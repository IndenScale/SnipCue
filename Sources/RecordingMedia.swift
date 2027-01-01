import AppKit
import AVFoundation
import ScreenCaptureKit

enum RecordingResolution: String, CaseIterable, Equatable {
    case p720 = "720p"
    case p1080 = "1080p"
    case original = "原画"

    var maxLongSide: Double? {
        switch self {
        case .p720: 1280
        case .p1080: 1920
        case .original: nil
        }
    }
    var maxShortSide: Double? {
        switch self {
        case .p720: 720
        case .p1080: 1080
        case .original: nil
        }
    }
}

enum RecordingCompression: String, CaseIterable, Equatable {
    case compact = "高压缩"
    case standard = "标准"
    case quality = "低压缩"

    var fps: Int32 {
        switch self {
        case .compact: 24
        case .standard: 30
        case .quality: 60
        }
    }
    var prefersHEVC: Bool { self == .compact }
    var codecLabel: String { prefersHEVC ? "H.265" : "H.264" }
    var trimPreset: String {
        prefersHEVC ? AVAssetExportPresetHEVCHighestQuality : AVAssetExportPresetHighestQuality
    }
}

struct RecordingOptions {
    var microphone = false
    var systemAudio = false
    var cursor = true
    var clicks = true
    var resolution: RecordingResolution = .p1080
    var compression: RecordingCompression = .standard

    var highQuality: Bool {
        get { resolution == .original && compression == .quality }
        set {
            resolution = newValue ? .original : .p1080
            compression = newValue ? .quality : .standard
        }
    }

    init(microphone: Bool = false, systemAudio: Bool = false, cursor: Bool = true, clicks: Bool = true,
         resolution: RecordingResolution = .p1080, compression: RecordingCompression = .standard) {
        self.microphone = microphone
        self.systemAudio = systemAudio
        self.cursor = cursor
        self.clicks = clicks
        self.resolution = resolution
        self.compression = compression
    }

    init(microphone: Bool = false, systemAudio: Bool = false, cursor: Bool = true, clicks: Bool = true, highQuality: Bool) {
        self.init(microphone: microphone, systemAudio: systemAudio, cursor: cursor, clicks: clicks,
                  resolution: highQuality ? .original : .p1080,
                  compression: highQuality ? .quality : .standard)
    }

    static let keys = ["record.mic", "record.systemAudio", "record.cursor", "record.clicks",
                       "record.highQuality", "record.resolution", "record.compression"]
    static func load(_ defaults: UserDefaults = .standard) -> Self {
        let mic = defaults.object(forKey: "record.mic") as? Bool ?? false
        let sys = defaults.object(forKey: "record.systemAudio") as? Bool ?? false
        let cursor = defaults.object(forKey: "record.cursor") as? Bool ?? true
        let clicks = defaults.object(forKey: "record.clicks") as? Bool ?? true
        let legacyHQ = defaults.object(forKey: "record.highQuality") as? Bool ?? false
        let resolution = (defaults.string(forKey: "record.resolution").flatMap(RecordingResolution.init(rawValue:)))
            ?? (legacyHQ ? .original : .p1080)
        let compression = (defaults.string(forKey: "record.compression").flatMap(RecordingCompression.init(rawValue:)))
            ?? (legacyHQ ? .quality : .standard)
        return Self(microphone: mic, systemAudio: sys, cursor: cursor, clicks: clicks,
                    resolution: resolution, compression: compression)
    }
    func store(_ defaults: UserDefaults = .standard) {
        defaults.set(microphone, forKey: "record.mic")
        defaults.set(systemAudio, forKey: "record.systemAudio")
        defaults.set(cursor, forKey: "record.cursor")
        defaults.set(clicks, forKey: "record.clicks")
        defaults.set(highQuality, forKey: "record.highQuality")
        defaults.set(resolution.rawValue, forKey: "record.resolution")
        defaults.set(compression.rawValue, forKey: "record.compression")
    }
    static func reset(_ defaults: UserDefaults) { keys.forEach { defaults.removeObject(forKey: $0) } }
}

