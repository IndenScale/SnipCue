import AppKit
import Foundation
import ImageIO

/// Only started by the explicit "mcp" CLI command. One client per process.
/// Capture grants are fixed at launch. No socket, clipboard access or model invocation.
@MainActor final class SnipCueMCP {
    typealias Object = [String: Any]
    private static let versions = ["2025-11-25", "2025-06-18", "2025-03-26", "2024-11-05"]
    private var negotiated = false
    private var initialized = false

    private let options: MCPCaptureOptions
    private let control = MCPControl()
    private var exposedTools: [Object] {
        Self.tools + (options.access.exposesCapture ? Self.captureTools(limited: options.captureRect != nil) : []) +
            (options.access.exposesControl ? Self.controlTools : [])
    }
    private var recording: MCPRecording?
    private var meetingStatusBar: BackgroundRecordingStatusController?
    private init(_ options: MCPCaptureOptions) { self.options = options }

    static func serve(_ options: MCPCaptureOptions) async -> Int32 {
        let server = SnipCueMCP(options)
        let code: Int32 = await Task.detached {
            while let line = readLine() {
                if line.isEmpty { continue }
                guard let response = await server.response(to: Data(line.utf8)) else { continue }
                do { try FileHandle.standardOutput.write(contentsOf: response + Data([10])) }
                catch { return 1 }
            }
            return 0
        }.value
        await server.recording?.finishIfNeeded()
        if BackgroundRecordingManager.shared.isActive {
            await BackgroundRecordingManager.shared.stop(reason: "mcp_disconnect")
        }
        return code
    }

    nonisolated private static func tool(_ name: String, _ description: String, _ properties: Object = [:],
                             required: [String] = [], interactive: Bool = false) -> Object {
        ["name": name, "description": description,
         "inputSchema": ["type": "object", "properties": properties, "required": required,
                         "additionalProperties": false] as Object,
         "annotations": ["readOnlyHint": !interactive, "destructiveHint": false, "openWorldHint": false]]
    }
    private static let tools: [Object] = [
        tool("snipcue_status", "检查本机 SnipCue 版本、运行状态、屏幕录制与辅助功能权限。"),
        tool("snipcue_ocr", "用本机 Vision 识别用户指定的本地图片，返回文字。不会读取剪贴板。",
             ["path": ["type": "string", "description": "本地图片的绝对路径"]], required: ["path"]),
        tool("snipcue_capture", "打开交互式截图界面。用户自行确认选区和保存。只返回打开状态，不会返回屏幕像素、文件或剪贴板。需要用户进行操作。",
             ["mode": ["type": "string", "enum": ["area", "window", "screen", "text"], "default": "area"] as Object],
             interactive: true),
        tool("snipcue_meeting_list", "列出本机保存的后台会议录制会话（含进行中和历史会话），返回目录、分片数、体积、提醒计数和 session.json 路径。",
             ["limit": ["type": "integer", "minimum": 1, "maximum": 100, "default": 20] as Object]),
        tool("snipcue_meeting_status", "读取指定或当前活动会议录制的完整 session.json 元数据（分片列表、音轨、书签、事件、静音活动和待处理提醒）。",
             ["sessionId": ["type": "string", "description": "可选。留空则返回当前活动或最近一次会话。"] as Object])
    ]

