import AppKit
import ApplicationServices

/// Public accessibility APIs only. Coordinates are Quartz points throughout
/// (origin at the upper left), never pixels from a preview or exported movie.
@MainActor private enum NativeAX {
    static func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
        return value
    }

    static func element(_ object: AXUIElement, _ name: String) -> AXUIElement? {
        guard let value = attribute(object, name), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    static func frame(_ object: AXUIElement) -> CGRect? {
        guard let p = attribute(object, kAXPositionAttribute), CFGetTypeID(p) == AXValueGetTypeID(),
              let s = attribute(object, kAXSizeAttribute), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero, size = CGSize.zero
        guard AXValueGetValue(p as! AXValue, .cgPoint, &origin), AXValueGetValue(s as! AXValue, .cgSize, &size),
              origin.x.isFinite, origin.y.isFinite, size.width.isFinite, size.height.isFinite,
              size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }

    static func children(_ object: AXUIElement, limit: Int) -> [AXUIElement] {
        guard limit > 0 else { return [] }
        var array: CFArray?
        guard AXUIElementCopyAttributeValues(object, kAXChildrenAttribute as CFString, 0, limit, &array) == .success
        else { return [] }
        return array as? [AXUIElement] ?? []
    }

    static func writable(_ element: AXUIElement, _ key: String) -> Bool {
        var yes = DarwinBoolean(false)
        return AXUIElementIsAttributeSettable(element, key as CFString, &yes) == .success && yes.boolValue
    }

    static func pressable(_ element: AXUIElement) -> Bool {
        var names: CFArray?
        return AXUIElementCopyActionNames(element, &names) == .success &&
            (names as? [String])?.contains(kAXPressAction) == true
    }

    static func string(_ element: AXUIElement, _ name: String) -> String? {
        guard let s = attribute(element, name) as? String, !s.isEmpty else { return nil }
        return String(s.prefix(240))
    }

    static func scrollbar(_ area: AXUIElement, key: String, scope: CGRect) -> AXUIElement? {
        guard let bar = element(area, key), string(bar, kAXRoleAttribute) == kAXScrollBarRole,
              let window = element(area, kAXWindowAttribute), let owner = element(bar, kAXWindowAttribute),
              CFEqual(owner, window), let box = frame(bar), scope.contains(box),
              attribute(bar, kAXEnabledAttribute) as? Bool != false, writable(bar, kAXValueAttribute) else { return nil }
        return bar
    }

    static func isTextInput(_ object: AXUIElement) -> Bool {
        guard let role = string(object, kAXRoleAttribute) else { return true }
        return [kAXTextFieldRole, kAXTextAreaRole].contains(role)
    }

    static func label(_ object: AXUIElement, role: String, inside rect: CGRect) -> String {
        if let s = string(object, kAXTitleAttribute) ?? string(object, kAXDescriptionAttribute) { return s }
        if role == kAXStaticTextRole { return string(object, kAXValueAttribute) ?? "" }
        // AppKit outlines often put the row name inside a cell's text child.
        guard role == kAXRowRole || role == kAXButtonRole else { return "" }
        var queue = children(object, limit: 12), i = 0
        while i < queue.count && i < 16 {
            let child = queue[i]; i += 1
            if isTextInput(child) || string(child, kAXSubroleAttribute) == kAXSecureTextFieldSubrole { continue }
            if let box = frame(child), rect.contains(box), string(child, kAXRoleAttribute) == kAXStaticTextRole,
               let s = string(child, kAXValueAttribute) ?? string(child, kAXTitleAttribute) { return s }
            queue += children(child, limit: 16 - queue.count)
        }
        return ""
    }

    static func targetWindow(_ target: MCPWindow.Target, requireFocus: Bool = true) throws -> AXUIElement {
        guard MacCapabilities.accessibility.canRun else { throw MCPFailure("请在系统设置中允许 SnipCue 使用辅助功能。") }
        let app = AXUIElementCreateApplication(target.identity.pid)
        AXUIElementSetMessagingTimeout(app, 0.3)
        guard let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] else {
            throw MCPFailure("目标应用没有可访问的窗口。")
        }
        let matches = windows.filter {
            guard let f = frame($0) else { return false }
            return abs(f.minX - target.frame.minX) <= 1 && abs(f.minY - target.frame.minY) <= 1 &&
                abs(f.width - target.frame.width) <= 1 && abs(f.height - target.frame.height) <= 1
        }
        guard matches.count == 1 else { throw MCPFailure("无法唯一匹配窗口，请检查同位置的其他窗口。") }
        if requireFocus {
            guard attribute(app, kAXFrontmostAttribute) as? Bool == true else {
                throw MCPFailure("目标应用不在前台，请先激活指定窗口。")
            }
            guard let focused = element(app, kAXFocusedWindowAttribute), CFEqual(focused, matches[0]) else {
                throw MCPFailure("目标窗口没有焦点，请检查其他窗口和对话框。")
            }
        }
        return matches[0]
    }

    static func activate(_ target: MCPWindow.Target) async throws {
        if (try? targetWindow(target)) != nil { return }
        let window = try targetWindow(target, requireFocus: false)
        guard let app = NSRunningApplication(processIdentifier: target.identity.pid),
              app.bundleIdentifier == target.identity.application, !app.isTerminated else {
            throw MCPFailure("目标应用已退出。")
        }
        _ = app.activate(options: [])
        _ = AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        // Allow the window server to finish the asynchronous activation.
        try await Task.sleep(for: .milliseconds(90))
        for _ in 0..<15 {
            if let focused = try? targetWindow(target), CFEqual(focused, window) { return }
            try await Task.sleep(for: .milliseconds(60))
        }
        throw MCPFailure("无法前置指定窗口，请检查系统弹窗。")
    }

    // Test the actual topmost element, including its ancestors (e.g. a
    // button's text). Never synthesize a global click when AX rejects one.
    static func hit(_ object: AXUIElement, frame: CGRect, pid: pid_t) -> Bool {
        let desktop = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(desktop, 0.3)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(desktop, Float(frame.midX), Float(frame.midY), &hit) == .success,
              var current = hit else { return false }
        var owner: pid_t = 0
        guard AXUIElementGetPid(current, &owner) == .success && owner == pid else { return false }
        for _ in 0..<16 {
            if CFEqual(current, object) { return true }
            guard let parent = element(current, kAXParentAttribute) else { break }
            current = parent
        }
        return false
    }
}

