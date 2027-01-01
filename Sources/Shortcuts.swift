import AppKit
import Carbon
import ApplicationServices

extension ScrollCaptureKeyAction {
    init?(key: UInt32, modifiers: UInt32, editing: @autoclosure () -> Bool = false) {
        switch (key, modifiers) {
        case (UInt32(kVK_Escape), 0): self = .cancel
        case (UInt32(kVK_ANSI_E), UInt32(cmdKey)): self = .edit
        case (UInt32(kVK_Return), UInt32(cmdKey)),
             (UInt32(kVK_ANSI_KeypadEnter), UInt32(cmdKey)): self = .complete
        case (UInt32(kVK_Return), UInt32(shiftKey)),
             (UInt32(kVK_ANSI_KeypadEnter), UInt32(shiftKey)):
            guard !editing() else { return nil }
            self = .copyPages
        case (UInt32(kVK_Return), 0),
             (UInt32(kVK_ANSI_KeypadEnter), 0):
            guard !editing() else { return nil }
            self = .complete
        case (UInt32(kVK_ANSI_S), UInt32(cmdKey)): self = .saveAs
        case (UInt32(kVK_ANSI_L), UInt32(shiftKey)): self = .toggleAutoScroll
        default: return nil
        }
    }
}

/// An active session tap consumes owned shortcuts before the system screenshot
/// service sees them. No system shortcut preferences are changed on disk.
@MainActor final class CaptureShortcutController {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var bindings: [CaptureMode: [CaptureShortcut]] = [:]
    private var pressed = Set<UInt32>()
    var onCapture: ((CaptureMode) -> Void)?
    var onScrollAction: ((ScrollCaptureKeyAction) -> Void)?
    weak var pendingRecording: RegionRecordingController?
    weak var activeThumbnail: RecordingPreviewController?
    weak var capturePanel: CapturePanel?
    static weak var recorder: RecorderView?
    var isActive: Bool { tap.map { CGEvent.tapIsEnabled(tap: $0) } ?? false }