enum RecordingFailure: LocalizedError {
    case region, missingDisplay, microphone, media, export, interrupted, timeout
    var errorDescription: String? {
        switch self {
        case .region: "请扩大录制选区，宽高至少 32 像素。"
        case .missingDisplay: "显示器已断开或分辨率已改变，请重新框选。"
        case .microphone: "麦克风不可用。请检查系统授权和输入设备，或关闭麦克风。"
        case .media: "未收到有效的录制画面，请检查屏幕录制权限。"
        case .export: "无法合并视频，请检查磁盘空间后重试。"
        case .interrupted: "录制已中断，请检查权限和磁盘空间。"
        case .timeout: "录制响应超时，请重试。"
        }
    }
}

/// Convert a top-left AppKit selection to a pixel-aligned region. Round
/// inwards so even a fractional selection cannot disclose an adjacent column.
struct RecordingRegion {
    let sourceRect: CGRect
    let screenRect: CGRect
    let width: Int
    let height: Int
    func output(resolution: RecordingResolution, compression: RecordingCompression) -> (width: Int, height: Int, fps: Int32) {
        guard let maxLong = resolution.maxLongSide, let maxShort = resolution.maxShortSide else {
            return (width, height, compression.fps)
        }
        let scale = min(1.0, maxLong / Double(max(width, height)), maxShort / Double(min(width, height)))
        func even(_ n: Int) -> Int { max(2, Int((Double(n) * scale).rounded()) & ~1) }
        return (even(width), even(height), compression.fps)
    }
    func output(highQuality: Bool) -> (width: Int, height: Int, fps: Int32) {
        output(resolution: highQuality ? .original : .p1080, compression: highQuality ? .quality : .standard)
    }

    init(selection: CGRect, screen: CGRect, pixels: CGSize) throws {
        guard let crop = VideoCrop(selection: selection, surface: screen.size, pixels: pixels) else { throw RecordingFailure.region }
        sourceRect = crop.sourceRect
        screenRect = CGRect(x: screen.minX + sourceRect.minX, y: screen.maxY - sourceRect.maxY,
                            width: sourceRect.width, height: sourceRect.height)
        width = crop.width
        height = crop.height
    }
}


struct RecordedMovie {
    let directory: URL
    let url: URL
    static func newDirectory() throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("SnipCue-Capture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        return directory
    }
    func remove() { try? FileManager.default.removeItem(at: directory) }

    static func assemble(_ files: [URL], directory: URL) async throws -> Self {
        guard let first = files.first else { throw RecordingFailure.media }
        let url = directory.appendingPathComponent("recording.mp4")
        let fm = FileManager.default
        let result = Self(directory: directory, url: url)
        if !fm.fileExists(atPath: url.path) {
            if files.count == 1 {
                try fm.moveItem(at: first, to: url)
            } else {
                let composition = AVMutableComposition()
                // Inserting a whole asset can create a new pair of tracks on
                // every resume. Some players then play only the first clip.
                // Reuse each target track, including separate mic/system tracks
                // when the capture framework provides them independently.
                var destinations: [AVMediaType: [AVMutableCompositionTrack]] = [:]
                var cursor = CMTime.zero
                for file in files {
                    let clip = AVURLAsset(url: file)
                    let duration = try await clip.load(.duration)
                    guard duration.isNumeric, duration.seconds > 0 else { throw RecordingFailure.media }
                    let bounds = CMTimeRange(start: .zero, duration: duration)
                    for kind in [AVMediaType.video, .audio] {
                        let sources = try await clip.loadTracks(withMediaType: kind)
                        if kind == .video && sources.isEmpty { throw RecordingFailure.media }
                        for (index, source) in sources.enumerated() {
                            let range = CMTimeRangeGetIntersection(try await source.load(.timeRange), otherRange: bounds)
                            guard range.isValid, !range.isEmpty else { throw RecordingFailure.media }
                            if destinations[kind, default: []].count <= index {
                                guard let track = composition.addMutableTrack(withMediaType: kind,
                                    preferredTrackID: kCMPersistentTrackID_Invalid) else { throw RecordingFailure.export }
                                destinations[kind, default: []].append(track)
                            }
                            let track = destinations[kind, default: []][index]
                            try track.insertTimeRange(range, of: source, at: cursor + range.start)
                        }
                    }
                    cursor = cursor + duration
                }
                guard let export = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough)
                else { throw RecordingFailure.export }
                let partial = directory.appendingPathComponent(UUID().uuidString + ".mp4")
                defer { try? fm.removeItem(at: partial) }
                try await export.export(to: partial, as: .mp4)
                try fm.moveItem(at: partial, to: url)
            }
        }
        for file in files where file != url { try? fm.removeItem(at: file) }
        return result
    }
}