/// Only the most recent inspection in this stdio connection is actionable.
/// IDs are opaque one-shot capabilities, not stable AX identifiers or indices.
@MainActor final class MCPControl {
    private typealias AX = NativeAX
    typealias Object = [String: Any]
    @MainActor private struct Element {
        let ref: AXUIElement
        let frame: CGRect
        let role: String
        let label: String
        let identifier: String?
        let enabled: Bool
        let actions: [String]
        let selected: Bool?
        let value: String?

        init?(_ ref: AXUIElement, scope: CGRect) {
            guard let box = AX.frame(ref), scope.contains(box),
                  let role = AX.string(ref, kAXRoleAttribute),
                  AX.string(ref, kAXSubroleAttribute) != kAXSecureTextFieldSubrole else { return nil }
            let enabled = AX.attribute(ref, kAXEnabledAttribute) as? Bool ?? true
            var actions = [String]()
            if enabled {
                if [kAXButtonRole,kAXCheckBoxRole,kAXRadioButtonRole,kAXPopUpButtonRole,kAXMenuButtonRole,
                    kAXRowRole,kAXDisclosureTriangleRole,"AXSwitch","AXLink"].contains(role), AX.pressable(ref) {
                    actions.append("press")
                }
                if role == kAXRowRole && AX.writable(ref, kAXSelectedAttribute) { actions.append("select") }
                if role == kAXScrollAreaRole {
                    for (axis, key) in [("vertical",kAXVerticalScrollBarAttribute),("horizontal",kAXHorizontalScrollBarAttribute)] {
                        if AX.scrollbar(ref, key: key, scope: scope) != nil { actions.append(axis) }
                    }
                }
                if [kAXTextFieldRole,kAXTextAreaRole].contains(role), AX.writable(ref, kAXValueAttribute) {
                    actions.append("setText")
                }
            }
            guard !actions.isEmpty || [kAXButtonRole,kAXStaticTextRole,kAXCheckBoxRole,kAXRadioButtonRole,
                kAXRowRole,kAXTextFieldRole,kAXTextAreaRole,kAXScrollAreaRole].contains(role) else { return nil }
            self.ref = ref
            self.frame = box
            self.role = role
            self.enabled = enabled
            self.actions = actions
            identifier = AX.string(ref, kAXIdentifierAttribute)
            label = AX.label(ref, role: role, inside: scope)
            selected = AX.attribute(ref, kAXSelectedAttribute) as? Bool
            // Never return the current contents of editable fields.
            if [kAXButtonRole,kAXCheckBoxRole,kAXRadioButtonRole,"AXSwitch"].contains(role),
               let raw = AX.attribute(ref, kAXValueAttribute) {
                value = (raw as? String).map { String($0.prefix(120)) } ?? (raw as? NSNumber)?.stringValue
            } else { value = nil }
        }

        func info(relativeTo window: CGRect) -> Object {
            var data: Object = ["role":role, "label":label, "actions":actions, "enabled":enabled,
                "rect":[frame.minX - window.minX, frame.minY - window.minY, frame.width, frame.height]]
            data["identifier"] = identifier
            data["selected"] = selected
            data["value"] = value
            return data
        }
    }

