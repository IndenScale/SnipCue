import AppKit
import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

enum BackgroundRecordingError: LocalizedError {
    case permissionDenied
    case microphoneDenied
    case windowNotFound
    case noVideo
    case alreadyRecording
    case writerSetupFailed(String)
    case noActiveSession
    case notPaused

    var errorDescription: String? {
        switch self {
        case .permissionDenied: "缺少屏幕录制权限，请在系统设置中允许 SnipCue。"
        case .microphoneDenied: "麦克风不可用，请检查系统授权和输入设备，或关闭麦克风。"
        case .windowNotFound: "找不到已授权的会议窗口，请重新列出窗口并确认目标。"
        case .noVideo: "未收到会议画面，请展开会议主窗口或切换到有画面的窗口后重试。"
        case .alreadyRecording: "已有后台会议录制正在进行中。"
        case .writerSetupFailed(let detail): "无法初始化分段视频写入器：\(detail)"
        case .noActiveSession: "当前没有进行中的后台会议录制。"
        case .notPaused: "录制未暂停，无需继续。"
        }
    }
}

/// Captures a single window (even when occluded) with app-isolated audio and optional mic,
/// writing fragmented HEVC MP4 segments via AVAssetWriter with automatic time-based rotation.
final class SegmentedHEVCStream: NSObject, SCStreamDelegate, SCStreamOutput, @unchecked Sendable {
    struct OutputSpec {
        let width: Int
        let height: Int
        let fps: Int32
        let videoBitrate: Int
        let audioBitrate: Int
        let captureAppAudio: Bool
        let microphone: Bool
        let segmentSeconds: Int
    }

    struct CompletedSegment {
        let index: Int
        let url: URL
        let startedAt: String
        let endedAt: String
        let offsetSeconds: Double
        let durationSeconds: Double
        let byteSize: Int64
        let status: String
    }

    private final class SegmentWriter {
        let index: Int
        let url: URL
        let startedAt: String
        let offsetSeconds: Double
        let writer: AVAssetWriter
        let videoInput: AVAssetWriterInput
        let appAudioInput: AVAssetWriterInput?
        let micAudioInput: AVAssetWriterInput?
        var sessionStarted = false
        var startPTS: CMTime = .invalid
        var lastPTS: CMTime = .invalid
        var lastVideoPTS: CMTime = .invalid
        var hasVideoFrame = false
        var hasAudioFrame = false

        init(index: Int, url: URL, startedAt: String, offsetSeconds: Double, spec: OutputSpec) throws {
            self.index = index
            self.url = url
            self.startedAt = startedAt
            self.offsetSeconds = offsetSeconds
            let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
            writer.shouldOptimizeForNetworkUse = false
            // Fragmented MP4 ensures crash/power-loss resilience up to the last 15s.
            writer.movieFragmentInterval = CMTime(seconds: 15, preferredTimescale: 600)

            let videoSettings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: spec.width,
                AVVideoHeightKey: spec.height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: spec.videoBitrate,
                    AVVideoMaxKeyFrameIntervalKey: max(1, Int(spec.fps) * 5),
                    AVVideoExpectedSourceFrameRateKey: Int(spec.fps),
                    AVVideoAllowFrameReorderingKey: false
                ]
            ]
            let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            vInput.expectsMediaDataInRealTime = true
            guard writer.canAdd(vInput) else {
                throw BackgroundRecordingError.writerSetupFailed("无法添加 HEVC 视频轨")
            }
            writer.add(vInput)