    private func response(to data: Data) async -> Data? {
        var id: Any = NSNull()
        func envelope(_ value: Object) -> Data? {
            var packet = value
            packet["jsonrpc"] = "2.0"
            packet["id"] = id
            return try? JSONSerialization.data(withJSONObject: packet, options: [.withoutEscapingSlashes])
        }
        func error(_ code: Int, _ message: String) -> Data? {
            envelope(["error": ["code": code, "message": message] as Object])
        }
        func result(_ object: Object) -> Data? { envelope(["result": object]) }
        func text(_ string: String, failed: Bool = false) -> Data? {
            result(["content": [["type":"text", "text":string]], "isError": failed])
        }
        guard data.count <= 65536 else { return error(-32600, "Request too large") }
        guard let value = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
            return error(-32700, "Parse error")
        }
        guard let request = value as? Object, request["jsonrpc"] as? String == "2.0",
              let method = request["method"] as? String else { return error(-32600, "Invalid request") }
        guard let requestID = request["id"] else {
            if method == "notifications/initialized", negotiated { initialized = true }
            return nil
        }
        guard requestID is String || (requestID is NSNumber && CFGetTypeID(requestID as CFTypeRef) != CFBooleanGetTypeID())
        else { return error(-32600, "Invalid request id") }
        id = requestID
        guard request["params"] == nil || request["params"] is Object else { return error(-32602, "Invalid params") }
        let params = request["params"] as? Object ?? [:]
        if method == "ping" { return result([:]) }
        if method == "initialize" {
            guard !negotiated, let version = params["protocolVersion"] as? String else {
                return error(-32602, "Invalid initialization")
            }
            negotiated = true
            return result(["protocolVersion": Self.versions.contains(version) ? version : Self.versions[0],
                           "capabilities": ["tools": ["listChanged": false]],
                           "serverInfo": ["name": "snipcue", "version": SnipCueCLI.status().version]])
        }
        guard initialized else { return error(-32002, "Server not initialized") }
        if method == "tools/list" { return result(["tools": exposedTools]) }
        guard method == "tools/call" else { return error(-32601, "Method not found") }
        guard let name = params["name"] as? String, params["arguments"] == nil || params["arguments"] is Object else {
            return error(-32602, "Invalid tool arguments")
        }
        let args = params["arguments"] as? Object ?? [:]
        if exposedTools.dropFirst(Self.tools.count).contains(where: { $0["name"] as? String == name }) {
            do { return result(try await runCaptureTool(name, args)) }
            catch is InvalidArguments { return error(-32602, "Invalid arguments for " + name) }
            catch { return text(error.localizedDescription, failed: true) }
        }
        switch name {
        case "snipcue_status":
            guard args.isEmpty else { return error(-32602, "No arguments expected") }
            guard let status = try? JSONEncoder().encode(SnipCueCLI.status()) else { return error(-32603, "Cannot read status") }
            return text(String(decoding: status, as: UTF8.self))
        case "snipcue_ocr":
            guard args.count == 1, let path = args["path"] as? String, path.hasPrefix("/"),
                  !path.utf8.contains(0) else { return error(-32602, "Expected an absolute image path") }
            guard let image = Self.localImage(path) else { return text("无法读取本地图片，或图片过大。", failed: true) }
            do { return text(try await TextRecognitionService.recognize(image)) }
            catch { return text("文字识别失败。", failed: true) }
        case "snipcue_capture":
            guard args.keys.allSatisfy({ $0 == "mode" }), let raw = (args["mode"] ?? "area") as? String,
                  let mode = CaptureMode(command: raw) else {
                return error(-32602, "Invalid capture mode")
            }
            guard recording?.active != true, await Self.requestEditor(mode) else {
                return text("未能打开截图界面。请检查屏幕录制权限和当前是否已有截图或录制任务。", failed: true)
            }
            return text("截图界面已打开，等待用户操作。未向 Agent 返回屏幕内容。")
        case "snipcue_meeting_list":
            guard args.keys.allSatisfy({ $0 == "limit" }) else { return error(-32602, "Invalid arguments for snipcue_meeting_list") }
            let limit: Int
            if let raw = args["limit"] {
                guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      let v = n as? Int, (1...100).contains(v) else { return error(-32602, "Invalid limit") }
                limit = v
            } else {
                limit = 20
            }
            let sessions = BackgroundRecordingStorage.listSessions(limit: limit)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? encoder.encode(["sessions": sessions]) else { return error(-32603, "Cannot encode sessions") }
            return text(String(decoding: data, as: UTF8.self))
        case "snipcue_meeting_status":
            guard args.keys.allSatisfy({ $0 == "sessionId" }) else { return error(-32602, "Invalid arguments for snipcue_meeting_status") }
            let sessionId = args["sessionId"] as? String
            if args["sessionId"] != nil && sessionId == nil { return error(-32602, "Invalid sessionId") }
            guard let meta = BackgroundRecordingStorage.findSession(sessionId: sessionId) else {
                return text("找不到指定的会议录制会话。", failed: true)
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.withoutEscapingSlashes]
            guard let data = try? encoder.encode(meta) else { return error(-32603, "Cannot encode session metadata") }
            return text(String(decoding: data, as: UTF8.self))
        default: return error(-32602, "Unknown tool")
        }
    }

    private static func localImage(_ path: String) -> CGImage? {
        let url = URL(fileURLWithPath: path).resolvingSymlinksInPath()
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .volumeIsLocalKey]),
              info.isRegularFile == true, info.volumeIsLocal == true, let size = info.fileSize, size <= 64 * 1024 * 1024,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png","public.jpeg","public.tiff","public.heic","public.heif","org.webmproject.webp","com.compuserve.gif"].contains(type),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, width <= 64_000_000 / height else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    @MainActor private final class Reply { var opened: Bool? }
    private static func requestEditor(_ mode: CaptureMode) async -> Bool {
        let token = UUID().uuidString
        let reply = Reply()
        let center = DistributedNotificationCenter.default()
        let observer = center.addObserver(forName: SnipCueCLI.captureReplyName, object: token, queue: .main) { note in
            MainActor.assumeIsolated { reply.opened = note.userInfo?["opened"] as? Bool }
        }
        defer { center.removeObserver(observer) }
        guard SnipCueCLI.runCapture(mode: mode, token: token) else { return false }
        for _ in 0..<100 {
            if let opened = reply.opened { return opened }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return false
    }
}