    func register(_ bindings: [CaptureMode: [CaptureShortcut]]) -> String {
        stop()
        self.bindings = bindings.filter { $0.key.isPrimaryMode }
        guard MacCapabilities.accessibility.canRun else {
            return self.bindings.values.contains { !$0.isEmpty }
                ? "尚未接管快捷键：请授权辅助功能；仍可从菜单栏截图。" : ""
        }
        let mask = (CGEventMask(1) << CGEventType.keyDown.rawValue) | (CGEventMask(1) << CGEventType.keyUp.rawValue)
        guard let tap = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                options: .defaultTap, eventsOfInterest: mask, callback: { _, type, event, context in
            guard let context else { return Unmanaged.passUnretained(event) }
            let controller = Unmanaged<CaptureShortcutController>.fromOpaque(context).takeUnretainedValue()
            return controller.handle(type: type, event: event)
        }, userInfo: Unmanaged.passUnretained(self).toOpaque()) else {
            return "快捷键暂未接管，正在自动重试。若持续失败，请重新启动 SnipCue。"
        }
        self.tap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        self.source = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        return ""
    }
    func stop() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: false); CFMachPortInvalidate(tap) }
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        tap = nil; source = nil; pressed.removeAll()
    }
    static func modifiers(_ flags: CGEventFlags) -> UInt32 {
        var result: UInt32 = 0
        if flags.contains(.maskCommand) { result |= UInt32(cmdKey) }
        if flags.contains(.maskShift) { result |= UInt32(shiftKey) }
        if flags.contains(.maskAlternate) { result |= UInt32(optionKey) }
        if flags.contains(.maskControl) { result |= UInt32(controlKey) }
        return result
    }
    func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            pressed.removeAll()
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return Unmanaged.passUnretained(event)
        }
        let key = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
        if type == .keyUp {
            return pressed.remove(key) != nil ? nil : Unmanaged.passUnretained(event)
        }
        guard type == .keyDown else { return Unmanaged.passUnretained(event) }
        if pressed.contains(key) { return nil }
        let modifiers = Self.modifiers(event.flags)
        let shortcut = CaptureShortcut(key: key, modifiers: modifiers,
            shiftSide: modifiers == UInt32(shiftKey) ? .init(flags: event.flags) : nil)
        if let recorder = Self.recorder, NSApp.isActive, recorder.window?.isKeyWindow == true {
            pressed.insert(key)
            CaptureRunLoop.perform { recorder.record(shortcut) }
            return nil
        }
        if let session = pendingRecording, session.phase == .live || session.phase == .paused,
           NSApp.modalWindow == nil, event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
           let action = RecordingKey(key: key, modifiers: shortcut.modifiers, editing: Self.editingText()) {
            pressed.insert(key)
            let phase = session.phase
            CaptureRunLoop.perform { [weak session] in
                guard let session, session.phase == phase else { return }
                switch action {
                case .finish: session.stop()
                case .pause:
                    if phase == .paused { session.begin() } else { session.stop(pause: true) }
                case .cancel: session.confirmCancel()
                }
            }
            return nil
        }
        if let pendingRecording, pendingRecording.phase == .ready, NSApp.modalWindow == nil, shortcut.modifiers == 0 {
            if key == UInt32(kVK_Escape) {
                pressed.insert(key)
                CaptureRunLoop.perform { [weak pendingRecording] in
                    if pendingRecording?.phase == .ready { pendingRecording?.cancel() }
                }
                return nil
            }
            if (key == UInt32(kVK_Return) || key == UInt32(kVK_ANSI_KeypadEnter)) && !Self.editingText() {
                pressed.insert(key)
                CaptureRunLoop.perform { [weak pendingRecording] in
                    guard let pendingRecording, pendingRecording.phase == .ready else { return }
                    pendingRecording.options.store()
                    pendingRecording.begin()
                }
                return nil
            }
        }
        // During scrolling, these actions belong to the capture session even
        // if a user has assigned the same chord to a new screenshot mode.
        // Leave keys alone while a SnipCue dialog or settings window owns focus.
        if let action = ScrollCaptureKeyAction(key: key, modifiers: shortcut.modifiers, editing: Self.editingText()),
           let onScrollAction, NSApp.modalWindow == nil,
           !(NSApp.isActive && NSApp.keyWindow?.isVisible == true) {
            pressed.insert(key)
            CaptureRunLoop.perform { onScrollAction(action) }
            return nil
        }
        if key == UInt32(kVK_Escape), shortcut.modifiers == 0,
           let preview = activeThumbnail, preview.thumbnail?.isVisible == true,
           NSApp.modalWindow == nil, !Self.editingText() {
            pressed.insert(key)
            CaptureRunLoop.perform { [weak preview] in
                preview?.dismissThumbnail()
            }
            return nil
        }
        if let mode = CaptureMode.primaryModes.first(where: { bindings[$0]?.contains(where: { $0.matches(shortcut) }) == true }) {
            pressed.insert(key)
            CaptureRunLoop.perform { [weak self] in self?.onCapture?(mode) }
            return nil
        }
        // The initial selection panel deliberately does not steal focus from
        // an open menu. Its first keyboard action transfers focus explicitly,
        // keeping Escape and editing shortcuts usable before a mouse click.
        if let panel = capturePanel, panel.isVisible, !panel.isKeyWindow,
           !(NSApp.isActive && (NSApp.keyWindow?.level.rawValue ?? 0) > panel.level.rawValue),
           let input = NSEvent(cgEvent: event) {
            pressed.insert(key)
            CaptureRunLoop.perform { [weak panel] in
                guard let panel, panel.isVisible else { return }
                panel.makeKeyAndOrderFront(nil)
                panel.sendEvent(input)
            }
            return nil
        }
        return Unmanaged.passUnretained(event)
    }
}

enum RecordingKey {
    case finish, pause, cancel

    init?(key: UInt32, modifiers: UInt32, editing: @autoclosure () -> Bool) {
        if key == kVK_ANSI_R && modifiers == UInt32(controlKey | optionKey) { self = .finish; return }
        guard modifiers == 0 else { return nil }
        switch Int(key) {
        case kVK_ANSI_R: self = .finish
        case kVK_Space: self = .pause
        case kVK_Escape: self = .cancel
        default: return nil
        }
        guard !editing() else { return nil }
    }
}

extension CaptureShortcutController {
    // Bound AX calls on the event tap. Leave ambiguous input with its owner.
    private static func editingText() -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return true }
        if front.processIdentifier == ProcessInfo.processInfo.processIdentifier {
            return NSApp.keyWindow?.firstResponder is NSText
        }
        let app = AXUIElementCreateApplication(front.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.035)
        var focus: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(app, kAXFocusedUIElementAttribute as CFString, &focus)
        if result == .noValue { return false }
        guard result == .success, let focus, CFGetTypeID(focus) == AXUIElementGetTypeID() else { return true }
        let element = focus as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.035)
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &value) == .success,
              let role = value as? String else { return true }
        if ["AXTextField","AXTextArea","AXComboBox","AXSearchField","AXSecureTextField"].contains(role) { return true }
        var editable: DarwinBoolean = false
        let status = AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &editable)
        return status == .cannotComplete || editable.boolValue
    }
}