            var appInput: AVAssetWriterInput?
            if spec.captureAppAudio {
                let aSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 2,
                    AVEncoderBitRateKey: spec.audioBitrate
                ]
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aSettings)
                input.expectsMediaDataInRealTime = true
                guard writer.canAdd(input) else { throw BackgroundRecordingError.writerSetupFailed("无法添加应用音轨") }
                writer.add(input)
                appInput = input
            }

            var micInput: AVAssetWriterInput?
            if spec.microphone {
                let mSettings: [String: Any] = [
                    AVFormatIDKey: kAudioFormatMPEG4AAC,
                    AVSampleRateKey: 48_000,
                    AVNumberOfChannelsKey: 1,
                    AVEncoderBitRateKey: spec.audioBitrate
                ]
                let input = AVAssetWriterInput(mediaType: .audio, outputSettings: mSettings)
                input.expectsMediaDataInRealTime = true
                guard writer.canAdd(input) else { throw BackgroundRecordingError.writerSetupFailed("无法添加麦克风音轨") }
                writer.add(input)
                micInput = input
            }

            guard writer.startWriting() else {
                throw BackgroundRecordingError.writerSetupFailed(writer.error?.localizedDescription ?? "startWriting 失败")
            }
            self.writer = writer
            self.videoInput = vInput
            self.appAudioInput = appInput
            self.micAudioInput = micInput
        }

        var currentDuration: Double {
            guard sessionStarted, startPTS.isValid, lastPTS.isValid else { return 0 }
            return max(0, (lastPTS - startPTS).seconds)
        }
    }

    private let directory: URL
    let spec: OutputSpec
    private let writerQueue = DispatchQueue(label: "com.indenscale.SnipCue.bgWriter", qos: .utility)
    private var stream: SCStream!
    private let filter: SCContentFilter
    private let finishingSegments = DispatchGroup()
    // All stream and writer state below belongs to writerQueue.
    typealias StartInfo = (startTime: TimeInterval, videoState: BackgroundVideoState)
    private var pendingStart: CheckedContinuation<StartInfo, Error>?
    private var captureStarted = false
    private var frameTimer: DispatchSourceTimer?
    private var suspended = false
    private var blank = false
    private var snapshotInFlight = false
    private var lastFrameTime: TimeInterval = 0
    private var videoState: BackgroundVideoState?
    private var activeWriter: SegmentWriter?
    private var nextSegmentIndex: Int
    private var cumulativeOffset: Double
    private var isStopped = false

    // Callbacks delivered on MainActor
    var onSegmentStarted: (@MainActor (Int, URL, String, Double) -> Void)?
    var onSegmentFinished: (@MainActor (CompletedSegment) -> Void)?
    var onAudioPeak: (@MainActor (Double, Bool) -> Void)?
    var onStreamError: (@MainActor (Error) -> Void)?
    var onVideoState: (@MainActor (BackgroundVideoState) -> Void)?

    private var lastAudioReportTime: Double = 0

    static func computeOutputSize(width: Int, height: Int, preset: BackgroundRecordingPreset) -> (width: Int, height: Int) {
        let w = max(16, width)
        let h = max(16, height)
        let longEdge = max(w, h)
        let shortEdge = min(w, h)
        let scale = min(1.0, Double(preset.maxLongEdge) / Double(longEdge), Double(preset.maxShortEdge) / Double(shortEdge))
        func even(_ v: Int) -> Int { max(16, Int((Double(v) * scale).rounded()) & ~1) }
        return (even(w), even(h))
    }

    init(directory: URL, filter: SCContentFilter, spec: OutputSpec,
         startSegmentIndex: Int, initialOffsetSeconds: Double) throws {
        self.directory = directory
        self.filter = filter
        self.spec = spec
        self.nextSegmentIndex = startSegmentIndex
        self.cumulativeOffset = initialOffsetSeconds

        let config = SCStreamConfiguration()
        config.width = spec.width
        config.height = spec.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: spec.fps)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = true
        config.queueDepth = 4
        config.ignoreShadowsSingleWindow = true
        config.capturesAudio = spec.captureAppAudio
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = spec.microphone
        config.sampleRate = 48_000
        config.channelCount = 2

        super.init()
        stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: writerQueue)
        if spec.captureAppAudio {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: writerQueue)
        }
        if spec.microphone {
            try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: writerQueue)
        }
    }

    func start() async throws -> StartInfo {
        try await withCheckedThrowingContinuation { cont in
            writerQueue.async { [self] in
                self.pendingStart = cont
                do {
                    try self.openNextSegmentLocked()
                    self.stream.startCapture { error in
                        self.writerQueue.async {
                            if let error { self.failLocked(error); return }
                            guard !self.isStopped, self.pendingStart != nil else {
                                self.stream.stopCapture { _ in }
                                return
                            }
                            self.captureStarted = true
                            self.startFrameTimerLocked()
                            self.confirmStartIfReadyLocked()
                        }
                    }
                    self.writerQueue.asyncAfter(deadline: .now() + 5) { [weak self] in
                        guard let self, self.pendingStart != nil else { return }
                        self.failLocked(BackgroundRecordingError.noVideo)
                    }
                } catch {
                    self.failLocked(error)
                }
            }
        }
    }

    private func confirmStartIfReadyLocked() {
        guard captureStarted, let videoState, let seg = activeWriter, let cont = pendingStart else { return }
        pendingStart = nil
        // Start the session clock at the first stored sample (often audio).
        // Publish the first segment only once its video track has real content.
        let cb = onSegmentStarted
        Task { @MainActor in
            cb?(seg.index, seg.url, seg.startedAt, seg.offsetSeconds)
            cont.resume(returning: (seg.startPTS.seconds, videoState))
        }
    }

    private func setVideoStateLocked(_ next: BackgroundVideoState) {
        guard videoState != next else { return }
        videoState = next
        guard pendingStart == nil else { return }
        let cb = onVideoState
        Task { @MainActor in cb?(next) }
    }

    private func failLocked(_ error: Error) {
        guard !isStopped else { return }
        if let cont = pendingStart {
            pendingStart = nil
            cont.resume(throwing: error)
        } else if let cb = onStreamError {
            Task { @MainActor in cb(error) }
        }
    }

    func stop(discard: Bool = false) async -> CompletedSegment? {
        return await withCheckedContinuation { cont in
            writerQueue.async {
                self.isStopped = true
                self.frameTimer?.cancel()
                self.frameTimer = nil
                let end = CMClockGetTime(CMClockGetHostTimeClock())
                if self.captureStarted {
                    self.finishingSegments.enter()
                    self.stream.stopCapture { _ in self.finishingSegments.leave() }
                }
                let current = self.activeWriter
                self.activeWriter = nil
                self.finishingSegments.notify(queue: self.writerQueue) {
                    guard let current else { cont.resume(returning: nil); return }
                    if discard {
                        current.writer.cancelWriting()
                        try? FileManager.default.removeItem(at: current.url)
                        cont.resume(returning: nil)
                    } else {
                        self.finalizeWriter(current, end: end) { completed in
                            cont.resume(returning: completed)
                        }
                    }
                }
            }
        }
    }

    private func openNextSegmentLocked() throws {
        let idx = nextSegmentIndex
        nextSegmentIndex += 1
        let filename = String(format: "segment-%03d.mp4", idx)
        let url = directory.appendingPathComponent(filename)
        let startedAt = BackgroundRecordingStorage.iso8601()
        let offset = cumulativeOffset
        let seg = try SegmentWriter(index: idx, url: url, startedAt: startedAt, offsetSeconds: offset, spec: spec)
        activeWriter = seg
        guard pendingStart == nil else { return }
        let cb = onSegmentStarted
        Task { @MainActor in cb?(idx, url, startedAt, offset) }
    }

    private func finalizeWriter(_ seg: SegmentWriter, end: CMTime, completion: @escaping (CompletedSegment?) -> Void) {
        let endedAt = BackgroundRecordingStorage.iso8601()
        let hadMedia = seg.sessionStarted && (seg.hasVideoFrame || seg.hasAudioFrame)
        let duration = hadMedia ? max(seg.currentDuration, (end - seg.startPTS).seconds) : 0
        let report = {
            let size = (try? FileManager.default.attributesOfItem(atPath: seg.url.path)[.size] as? NSNumber)?.int64Value ?? 0
            let finalStatus = seg.writer.status == .completed && seg.hasVideoFrame && size > 0 ? "finalized" : "interrupted"
            let result = CompletedSegment(
                index: seg.index,
                url: seg.url,
                startedAt: seg.startedAt,
                endedAt: endedAt,
                offsetSeconds: seg.offsetSeconds,
                durationSeconds: duration,
                byteSize: size,
                status: finalStatus
            )
            completion(result)
        }
        guard hadMedia, seg.writer.status == .writing else {
            if seg.writer.status == .writing { seg.writer.cancelWriting() }
            report()
            return
        }
        if end > seg.lastPTS { seg.writer.endSession(atSourceTime: end) }
        seg.videoInput.markAsFinished()
        seg.appAudioInput?.markAsFinished()
        seg.micAudioInput?.markAsFinished()
        seg.writer.finishWriting(completionHandler: report)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        writerQueue.async { self.failLocked(error) }
    }

    // Some off-Space windows send only .suspended and audio. A single-window
    // screenshot can still return a fresh image for the same SCContentFilter.
    // Never switch to a display capture or reuse an image from another target.
    private func startFrameTimerLocked() {
        let timer = DispatchSource.makeTimerSource(queue: writerQueue)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
        timer.setEventHandler { [weak self] in self?.refreshFrameIfNeededLocked() }
        frameTimer = timer
        timer.resume()
    }

    private func refreshFrameIfNeededLocked() {
        guard !isStopped else { return }
        let age = ProcessInfo.processInfo.systemUptime - lastFrameTime
        if videoState != nil, age > 3, suspended || blank {
            setVideoStateLocked(.unavailable)
        }
        // A static slide may produce no new stream samples at a rotation boundary.
        guard !blank, !snapshotInFlight, suspended || activeWriter?.hasVideoFrame == false || age >= 2 else { return }
        snapshotInFlight = true
        let config = SCStreamConfiguration()
        config.width = spec.width
        config.height = spec.height
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.ignoreShadowsSingleWindow = true
        config.showsCursor = false
        // captureSampleBuffer can wait indefinitely for live stream updates on
        // a hidden window. captureImage can read its existing backing store.
        let pts = CMClockGetTime(CMClockGetHostTimeClock())
        SCScreenshotManager.captureImage(contentFilter: filter, configuration: config) { [weak self] image, _ in
            guard let self else { return }
            self.writerQueue.async {
                self.snapshotInFlight = false
                guard !self.isStopped, !self.blank, let image, self.lastFrameTime < pts.seconds,
                      let sample = Self.videoSample(image, at: pts) else { return }
                self.appendLocked(sample, type: .screen, snapshot: true)
            }
        }
    }

    private static func videoSample(_ image: CGImage, at pts: CMTime) -> CMSampleBuffer? {
        let width = image.width, height = image.height
        var buffer: CVPixelBuffer?
        let attrs = [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary
        guard CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attrs, &buffer) == kCVReturnSuccess,
              let buffer, CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else { return nil }
        let visible: Bool = {
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let flags = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            guard let base = CVPixelBufferGetBaseAddress(buffer),
                  let context = CGContext(data: base, width: width, height: height, bitsPerComponent: 8,
                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer), space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: flags) else { return false }
            context.setBlendMode(.copy)
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return hasVisiblePixels(base, width: width, height: height, stride: CVPixelBufferGetBytesPerRow(buffer))
        }()
        guard visible else { return nil }
        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: nil, imageBuffer: buffer,
                                                          formatDescriptionOut: &format) == noErr, let format else { return nil }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: nil, imageBuffer: buffer, formatDescription: format,
                                                       sampleTiming: &timing, sampleBufferOut: &sample) == noErr else { return nil }
        return sample
    }

    // A never-rendered window can have an entirely transparent backing store.
    // Opaque black content is still a valid meeting frame.
    private static func hasVisiblePixels(_ base: UnsafeMutableRawPointer, width: Int, height: Int, stride rowBytes: Int) -> Bool {
        for y in stride(from: 0, to: height, by: max(1, height / 32)) {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in stride(from: 0, to: width, by: max(1, width / 32)) where row[x * 4 + 3] != 0 { return true }
        }
        return false
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !isStopped else { return }
        if type == .screen {
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
               let rawStatus = attachments.first?[.status] as? Int,
               let status = SCFrameStatus(rawValue: rawStatus) {
                switch status {
                case .suspended: suspended = true; return
                case .blank, .stopped: blank = true; return
                case .complete, .started: suspended = false; blank = false
                case .idle: break
                @unknown default: return
                }
            }
            guard sampleBuffer.imageBuffer != nil else { return }
        }
        appendLocked(sampleBuffer, type: type)
    }

    private func appendLocked(_ sampleBuffer: CMSampleBuffer, type: SCStreamOutputType, snapshot: Bool = false) {
        guard CMSampleBufferIsValid(sampleBuffer), CMSampleBufferDataIsReady(sampleBuffer) else { return }
        let pts = sampleBuffer.presentationTimeStamp
        guard pts.isNumeric else { return }
        if type == .audio || type == .microphone {
            reportAudioLevelIfNeeded(sampleBuffer, isMic: type == .microphone)
        }
        guard let seg = activeWriter else { return }

        // Use the same boundary for the old segment end and the new segment offset.
        if seg.sessionStarted && (pts - seg.startPTS).seconds >= Double(spec.segmentSeconds) {
            let finishedSeg = seg
            cumulativeOffset += (pts - finishedSeg.startPTS).seconds
            activeWriter = nil
            finishingSegments.enter()
            finalizeWriter(finishedSeg, end: pts) { completed in
                Task { @MainActor in
                    if let completed { self.onSegmentFinished?(completed) }
                    self.finishingSegments.leave()
                }
            }
            do {
                try openNextSegmentLocked()
            } catch {
                failLocked(error)
                return
            }
        }

        guard let writerSeg = activeWriter else { return }
        guard writerSeg.writer.status == .writing else {
            failLocked(writerSeg.writer.error ?? RecordingFailure.media)
            return
        }

        if !writerSeg.sessionStarted {
            // Keep the first audio packets even if a video frame is still in flight.
            writerSeg.writer.startSession(atSourceTime: pts)
            writerSeg.sessionStarted = true
            writerSeg.startPTS = pts
            writerSeg.lastPTS = pts
        }

        if pts < writerSeg.startPTS { return }

        switch type {
        case .screen:
            if writerSeg.lastVideoPTS.isValid && pts <= writerSeg.lastVideoPTS { return }
            if writerSeg.videoInput.isReadyForMoreMediaData {
                if writerSeg.videoInput.append(sampleBuffer) {
                    writerSeg.hasVideoFrame = true
                    writerSeg.lastVideoPTS = pts
                    lastFrameTime = ProcessInfo.processInfo.systemUptime
                    setVideoStateLocked(snapshot && (suspended || videoState != .streaming) ? .windowSnapshot : .streaming)
                    confirmStartIfReadyLocked()
                    if pts > writerSeg.lastPTS { writerSeg.lastPTS = pts }
                }
            }
        case .audio:
            if let input = writerSeg.appAudioInput, input.isReadyForMoreMediaData {
                if input.append(sampleBuffer) {
                    writerSeg.hasAudioFrame = true
                    if pts > writerSeg.lastPTS { writerSeg.lastPTS = pts }
                }
            }
        case .microphone:
            if let input = writerSeg.micAudioInput, input.isReadyForMoreMediaData {
                if input.append(sampleBuffer) {
                    writerSeg.hasAudioFrame = true
                    if pts > writerSeg.lastPTS { writerSeg.lastPTS = pts }
                }
            }
        @unknown default:
            break
        }
    }

    private func reportAudioLevelIfNeeded(_ sampleBuffer: CMSampleBuffer, isMic: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastAudioReportTime >= 0.25 else { return }
        guard let format = sampleBuffer.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM,
              let block = sampleBuffer.dataBuffer else { return }

        var peak: Double = 0
        let byteLen = CMBlockBufferGetDataLength(block)
        guard byteLen > 0, byteLen <= 1_048_576 else { return }

        if (asbd.mFormatFlags & kAudioFormatFlagIsFloat) != 0 && asbd.mBitsPerChannel == 32 {
            let count = byteLen / 4
            var samples = [Float](repeating: 0, count: count)
            let status = samples.withUnsafeMutableBytes { buf in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 4, destination: buf.baseAddress!)
            }
            if status == noErr {
                var m: Float = 0
                for s in samples { let a = abs(s); if a > m { m = a } }
                peak = Double(min(1.0, m))
            }
        } else if (asbd.mFormatFlags & kAudioFormatFlagIsSignedInteger) != 0 && asbd.mBitsPerChannel == 16 {
            let count = byteLen / 2
            var samples = [Int16](repeating: 0, count: count)
            let status = samples.withUnsafeMutableBytes { buf in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count * 2, destination: buf.baseAddress!)
            }
            if status == noErr {
                var m: Int32 = 0
                for s in samples { let a = abs(Int32(s)); if a > m { m = a } }
                peak = min(1.0, Double(m) / 32768.0)
            }
        }

        lastAudioReportTime = now
        let cb = onAudioPeak
        Task { @MainActor in cb?(peak, isMic) }
    }
}

