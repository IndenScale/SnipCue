import AppKit
import ScreenCaptureKit
import Vision

struct CapturedWindow: Equatable {
    let windowID: CGWindowID
    let pid: pid_t
    let bundleID: String
    let appName: String
    let title: String
    let rect: CGRect
}

struct CapturedScreen {
    let screen: NSScreen
    let image: CGImage?
    var pixelSize: CGSize {
        if let image { return CGSize(width: image.width, height: image.height) }
        let scale = screen.backingScaleFactor
        return CGSize(width: screen.frame.width * scale, height: screen.frame.height * scale)
    }
    let windows: [CGRect]
    var retainedOwnWindowIDs: Set<CGWindowID> = []
    var windowTargets: [CapturedWindow] = []
}

enum CaptureError: LocalizedError {
    case permission, noDisplay, noImage, invalidSelection, saveFailed
    var errorDescription: String? {
        switch self {
        case .permission: "当前应用文件无法读取屏幕。"
        case .noDisplay: "未找到可截图的显示器。"
        case .noImage: "未能读取截图画面，请重试。"
        case .invalidSelection: "请选择有效截图区域。"
        case .saveFailed: "保存目录不可写。"
        }
    }
}

@MainActor enum CaptureService {
    @MainActor private final class Request {
        let screen: NSScreen
        let retained: Set<CGWindowID>
        let completion: @MainActor (Result<CapturedScreen, Error>) -> Void
        init(screen: NSScreen, retained: Set<CGWindowID>, completion: @escaping @MainActor (Result<CapturedScreen, Error>) -> Void) {
            self.screen = screen; self.retained = retained; self.completion = completion
        }
    }
    static func captureWindowIDs(_ numbers: [Int]) -> Set<CGWindowID> {
        Set(numbers.compactMap { number -> CGWindowID? in
            // AppKit can expose unassigned or internal window numbers outside
            // CGWindowID's UInt32 range (including NSStatusBarWindow). Never trap
            // or truncate those into the ID of an unrelated window.
            guard let id = CGWindowID(exactly: number), id != kCGNullWindowID else { return nil }
            return id
        })
    }
    static func screenUnderMouse() -> NSScreen? {
        let point = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { $0.frame.contains(point) }) ?? NSScreen.main
    }
    static func contentFilter(display: SCDisplay, content: SCShareableContent,
                              strict: Bool = false, diagnostics: ScrollDiagnostics? = nil,
                              retainedOwnWindowIDs: Set<CGWindowID> = []) -> SCContentFilter {
        // Match process identity as well as bundle ID. Development launches can
        // have missing/different bundle metadata; never capture our own panels.
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let ownApps = content.applications.filter {
            $0.processID == ownPID ||
            (Bundle.main.bundleIdentifier != nil && $0.bundleIdentifier == Bundle.main.bundleIdentifier)
        }
        // Only windows explicitly retained before the capture began may enter
        // the image. A later overlay/toolbar/preview can never be an exception.
        let retained = content.windows.filter {
            retainedOwnWindowIDs.contains($0.windowID) && $0.owningApplication?.processID == ownPID
        }
        if strict {
            // A display with an empty exclusion list is NOT safe: accessory and
            // high-level transparent windows may be missing from enumeration.
            // Capture only known foreign processes; newly created own panels can
            // never enter this stream, regardless of their window metadata.
            var foreign: [pid_t: SCRunningApplication] = [:]
            for app in content.applications + content.windows.compactMap(\.owningApplication) {
                if app.processID != ownPID && app.bundleIdentifier != Bundle.main.bundleIdentifier {
                    foreign[app.processID] = app
                }
            }
            diagnostics?.record("capture_filter", ["mode": "foreign_process_allowlist", "own_pid": ownPID,
                "own_listed": ownApps.count, "included_pids": foreign.keys.sorted(),
                "local_window_ids": NSApp.windows.map(\.windowNumber), "shareable_windows": content.windows.count,
                "retained_own_window_ids": retained.map(\.windowID)])
            return SCContentFilter(display: display, including: Array(foreign.values), exceptingWindows: retained)
        }
        if ownApps.contains(where: { $0.processID == ownPID }) {
            return SCContentFilter(display: display, excludingApplications: ownApps, exceptingWindows: retained)
        }
        let ids = captureWindowIDs(NSApp.windows.map(\.windowNumber))
        let windows = content.windows.filter {
            !retainedOwnWindowIDs.contains($0.windowID) &&
                (ids.contains($0.windowID) || $0.owningApplication?.processID == ownPID ||
                 (Bundle.main.bundleIdentifier != nil && $0.owningApplication?.bundleIdentifier == Bundle.main.bundleIdentifier))
        }
        return SCContentFilter(display: display, excludingWindows: windows)
    }
    static func capture(screen: NSScreen, hideOwnWindows: Bool = true) async throws -> CapturedScreen {
        try await withCheckedThrowingContinuation { continuation in
            capture(screen: screen, hideOwnWindows: hideOwnWindows) { continuation.resume(with: $0) }
        }
    }
    static func capture(screen: NSScreen, hideOwnWindows: Bool = true, includePins: Bool = false,
                        completion: @escaping @MainActor (Result<CapturedScreen, Error>) -> Void) {
        let retained = retainedIDs(hideOwnWindows: hideOwnWindows, includePins: includePins)
        requestFullScreen(screen, retained, completion)
    }
    private static func retainedIDs(hideOwnWindows: Bool, includePins: Bool) -> Set<CGWindowID> {
        let retainedWindows = captureWindowIDs(NSApp.windows.filter {
            $0.isVisible && ($0 is PinnedImagePanel ? includePins : !hideOwnWindows && $0.styleMask.contains(.titled))
        }.map(\.windowNumber))
        // A menu opened before the shortcut is screenshot content, including
        // our own status menu. It is not a newly created capture/editor panel.
        // AppKit's menu windows need not appear in NSApp.windows.
        let windowInfoBeforeCapture = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        let menuIDs = Set(windowInfoBeforeCapture.compactMap { info -> CGWindowID? in
            guard (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ProcessInfo.processInfo.processIdentifier,
                  (info[kCGWindowLayer as String] as? NSNumber)?.intValue == Int(CGWindowLevelForKey(.popUpMenuWindow)) else { return nil }
            return (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        })
        return retainedWindows.union(menuIDs)
    }

    // Only Window Server geometry is needed to hit-test a live selection.
    static func liveScreen(_ screen: NSScreen, hideOwnWindows: Bool, includePins: Bool) -> CapturedScreen {
        let retained = retainedIDs(hideOwnWindows: hideOwnWindows, includePins: includePins)
        let top = (NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY) - screen.frame.maxY
        let info = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        var appsByPID: [pid_t: (bundleID: String, appName: String)] = [:]
        var targets: [CapturedWindow] = []
        let windows = info.compactMap { item -> CGRect? in
            guard item[kCGWindowLayer as String] as? Int == 0,
                  let id = item[kCGWindowNumber as String] as? CGWindowID,
                  let pid = item[kCGWindowOwnerPID as String] as? pid_t,
                  pid != getpid() || retained.contains(id),
                  let raw = item[kCGWindowBounds as String] as? NSDictionary,
                  let box = CGRect(dictionaryRepresentation: raw), box.width > 40, box.height > 30 else { return nil }
            let localRect = box.offsetBy(dx: -screen.frame.minX, dy: -top)
            if pid != getpid() {
                let appInfo: (bundleID: String, appName: String)
                if let cached = appsByPID[pid] {
                    appInfo = cached
                } else {
                    let running = NSRunningApplication(processIdentifier: pid)
                    let bundle = running?.bundleIdentifier ?? ""
                    let name = running?.localizedName ?? (item[kCGWindowOwnerName as String] as? String ?? "Unknown")
                    appInfo = (bundle, name)
                    appsByPID[pid] = appInfo
                }
                let title = (item[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                targets.append(CapturedWindow(windowID: id, pid: pid, bundleID: appInfo.bundleID,
                                              appName: appInfo.appName, title: title, rect: localRect))
            }
            return localRect
        }
        return CapturedScreen(screen: screen, image: nil, windows: windows, retainedOwnWindowIDs: retained, windowTargets: targets)
    }

    static func sample(_ surface: CapturedScreen, rect: CGRect) async throws -> CGImage {
        let screen = surface.screen
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        try Task.checkCancellation()
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let display = content.displays.first(where: { $0.displayID == id.uint32Value }),
              display.frame.size == screen.frame.size,
              CGRect(origin: .zero, size: display.frame.size).contains(rect) else { throw CaptureError.noDisplay }
        let filter = contentFilter(display: display, content: content, retainedOwnWindowIDs: surface.retainedOwnWindowIDs)
        filter.includeMenuBar = true
        let config = SCStreamConfiguration()
        config.sourceRect = rect
        config.width = Int((rect.width * screen.backingScaleFactor).rounded())
        config.height = Int((rect.height * screen.backingScaleFactor).rounded())
        config.showsCursor = false
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard image.width == config.width, image.height == config.height else { throw CaptureError.noImage }
        return image
    }

    private static func requestFullScreen(_ screen: NSScreen, _ retained: Set<CGWindowID>,
                                          _ completion: @escaping @MainActor (Result<CapturedScreen, Error>) -> Void) {
        let request = Request(screen: screen, retained: retained, completion: completion)
        SCShareableContent.getExcludingDesktopWindows(false, onScreenWindowsOnly: true) { content, error in
            CaptureRunLoop.perform {
                guard let content else {
                    request.completion(.failure(MacCapabilities.screenCapture.canRun ? (error ?? CaptureError.noDisplay) : CaptureError.permission))
                    return
                }
                captureImage(content: content, request: request)
            }
        }
    }
    private static func captureImage(content: SCShareableContent, request: Request) {
        let screen = request.screen
        guard let id = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
              let display = content.displays.first(where: { $0.displayID == id.uint32Value }) else {
            request.completion(.failure(CaptureError.noDisplay)); return
        }
        let filter = contentFilter(display: display, content: content, retainedOwnWindowIDs: request.retained)
        filter.includeMenuBar = true
        let pixelScale = max(CGFloat(filter.pointPixelScale), screen.backingScaleFactor)
        let width = Int((CGFloat(display.width) * pixelScale).rounded())
        let height = Int((CGFloat(display.height) * pixelScale).rounded())
        let received: @Sendable (CGImage?, Error?) -> Void = { image, error in
            CaptureRunLoop.perform {
                guard let image else { request.completion(.failure(error ?? CaptureError.noImage)); return }
                request.completion(.success(capturedScreen(screen: request.screen, image: image, content: content, retained: request.retained)))
            }
        }
        if #available(macOS 26.0, *) {
            // Use a still screenshot, not a frame from a temporary SCStream.
            // Finish taking the image before presenting or activating any UI,
            // so transient menus/popovers are part of the frozen screenshot.
            let config = SCScreenshotConfiguration()
            config.width = width; config.height = height
            config.showsCursor = false
            config.includeChildWindows = true
            config.dynamicRange = .sdr
            SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config) { output, error in
                received(output?.sdrImage, error)
            }
        } else {
            let config = SCStreamConfiguration()
            config.width = width; config.height = height
            config.colorSpaceName = CGColorSpace.sRGB
            config.showsCursor = false
            config.includeChildWindows = true
            SCScreenshotManager.captureImage(contentFilter: filter, configuration: config, completionHandler: received)
        }
    }
    private static func capturedScreen(screen: NSScreen, image: CGImage, content: SCShareableContent,
                                       retained: Set<CGWindowID>) -> CapturedScreen {
        let displayTop = (NSScreen.screens.first?.frame.maxY ?? screen.frame.maxY) - screen.frame.maxY
        // Use Window Server's front-to-back order so an overlapping foreground
        // window wins hit testing. Ignore desktop/menu/popup layers.
        let windowInfo = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        let order = windowInfo.compactMap { ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value }
        let ranks = Dictionary(order.enumerated().map { ($0.element, $0.offset) }, uniquingKeysWith: min)
        let ownPID = ProcessInfo.processInfo.processIdentifier
        let rects = content.windows.filter {
            $0.isOnScreen && $0.windowLayer == 0 &&
                ($0.owningApplication?.processID != ownPID || retained.contains($0.windowID))
        }
            .sorted { (ranks[$0.windowID] ?? Int.max) < (ranks[$1.windowID] ?? Int.max) }
            .map { window -> CGRect in
                // ScreenCaptureKit window frames use top-left display coordinates.
                let f = window.frame
                return CGRect(x: f.minX - screen.frame.minX,
                              y: f.minY - displayTop,
                              width: f.width, height: f.height)
            }.filter { $0.width > 40 && $0.height > 30 }
        return CapturedScreen(screen: screen, image: image, windows: rects, retainedOwnWindowIDs: retained)
    }
    static func crop(_ image: CGImage, rect: CGRect, viewSize: CGSize) -> CGImage? {
        guard let pixels = CaptureGeometry.stillCrop(rect, in: viewSize, width: image.width, height: image.height) else { return nil }
        return image.cropping(to: pixels)
    }
    static func rgba(_ image: CGImage) -> [UInt8]? {
        let width = image.width, height = image.height
        guard let size = PixelSize(width, height) else { return nil }
        var pixels = [UInt8](repeating: 0, count: size.byteCount)
        let ok = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return false }
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return ok ? pixels : nil
    }
    nonisolated static func cgImage(_ rgba: [UInt8], width: Int, height: Int) -> CGImage? {
        guard let size = PixelSize(width, height), size.byteCount == rgba.count,
              let provider = CGDataProvider(data: Data(rgba) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }
    static func save(_ rgba: [UInt8], width: Int, height: Int, url: URL, format: ImageFormat, overwrite: Bool = false) -> Bool {
        PixelCore.save(rgba, width: width, height: height, path: url.path, jpeg: format == .jpeg, overwrite: overwrite)
    }
    static func uniqueURL(directory: String, format: ImageFormat) -> URL? {
        PixelCore.uniquePath(directory: directory, jpeg: format == .jpeg).map { URL(fileURLWithPath: $0) }
    }
    static func recognize(_ image: CGImage) async throws -> String {
        try await TextRecognitionService.recognize(image)
    }
}
