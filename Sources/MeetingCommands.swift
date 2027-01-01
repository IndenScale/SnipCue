import Foundation

// Only the process that owns active.json listens, whether it is the menu bar app
// or a stdio server. The session ID prevents a delayed command reaching a new recording.
extension SnipCueCLI {
    typealias MeetingReply = (ok: Bool, message: String, sessionJsonPath: String?)
    @MainActor private final class MeetingReplyBox {
        var reply: MeetingReply?
    }

    @MainActor static func sendMeetingCommand(_ command: String, arg: String? = nil,
                                              access: AgentAccess? = nil,
                                              destination: MCPWindow.Identity? = nil) async -> MeetingReply {
        guard let active = BackgroundRecordingStorage.readActivePointer(),
              let meta = BackgroundRecordingStorage.readSession(at: URL(fileURLWithPath: active.sessionJsonPath)),
              meta.sessionId == active.sessionId else {
            return (false, BackgroundRecordingError.noActiveSession.localizedDescription, nil)
        }
        if let access, !access.allowsCapture(of: meta.target.bundleID) {
            return (false, "当前连接未获授权控制这场会议录制。", nil)
        }

        let token = UUID().uuidString
        let box = MeetingReplyBox()
        let center = DistributedNotificationCenter.default()
        let observer = center.addObserver(forName: meetingReplyName, object: token, queue: .main) { note in
            guard note.userInfo?["sessionId"] as? String == active.sessionId else { return }
            let ok = note.userInfo?["ok"] as? Bool ?? false
            let msg = note.userInfo?["message"] as? String ?? ""
            MainActor.assumeIsolated { box.reply = (ok, msg, ok ? active.sessionJsonPath : nil) }
        }
        defer { center.removeObserver(observer) }
        var info: [String: Any] = ["request": token, "command": command, "owner": active.pid,
                                   "windowId": meta.target.windowID]
        if let arg { info["arg"] = arg }
        if let destination {
            info["destinationPID"] = destination.pid
            info["destinationBundle"] = destination.application
        }
        center.postNotificationName(meetingCommandNotificationName, object: active.sessionId,
                                    userInfo: info, deliverImmediately: true)
        for _ in 0..<240 {
            if let reply = box.reply { return reply }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return (false, "录制进程未响应，请先用 snipcue meeting status 检查录制状态。", nil)
    }

    @MainActor static func observeMeetingCommands(for manager: BackgroundRecordingManager,
                                                  sessionID: String) -> NSObjectProtocol {
        DistributedNotificationCenter.default().addObserver(
            forName: meetingCommandNotificationName, object: sessionID, queue: .main
        ) { [weak manager] note in
            guard let info = note.userInfo, info["owner"] as? pid_t == getpid(),
                  let token = info["request"] as? String, UUID(uuidString: token) != nil,
                  let command = info["command"] as? String, let windowID = info["windowId"] as? UInt32 else { return }
            let arg = info["arg"] as? String
            let destinationPID = info["destinationPID"] as? pid_t
            let destinationBundle = info["destinationBundle"] as? String
            Task { @MainActor in
                guard let manager, manager.metadata?.sessionId == sessionID else { return }
                func reply(_ ok: Bool, _ message: String) {
                    DistributedNotificationCenter.default().postNotificationName(
                        meetingReplyName, object: token,
                        userInfo: ["ok": ok, "message": message, "sessionId": sessionID], deliverImmediately: true
                    )
                }
                guard manager.metadata?.target.windowID == windowID,
                      manager.state == .recording || manager.state == .paused else {
                    reply(false, "录制状态或目标已改变，请先检查会议状态。")
                    return
                }
                do {
                    switch command {
                    case "bookmark":
                        guard let mark = manager.addBookmark(label: arg) else {
                            reply(false, "未能保存书签。")
                            return
                        }
                        reply(true, "已添加书签：\(mark.label) @ \(mark.t)s")
                    case "pause":
                        guard manager.state == .recording else { reply(false, "录制已暂停。"); return }
                        await manager.pause()
                        reply(true, "已暂停后台录制。")
                    case "resume":
                        try await manager.resume()
                        reply(true, "已继续后台录制。")
                    case "stop":
                        await manager.stop(reason: "cli_or_mcp")
                        reply(true, "已停止并保存后台录制。")
                    case "switch":
                        guard let arg, let id = UInt32(arg), id > 0 else { reply(false, "无效的 windowId。"); return }
                        var expected: MCPWindow.Identity?
                        if let destinationPID, let destinationBundle {
                            expected = MCPWindow.Identity(id: id, pid: destinationPID, application: destinationBundle)
                        }
                        try await manager.switchTarget(windowID: id, expected: expected)
                        reply(true, "已切换目标窗口至 \(id)。")
                    default:
                        reply(false, "未知会议命令。")
                    }
                } catch { reply(false, error.localizedDescription) }
            }
        }
    }
}