/// Manages a single active background meeting recording session, metadata persistence,
/// meeting state heuristics (end, free-tier limit, migration candidates, extended silence),
/// and sleep/disk protection.
@MainActor final class BackgroundRecordingManager: ObservableObject {
    static let shared = BackgroundRecordingManager()

    enum State: String {
        case idle, starting, recording, pausing, paused, resuming, switching, stopping
    }

    @Published private(set) var state: State = .idle
    @Published private(set) var elapsedSeconds: Double = 0
    @Published private(set) var totalBytes: Int64 = 0
    @Published private(set) var currentSegmentIndex: Int = 0
    @Published private(set) var latestAlert: String?
    @Published private(set) var migrationCandidates: [MeetingWindowCandidate] = []
    @Published private(set) var metadata: BackgroundSessionMetadata?

    var isActive: Bool { state != .idle }
    var sessionDirectory: URL? { metadata.map { URL(fileURLWithPath: $0.directory, isDirectory: true) } }
    var onStateChanged: (() -> Void)?

    private var stream: SegmentedHEVCStream?
    private var lease: BackgroundRecordingLease?
    private var commandObserver: NSObjectProtocol?
    private var access: AgentAccess?
    var visibleSwitchTargets: [MeetingWindowCandidate] { MeetingHeuristics.listWindows(allowedBy: access) }
    private var baseDirectory: String?
    private var sleepActivity: NSObjectProtocol?
    private var tickTimer: Timer?
    private var monitorTimer: Timer?
    private var segmentStartUptime: Double = 0
    private var accumulatedDuration: Double = 0
    private var nextSegmentIndex: Int = 1
    private var currentSegmentURL: URL?

