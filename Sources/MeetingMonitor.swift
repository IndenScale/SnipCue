import AppKit
import Foundation
import UserNotifications

struct MeetingWindowCandidate: Equatable {
    let windowID: CGWindowID
    let pid: pid_t
    let bundleID: String
    let appName: String
    let title: String
    let width: Int
    let height: Int
    let isKnownMeetingApp: Bool
}

enum MeetingHeuristics {
    // Stage Manager thumbnails may be reported as ordinary, on-screen windows.
    // Keep them selectable, but prefer full-size targets when looking for a meeting.
    static func isSmallWindow(_ size: CGSize) -> Bool {
        size.width < 160 || size.height < 120
    }

    static let knownMeetingBundleIDs: Set<String> = [
        "us.zoom.xos",
        "com.tencent.meeting",
        "com.electron.lark",
        "com.bytedance.feishu",
        "com.microsoft.teams",
        "com.microsoft.teams2",
        "com.alibaba.DingTalkMac",
        "com.cisco.webexmeetingsapp",
        "com.apple.FaceTime",
        "com.tencent.xinWeChat"
    ]

    static let meetingEndKeywords: [String] = [
        "会议已结束", "已结束会议", "已离开会议", "已被移出", "通话已结束", "通话结束",
        "meeting ended", "meeting has ended", "host ended", "removed from the meeting",
        "left the meeting", "call ended"
    ]

    static let freeLimitKeywords: [String] = [
        "免费版", "限时", "剩余时间", "即将结束", "时长即将耗尽", "时长已耗尽", "升级会员", "购买专业版",
        "40 分钟", "40分钟", "45 分钟", "45分钟", "60 分钟", "60分钟",
        "remaining time", "minutes remaining", "time limit", "upgrade to pro", "free meeting will end"
    ]

    static let meetingTitleKeywords: [String] = [
        "meeting", "zoom", "teams", "meet", "会议", "腾讯会议", "飞书会议", "钉钉会议", "通话"
    ]

    static func detectTitleSignal(_ title: String) -> (kind: String, message: String)? {
        let lower = title.lowercased()
        for kw in freeLimitKeywords where lower.contains(kw.lowercased()) {
            return ("free_limit_signal", "检测到免费时长或会议即将到期提示（窗口标题：\(title)）")
        }
        for kw in meetingEndKeywords where lower.contains(kw.lowercased()) {
            return ("meeting_end_signal", "检测到会议可能已结束（窗口标题：\(title)）")
        }
        return nil
    }

    // The selected window can be off Space, minimized or smaller than a
    // migration candidate. Only surface other windows when they are visible.
    static func listWindows(including target: BackgroundTargetWindow? = nil,
                            allowedBy access: AgentAccess? = nil) -> [MeetingWindowCandidate] {
        let ownPID = getpid()
        let options: CGWindowListOption = target == nil ? [.optionOnScreenOnly, .excludeDesktopElements]
            : [.optionAll, .excludeDesktopElements]
        let info = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] ?? []
        var appsByPID: [pid_t: (bundleID: String, name: String)] = [:]
        var results: [MeetingWindowCandidate] = []
        for item in info {
            guard item[kCGWindowLayer as String] as? Int == 0,
                  let windowID = item[kCGWindowNumber as String] as? CGWindowID,
                  let pid = item[kCGWindowOwnerPID as String] as? pid_t,
                  pid != ownPID,
                  let rawBounds = item[kCGWindowBounds as String] as? NSDictionary,
                  let box = CGRect(dictionaryRepresentation: rawBounds) else { continue }
            let selected = windowID == target?.windowID && pid == target?.pid
            guard selected || (item[kCGWindowIsOnscreen as String] as? Bool == true &&
                               !isSmallWindow(box.size)) else { continue }
            let appInfo: (bundleID: String, name: String)
            if selected, let target {
                // The system app registry may be temporarily unavailable. The
                // selected CG window and PID have already been verified by SCK.
                appInfo = (target.bundleID, target.appName)
            } else if let cached = appsByPID[pid] {
                appInfo = cached
            } else {
                let running = NSRunningApplication(processIdentifier: pid)
                let bundle = running?.bundleIdentifier ?? ""
                let name = running?.localizedName ?? (item[kCGWindowOwnerName as String] as? String ?? "Unknown")
                appInfo = (bundle, name)
                appsByPID[pid] = appInfo
            }
            guard access?.allowsCapture(of: appInfo.bundleID) ?? true else { continue }
            let title = (item[kCGWindowName as String] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let isKnown = knownMeetingBundleIDs.contains(appInfo.bundleID)
                || meetingTitleKeywords.contains(where: { title.lowercased().contains($0) })
            results.append(MeetingWindowCandidate(
                windowID: windowID, pid: pid, bundleID: appInfo.bundleID, appName: appInfo.name,
                title: title, width: Int(box.width.rounded()), height: Int(box.height.rounded()),
                isKnownMeetingApp: isKnown
            ))
        }
        return results
    }
}

@MainActor final class MeetingNotifier: NSObject, UNUserNotificationCenterDelegate {
    static let shared = MeetingNotifier()
    static let categoryID = "SNIPCUE_MEETING_ALERT"
    static let stopActionID = "SNIPCUE_MEETING_STOP"
    static let openActionID = "SNIPCUE_MEETING_OPEN"

    var onStopRequested: (() -> Void)?
    var onOpenDirectoryRequested: (() -> Void)?

    private var configured = false

    private var canUseUserNotifications: Bool {
        Bundle.main.bundleURL.pathExtension == "app" && Bundle.main.bundleIdentifier != nil
    }

    func prepare() {
        guard !configured, canUseUserNotifications else { return }
        configured = true
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        let stopAction = UNNotificationAction(identifier: Self.stopActionID, title: "停止录制", options: [])
        let openAction = UNNotificationAction(identifier: Self.openActionID, title: "打开目录", options: [.foreground])
        let category = UNNotificationCategory(identifier: Self.categoryID, actions: [stopAction, openAction],
                                              intentIdentifiers: [], options: [])
        center.setNotificationCategories([category])
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    func post(title: String, body: String, identifier: String? = nil) {
        guard canUseUserNotifications else { return }
        prepare()
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.categoryIdentifier = Self.categoryID
        let reqID = identifier ?? ("snipcue-meeting-" + UUID().uuidString)
        let request = UNNotificationRequest(identifier: reqID, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        let action = response.actionIdentifier
        Task { @MainActor in
            if action == Self.stopActionID {
                self.onStopRequested?()
            } else if action == Self.openActionID || action == UNNotificationDefaultActionIdentifier {
                self.onOpenDirectoryRequested?()
            }
        }
        completionHandler()
    }
}
