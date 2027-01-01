import AppKit
import ScreenCaptureKit

/// A packaged-app fixture verifies real ScreenCaptureKit filtering without
/// changing user preferences, sending input or saving screen contents.
@MainActor enum CaptureVisibilityVerification {
    struct Failure: Error { let message: String }
    static func run(output: URL) async -> Bool {
        var record: [String: Any] = [:]
        do {
            guard let screen = NSScreen.main else { throw Failure(message: "No display") }
            let frame = CGRect(x: screen.visibleFrame.midX - 90, y: screen.visibleFrame.midY - 70, width: 180, height: 140)
            let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
            window.title = "SnipCue Capture Fixture"
            window.isReleasedWhenClosed = false
            window.level = .floating
            window.contentView = ColorView(color: .magenta, frame: CGRect(origin: .zero, size: frame.size))
            window.orderFrontRegardless()
            defer { window.close() }
            try await Task.sleep(for: .milliseconds(200))
            let sample = CGRect(x: window.frame.midX - screen.frame.minX - 20,
                                y: screen.frame.maxY - window.frame.midY - 20, width: 40, height: 40)
            func fraction(_ image: CGImage) throws -> Double {
                guard let cropped = CaptureService.crop(image, rect: sample, viewSize: screen.frame.size),
                      let pixels = CaptureService.rgba(cropped) else { throw Failure(message: "Cannot sample fixture") }
                let count = stride(from: 0, to: pixels.count, by: 4).filter {
                    pixels[$0] > 210 && pixels[$0+1] < 50 && pixels[$0+2] > 210
                }.count
                return Double(count) / Double(pixels.count / 4)
            }
            let shown = try await CaptureService.capture(screen: screen, hideOwnWindows: false)
            let hidden = try await CaptureService.capture(screen: screen, hideOwnWindows: true)
            guard let visible = shown.image, let excluded = hidden.image else { throw CaptureError.noImage }
            let shownFraction = try fraction(visible), hiddenFraction = try fraction(excluded)
            record["retained_window_fraction"] = shownFraction
            record["hidden_window_fraction"] = hiddenFraction
            guard shownFraction > 0.95, hiddenFraction < 0.05 else { throw Failure(message: "Hide/keep pixel mismatch") }
            guard shown.retainedOwnWindowIDs.contains(CGWindowID(window.windowNumber)),
                  hidden.retainedOwnWindowIDs.isEmpty else { throw Failure(message: "Window retention mismatch") }

            // A later, opaque preview must not enter the scrolling filter even
            // while the original normal app window is explicitly retained.
            let panel = NSPanel(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.level = .screenSaver
            panel.contentView = ColorView(color: .blue, frame: CGRect(origin: .zero, size: frame.size))
            panel.orderFrontRegardless()
            defer { panel.close() }
            try await Task.sleep(for: .milliseconds(100))
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value
            guard let display = content.displays.first(where: { $0.displayID == id }) else { throw Failure(message: "No display content") }
            let filter = CaptureService.contentFilter(display: display, content: content, strict: true,
                retainedOwnWindowIDs: shown.retainedOwnWindowIDs)
            let config = SCStreamConfiguration()
            config.width = visible.width; config.height = visible.height
            config.colorSpaceName = CGColorSpace.sRGB; config.showsCursor = false
            let strictImage = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
            let strictFraction = try fraction(strictImage)
            record["retained_window_under_excluded_panel_fraction"] = strictFraction
            guard strictFraction > 0.95 else { throw Failure(message: "Preview entered retained-window stream") }
            record["passed"] = true
        } catch {
            record["passed"] = false
            record["error"] = String(describing: error)
        }
        if let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: output)
            FileHandle.standardError.write(data)
        }
        return record["passed"] as? Bool == true
    }

    private final class ColorView: NSView {
        let color: NSColor
        init(color: NSColor, frame: CGRect) { self.color = color; super.init(frame: frame) }
        required init?(coder: NSCoder) { fatalError() }
        override func draw(_ dirtyRect: NSRect) { color.setFill(); bounds.fill() }
    }
}