    private struct Inspection {
        let target: MCPWindow.Identity
        let window: AXUIElement
        let frame: CGRect
        let rect: CGRect
        let expires: Double
        let elements: [String: Element]
    }
    private var last: Inspection?
    private var now: Double { ProcessInfo.processInfo.systemUptime }

    func inspect(windowId: CGWindowID, rect: CGRect, activate: Bool, options: MCPCaptureOptions,
                 recording: MCPRecording?) async throws -> Object {
        last = nil
        let target = try await MCPWindow.controlTarget(windowId, rect: rect, options: options)
        guard recording?.permitsControl(target, in: rect) ?? true else {
            throw MCPFailure("该应用、窗口或选区不在允许操作的范围内。")
        }
        if activate { try await AX.activate(target) }
        let window = try AX.targetWindow(target)
        let scope = rect.offsetBy(dx: target.frame.minX, dy: target.frame.minY)
        var nodes = [window], index = 0, output = [Object](), refs = [String: Element]()
        let deadline = now + 3
        while index < nodes.count && now < deadline && output.count < 256 {
            let node = nodes[index]; index += 1
            if AX.string(node, kAXSubroleAttribute) == kAXSecureTextFieldSubrole { continue }
            if let element = Element(node, scope: scope) {
                var info = element.info(relativeTo: target.frame)
                if !element.actions.isEmpty {
                    let id = UUID().uuidString
                    refs[id] = element
                    info["elementId"] = id
                }
                output.append(info)
            }
            if !AX.isTextInput(node) { nodes += AX.children(node, limit: 1024 - nodes.count) }
        }
        last = Inspection(target: target.identity, window: window, frame: target.frame,
                          rect: rect, expires: now + 30, elements: refs)
        return ["windowId":windowId, "rect":[rect.minX,rect.minY,rect.width,rect.height],
                "elements":output, "expiresIn":30, "truncated":index < nodes.count || nodes.count >= 1024]
    }

    enum Action { case click, scroll(String, Double), setText(String) }

    func act(_ action: Action, id: String, options: MCPCaptureOptions,
             recording: MCPRecording?) async throws -> Object {
        guard let inspection = last, now < inspection.expires, let old = inspection.elements[id] else {
            throw MCPFailure("控件引用无效或已过期，请重新检查选区。")
        }
        last = nil
        let target = try await MCPWindow.controlTarget(inspection.target.id, rect: inspection.rect, options: options)
        guard target.identity == inspection.target, target.frame == inspection.frame,
              recording?.permitsControl(target, in: inspection.rect) ?? true,
              CFEqual(try AX.targetWindow(target), inspection.window) else {
            throw MCPFailure("窗口或允许操作的范围已改变，请重新检查。")
        }
        let scope = inspection.rect.offsetBy(dx: target.frame.minX, dy: target.frame.minY)
        guard let current = Element(old.ref, scope: scope), current.enabled, current.frame == old.frame,
              current.role == old.role, current.identifier == old.identifier, current.label == old.label,
              current.actions == old.actions, current.selected == old.selected, current.value == old.value,
              let owner = AX.element(current.ref, kAXWindowAttribute), CFEqual(owner, inspection.window),
              AX.hit(current.ref, frame: current.frame, pid: target.identity.pid), now < inspection.expires else {
            throw MCPFailure("控件已变化、被遮挡或不在选区内，请重新检查。")
        }
        let method: String
        let result: AXError
        switch action {
        case .click:
            if current.actions.contains("press") {
                method = kAXPressAction
                result = AXUIElementPerformAction(current.ref, kAXPressAction as CFString)
            } else if current.actions.contains("select") {
                method = kAXSelectedAttribute
                result = AXUIElementSetAttributeValue(current.ref, kAXSelectedAttribute as CFString, kCFBooleanTrue)
            } else { throw MCPFailure("该控件不支持点击。") }
        case let .scroll(axis, fraction):
            let key = axis == "vertical" ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute
            guard current.actions.contains(axis), let bar = AX.scrollbar(current.ref, key: key, scope: scope),
                  let value = AX.attribute(bar, kAXValueAttribute) as? Double, (0...1).contains(value) else {
                throw MCPFailure("选区内没有可操作的对应滚动条。")
            }
            method = key
            result = AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString,
                                                  NSNumber(value: min(1, max(0, value + fraction))))
        case let .setText(text):
            guard current.actions.contains("setText") else { throw MCPFailure("该控件不支持文本写入。") }
            method = kAXValueAttribute
            result = AXUIElementSetAttributeValue(current.ref, kAXValueAttribute as CFString, text as CFString)
        }
        guard result == .success else {
            throw MCPFailure("未确认操作完成，请重新读取界面状态，不要直接重试。")
        }
        return ["windowId":target.identity.id, "elementId":id, "method":method, "accepted":true,
                "label":current.label,"role":current.role]
    }
}