private extension SnipCueMCP {
    struct InvalidArguments: Error {}

    static let controlTools: [Object] = {
        let ref: Object = ["type":"string", "description":"最近一次 inspect 的一次性控件 ID，30 秒内有效"]
        func action(_ name: String, _ description: String, _ extra: Object = [:]) -> Object {
            var properties = extra
            properties["elementId"] = ref
            var item = tool(name, description, properties, required: properties.keys.sorted(), interactive: true)
            item["annotations"] = ["readOnlyHint":false, "destructiveHint":true,
                                   "openWorldHint":true, "idempotentHint":false]
            return item
        }
        var inspect = targetSchema
        inspect["activate"] = ["type":"boolean","default":false,"description":"先前置明确指定的窗口。"] as Object
        return [
            tool("snipcue_inspect", "检查前台窗口选区内的原生元素，返回名称、位置、状态和可用操作。每次检查使旧 ID 失效。",
                 inspect, required: ["windowId","rect"], interactive: true),
            action("snipcue_click", "点击原生控件或选中列表行。执行后请用 inspect 检查实际变化。"),
            action("snipcue_scroll", "按滚动条总行程的非零比例滚动。正数向下或向右，负数反向。",
                   ["axis":["type":"string","enum":["vertical","horizontal"]] as Object,
                    "fraction":["type":"number","minimum":-1,"maximum":1,"not":["const":0]] as Object]),
            action("snipcue_set_text", "替换普通文本控件的全部内容，不发送按键或提交表单。",
                   ["text":["type":"string","maxLength":4096] as Object])
        ]
    }()

    static let targetSchema: Object = [
        "windowId": ["type": "integer", "minimum": 1, "maximum": 4294967295] as Object,
        "rect": ["type": "array", "items": ["type": "integer", "minimum": 0] as Object,
                 "minItems": 4, "maxItems": 4,
                 "description": "[x,y,width,height]，相对窗口左上角的点数。局部录制时请保持窗口位置不变。"] as Object
    ]