/// A pause closes a real MP4 segment, releasing both audio inputs. A new
/// segment on resume shares the same source rectangle and format.
final class RecordingSegment: NSObject, SCStreamDelegate, SCRecordingOutputDelegate, SCStreamOutput, @unchecked Sendable {
    let url: URL
    private var recording: SCRecordingOutput!
    private var stream: SCStream!
    private let meterQueue = DispatchQueue(label: "com.indenscale.SnipCue.meter")
    private var lastMeter = 0.0
    var started: @MainActor () -> Void = {}
    var ended: @MainActor (Bool) -> Void = { _ in }
    var meter: @MainActor (Double) -> Void = { _ in }

    @MainActor init(directory: URL, filter: SCContentFilter, region: RecordingRegion, options: RecordingOptions,
                    independentWindow: Bool = false) throws {
        url = directory.appendingPathComponent(UUID().uuidString + ".mp4")
        super.init()
        let config = SCStreamConfiguration()
        if independentWindow {
            config.ignoreShadowsSingleWindow = true
        } else {
            config.sourceRect = region.sourceRect
        }
        let output = region.output(resolution: options.resolution, compression: options.compression)
        config.width = output.width
        config.height = output.height
        config.minimumFrameInterval = CMTime(value: 1, timescale: output.fps)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = options.cursor
        config.showMouseClicks = options.clicks
        config.queueDepth = 4
        config.capturesAudio = options.systemAudio
        config.excludesCurrentProcessAudio = true
        config.captureMicrophone = options.microphone
        let settings = SCRecordingOutputConfiguration()
        settings.outputURL = url
        settings.outputFileType = .mp4
        settings.videoCodecType = (options.compression.prefersHEVC && settings.availableVideoCodecTypes.contains(.hevc)) ? .hevc : .h264
        if #available(macOS 27, *) { settings.mixesAudioWithMicrophone = true }
        recording = SCRecordingOutput(configuration: settings, delegate: self)
        stream = SCStream(filter: filter, configuration: config, delegate: self)
        if options.microphone { try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: meterQueue) }
        try stream.addRecordingOutput(recording)
    }
    func start() async throws { try await stream.startCapture() }
    func stop() async throws { try await stream.stopCapture() }
    func recordingOutputDidStartRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in started() }
    }
    func recordingOutputDidFinishRecording(_ recordingOutput: SCRecordingOutput) {
        Task { @MainActor in ended(true) }
    }
    func recordingOutput(_ recordingOutput: SCRecordingOutput, didFailWithError error: Error) {
        Task { @MainActor in ended(false) }
    }
    func stream(_ stream: SCStream, didStopWithError error: Error) {
        Task { @MainActor in ended(false) }
    }
    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        let now = ProcessInfo.processInfo.systemUptime
        guard type == .microphone, now - lastMeter >= 0.08, let format = sampleBuffer.formatDescription,
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(format)?.pointee,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32, let data = sampleBuffer.dataBuffer else { return }
        lastMeter = now
        var samples = [Float](repeating: 0, count: data.dataLength / 4)
        guard !samples.isEmpty, samples.withUnsafeMutableBytes({ buffer in
            CMBlockBufferCopyDataBytes(data, atOffset: 0, dataLength: buffer.count, destination: buffer.baseAddress!)
        }) == noErr else { return }
        let peak = Double(samples.reduce(Float.zero) { max($0, abs($1)) })
        Task { @MainActor in meter(min(1.0, sqrt(peak))) }
    }
}

extension RecordedMovie {
    // Re-encode the interval so the exported file cannot expose earlier keyframes.
    func trim(from start: Double, to end: Double, into url: URL, compression: RecordingCompression = .standard) async throws {
        let asset = AVURLAsset(url: self.url)
        let duration = try await asset.load(.duration)
        guard start >= 0, end > start, end <= duration.seconds,
              let session = AVAssetExportSession(asset: asset, presetName: compression.trimPreset)
                ?? AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality)
        else { throw RecordingFailure.export }
        session.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 60000),
                                        end: CMTime(seconds: end, preferredTimescale: 60000))
        try await session.export(to: url, as: .mp4)
    }
}