    // Silence & audio activity tracking
    private let silenceThreshold: Double = 0.012
    private var bucketStartSeconds: Double = 0
    private var bucketPeak: Double = 0
    private var lastAudioActiveUptime: Double = 0
    private var silenceAlertSent = false
    private var lastObservedTitle: String = ""
    private var windowClosedNotified = false
    private var knownSiblingWindowIDs: Set<CGWindowID> = []
    private var notifiedMigrationIDs: Set<CGWindowID> = []
    private var lastTitleSignalKey: String = ""
    private var lastDiskCheckUptime: Double = 0
    private var lastMetadataFlushUptime: Double = 0

    func start(windowID: CGWindowID, options: BackgroundRecordingOptions, access: AgentAccess? = nil,
               baseDirectory: String? = nil, notify: Bool = true) async throws -> BackgroundSessionMetadata {
        guard state == .idle else { throw BackgroundRecordingError.alreadyRecording }
        guard MacCapabilities.screenCapture.canRun else { throw BackgroundRecordingError.permissionDenied }
        state = .starting
        metadata = nil
        self.access = access
        self.baseDirectory = BackgroundRecordingStorage.meetingsRoot(baseDirectory: baseDirectory).deletingLastPathComponent().path
        onStateChanged?()

        do {
            let (scWindow, target) = try await resolveSCWindow(windowID: windowID)
            lease = try BackgroundRecordingLease(baseDirectory: self.baseDirectory)
            guard BackgroundRecordingStorage.readActivePointer(baseDirectory: self.baseDirectory) == nil else {
                throw BackgroundRecordingError.alreadyRecording
            }
            if options.microphone {
                guard await AVCaptureDevice.requestAccess(for: .audio), AVCaptureDevice.default(for: .audio) != nil else {
                    throw BackgroundRecordingError.microphoneDenied
                }
            }
            let sessionId = UUID().uuidString
            let dir = try BackgroundRecordingStorage.createSessionDirectory(
                appName: target.appName, sessionId: sessionId, baseDirectory: self.baseDirectory
            )
            let outSize = SegmentedHEVCStream.computeOutputSize(
                width: target.width, height: target.height, preset: options.preset
            )
            var audioTracks: [BackgroundAudioTrackInfo] = []
            if options.captureAppAudio {
                audioTracks.append(BackgroundAudioTrackInfo(
                    trackIndex: audioTracks.count + 1, source: "app_audio", codec: "aac",
                    sampleRate: 48_000, channels: 2, bitrateKbps: options.preset.audioBitrate / 1000
                ))
            }
            if options.microphone {
                audioTracks.append(BackgroundAudioTrackInfo(
                    trackIndex: audioTracks.count + 1, source: "microphone", codec: "aac",
                    sampleRate: 48_000, channels: 1, bitrateKbps: options.preset.audioBitrate / 1000
                ))
            }

            let nowISO = BackgroundRecordingStorage.iso8601()
            let meta = BackgroundSessionMetadata(
                sessionId: sessionId,
                state: "recording",
                directory: dir.path,
                startedAt: nowISO,
                updatedAt: nowISO,
                endedAt: nil,
                durationSeconds: 0,
                totalBytes: 0,
                stopReason: nil,
                target: target,
                options: options,
                audioTracks: audioTracks,
                segments: [],
                bookmarks: [],
                events: [BackgroundEvent(
                    t: 0, wallTime: nowISO, kind: "session_started",
                    message: "开始后台录制 \(target.appName)\(target.title.isEmpty ? "" : " · \(target.title)")",
                    details: ["bundleId": target.bundleID, "windowId": String(target.windowID), "preset": options.preset.rawValue]
                )],
                audioActivity: [],
                pendingAlerts: []
            )

            metadata = meta
            accumulatedDuration = 0
            elapsedSeconds = 0
            totalBytes = 0
            nextSegmentIndex = 1
            currentSegmentIndex = 1
            latestAlert = nil
            migrationCandidates = []
            bucketStartSeconds = 0
            bucketPeak = 0
            silenceAlertSent = false
            windowClosedNotified = false
            lastObservedTitle = target.title
            lastTitleSignalKey = ""
            notifiedMigrationIDs = []
            knownSiblingWindowIDs = Set(visibleSwitchTargets.map(\.windowID))
            lastAudioActiveUptime = ProcessInfo.processInfo.systemUptime
            lastDiskCheckUptime = lastAudioActiveUptime
            lastMetadataFlushUptime = lastAudioActiveUptime

            sleepActivity = ProcessInfo.processInfo.beginActivity(
                options: [.idleSystemSleepDisabled, .suddenTerminationDisabled, .automaticTerminationDisabled],
                reason: "SnipCue Background Meeting Recording"
            )

            let video = try await launchStream(scWindow: scWindow, outSize: outSize, options: options, directory: dir)
            state = .recording
            commandObserver = SnipCueCLI.observeMeetingCommands(for: self, sessionID: sessionId)
            setVideoState(video, initialSize: scWindow.frame.size)
            try saveMetadata()
            startTimers()
            if notify {
                MeetingNotifier.shared.prepare()
            }
            onStateChanged?()
            return metadata!
        } catch {
            if let stream { _ = await stream.stop() }
            cleanupAfterFailure()
            throw error
        }
    }

