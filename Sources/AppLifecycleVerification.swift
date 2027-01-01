import AppKit
import SwiftUI
import Carbon

/// Exercises the packaged app's real menus and retained settings window.
/// Sends no desktop input and does not change saved preferences.
@MainActor final class AppLifecycleVerification {
    private let output: URL
    private var record: [String: Any] = [:]
    private var readyToQuit = false
    private struct Failure: Error { let message: String }
    init(output: URL) { self.output = output }

    func run(statusItem: NSStatusItem, reopen: () -> Void, shortcuts: CaptureShortcutController) async {
        do {
            func check(_ name: String, _ passed: Bool) throws {
                record[name] = passed
                if !passed { throw Failure(message: name) }
            }
            try check("accessory_activation_policy", NSApp.activationPolicy() == .accessory)
            try check("agent_bundle", Bundle.main.object(forInfoDictionaryKey: "LSUIElement") as? Bool == true)
            try check("status_bar_entry_visible", statusItem.isVisible && statusItem.button?.window != nil)
            try check("icon_resource", Bundle.main.url(forResource: "AppIcon", withExtension: "icns") != nil)
            let launch = NSAppleEventDescriptor(eventClass: kCoreEventClass, eventID: kAEOpenApplication,
                targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID), transactionID: AETransactionID(kAnyTransactionID))
            try check("manual_launch_presents_window", !AppLaunchContext.isBackgroundLaunch(launch))
            launch.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsLogInItem), forKeyword: keyAEPropData)
            try check("login_launch_stays_in_background", AppLaunchContext.isBackgroundLaunch(launch))
            launch.setParam(NSAppleEventDescriptor(enumCode: keyAELaunchedAsServiceItem), forKeyword: keyAEPropData)
            try check("service_launch_stays_in_background", AppLaunchContext.isBackgroundLaunch(launch))

            guard let menu = statusItem.menu, let settingsItem = menu.item(withTitle: "设置") else {
                throw Failure(message: "Status bar settings entry missing")
            }
            func openSettings() { menu.performActionForItem(at: menu.index(of: settingsItem)) }
            openSettings()
            try await Task.sleep(for: .milliseconds(350))
            guard let window = NSApp.windows.first(where: { $0.title == "SnipCue 设置" }),
                  let host = window.contentView as? NSHostingView<SettingsView> else {
                throw Failure(message: "Settings window missing")
            }
            let navigation = host.rootView.navigation
            navigation.selection = .annotation
            try await Task.sleep(for: .milliseconds(200))
            let frame = window.frame
            try check("settings_visible_and_key", window.isVisible && window.isKeyWindow)
            try check("settings_keeps_accessory_policy", NSApp.activationPolicy() == .accessory)
            try check("settings_uses_close_and_zoom", !window.styleMask.contains(.miniaturizable))
            let shortcutsWereActive = shortcuts.isActive
            record["shortcuts_active_before_close"] = shortcutsWereActive

            window.standardWindowButton(.closeButton)?.performClick(nil)
            try await Task.sleep(for: .milliseconds(200))
            try check("red_button_closes_only_window", !window.isVisible && NSApp.isRunning)
            try check("shortcuts_survive_close", shortcuts.isActive == shortcutsWereActive)
            try check("accessory_survives_last_window_close", NSApp.activationPolicy() == .accessory)
            try check("status_bar_survives_close", statusItem.isVisible && statusItem.button?.window != nil)
            openSettings()
            try await Task.sleep(for: .milliseconds(200))
            try check("status_bar_reuses_window_and_category", window.isVisible && window.isKeyWindow &&
                      NSApp.windows.filter { $0.title == "SnipCue 设置" }.count == 1 &&
                      window.contentView === host && navigation.selection == .annotation && window.frame == frame)

            try check("command_m_keeps_window_on_desktop", !dispatch("m", keyCode: 46) && !window.isMiniaturized)
            reopen()
            try await Task.sleep(for: .milliseconds(200))
            try check("manual_reopen_keeps_accessory_policy", NSApp.activationPolicy() == .accessory && window.isVisible && window.isKeyWindow)
            try check("command_w_dispatched", dispatch("w", keyCode: 13))
            try await Task.sleep(for: .milliseconds(200))
            try check("command_w_keeps_application_running", !window.isVisible && NSApp.isRunning)
            try check("command_comma_dispatched", dispatch(",", keyCode: 43))
            try await Task.sleep(for: .milliseconds(200))
            try check("command_comma_reopens_settings", window.isVisible && window.isKeyWindow && navigation.selection == .annotation)
            try check("keyboard_reopen_keeps_accessory_policy", NSApp.activationPolicy() == .accessory)
            try check("close_does_not_quit_delegate", NSApp.delegate?.applicationShouldTerminateAfterLastWindowClosed?(NSApp) == false)

            readyToQuit = true
            // Only applicationWillTerminate marks success; the wrapper also
            // requires this process to actually exit successfully.
            if !dispatch("q", keyCode: 12) { throw Failure(message: "command_q_dispatched") }
        } catch {
            record["error"] = String(describing: error)
            record["passed"] = false
            write()
            exit(1)
        }
    }

    func didTerminate(shortcutsReleased: Bool, permissionTimerStopped: Bool) {
        record["command_q_terminated_application"] = readyToQuit
        record["shortcuts_released_on_quit"] = shortcutsReleased
        record["permission_timer_stopped_on_quit"] = permissionTimerStopped
        record["passed"] = readyToQuit && shortcutsReleased && permissionTimerStopped
        write()
    }

    private func dispatch(_ key: String, keyCode: UInt16) -> Bool {
        guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: NSApp.keyWindow?.windowNumber ?? 0,
            context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: keyCode) else { return false }
        return NSApp.mainMenu?.performKeyEquivalent(with: event) == true
    }

    private func write() {
        do {
            let data = try JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys])
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: output)
            FileHandle.standardError.write(data)
        } catch {
            FileHandle.standardError.write(Data("Lifecycle result could not be saved: \(error)\n".utf8))
        }
    }
}