    static func captureTools(limited: Bool) -> [Object] {
        let required = limited ? ["windowId", "rect"] : ["windowId"]
        let id: Object = ["type": "string", "description": "本次连接中 record_start 返回的 recordingId"]
        var screenshot = targetSchema, record = targetSchema
        screenshot["preview"] = ["type": "boolean", "default": true] as Object
        record["cursor"] = ["type": "boolean", "default": true] as Object
        record["clicks"] = ["type": "boolean", "default": true] as Object
        record["maxSeconds"] = ["type": "integer", "minimum": 1, "maximum": 600, "default": 120] as Object
        let session = ["recordingId": id]
        return [
            tool("snipcue_list_windows", "列出授权应用的普通窗口，尺寸单位为点。默认仅列出可见窗口。后台会议录制请传 includeOffscreen:true，并检查 isOnScreen 和窗口尺寸。",
                 ["includeOffscreen": ["type": "boolean", "default": false,
                    "description": "包含系统可共享的离屏窗口，仅后台会议录制支持选择这些窗口。"] as Object]),
            tool("snipcue_snapshot", "直接保存指定窗口或局部的 PNG，返回绝对路径及可选 JPEG 预览。", screenshot,
                 required: required, interactive: true),
            tool("snipcue_record_start", "开始无声录制指定窗口或局部。返回 recordingId，需在此连接内停止。含暂停时间，最长 600 秒。",
                 record, required: required, interactive: true),
            tool("snipcue_record_status", "查询录制状态、时长和已完成的视频路径。", session, required: ["recordingId"]),
            tool("snipcue_record_pause", "暂停，暂停时间不进入视频。", session, required: ["recordingId"], interactive: true),
            tool("snipcue_record_resume", "继续录制同一窗口。", session, required: ["recordingId"], interactive: true),
            tool("snipcue_record_mark", "按有效录制时间插入步骤标记。", ["recordingId": id,
                "label": ["type": "string", "minLength": 1, "maxLength": 128] as Object],
                 required: ["recordingId", "label"], interactive: true),
            tool("snipcue_record_stop", "结束并校验 MP4，返回本机绝对路径、时长、尺寸和可选标记文件。",
                 session, required: ["recordingId"], interactive: true),
            tool("snipcue_meeting_start", "对授权的整窗启动后台会议录制，支持离屏窗口。默认录制应用声音，麦克风关闭。请保持本连接，检查 pendingAlerts 中的画面提示。",
                 [
                    "windowId": ["type": "integer", "minimum": 1, "maximum": 4294967295] as Object,
                    "preset": ["type": "string", "enum": ["meetingArchive", "standardMotion"], "default": "meetingArchive"] as Object,
                    "segmentSeconds": ["type": "integer", "minimum": 30, "maximum": 7200, "default": 1800] as Object,
                    "captureAppAudio": ["type": "boolean", "default": true] as Object,
                    "microphone": ["type": "boolean", "default": false] as Object,
                    "silenceAlertMinutes": ["type": "integer", "minimum": 0, "maximum": 60, "default": 5] as Object
                 ], required: ["windowId"], interactive: true),
            tool("snipcue_meeting_bookmark", "在当前活动后台会议录制中插入时间戳书签，写入 session.json。",
                 ["label": ["type": "string", "maxLength": 128] as Object], interactive: true),
            tool("snipcue_meeting_switch", "将会议录制切换到新的授权窗口，可选离屏窗口。保留原会话和暂停状态。",
                 ["windowId": ["type": "integer", "minimum": 1, "maximum": 4294967295] as Object],
                 required: ["windowId"], interactive: true),
            tool("snipcue_meeting_pause", "暂停当前活动后台会议录制。", [:], interactive: true),
            tool("snipcue_meeting_resume", "继续当前暂停的后台会议录制。", [:], interactive: true),
            tool("snipcue_meeting_stop", "停止当前活动后台会议录制，完成当前分片落盘并返回完整 session.json。", [:], interactive: true)
        ]
    }