    func pause() async {
        guard state == .recording, let current = stream else { return }
        updateElapsedTime()
        state = .pausing
        onStateChanged?()
        stopTimers()
        if let completed = await current.stop() {
            recordCompletedSegment(completed)
        }
        stream = nil
        accumulatedDuration = elapsedSeconds
        state = .paused
        metadata?.state = "paused"
        setVideoState(nil)
        appendEvent(kind: "paused", message: "录制已暂停")
        persistMetadata()
        onStateChanged?()
    }

    func resume() async throws {
        guard state == .paused, let meta = metadata else { throw BackgroundRecordingError.notPaused }
        state = .resuming
        defer { if state == .resuming { state = .paused; onStateChanged?() } }
        let dir = URL(fileURLWithPath: meta.directory, isDirectory: true)
        let expected = MCPWindow.Identity(id: meta.target.windowID, pid: meta.target.pid, application: meta.target.bundleID)
        let (scWindow, target) = try await resolveSCWindow(windowID: meta.target.windowID, expected: expected)
        let outSize = SegmentedHEVCStream.computeOutputSize(width: target.width, height: target.height, preset: meta.options.preset)
        let video = try await launchStream(scWindow: scWindow, outSize: outSize, options: meta.options, directory: dir)
        state = .recording
        lastAudioActiveUptime = segmentStartUptime
        silenceAlertSent = false
        metadata?.state = "recording"
        metadata?.target = target
        appendEvent(kind: "resumed", message: "录制已继续")
        setVideoState(video, initialSize: scWindow.frame.size)
        startTimers()
        persistMetadata()
        onStateChanged?()
    }

    func switchTarget(windowID: CGWindowID, expected: MCPWindow.Identity? = nil) async throws {
        guard state == .recording || state == .paused, let meta = metadata else {
            throw BackgroundRecordingError.noActiveSession
        }
        let previous = state
        state = .switching
        defer { if state == .switching { state = previous; onStateChanged?() } }
        let (scWindow, newTarget) = try await resolveSCWindow(windowID: windowID, expected: expected)
        if let current = stream {
            updateElapsedTime()
            stopTimers()
            if let completed = await current.stop() {
                recordCompletedSegment(completed)
            }
            stream = nil
            accumulatedDuration = elapsedSeconds
            setVideoState(nil)
        }
        var video: BackgroundVideoState?
        if previous == .recording {
            let dir = URL(fileURLWithPath: meta.directory, isDirectory: true)
            let outSize = SegmentedHEVCStream.computeOutputSize(width: newTarget.width, height: newTarget.height, preset: meta.options.preset)
            do {
                video = try await launchStream(scWindow: scWindow, outSize: outSize, options: meta.options, directory: dir)
            } catch {
                state = .paused
                metadata?.state = "paused"
                appendEvent(kind: "paused", message: "新窗口启动失败，已暂停。可继续录制原窗口或重新切换。")
                persistMetadata()
                onStateChanged?()
                throw error
            }
            lastAudioActiveUptime = segmentStartUptime
            silenceAlertSent = false
            startTimers()
        }
        state = previous
        metadata?.target = newTarget
        lastObservedTitle = newTarget.title
        lastTitleSignalKey = ""
        windowClosedNotified = false
        latestAlert = nil
        migrationCandidates.removeAll { $0.windowID == windowID }
        appendEvent(
            kind: "target_switched",
            message: "已切换录制目标至 \(newTarget.appName)\(newTarget.title.isEmpty ? "" : " · \(newTarget.title)")",
            details: ["windowId": String(newTarget.windowID), "bundleId": newTarget.bundleID, "title": newTarget.title]
        )
        setVideoState(video, initialSize: scWindow.frame.size)
        persistMetadata()
        onStateChanged?()
    }

