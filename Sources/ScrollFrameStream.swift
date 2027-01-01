import Foundation
import ScreenCaptureKit
import CoreMedia
import CoreVideo

final class ScrollFrameOutput: NSObject, SCStreamOutput, SCStreamDelegate {
    private let stitcher: ScrollStitcher
    private let onStitched: (Int) -> Void
    private let onRebased: () -> Void
    private let onNoOverlap: () -> Void
    private let onLimit: () -> Void
    private let onIncompatibleFrame: () -> Void
    private let onStopped: (Error) -> Void
    private var progress = ScrollProgress()
    private var pageTimer: DispatchSourceTimer?

    // A completed frame may be followed by silence. Run settlement on the
    // same serial queue so an already queued animation frame wins the race.
    func startPageTimer(on queue: DispatchQueue) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            guard let self, self.stitcher.isCarousel else { return }
            self.settleIdle()
        }
        pageTimer = timer
        timer.resume()
    }

    deinit { pageTimer?.cancel() }

    private func settleIdle() {
        switch stitcher.observeIdle() {
        case .stitched(let height):
            let state = stitcher.trackingState()
            feedbackLock.withLock {
                feedback = ScrollFrameFeedback(state: state, latency: 0, processing: 0, unlocatedSince: nil)
            }
            onStitched(height)
        case .noOverlap: onNoOverlap()
        case .limitReached: onLimit()
        default: break
        }
    }
    private var incompatibleFrameReported = false
    private let diagnostics: ScrollDiagnostics?
    private var lastTimestamp: Double?
    private let feedbackLock = NSLock()
    private var feedback: ScrollFrameFeedback?

    // A display tick must never wait for registration or a full-sized export.
    var latestFeedback: ScrollFrameFeedback? {
        feedbackLock.withLock { feedback }
    }

    init(stitcher: ScrollStitcher,
         onStitched: @escaping (Int) -> Void,
         onRebased: @escaping () -> Void,
         onNoOverlap: @escaping () -> Void,
         onLimit: @escaping () -> Void,
         onIncompatibleFrame: @escaping () -> Void,
         onStopped: @escaping (Error) -> Void,
         diagnostics: ScrollDiagnostics? = nil) {
        self.stitcher = stitcher
        self.onStitched = onStitched
        self.onRebased = onRebased
        self.onNoOverlap = onNoOverlap
        self.onLimit = onLimit
        self.onIncompatibleFrame = onIncompatibleFrame
        self.onStopped = onStopped
        self.diagnostics = diagnostics
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        if timestamp.isFinite {
            if let lastTimestamp, timestamp <= lastTimestamp { return }
            diagnostics?.record("frame_received", ["timestamp": timestamp,
                "interval_ms": lastTimestamp.map { (timestamp - $0) * 1000 } ?? 0])
            lastTimestamp = timestamp
        }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let statusValue = attachments.first?[.status] as? Int,
           let status = SCFrameStatus(rawValue: statusValue), status != .complete {
            if progress.reportLoss(at: ProcessInfo.processInfo.systemUptime) { onNoOverlap() }
            if status == .idle { settleIdle() }
            return
        }
        guard
              let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let processingStarted = ProcessInfo.processInfo.systemUptime
        let frameAge = CMClockGetTime(CMClockGetHostTimeClock()).seconds - timestamp
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA,
              CVPixelBufferGetWidth(buffer) == stitcher.width,
              CVPixelBufferGetHeight(buffer) == stitcher.frameHeight else {
            if !incompatibleFrameReported {
                incompatibleFrameReported = true
                onIncompatibleFrame()
                NSLog("SnipCue scroll frame mismatch: %ld×%ld format=%u expected=%ld×%ld",
                      CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer),
                      CVPixelBufferGetPixelFormatType(buffer), stitcher.width, stitcher.frameHeight)
            }
            return
        }
        guard let rgba = Self.pixels(buffer) else { return }
        let converted = ProcessInfo.processInfo.systemUptime
        defer {
            diagnostics?.record("frame_processed", ["conversion_ms": (converted-processingStarted)*1000,
                "total_ms": (ProcessInfo.processInfo.systemUptime-processingStarted)*1000,
                "age_at_start_ms": frameAge.isFinite ? frameAge*1000 : -1])
        }
        let result = stitcher.append(rgba)
        let now = ProcessInfo.processInfo.systemUptime
        let state = stitcher.trackingState()
        if case .noOverlap = result, stitcher.isCarousel { onNoOverlap(); return }
        let notification = progress.update(result, height: state.height, at: now)
        let elapsed = now - processingStarted
        let snapshot = ScrollFrameFeedback(state: state,
            latency: elapsed + (frameAge.isFinite ? max(0, frameAge) : 0),
            processing: elapsed, unlocatedSince: progress.unlocatedSince)
        feedbackLock.withLock { feedback = snapshot }
        switch notification {
        case .rebased: onRebased()
        case .refresh(let height): onStitched(height)
        case .lost: onNoOverlap()
        case .limit: onLimit()
        case .none: break
        }
    }

    // Keep the surface locked only while copying. Matching and preview work
    // own their bytes and must never retain a CoreVideo pointer.
    private static func pixels(_ buffer: CVPixelBuffer) -> [UInt8]? {
        guard CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer),
              let size = PixelSize(CVPixelBufferGetWidth(buffer), CVPixelBufferGetHeight(buffer)) else { return nil }
        let bytes = UnsafeBufferPointer(start: base.assumingMemoryBound(to: UInt8.self), count: CVPixelBufferGetDataSize(buffer))
        return PixelCore.copy(bytes, size: size, stride: CVPixelBufferGetBytesPerRow(buffer), format: .bgra, region: size.full)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        onStopped(error)
    }
}
