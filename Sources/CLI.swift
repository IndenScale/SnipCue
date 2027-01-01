import AppKit
import ApplicationServices
import CoreGraphics
import Foundation
import ImageIO

/// User-facing CLI entrypoint for status diagnostics, headless OCR, and triggering capture.
enum SnipCueCLI {
    static let captureNotificationName = Notification.Name("com.indenscale.SnipCue.cliCapture")
    static let captureReplyName = Notification.Name("com.indenscale.SnipCue.captureReply")
    static let meetingCommandNotificationName = Notification.Name("com.indenscale.SnipCue.meetingCommand")
    static let meetingReplyName = Notification.Name("com.indenscale.SnipCue.meetingReply")
    private static let bundleID = "com.indenscale.SnipCue"

    struct StatusReport: Codable {
        let version: String
        let build: String
        let bundlePath: String
        let runningPIDs: [Int32]
        let screenRecording: Bool
        let accessibility: Bool
        let ocrEngine: String
    }

    private struct OCRJSONOutput: Codable {
        let text: String
    }

    static func runIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("-psn_") })
        guard let command = args.first else { return }

        switch command {
        case "-h", "--help", "help":
            printHelp()
            exit(0)
        case "-v", "--version", "version":
            let (version, build) = versionInfo()
            print("SnipCue \(version) (\(build))")
            exit(0)
        case "mcp":
            guard let options = MCPCaptureOptions(Array(args.dropFirst())) else {
                writeStderr("用法: snipcue mcp [--allow-app <bundle-id>] [--allow-control <bundle-id>] [--capture-rect x,y,w,h] [--control-rect x,y,w,h] [--output-dir <绝对路径>]\n")
                exit(2)
            }
            if !options.access.exposesCapture { runMainActorAndExit { await SnipCueMCP.serve(options) } }
            // Only enabled capture sessions need an event loop for the user stop button.
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            Task { @MainActor in exit(await SnipCueMCP.serve(options)) }
            app.run()
            exit(1)
        case "status", "doctor":
            let json = args.dropFirst().contains("--json")
            runMainActorAndExit { runStatus(json: json) }
        case "ocr":
            let rest = Array(args.dropFirst())
            let json = rest.contains("--json")
            guard let imagePath = rest.first(where: { !$0.hasPrefix("-") }) else {
                writeStderr("用法: snipcue ocr <image-path> [--json]\n")
                exit(2)
            }
            runMainActorAndExit { await runOCR(imagePath: imagePath, json: json) }
        case "capture":
            let rest = Array(args.dropFirst())
            let modeRaw = rest.first(where: { !$0.hasPrefix("-") }) ?? CaptureMode.area.rawValue
            guard let mode = CaptureMode(command: modeRaw) else {
                let valid = CaptureMode.commandModes.map(\.rawValue).joined(separator: ", ")
                writeStderr("不支持的截图模式 '\(modeRaw)'。可选: \(valid)\n")
                exit(2)
            }
            exit(runCapture(mode: mode) ? 0 : 1)
        case "meeting":
            let rest = Array(args.dropFirst())
            runMainActorAndExit { await runMeeting(rest) }
        default:
            return
        }
    }

    private static func runMainActorAndExit(_ work: @escaping @MainActor () async -> Int32) -> Never {
        Task { @MainActor in
            let code = await work()
            exit(code)
        }
        RunLoop.main.run()
        exit(1)
    }

    private static func versionInfo() -> (String, String) {
        let info = Bundle.main.infoDictionary ?? [:]
        let version = info["CFBundleShortVersionString"] as? String ?? "0.0.0"
        let build = info["CFBundleVersion"] as? String ?? "0"
        return (version, build)
    }

    private static func printHelp() {
        let (version, build) = versionInfo()
        print("""
        SnipCue \(version) (\(build))

        用法:
          snipcue mcp                        启动本地 MCP 服务（标准输入输出）
            --allow-app <bundle-id>          允许指定应用的截图、无声录制及整窗会议录制（含离屏窗口和应用音频），可重复
            --allow-control <bundle-id>      额外允许识别、点击和操作该应用的原生控件，可重复
            --capture-rect x,y,w,h           限制截图和录制范围，必须显式指定范围（窗口内点数）
            --control-rect x,y,w,h           固定允许操作的窗口局部范围，单位为点
            --output-dir <绝对路径>           指定 MCP 产物目录，默认保存在当天截图目录下
          snipcue status [--json]            检查运行状态、系统权限和本地文字识别
          snipcue ocr <image> [--json]       使用本机 Vision 提取图片文字
          snipcue capture [mode]             触发截图（area | window | screen | text）
          snipcue meeting <subcommand>       查询或控制后台会议录制（list | status | bookmark | pause | resume | switch | stop）
          snipcue version                    显示版本信息
          snipcue help                       显示此帮助
        """)
    }

    @MainActor
    static func status() -> StatusReport {
        let (version, build) = versionInfo()
        let currentPID = getpid()
        let runningPIDs = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .map(\.processIdentifier)
            .filter { $0 != currentPID }

        let screenRecording = MacCapabilities.screenCapture.canRun
        let accessibility = MacCapabilities.accessibility.canRun
        return StatusReport(
            version: version,
            build: build,
            bundlePath: Bundle.main.bundlePath,
            runningPIDs: runningPIDs,
            screenRecording: screenRecording,
            accessibility: accessibility,
            ocrEngine: "Vision"
        )

    }

    @MainActor
    private static func runStatus(json: Bool) -> Int32 {
        let report = status()
        let (version, build) = (report.version, report.build)
        let runningPIDs = report.runningPIDs
        let screenRecording = report.screenRecording, accessibility = report.accessibility
        if json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            if let data = try? encoder.encode(report), let text = String(data: data, encoding: .utf8) {
                print(text)
                return 0
            }
            writeStderr("无法序列化状态 JSON\n")
            return 1
        }

        let pidText = runningPIDs.isEmpty ? "未运行" : runningPIDs.map(String.init).joined(separator: ", ")
        print("SnipCue \(version) (\(build))")
        print("应用路径: \(report.bundlePath)")
        print("运行进程: \(pidText)")
        print("屏幕录制权限: \(screenRecording ? "已授权" : "未授权")")
        let ocrSummary: String = {
            let prefs = Preferences.shared
            switch prefs.ocrEngine {
            case .vision: return "Apple Intelligence（本机）"
            case .openAI:
                let model = prefs.ocrModel.trimmingCharacters(in: .whitespacesAndNewlines)
                return model.isEmpty ? "VLM（未配置模型）" : "VLM（\(model)）"
            }
        }()
        print("OCR  \(ocrSummary)")
        print("辅助功能权限: \(accessibility ? "已授权" : "未授权")")
        return 0
    }

    @MainActor
    private static func runOCR(imagePath: String, json: Bool) async -> Int32 {
        let url = URL(fileURLWithPath: imagePath)
        guard FileManager.default.fileExists(atPath: url.path) else {
            writeStderr("文件不存在: \(url.path)\n")
            return 1
        }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            writeStderr("无法读取图片: \(url.path)\n")
            return 1
        }
        do {
            let text = try await TextRecognitionService.recognize(cgImage)
            if json {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                let data = try encoder.encode(OCRJSONOutput(text: text))
                print(String(data: data, encoding: .utf8) ?? "{}")
            } else {
                print(text)
            }
            return 0
        } catch {
            writeStderr("识别失败: \(error.localizedDescription)\n")
            return 1
        }
    }

    @discardableResult static func runCapture(mode: CaptureMode, token: String? = nil) -> Bool {
        let currentPID = getpid()
        let running = NSRunningApplication
            .runningApplications(withBundleIdentifier: bundleID)
            .filter { $0.processIdentifier != currentPID }

        if running.isEmpty {
            let bundleURL = Bundle.main.bundleURL
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            process.arguments = ["-g", "-a", bundleURL.path, "--args", "--background"]
            do { try process.run() } catch { return false }
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return false }
            Thread.sleep(forTimeInterval: 0.8)
        }

        DistributedNotificationCenter.default().postNotificationName(
            captureNotificationName,
            object: mode.rawValue,
            userInfo: token.map { ["request": $0] },
            deliverImmediately: true
        )
        return true
    }

    @MainActor
    private static func runMeeting(_ args: [String]) async -> Int32 {
        let json = args.contains("--json")
        let positional = args.filter { !$0.hasPrefix("-") }
        guard let sub = positional.first else {
            writeStderr("用法: snipcue meeting <list|status|bookmark|pause|resume|switch|stop> [参数] [--json]\n")
            return 2
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        switch sub {
        case "list":
            let sessions = BackgroundRecordingStorage.listSessions()
            if json {
                if let data = try? encoder.encode(sessions), let text = String(data: data, encoding: .utf8) {
                    print(text); return 0
                }
                return 1
            }
            if sessions.isEmpty { print("暂无会议录制记录。"); return 0 }
            for s in sessions {
                let mb = Double(s.totalBytes) / (1024 * 1024)
                print("[\(s.state)] \(s.sessionId)  \(s.appName)  \(Int(s.durationSeconds))s  \(s.segmentCount)段  \(String(format: "%.1f", mb))MB  \(s.directory)")
            }
            return 0
        case "status":
            let id = positional.dropFirst().first
            guard let meta = BackgroundRecordingStorage.findSession(sessionId: id) else {
                writeStderr("找不到指定的会议录制记录。\n"); return 1
            }
            if json {
                if let data = try? encoder.encode(meta), let text = String(data: data, encoding: .utf8) {
                    print(text); return 0
                }
                return 1
            }
            let mb = Double(meta.totalBytes) / (1024 * 1024)
            print("会话: \(meta.sessionId) (\(meta.state))")
            print("目标: \(meta.target.appName) · \(meta.target.title) (windowId=\(meta.target.windowID))")
            print("时长: \(Int(meta.durationSeconds))s · 分片: \(meta.segments.count) · 体积: \(String(format: "%.1f", mb)) MB")
            print("目录: \(meta.directory)")
            if !meta.pendingAlerts.isEmpty {
                print("最新提醒: \(meta.pendingAlerts.last?.message ?? "")")
            }
            return 0
        case "bookmark":
            let label = positional.dropFirst().joined(separator: " ")
            let res = await sendMeetingCommand("bookmark", arg: label.isEmpty ? nil : label)
            if json {
                let obj: [String: Any] = ["ok": res.ok, "message": res.message, "sessionJsonPath": res.sessionJsonPath ?? ""]
                if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .withoutEscapingSlashes]) {
                    print(String(decoding: data, as: UTF8.self))
                }
            } else {
                print(res.message)
            }
            return res.ok ? 0 : 1
        case "pause", "resume", "stop":
            let res = await sendMeetingCommand(sub)
            if json {
                let obj: [String: Any] = ["ok": res.ok, "message": res.message, "sessionJsonPath": res.sessionJsonPath ?? ""]
                if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .withoutEscapingSlashes]) {
                    print(String(decoding: data, as: UTF8.self))
                }
            } else {
                print(res.message)
            }
            return res.ok ? 0 : 1
        case "switch":
            guard let wid = positional.dropFirst().first, UInt32(wid) != nil else {
                writeStderr("用法: snipcue meeting switch <windowId>\n"); return 2
            }
            let res = await sendMeetingCommand("switch", arg: wid)
            if json {
                let obj: [String: Any] = ["ok": res.ok, "message": res.message, "sessionJsonPath": res.sessionJsonPath ?? ""]
                if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .withoutEscapingSlashes]) {
                    print(String(decoding: data, as: UTF8.self))
                }
            } else {
                print(res.message)
            }
            return res.ok ? 0 : 1
        default:
            writeStderr("未知子命令 '\(sub)'。可选: list | status | bookmark | pause | resume | switch | stop\n")
            return 2
        }
    }

    private static func writeStderr(_ message: String) {
        FileHandle.standardError.write(Data(message.utf8))
    }
}
