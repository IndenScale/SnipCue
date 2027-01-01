import AppKit
import ScreenCaptureKit

/// Captures a real menu owned by another process before presenting the editor.
/// Only fixture menu crops and numeric results are written, never the desktop.
@MainActor enum MenuCaptureVerification {
    struct Failure: Error { let message: String }
    static func run(fixture: String, output: URL) async -> Bool {
        var records: [[String: Any]] = []
        do {
            try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            for legacy in [true, false] {
                let name = legacy ? "stream" : "still"
                let marker = output.appendingPathComponent(UUID().uuidString)
                let process = Process()
                process.executableURL = URL(fileURLWithPath: fixture)
                process.arguments = [marker.path]
                try process.run()
                defer { if process.isRunning { process.terminate() } }
                let opened = marker.appendingPathExtension("opened")
                let closed = marker.appendingPathExtension("closed")
                for _ in 0..<50 {
                    if FileManager.default.fileExists(atPath: opened.path) { break }
                    try await Task.sleep(for: .milliseconds(100))
                }
                guard FileManager.default.fileExists(atPath: opened.path) else { throw Failure(message: "Fixture menu did not open") }
                try await Task.sleep(for: .milliseconds(200))
                let info = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
                guard let menu = info.first(where: {
                    ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == process.processIdentifier &&
                    ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == Int(CGWindowLevelForKey(.popUpMenuWindow))
                }), let bounds = menu[kCGWindowBounds as String] as? NSDictionary,
                    let rect = CGRect(dictionaryRepresentation: bounds),
                    let screen = NSScreen.screens.first(where: {
                        let top = (NSScreen.screens.first?.frame.maxY ?? 0) - $0.frame.maxY
                        return CGRect(x: $0.frame.minX, y: top, width: $0.frame.width, height: $0.frame.height).intersects(rect)
                    }) else { throw Failure(message: "Fixture menu window missing") }
                let image: CGImage
                var frozen: CapturedScreen?
                if legacy {
                    let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                    let id = (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as! NSNumber).uint32Value
                    let display = content.displays.first { $0.displayID == id }!
                    let filter = CaptureService.contentFilter(display: display, content: content)
                    let config = SCStreamConfiguration()
                    config.width = Int(screen.frame.width * screen.backingScaleFactor)
                    config.height = Int(screen.frame.height * screen.backingScaleFactor)
                    config.showsCursor = false
                    image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
                } else {
                    let captured = try await CaptureService.capture(screen: screen)
                    frozen = captured
                    guard let still = captured.image else { throw CaptureError.noImage }
                    image = still
                }
                let top = (NSScreen.screens.first?.frame.maxY ?? 0) - screen.frame.maxY
                let localRect = rect.offsetBy(dx: -screen.frame.minX, dy: -top)
                guard let crop = CaptureService.crop(image, rect: localRect, viewSize: screen.frame.size),
                      let rgba = CaptureService.rgba(crop) else { throw Failure(message: "Cannot read menu crop") }
                let magenta = stride(from: 0, to: rgba.count, by: 4).filter {
                    rgba[$0] > 210 && rgba[$0+1] < 60 && rgba[$0+2] > 210
                }.count
                let stayedOpen = !FileManager.default.fileExists(atPath: closed.path)
                var record: [String: Any] = ["api": name, "menu_stayed_open_until_snapshot": stayedOpen,
                    "menu_marker_pixels": magenta, "width": crop.width, "height": crop.height]
                if magenta > 1000 {
                    try NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:])?
                        .write(to: output.appendingPathComponent("\(name)-menu.png"))
                }
                if let frozen {
                    let frontmost = NSWorkspace.shared.frontmostApplication?.processIdentifier
                    let controller = OverlayController(captured: frozen, mode: .area)
                    defer { controller.close() }
                    try await Task.sleep(for: .milliseconds(120))
                    controller.canvas.selection = localRect
                    record["editor_uses_frozen_menu_image"] = controller.captured.image === frozen.image
                    let preservedFocus = NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmost
                    let menuStillOpen = !FileManager.default.fileExists(atPath: closed.path)
                    record["editor_preserves_frontmost_application"] = preservedFocus
                    record["menu_stayed_open_after_editor"] = menuStillOpen
                    record["editor_covers_entire_screen"] = controller.panel.frame == screen.frame
                    records.append(record)
                    guard preservedFocus, menuStillOpen, controller.panel.frame == screen.frame else {
                        throw Failure(message: "Editor changed menu/focus or displaced screen coordinates")
                    }
                } else {
                    records.append(record)
                }
                if !legacy && (!stayedOpen || magenta <= 1000) { throw Failure(message: "Menu missing or dismissed before snapshot") }
            }
            try await renderGlassToolbars(output: output)
            try write(["passed": true, "captures": records, "glass_toolbar_snapshots": ["toolbar-light.png", "toolbar-dark.png"]], to: output)
            return true
        } catch {
            try? write(["passed": false, "captures": records, "error": String(describing: error)], to: output)
            return false
        }
    }
    private static func renderGlassToolbars(output: URL) async throws {
        guard let screen = NSScreen.main else { throw Failure(message: "No toolbar display") }
        let width = 640, height = 360
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                pixels[i] = UInt8(40 + x * 180 / width)
                pixels[i+1] = UInt8(80 + y * 100 / height)
                pixels[i+2] = UInt8(180 - x * 100 / width)
            }
        }
        let image = CaptureService.cgImage(pixels, width: width, height: height)!
        for dark in [false, true] {
            let captured = CapturedScreen(screen: screen, image: image, windows: [])
            let editor = OverlayController(captured: captured, mode: .screen)
            defer { editor.close() }
            editor.panel.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            editor.canvas.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            guard let bar = editor.canvas.subviews.compactMap({ $0 as? CaptureGlassView }).first(where: { !$0.isHidden }),
                  bar.frame.width > 300, bar.frame.height >= 40 else { throw Failure(message: "Glass toolbar has invalid layout") }
            if #available(macOS 26.0, *) {
                guard bar.subviews.contains(where: { $0 is NSGlassEffectView }) else { throw Failure(message: "Native glass missing") }
                let top = (NSScreen.screens.first?.frame.maxY ?? 0) - screen.frame.maxY
                let rect = bar.frame.offsetBy(dx: screen.frame.minX, dy: top).insetBy(dx: -4, dy: -4)
                let config = SCScreenshotConfiguration()
                config.showsCursor = false; config.dynamicRange = .sdr
                let snapshot = try await SCScreenshotManager.captureScreenshot(rect: rect, configuration: config)
                guard let image = snapshot.sdrImage else { throw Failure(message: "No toolbar snapshot") }
                try NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?
                    .write(to: output.appendingPathComponent("toolbar-\(dark ? "dark" : "light").png"))
            }
        }
    }
    private static func write(_ record: [String: Any], to output: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: output.appendingPathComponent("result.json"))
        FileHandle.standardError.write(data)
    }
}
