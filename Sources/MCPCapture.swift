import AppKit
import ScreenCaptureKit
import ImageIO

/// Grants come only from the trusted launch configuration, never from JSON-RPC.
struct MCPCaptureOptions {
    let access: AgentAccess
    private(set) var controlRect: CGRect?
    private(set) var captureRect: CGRect?
    private var outputDirectory: URL?

    init?(_ args: [String]) {
        var appIDs = Set<String>(), controlIDs = Set<String>()
        var it = args.makeIterator()
        while let flag = it.next() {
            guard let value = it.next() else { return nil }
            switch flag {
            case "--allow-app", "--allow-control":
                guard value.range(of: #"^[A-Za-z0-9][A-Za-z0-9.-]*$"#, options: .regularExpression) != nil else { return nil }
                if flag == "--allow-control" { controlIDs.insert(value) } else { appIDs.insert(value) }
            case "--control-rect", "--capture-rect":
                let parts = value.split(separator: ",", omittingEmptySubsequences: false)
                let values = parts.compactMap { Int($0) }
                guard parts.count == 4, values.count == 4,
                      values.allSatisfy({ (0...65535).contains($0) }), values[2] > 0, values[3] > 0 else { return nil }
                let box = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
                if flag == "--capture-rect" {
                    guard captureRect == nil else { return nil }
                    captureRect = box
                } else {
                    guard controlRect == nil else { return nil }
                    controlRect = box
                }
            case "--output-dir":
                guard value.hasPrefix("/"), outputDirectory == nil else { return nil }
                outputDirectory = URL(fileURLWithPath: value, isDirectory: true)
            default: return nil
            }
        }
        access = AgentAccess(captureIDs: appIDs, controlIDs: controlIDs,
                             windowCapture: appIDs.isEmpty && controlIDs.isEmpty ? .unsupported : MacCapabilities.screenCapture,
                             nativeControl: controlIDs.isEmpty ? .unsupported : MacCapabilities.accessibility)
        if (outputDirectory != nil || captureRect != nil) && !access.exposesCapture { return nil }
        if controlRect != nil && controlIDs.isEmpty { return nil }
    }

    func createDirectory(_ id: UUID) throws -> URL {
        let root = outputDirectory ?? CaptureStorage.datedDirectory(root: CaptureStorage.defaultDirectory)
            .appendingPathComponent("MCP", isDirectory: true)
        let fm = FileManager.default
        let permissions: [FileAttributeKey: Any] = [.posixPermissions: 0o700]
        try fm.createDirectory(at: root, withIntermediateDirectories: true, attributes: permissions)
        let directory = root.appendingPathComponent(id.uuidString, isDirectory: true)
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: permissions)
        return directory
    }
}

struct MCPFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

extension SCWindow {
    // Check the owner of the actual SCWindow handed to ScreenCaptureKit.
    // A window ID alone is not an authorization, including after a pause.
    func isCaptureTarget(allowedBy access: AgentAccess?) -> Bool {
        guard let app = owningApplication, app.processID != getpid(),
              windowLayer == 0, !frame.isEmpty else { return false }
        return access?.allowsCapture(of: app.bundleIdentifier) ?? true
    }
}

@MainActor struct MCPWindow {
    typealias Target = AgentWindow<CGWindowID, pid_t>
    typealias Identity = Target.Identity
    let identity: Identity
    let filter: SCContentFilter
    let region: RecordingRegion
    let independent: Bool
    let frame: CGRect

