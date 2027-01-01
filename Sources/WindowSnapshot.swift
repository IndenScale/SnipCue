import AppKit
import ScreenCaptureKit
@MainActor enum WindowSnapshot {
    static func capture(window: NSWindow, to url: URL) async throws {
        var shareable: SCWindow?
        for _ in 0..<6 {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            shareable = content.windows.first { $0.windowID == CGWindowID(window.windowNumber) }
            if shareable != nil { break }
            try await Task.sleep(for: .milliseconds(150))
        }
        guard let shareable else {
            throw CaptureError.noImage
        }
        let filter = SCContentFilter(desktopIndependentWindow: shareable)
        let image: CGImage
        if #available(macOS 26.0, *) {
            let configuration = SCScreenshotConfiguration()
            configuration.showsCursor = false
            configuration.ignoreShadows = true
            configuration.dynamicRange = .sdr
            image = try await withCheckedThrowingContinuation { continuation in
                SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: configuration) { result, error in
                    if let image = result?.sdrImage { continuation.resume(returning: image) }
                    else { continuation.resume(throwing: error ?? CaptureError.noImage) }
                }
            }
        } else {
            let configuration = SCStreamConfiguration()
            configuration.showsCursor = false
            configuration.width = Int(window.frame.width * window.backingScaleFactor)
            configuration.height = Int(window.frame.height * window.backingScaleFactor)
            image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        }
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CaptureError.noImage
        }
        try data.write(to: url)
    }
}