    func runCaptureTool(_ name: String, _ args: Object) async throws -> Object {
        func checkKeys(_ allowed: Set<String>) throws {
            guard Set(args.keys).isSubset(of: allowed) else { throw InvalidArguments() }
        }
        func integer(_ value: Any?, _ range: ClosedRange<Int>) throws -> Int {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let value = number as? Int, range.contains(value) else { throw InvalidArguments() }
            return value
        }
        func flag(_ key: String, default fallback: Bool = true) throws -> Bool {
            guard let value = args[key] else { return fallback }
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw InvalidArguments() }
            return number.boolValue
        }
        func response(_ object: Object, preview: String? = nil) throws -> Object {
            let data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes])
            var blocks: [Object] = [["type": "text", "text": String(decoding: data, as: UTF8.self)]]
            if let preview { blocks.append(["type": "image", "mimeType": "image/jpeg", "data": preview]) }
            return ["content": blocks, "structuredContent": object, "isError": false]
        }

        if name.hasPrefix("snipcue_meeting_"), options.captureRect != nil {
            throw MCPFailure("后台会议录制需要整窗授权，不能在 --capture-rect 限定的连接中控制。")
        }
        switch name {
        case "snipcue_list_windows":
            try checkKeys(["includeOffscreen"])
            let includeOffscreen = try flag("includeOffscreen", default: false)
            return try response(["windows": try await MCPWindow.list(options, includeOffscreen: includeOffscreen)])
        case "snipcue_click", "snipcue_scroll", "snipcue_set_text":
            guard let id = args["elementId"] as? String, UUID(uuidString:id) != nil else { throw InvalidArguments() }
            let action: MCPControl.Action
            switch name {
            case "snipcue_click":
                try checkKeys(["elementId"])
                action = .click
            case "snipcue_scroll":
                try checkKeys(["elementId","axis","fraction"])
                guard let axis = args["axis"] as? String, ["vertical","horizontal"].contains(axis),
                      let n = args["fraction"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      n.doubleValue != 0, abs(n.doubleValue) <= 1 else { throw InvalidArguments() }
                action = .scroll(axis, n.doubleValue)
            default:
                try checkKeys(["elementId","text"])
                guard let s = args["text"] as? String, s.unicodeScalars.count <= 4096, !s.utf8.contains(0)
                else { throw InvalidArguments() }
                action = .setText(s)
            }
            return try response(try await control.act(action, id:id, options:options, recording:recording))
        case "snipcue_snapshot", "snipcue_record_start", "snipcue_inspect":
            let snapshot = name == "snipcue_snapshot"
            if name == "snipcue_inspect" { try checkKeys(["windowId","rect","activate"]) }
            else { try checkKeys(snapshot ? ["windowId", "rect", "preview"] : ["windowId", "rect", "cursor", "clicks", "maxSeconds"]) }
            let windowId = CGWindowID(try integer(args["windowId"], 1...Int(UInt32.max)))
            var rect: CGRect?
            if let raw = args["rect"] {
                guard let values = raw as? [Any], values.count == 4 else { throw InvalidArguments() }
                let v = try values.map { try integer($0, 0...65535) }
                guard v[2] > 0 && v[3] > 0 else { throw InvalidArguments() }
                rect = CGRect(x: v[0], y: v[1], width: v[2], height: v[3])
            }
            if name == "snipcue_inspect" {
                guard let rect else { throw InvalidArguments() }
                let activate = try args["activate"] == nil ? false : flag("activate")
                return try response(try await control.inspect(windowId:windowId, rect:rect, activate:activate,
                                                              options:options, recording:recording))
            }
            let preview = try flag("preview"), cursor = try flag("cursor"), clicks = try flag("clicks")
            let limit = try integer(args["maxSeconds"] ?? 120, 1...600)
            if !snapshot && recording?.active == true { throw MCPFailure("当前连接已有录制任务。") }
            let window = try await MCPWindow.resolve(windowId, rect: rect, options: options)
            if snapshot {
                let (data, thumbnail) = try await window.snapshot(options, preview: preview)
                return try response(data, preview: thumbnail)
            }
            let session = try MCPRecording(options: options, source: window, rect: rect, cursor: cursor, clicks: clicks, limit: limit)
            recording = session
            try await session.begin()
            return try response(session.status)
        case "snipcue_meeting_start":
            try checkKeys(["windowId", "preset", "segmentSeconds", "captureAppAudio", "microphone", "silenceAlertMinutes"])
            let windowId = CGWindowID(try integer(args["windowId"], 1...Int(UInt32.max)))
            var bgOpts = BackgroundRecordingOptions()
            if let presetRaw = args["preset"] as? String {
                guard let preset = BackgroundRecordingPreset(rawValue: presetRaw) else { throw InvalidArguments() }
                bgOpts.preset = preset
            } else if args["preset"] != nil { throw InvalidArguments() }
            bgOpts.segmentSeconds = try integer(args["segmentSeconds"] ?? 1800, 30...7200)
            if args["captureAppAudio"] != nil { bgOpts.captureAppAudio = try flag("captureAppAudio") }
            if args["microphone"] != nil { bgOpts.microphone = try flag("microphone") }
            bgOpts.silenceAlertMinutes = try integer(args["silenceAlertMinutes"] ?? 5, 0...60)
            if meetingStatusBar == nil {
                meetingStatusBar = BackgroundRecordingStatusController()
            }
            let meta = try await BackgroundRecordingManager.shared.start(windowID: windowId, options: bgOpts,
                                                                          access: options.access)
            return try encodeMeetingResponse(meta)
        case "snipcue_meeting_bookmark":
            try checkKeys(["label"])
            let label = args["label"] as? String
            if args["label"] != nil && label == nil { throw InvalidArguments() }
            if let label, label.unicodeScalars.count > 128 { throw InvalidArguments() }
            if BackgroundRecordingManager.shared.isActive {
                guard let mark = BackgroundRecordingManager.shared.addBookmark(label: label) else {
                    throw MCPFailure("无法添加书签。")
                }
                return try response(["ok": true, "t": mark.t, "wallTime": mark.wallTime, "label": mark.label, "segmentIndex": mark.segmentIndex])
            }
            let res = await SnipCueCLI.sendMeetingCommand("bookmark", arg: label, access: options.access)
            guard res.ok else { throw MCPFailure(res.message) }
            return try response(["ok": true, "message": res.message, "sessionJsonPath": res.sessionJsonPath ?? ""])
        case "snipcue_meeting_switch":
            try checkKeys(["windowId"])
            let windowId = CGWindowID(try integer(args["windowId"], 1...Int(UInt32.max)))
            if BackgroundRecordingManager.shared.isActive {
                try await BackgroundRecordingManager.shared.switchTarget(windowID: windowId)
                if let meta = BackgroundRecordingManager.shared.metadata {
                    return try encodeMeetingResponse(meta)
                }
            }
            let target = try await MCPWindow.meetingIdentity(windowId, options: options)
            let res = await SnipCueCLI.sendMeetingCommand("switch", arg: String(windowId), access: options.access,
                                                          destination: target)
            guard res.ok else { throw MCPFailure(res.message) }
            if let path = res.sessionJsonPath, let meta = BackgroundRecordingStorage.readSession(at: URL(fileURLWithPath: path)) {
                return try encodeMeetingResponse(meta)
            }
            return try response(["ok": true, "message": res.message, "sessionJsonPath": res.sessionJsonPath ?? ""])
        case "snipcue_meeting_pause", "snipcue_meeting_resume", "snipcue_meeting_stop":
            try checkKeys([])
            let action = name.replacingOccurrences(of: "snipcue_meeting_", with: "")
            if BackgroundRecordingManager.shared.isActive {
                switch action {
                case "pause":
                    guard BackgroundRecordingManager.shared.state == .recording else {
                        throw MCPFailure("当前未处于录制状态。")
                    }
                    await BackgroundRecordingManager.shared.pause()
                    if let meta = BackgroundRecordingManager.shared.metadata { return try encodeMeetingResponse(meta) }
                case "resume":
                    try await BackgroundRecordingManager.shared.resume()
                    if let meta = BackgroundRecordingManager.shared.metadata { return try encodeMeetingResponse(meta) }
                case "stop":
                    if let meta = await BackgroundRecordingManager.shared.stop(reason: "mcp_stop") {
                        return try encodeMeetingResponse(meta)
                    }
                default: break
                }
            }
            let res = await SnipCueCLI.sendMeetingCommand(action, access: options.access)
            guard res.ok else { throw MCPFailure(res.message) }
            if let path = res.sessionJsonPath, let meta = BackgroundRecordingStorage.readSession(at: URL(fileURLWithPath: path)) {
                return try encodeMeetingResponse(meta)
            }
            return try response(["ok": true, "message": res.message])
        default:
            try checkKeys(name == "snipcue_record_mark" ? ["recordingId", "label"] : ["recordingId"])
            guard let raw = args["recordingId"] as? String, let id = UUID(uuidString: raw) else { throw InvalidArguments() }
            guard let session = recording, session.id == id else { throw MCPFailure("当前连接中找不到这次录制。") }
            switch name {
            case "snipcue_record_status": break
            case "snipcue_record_mark":
                guard let label = args["label"] as? String, (1...128).contains(label.unicodeScalars.count),
                      !label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw InvalidArguments() }
                try session.mark(label)
            case "snipcue_record_pause": try await session.stop(pause: true)
            case "snipcue_record_resume": try await session.begin()
            case "snipcue_record_stop": try await session.stop()
            default: throw InvalidArguments()
            }
            return try response(session.status)
        }
    }

    func encodeMeetingResponse(_ meta: BackgroundSessionMetadata) throws -> Object {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.withoutEscapingSlashes]
        let data = try encoder.encode(meta)
        let jsonText = String(decoding: data, as: UTF8.self)
        let structured = (try? JSONSerialization.jsonObject(with: data)) as? Object ?? [:]
        return ["content": [["type": "text", "text": jsonText]], "structuredContent": structured, "isError": false]
    }
}