    @discardableResult
    func addBookmark(label: String? = nil) -> BackgroundBookmark? {
        guard state == .recording || state == .paused, metadata != nil else { return nil }
        if state == .recording { updateElapsedTime() }
        let nowISO = BackgroundRecordingStorage.iso8601()
        let text = (label?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
            ?? "重点标记 #\((metadata?.bookmarks.count ?? 0) + 1)"
        let mark = BackgroundBookmark(
            t: (elapsedSeconds * 10).rounded() / 10,
            wallTime: nowISO,
            label: text,
            segmentIndex: max(1, currentSegmentIndex)
        )
        metadata?.bookmarks.append(mark)
        appendEvent(kind: "bookmark", message: "书签：\(text)")
        persistMetadata()
        onStateChanged?()
        return mark
    }

    @discardableResult
    func stop(reason: String = "manual") async -> BackgroundSessionMetadata? {
        // EOF or app quit can arrive while the owner is finishing a CLI transition.
        while state != .idle && state != .recording && state != .paused {
            try? await Task.sleep(for: .milliseconds(25))
        }
        guard state != .idle else { return metadata }
        if state == .recording { updateElapsedTime() }
        state = .stopping
        onStateChanged?()
        stopTimers()
        flushAudioBucketIfNeeded()
        if let current = stream {
            if let completed = await current.stop() {
                recordCompletedSegment(completed)
            }
            stream = nil
        }
        let nowISO = BackgroundRecordingStorage.iso8601()
        metadata?.state = "stopped"
        setVideoState(nil)
        metadata?.endedAt = nowISO
        metadata?.updatedAt = nowISO
        metadata?.stopReason = reason
        metadata?.durationSeconds = (elapsedSeconds * 10).rounded() / 10
        recomputeTotalBytes()
        appendEvent(kind: "session_stopped", message: "后台录制已结束（原因：\(reason)）")
        persistMetadata(clearActive: true)

        let finalMeta = metadata
        releaseOwnership()
        releaseSleepAssertion()
        state = .idle
        currentSegmentURL = nil
        latestAlert = nil
        migrationCandidates = []
        onStateChanged?()
        return finalMeta
    }

    private func resolveSCWindow(windowID: CGWindowID, expected: MCPWindow.Identity? = nil) async throws -> (SCWindow, BackgroundTargetWindow) {
        guard MacCapabilities.screenCapture.canRun else { throw BackgroundRecordingError.permissionDenied }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        guard let scWindow = content.windows.first(where: { $0.windowID == windowID }),
              scWindow.isCaptureTarget(allowedBy: access), let app = scWindow.owningApplication else {
            throw BackgroundRecordingError.windowNotFound
        }
        if let expected, expected != MCPWindow.Identity(id: windowID, pid: app.processID, application: app.bundleIdentifier) {
            throw BackgroundRecordingError.windowNotFound
        }
        let pixelScale = CGFloat(SCContentFilter(desktopIndependentWindow: scWindow).pointPixelScale)
        let scale = pixelScale.isFinite && pixelScale > 0 ? pixelScale : (NSScreen.main?.backingScaleFactor ?? 1)
        let pixelW = max(16, Int((scWindow.frame.width * scale).rounded()))
        let pixelH = max(16, Int((scWindow.frame.height * scale).rounded()))
        let target = BackgroundTargetWindow(
            windowID: scWindow.windowID,
            pid: app.processID,
            bundleID: app.bundleIdentifier,
            appName: app.applicationName,
            title: scWindow.title ?? "",
            width: pixelW,
            height: pixelH
        )
        return (scWindow, target)
    }

    private func launchStream(scWindow: SCWindow, outSize: (width: Int, height: Int),
                              options: BackgroundRecordingOptions, directory: URL) async throws -> BackgroundVideoState {
        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let spec = SegmentedHEVCStream.OutputSpec(
            width: outSize.width,
            height: outSize.height,
            fps: options.preset.fps,
            videoBitrate: options.preset.videoBitrate,
            audioBitrate: options.preset.audioBitrate,
            captureAppAudio: options.captureAppAudio,
            microphone: options.microphone,
            segmentSeconds: options.segmentSeconds
        )
        let recorder = try SegmentedHEVCStream(
            directory: directory,
            filter: filter,
            spec: spec,
            startSegmentIndex: nextSegmentIndex,
            initialOffsetSeconds: accumulatedDuration
        )
        recorder.onSegmentStarted = { [weak self, weak recorder] index, url, startedAt, offset in
            guard let self, let recorder, self.stream === recorder else { return }
            self.currentSegmentIndex = index
            self.nextSegmentIndex = max(self.nextSegmentIndex, index + 1)
            self.currentSegmentURL = url
            let info = BackgroundSegmentInfo(
                index: index,
                filename: url.lastPathComponent,
                path: url.path,
                startedAt: startedAt,
                endedAt: nil,
                offsetSeconds: (offset * 10).rounded() / 10,
                durationSeconds: 0,
                byteSize: 0,
                width: spec.width,
                height: spec.height,
                fps: Int(spec.fps),
                videoCodec: "hevc",
                videoBitrateKbps: spec.videoBitrate / 1000,
                audioBitrateKbps: spec.audioBitrate / 1000,
                status: "recording"
            )
            self.metadata?.segments.append(info)
            if self.state == .recording && index > 1 {
                // The one-second UI timer can lag behind the actual media boundary.
                self.updateElapsedTime()
                self.appendEvent(kind: "segment_rotated", message: "已自动切分至第 \(index) 段（\(url.lastPathComponent)）",
                                 at: info.offsetSeconds)
            }
            if self.state == .recording { self.persistMetadata() }
            self.onStateChanged?()
        }
        recorder.onSegmentFinished = { [weak self, weak recorder] completed in
            guard let self, let recorder, self.stream === recorder else { return }
            self.recordCompletedSegment(completed)
            if self.state == .recording { self.persistMetadata() }
            self.onStateChanged?()
        }
        recorder.onAudioPeak = { [weak self, weak recorder] peak, isMic in
            guard let self, let recorder, self.stream === recorder, self.state == .recording else { return }
            if !isMic {
                self.handleAppAudioPeak(peak)
            }
        }
        recorder.onVideoState = { [weak self, weak recorder] video in
            guard let self, let recorder, self.stream === recorder, self.state == .recording else { return }
            self.updateElapsedTime()
            self.setVideoState(video)
            self.persistMetadata()
            self.onStateChanged?()
        }
        recorder.onStreamError = { [weak self, weak recorder] _ in
            guard let self, let recorder, self.stream === recorder, self.state == .recording else { return }
            self.emitAlert(
                kind: "stream_interrupted",
                message: "会议采集中断，已保留完成的分片。请检查目标窗口和录制目录后重新录制。",
                notifyTitle: "后台录制流已中断"
            )
            Task { await self.stop(reason: "stream_interrupted") }
        }
        stream = recorder
        do {
            let info = try await recorder.start()
            segmentStartUptime = info.startTime
            return info.videoState
        } catch {
            _ = await recorder.stop(discard: true)
            stream = nil
            metadata?.segments.removeAll { $0.status == "recording" }
            throw error
        }
    }

    private func setVideoState(_ next: BackgroundVideoState?, initialSize: CGSize? = nil) {
        let previous = metadata?.videoState
        guard previous != next else { return }
        metadata?.videoState = next
        var kinds: Set<String> = ["video_suspended", "video_unavailable"]
        if next == nil { kinds.insert("small_window") }
        if let latestAlert, metadata?.pendingAlerts.contains(where: { kinds.contains($0.kind) && $0.message == latestAlert }) == true {
            self.latestAlert = nil
        }
        metadata?.pendingAlerts.removeAll { kinds.contains($0.kind) }
        guard let next else { return }
        if next == .streaming {
            if previous != nil { appendEvent(kind: "video_resumed", message: "会议窗口已恢复实时画面。") }
        } else {
            let kind = next == .windowSnapshot ? "video_suspended" : "video_unavailable"
            let message = next == .windowSnapshot
                ? "窗口画面可能停在最后一帧。请展开会议主窗口，可用其他窗口遮挡。"
                : "暂时收不到会议画面，请展开会议主窗口或切换目标。"
            appendEvent(kind: kind, message: message)
            if let event = metadata?.events.last { enqueueAlert(event) }
            latestAlert = message
            if previous != nil { MeetingNotifier.shared.post(title: "会议画面暂停更新", body: message) }
        }
        // The encoder dimensions are fixed until a new segment is started by a
        // resume or switch. A live feed can still be encoded at thumbnail size.
        if let initialSize, MeetingHeuristics.isSmallWindow(initialSize) {
            let message = "录制窗口过小。请切换到主窗，或展开该窗口后暂停再继续，以恢复清晰度。"
            appendEvent(kind: "small_window", message: message)
            if let event = metadata?.events.last { enqueueAlert(event) }
            latestAlert = message
        } else if latestAlert == nil {
            latestAlert = metadata?.pendingAlerts.last(where: { $0.kind == "small_window" })?.message
        }
    }

    private func recordCompletedSegment(_ completed: SegmentedHEVCStream.CompletedSegment) {
        guard var meta = metadata else { return }
        if let idx = meta.segments.firstIndex(where: { $0.index == completed.index }) {
            meta.segments[idx].endedAt = completed.endedAt
            meta.segments[idx].durationSeconds = (completed.durationSeconds * 10).rounded() / 10
            meta.segments[idx].byteSize = completed.byteSize
            meta.segments[idx].status = completed.status
        }
        metadata = meta
        recomputeTotalBytes()
    }

    private func handleAppAudioPeak(_ peak: Double) {
        if peak > bucketPeak { bucketPeak = peak }
        let now = ProcessInfo.processInfo.systemUptime
        if peak >= silenceThreshold {
            lastAudioActiveUptime = now
            if silenceAlertSent {
                silenceAlertSent = false
                latestAlert = nil
                appendEvent(kind: "audio_resumed", message: "检测到会议声音恢复")
                onStateChanged?()
            }
        }
        if elapsedSeconds - bucketStartSeconds >= 10 {
            flushAudioBucketIfNeeded()
        }
    }

    private func flushAudioBucketIfNeeded() {
        guard metadata?.options.captureAppAudio == true, elapsedSeconds > bucketStartSeconds else { return }
        let bucket = AudioActivityBucket(
            t: (bucketStartSeconds * 10).rounded() / 10,
            peak: (bucketPeak * 1000).rounded() / 1000,
            active: bucketPeak >= silenceThreshold
        )
        metadata?.audioActivity.append(bucket)
        bucketStartSeconds = elapsedSeconds
        bucketPeak = 0
    }

    private func startTimers() {
        stopTimers()
        tickTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.onTick() }
        }
        monitorTimer = Timer.scheduledTimer(withTimeInterval: 3.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pollMeetingState() }
        }
    }

    private func stopTimers() {
        tickTimer?.invalidate(); tickTimer = nil
        monitorTimer?.invalidate(); monitorTimer = nil
    }

    private func updateElapsedTime() {
        let now = ProcessInfo.processInfo.systemUptime
        elapsedSeconds = accumulatedDuration + max(0, now - segmentStartUptime)
        metadata?.durationSeconds = (elapsedSeconds * 10).rounded() / 10
    }

    private func onTick() {
        guard state == .recording else { return }
        let now = ProcessInfo.processInfo.systemUptime
        updateElapsedTime()
        recomputeTotalBytes()

        if now - lastMetadataFlushUptime >= 15 {
            lastMetadataFlushUptime = now
            persistMetadata()
        }
        if now - lastDiskCheckUptime >= 30 {
            lastDiskCheckUptime = now
            checkDiskSpace()
        }
        onStateChanged?()
    }

    private func checkDiskSpace() {
        guard let dir = sessionDirectory,
              let free = BackgroundRecordingStorage.availableDiskBytes(at: dir) else { return }
        let minBytes: Int64 = 500 * 1024 * 1024
        if free < minBytes {
            emitAlert(
                kind: "low_disk_space",
                message: "可用磁盘空间不足 500 MB，已自动停止并保存当前会议分片。",
                notifyTitle: "磁盘空间不足，已自动保存录制"
            )
            Task { await self.stop(reason: "low_disk_space") }
        }
    }

    private func pollMeetingState() {
        guard state == .recording, let meta = metadata else { return }
        let target = meta.target

        // 1. Extended silence detection
        if meta.options.captureAppAudio && meta.options.silenceAlertMinutes > 0 && !silenceAlertSent {
            let silentFor = ProcessInfo.processInfo.systemUptime - lastAudioActiveUptime
            if silentFor >= Double(meta.options.silenceAlertMinutes * 60) {
                silenceAlertSent = true
                let mins = meta.options.silenceAlertMinutes
                emitAlert(
                    kind: "extended_silence",
                    message: "目标应用已连续静音 \(mins) 分钟，会议可能已结束或中场休息。",
                    notifyTitle: "会议已持续静音 \(mins) 分钟"
                )
            }
        }

        // A missing NSRunningApplication is not proof of exit (e.g. multiple
        // Chrome instances). Only terminate when the process is actually gone.
        if kill(target.pid, 0) != 0 && errno == ESRCH {
            emitAlert(
                kind: "app_terminated",
                message: "\(target.appName) 已退出，正在保存会议录制分片。",
                notifyTitle: "会议应用已退出"
            )
            Task { await self.stop(reason: "app_terminated") }
            return
        }

        // 3. The target need not be on the current desktop.
        let windows = MeetingHeuristics.listWindows(including: target, allowedBy: access)
        if let current = windows.first(where: { $0.windowID == target.windowID && $0.pid == target.pid }) {
            windowClosedNotified = false
            if current.title != lastObservedTitle {
                lastObservedTitle = current.title
                metadata?.target.title = current.title
                appendEvent(
                    kind: "window_title_changed",
                    message: "窗口标题变更为：\(current.title.isEmpty ? "（无标题）" : current.title)",
                    details: ["title": current.title]
                )
                if let signal = MeetingHeuristics.detectTitleSignal(current.title) {
                    let key = "\(signal.kind):\(current.title)"
                    if key != lastTitleSignalKey {
                        lastTitleSignalKey = key
                        emitAlert(
                            kind: signal.kind,
                            message: signal.message,
                            notifyTitle: signal.kind == "free_limit_signal" ? "检测到会议免费时长提醒" : "检测到会议可能已结束"
                        )
                    }
                }
            }
        } else if !windowClosedNotified {
            windowClosedNotified = true
            emitAlert(
                kind: "window_closed",
                message: "找不到目标窗口，请确认会议是否已结束或切换到新窗口。",
                notifyTitle: "找不到会议窗口"
            )
        }

        // 4. Detect migration candidates (newly appeared meeting/sibling windows)
        let newCandidates = windows.filter { candidate in
            candidate.windowID != target.windowID &&
            !knownSiblingWindowIDs.contains(candidate.windowID) &&
            (candidate.pid == target.pid || candidate.bundleID == target.bundleID || candidate.isKnownMeetingApp)
        }
        for candidate in newCandidates where !notifiedMigrationIDs.contains(candidate.windowID) {
            notifiedMigrationIDs.insert(candidate.windowID)
            knownSiblingWindowIDs.insert(candidate.windowID)
            migrationCandidates.append(candidate)
            if windowClosedNotified || silenceAlertSent || lastTitleSignalKey.hasPrefix("free_limit") {
                emitAlert(
                    kind: "migration_candidate",
                    message: "检测到新会议窗口：\(candidate.appName)\(candidate.title.isEmpty ? "" : " · \(candidate.title)")，可在菜单栏一键切换目标继续录制。",
                    notifyTitle: "检测到新会议窗口（可能已迁移）",
                    details: [
                        "candidateWindowId": String(candidate.windowID),
                        "candidateApp": candidate.appName,
                        "candidateBundleId": candidate.bundleID,
                        "candidateTitle": candidate.title
                    ]
                )
            } else {
                appendEvent(
                    kind: "migration_candidate",
                    message: "发现同应用/会议新窗口：\(candidate.appName) · \(candidate.title)",
                    details: ["candidateWindowId": String(candidate.windowID), "candidateTitle": candidate.title]
                )
            }
        }
    }

    private func appendEvent(kind: String, message: String, details: [String: String]? = nil, at time: Double? = nil) {
        let ev = BackgroundEvent(
            t: ((time ?? elapsedSeconds) * 10).rounded() / 10,
            wallTime: BackgroundRecordingStorage.iso8601(),
            kind: kind,
            message: message,
            details: details
        )
        metadata?.events.append(ev)
    }

    private func emitAlert(kind: String, message: String, notifyTitle: String, details: [String: String]? = nil) {
        let ev = BackgroundEvent(
            t: (elapsedSeconds * 10).rounded() / 10,
            wallTime: BackgroundRecordingStorage.iso8601(),
            kind: kind,
            message: message,
            details: details
        )
        metadata?.events.append(ev)
        enqueueAlert(ev)
        latestAlert = message
        persistMetadata()
        MeetingNotifier.shared.post(title: notifyTitle, body: message)
        onStateChanged?()
    }

    private func enqueueAlert(_ event: BackgroundEvent) {
        metadata?.pendingAlerts.append(event)
        if let count = metadata?.pendingAlerts.count, count > 20 {
            metadata?.pendingAlerts.removeFirst(count - 20)
        }
    }

    private func recomputeTotalBytes() {
        guard let meta = metadata else { totalBytes = 0; return }
        var sum: Int64 = 0
        for seg in meta.segments {
            if seg.status == "recording" {
                let liveSize = (try? FileManager.default.attributesOfItem(atPath: seg.path)[.size] as? NSNumber)?.int64Value ?? seg.byteSize
                sum += liveSize
            } else {
                sum += seg.byteSize
            }
        }
        totalBytes = sum
        metadata?.totalBytes = sum
    }

    private func persistMetadata(clearActive: Bool = false) {
        do { try saveMetadata(clearActive: clearActive) }
        catch {
            latestAlert = "无法保存会议记录，请检查录制目录和可用空间。"
            if clearActive, let id = metadata?.sessionId {
                BackgroundRecordingStorage.clearActivePointer(sessionId: id, baseDirectory: baseDirectory)
            }
        }
    }

    private func saveMetadata(clearActive: Bool = false) throws {
        guard var meta = metadata else { return }
        meta.updatedAt = BackgroundRecordingStorage.iso8601()
        meta.totalBytes = totalBytes
        metadata = meta
        let dir = URL(fileURLWithPath: meta.directory, isDirectory: true)
        let metaURL = dir.appendingPathComponent("session.json")
        try BackgroundRecordingStorage.writeJSON(meta, to: metaURL)
        if clearActive {
            BackgroundRecordingStorage.clearActivePointer(sessionId: meta.sessionId, baseDirectory: baseDirectory)
        } else {
            let pointer = ActiveBackgroundPointer(
                sessionId: meta.sessionId,
                pid: getpid(),
                directory: meta.directory,
                sessionJsonPath: metaURL.path,
                state: meta.state,
                updatedAt: meta.updatedAt
            )
            try BackgroundRecordingStorage.writeJSON(pointer, to: BackgroundRecordingStorage.activePointerURL(baseDirectory: baseDirectory))
        }
    }

    private func releaseOwnership() {
        if let commandObserver {
            DistributedNotificationCenter.default().removeObserver(commandObserver)
            self.commandObserver = nil
        }
        lease = nil
        access = nil
    }

    private func releaseSleepAssertion() {
        if let sleepActivity {
            ProcessInfo.processInfo.endActivity(sleepActivity)
            self.sleepActivity = nil
        }
    }

    private func cleanupAfterFailure() {
        stopTimers()
        releaseSleepAssertion()
        if let meta = metadata {
            BackgroundRecordingStorage.clearActivePointer(sessionId: meta.sessionId, baseDirectory: baseDirectory)
            // Remove only an empty directory created by this attempt.
            _ = rmdir(meta.directory)
        }
        releaseOwnership()
        metadata = nil
        stream = nil
        state = .idle
        onStateChanged?()
    }
}
