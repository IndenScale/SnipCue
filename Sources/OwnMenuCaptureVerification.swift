import AppKit

/// Exercises the real app's status menu -> shortcut handler -> AppDelegate.start
/// while AppKit is tracking that same menu. No events are posted to the desktop.
@MainActor final class OwnMenuCaptureVerification: NSObject, NSMenuDelegate {
    private let statusItem: NSStatusItem
    private let shortcuts: CaptureShortcutController
    private let output: URL
    private var finished: ((Bool) -> Void)?
    private var timer: Timer?
    private var opened = false
    private var openedAt = Date.distantFuture
    private var closed = false
    private var triggered = false
    private var deadline = Date.distantFuture
    private var menuRect: CGRect?
    private let marker = NSMenuItem()
    private var record: [String: Any] = [:]
    private let mode: CaptureMode
    private var editor: OverlayController?
    private var checkAfter = Date.distantFuture
    private var frontmostPID: pid_t?
    private var keyWindowNumber: Int?
    private var foreignWindowIDs: Set<CGWindowID> = []
    private var stableFocus = true

    init(statusItem: NSStatusItem, shortcuts: CaptureShortcutController, output: URL, mode: CaptureMode, hideOwnWindows: Bool) {
        self.statusItem = statusItem; self.shortcuts = shortcuts; self.output = output
        self.mode = mode
        self.record = ["mode": mode.rawValue, "hide_own_windows": hideOwnWindows]
        super.init()
        marker.view = Marker(frame: CGRect(x: 0, y: 0, width: 220, height: 36))
    }
    func run() async -> Bool {
        await withCheckedContinuation { continuation in
            finished = { continuation.resume(returning: $0) }
            statusItem.menu?.delegate = self
            statusItem.menu?.addItem(marker)
            deadline = Date().addingTimeInterval(5)
            let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
                MainActor.assumeIsolated { self.tick() }
            }
            self.timer = timer
            RunLoop.main.add(timer, forMode: .common)
            DispatchQueue.main.async { self.statusItem.button?.performClick(nil) }
        }
    }
    func menuWillOpen(_ menu: NSMenu) { opened = true; openedAt = Date() }
    func menuDidClose(_ menu: NSMenu) { closed = true }
    private func tick() {
        if Date() >= deadline {
            record["error"] = "Capture did not finish while SnipCue's own menu was tracking"
            finish(false); return
        }
        if let editor {
            stableFocus = stableFocus && NSWorkspace.shared.frontmostApplication?.processIdentifier == frontmostPID &&
                NSApp.keyWindow?.windowNumber == keyWindowNumber
            if Date() >= checkAfter {
                record["menu_open_after_settle"] = !closed
                record["frontmost_and_key_window_unchanged"] = stableFocus
                record["joins_current_app_set"] = editor.panel.collectionBehavior.contains(.canJoinAllApplications)
                record["window_animation_disabled"] = editor.panel.animationBehavior == .none
                record["not_main_or_key_window"] = !editor.panel.isMainWindow && !editor.panel.isKeyWindow
                record["underlying_app_windows_still_onscreen"] = foreignWindowIDs.isSubset(of: visibleForeignWindows())
                let passed = !closed && stableFocus && editor.captured.image == nil && editor.canvas.needsSample &&
                    !editor.panel.isMainWindow && !editor.panel.isKeyWindow && editor.panel.animationBehavior == .none &&
                    foreignWindowIDs.isSubset(of: visibleForeignWindows())
                finish(passed)
                editor.cancel(); self.editor = nil
            }
            return
        }
        guard opened, !triggered, Date().timeIntervalSince(openedAt) >= 0.3 else { return }
        let info = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        guard let menu = info.first(where: {
            ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == ProcessInfo.processInfo.processIdentifier &&
            ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == Int(CGWindowLevelForKey(.popUpMenuWindow))
        }), let bounds = menu[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds) else { return }
        menuRect = rect; triggered = true
        frontmostPID = NSWorkspace.shared.frontmostApplication?.processIdentifier
        keyWindowNumber = NSApp.keyWindow?.windowNumber
        foreignWindowIDs = visibleForeignWindows()
        let shortcut = Preferences.shared.shortcut(for: mode)
        let event = CGEvent(keyboardEventSource: nil, virtualKey: CGKeyCode(shortcut.key), keyDown: true)!
        var flags: CGEventFlags = []
        if shortcut.menuModifiers.contains(.command) { flags.insert(.maskCommand) }
        if shortcut.menuModifiers.contains(.shift) { flags.insert(.maskShift) }
        if shortcut.menuModifiers.contains(.control) { flags.insert(.maskControl) }
        if shortcut.menuModifiers.contains(.option) { flags.insert(.maskAlternate) }
        event.flags = flags
        record["shortcut_consumed"] = shortcuts.handle(type: .keyDown, event: event) == nil
        _ = shortcuts.handle(type: .keyUp, event: event)
    }
    func captured(_ captured: CapturedScreen, editor: OverlayController) {
        self.editor = editor
        checkAfter = Date().addingTimeInterval(0.4)
        record["menu_open_at_entry"] = opened && !closed
        record["live_without_pixels"] = captured.image == nil && editor.canvas.needsSample
        record["retained_own_window_ids"] = captured.retainedOwnWindowIDs.sorted()
    }
    private func visibleForeignWindows() -> Set<CGWindowID> {
        let info = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return Set(info.compactMap {
            guard ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == frontmostPID,
                  ($0[kCGWindowLayer as String] as? NSNumber)?.intValue == 0 else { return nil }
            return ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value
        })
    }
    private func finish(_ passed: Bool) {
        guard let completion = finished else { return }
        finished = nil; timer?.invalidate(); timer = nil
        record["passed"] = passed
        record["menu_opened"] = opened
        record["shortcut_triggered"] = triggered
        statusItem.menu?.cancelTrackingWithoutAnimation()
        statusItem.menu?.removeItem(marker)
        statusItem.menu?.delegate = nil
        if let data = try? JSONSerialization.data(withJSONObject: record, options: [.prettyPrinted, .sortedKeys]) {
            try? FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
            try? data.write(to: output.appendingPathComponent("result.json"))
            FileHandle.standardError.write(data)
        }
        completion(passed)
    }
    private final class Marker: NSView {
        override func draw(_ rect: NSRect) { NSColor.magenta.setFill(); bounds.insetBy(dx: 24, dy: 6).fill() }
    }
}