    private static func available(_ options: MCPCaptureOptions, includeOffscreen: Bool = false) async throws -> (SCShareableContent, [SCWindow]) {
        guard options.access.exposesCapture, MacCapabilities.screenCapture.canRun else {
            throw MCPFailure("需要屏幕录制权限和 --allow-app 或 --allow-control 授权。")
        }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: !includeOffscreen)
        let windows = content.windows.filter { window in
            window.isCaptureTarget(allowedBy: options.access) && (includeOffscreen || window.isOnScreen)
        }
        return (content, windows)
    }

    static func list(_ options: MCPCaptureOptions, includeOffscreen: Bool = false) async throws -> [[String: Any]] {
        let (_, windows) = try await available(options, includeOffscreen: includeOffscreen)
        let ordered = includeOffscreen ? windows.sorted { lhs, rhs in
            let small = MeetingHeuristics.isSmallWindow(lhs.frame.size)
            let otherSmall = MeetingHeuristics.isSmallWindow(rhs.frame.size)
            if small != otherSmall { return !small }
            return lhs.frame.width * lhs.frame.height > rhs.frame.width * rhs.frame.height
        } : windows
        return ordered.compactMap { window in
            guard let app = window.owningApplication else { return nil }
            return ["windowId": window.windowID, "pid": app.processID, "bundleId": app.bundleIdentifier,
                    "title": window.title ?? "", "width": window.frame.width, "height": window.frame.height,
                    "isOnScreen": window.isOnScreen]
        }
    }

    // A switch routed to another process must be allowed at both ends.
    static func meetingIdentity(_ id: CGWindowID, options: MCPCaptureOptions) async throws -> Identity {
        let (_, windows) = try await available(options, includeOffscreen: true)
        guard let app = windows.first(where: { $0.windowID == id })?.owningApplication else {
            throw BackgroundRecordingError.windowNotFound
        }
        return Identity(id: id, pid: app.processID, application: app.bundleIdentifier)
    }

    private static func locate(_ id: CGWindowID, rect: CGRect?, options: MCPCaptureOptions,
                               retries: Int = 2) async throws -> (window: SCWindow, identity: Identity, display: SCDisplay?) {
        let (content, windows) = try await available(options)
        guard let window = windows.first(where: { $0.windowID == id }), let app = window.owningApplication else {
            throw MCPFailure("找不到已授权的可见窗口，请重新列出窗口。")
        }
        let identity = Identity(id: id, pid: app.processID, application: app.bundleIdentifier)
        guard let rect else { return (window, identity, nil) }
        guard CGRect(origin: .zero, size: window.frame.size).contains(rect) else {
            throw MCPFailure("局部范围必须完全位于指定窗口内。")
        }
        let absolute = rect.offsetBy(dx: window.frame.minX, dy: window.frame.minY)
        if let display = content.displays.first(where: { $0.frame.contains(absolute) }) {
            return (window, identity, display)
        }
        // A fresh content snapshot can briefly lack a matching display after
        // a stream stops. Only re-enumerate. Never retry an action or clip the box.
        guard retries > 0 else { throw MCPFailure("选区必须完整落在同一显示器内。") }
        try await Task.sleep(for: .milliseconds(120))
        let next = try await locate(id, rect: rect, options: options, retries: retries - 1)
        guard next.identity == identity else { throw MCPFailure("目标窗口已更换。") }
        return next
    }

    // AX operates in points. A small native button should not have to meet
    // the video encoder's minimum size, or allocate a recording filter.
    static func controlTarget(_ id: CGWindowID, rect: CGRect, options: MCPCaptureOptions) async throws -> Target {
        guard options.controlRect?.contains(rect) ?? true else { throw MCPFailure("选区超出启动配置允许的操作范围。") }
        let (window, identity, _) = try await locate(id, rect: rect, options: options)
        guard options.access.allowsControl(of: identity.application) else { throw MCPFailure("未授权操作该应用。") }
        return Target(identity: identity, frame: window.frame)
    }

    static func resolve(_ id: CGWindowID, rect: CGRect?, options: MCPCaptureOptions) async throws -> MCPWindow {
        if let limit = options.captureRect {
            guard let rect, limit.contains(rect) else {
                throw MCPFailure("请指定 rect，截图和录制必须完全位于 --capture-rect 允许的范围内。")
            }
        }
        let (window, identity, display) = try await locate(id, rect: rect, options: options)
        let filter: SCContentFilter
        let bounds: CGRect, selection: CGRect
        if let rect {
            // A desktopIndependentWindow ignores sourceRect. Restrict the display
            // filter to *this window alone* before cropping in display points.
            guard let display else { throw RecordingFailure.missingDisplay }
            let absolute = rect.offsetBy(dx: window.frame.minX, dy: window.frame.minY)
            filter = SCContentFilter(display: display, including: [window])
            bounds = CGRect(origin: .zero, size: display.frame.size)
            selection = absolute.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        } else {
            filter = SCContentFilter(desktopIndependentWindow: window)
            bounds = CGRect(origin: .zero, size: window.frame.size)
            selection = bounds
        }
        let scale = CGFloat(filter.pointPixelScale)
        guard scale.isFinite, scale > 0, scale <= 8 else { throw RecordingFailure.missingDisplay }
        let region = try RecordingRegion(selection: selection, screen: bounds,
            pixels: CGSize(width: bounds.width * scale, height: bounds.height * scale))
        return MCPWindow(identity: identity, filter: filter, region: region, independent: rect == nil, frame: window.frame)
    }

    func snapshot(_ options: MCPCaptureOptions, preview: Bool) async throws -> ([String: Any], String?) {
        let config = SCStreamConfiguration()
        config.showsCursor = false
        if independent { config.ignoreShadowsSingleWindow = true }
        else { config.sourceRect = region.sourceRect }
        let scale = CGFloat(filter.pointPixelScale)
        config.width = Int((region.sourceRect.width * scale).rounded())
        config.height = Int((region.sourceRect.height * scale).rounded())
        guard config.width <= 16384, config.height <= 16384, config.width * config.height <= 64_000_000 else {
            throw MCPFailure("窗口过大，请指定较小范围。")
        }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CaptureError.noImage
        }
        let directory = try options.createDirectory(UUID())
        let url = directory.appendingPathComponent("snapshot.png")
        do { try png.write(to: url, options: .atomic) }
        catch { try? FileManager.default.removeItem(at: directory); throw error }
        var thumbnail: String?
        if preview, let source = CGImageSourceCreateWithData(png as CFData, nil),
           let small = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 1280
           ] as CFDictionary) {
            thumbnail = NSBitmapImageRep(cgImage: small).representation(using: .jpeg,
                properties: [.compressionFactor: 0.86])?.base64EncodedString()
        }
        return (["windowId": identity.id, "path": url.path, "mimeType": "image/png",
                 "width": image.width, "height": image.height, "bytes": png.count], thumbnail)
    }
}
