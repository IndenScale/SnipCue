import AppKit

/// Some drop targets want image data, others only accept a file URL. Publish both
/// on one item, never on the user's general pasteboard.
struct PinExport {
    let url: URL
    let item: NSPasteboardItem

    init(_ image: CGImage) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("SnipCue-Pin-Exports", isDirectory: true)
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        for old in (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            where old.lastPathComponent.hasPrefix("SnipCue-") && old.pathExtension == "png" {
            if let date = try? old.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
               date.timeIntervalSinceNow < -86400 { try? fm.removeItem(at: old) }
        }
        guard let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        url = directory.appendingPathComponent("SnipCue-\(UUID().uuidString).png")
        try data.write(to: url, options: .atomic)
        item = NSPasteboardItem()
        item.setString(url.absoluteString, forType: .fileURL)
        item.setData(data, forType: .png)
    }
}

@MainActor final class PinView: NSView, NSDraggingSource {
    fileprivate enum Handle { case close, move, dock }
    private let bitmap: NSImage
    private let dockClose = PinHandle()
    private lazy var closeGlass = CaptureGlassView(content: dockClose, cornerRadius: 15)
    private lazy var closeFade = HoverFade(closeGlass)
    private var controls: [(Handle, PinHandle)] = []
    private var resizeStart: (edge: PinEdge, point: CGPoint, frame: CGRect)?
    private var tracking: NSTrackingArea?
    private var hover = false

    private var copiedFlashTask: Task<Void, Never>?
    private var showCopiedFeedback = false { didSet { if oldValue != showCopiedFeedback { needsDisplay = true } } }
    private var press: NSEvent?
    private var dragged: [PinnedImagePanel] = []
    private weak var dragOwner: PinnedImages?
    private var files: [PinExport] = []
    private var keep = false
    private var panel: PinnedImagePanel? { window as? PinnedImagePanel }
    /// Continuous morph progress from frozen raw capture (0) to uniform docked card (1).
    var cardMorph: CGFloat = 1 {
        didSet {
            if abs(oldValue - cardMorph) > 0.001 {
                applyLayerChrome(animated: false)
                needsLayout = true
                needsDisplay = true
            }
        }
    }
    /// Freeze-frame border highlight intensity (0...1) shown during capture hold & early flight.
    var captureFrameGlow: CGFloat = 0 {
        didSet {
            if abs(oldValue - captureFrameGlow) > 0.001 {
                applyLayerChrome(animated: false)
            }
        }
    }
    var suppressed = false { didSet {
        if suppressed {
            hover = false
            press = nil
            resizeStart = nil
            closeFade.hide(immediately: true)
            for (_, button) in controls { button.fade.hide(immediately: true) }
        }
        refresh()
    } }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(image: CGImage, size: CGSize) {
        bitmap = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
        super.init(frame: CGRect(origin: .zero, size: size))
        wantsLayer = true
        setAccessibilityLabel("贴图")
        dockClose.isGlass = true
        dockClose.isBordered = false
        dockClose.title = ""
        dockClose.target = self
        dockClose.action = #selector(removePin)
        dockClose.setAccessibilityLabel("关闭贴图")
        closeGlass.isHidden = true
        addSubview(closeGlass)
        let light = PinHandle.lightBackdrop(image)
        for (role, title) in [(Handle.close, "关闭贴图"), (.move, "拖动贴图"), (.dock, "停靠到屏幕角落")] {
            let button = PinHandle()
            button.role = role
            button.light = light
            button.isBordered = false
            button.title = ""
            button.focusRingType = .none
            button.toolTip = title
            button.setAccessibilityLabel(title)
            button.isHidden = true
            button.target = self
            switch role {
            case .close: button.action = #selector(removePin)
            case .dock: button.action = #selector(dockPin)
            case .move:
                button.adjust = { [weak self] event in self?.movePin(event) }
            }
            addSubview(button)
            controls.append((role, button))
        }
    }

    required init?(coder: NSCoder) { fatalError() }
    @objc private func removePin() { panel?.close() }
    @objc private func dockPin() { panel?.toggleDock() }
    func flashCopied() {
        showCopiedFeedback = true
        copiedFlashTask?.cancel()
        copiedFlashTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            self?.showCopiedFeedback = false
        }
    }

    func refresh() {
        let docked = panel?.docked == true
        if let pin = controls.first(where: { $0.0 == .dock })?.1 {
            let label = docked ? "解除停靠" : "停靠到屏幕角落"
            pin.docked = docked
            pin.toolTip = suppressed ? nil : label
            pin.setAccessibilityLabel(label)
            pin.needsDisplay = true
        }

        needsLayout = true
        needsDisplay = true
        applyLayerChrome(animated: true)
    }

    private func applyLayerChrome(animated: Bool) {
        let docked = panel?.docked == true
        let selected = panel?.selected == true && !suppressed
        let morph = docked ? max(0, min(1, cardMorph)) : 0
        let glow = max(0, min(1, captureFrameGlow))
        let hairline = 1 / (window?.backingScaleFactor ?? 2)

        let targetRadius: CGFloat = docked ? (SnipCardMetrics.cornerRadius * morph + 4 * glow * (1 - morph)) : 0
        let targetBorderWidth: CGFloat = selected ? 2 : (hairline + (2.0 - hairline) * glow)
        let targetBorderColor: CGColor
        if selected {
            targetBorderColor = NSColor.controlAccentColor.cgColor
        } else if glow > 0.01 {
            targetBorderColor = NSColor.white.withAlphaComponent(0.22 + 0.72 * glow).cgColor
        } else {
            targetBorderColor = NSColor.white.withAlphaComponent(docked ? 0.22 : 0.32).cgColor
        }

        let apply = {
            self.layer?.cornerRadius = targetRadius
            self.layer?.cornerCurve = .continuous
            self.layer?.masksToBounds = true
            self.layer?.borderWidth = targetBorderWidth
            self.layer?.borderColor = targetBorderColor
        }
        if animated {
            SnipAppKit.animateLayer(duration: SnipMotion.microDuration, timing: SnipMotion.microCurve, changes: apply)
        } else {
            SnipAppKit.animateLayer(duration: 0, changes: apply)
        }
    }

    override func layout() {
        super.layout()
        let docked = panel?.docked == true
        let canClose = docked && !suppressed && cardMorph >= 0.99
        if canClose && hover { closeFade.show() }
        else { closeFade.hide(immediately: !canClose) }
        if docked {
            for (_, button) in controls { button.fade.hide(immediately: true) }
            let corner = panel?.owner?.corner ?? .topRight
            let side = min(30, bounds.width, bounds.height)
            let dx = min(6, (bounds.width - side) / 2)
            let dy = min(6, (bounds.height - side) / 2)
            closeGlass.frame = CGRect(x: corner.right ? bounds.width - side - dx : dx,
                                      y: corner.top ? bounds.height - side - dy : dy,
                                      width: side, height: side)
            return
        }
        let count = min(3, max(1, floor((bounds.width - 10) / 16)))
        let side = min(24, floor((bounds.width - 10) / count), bounds.height - 10)
        for (role, button) in controls {
            guard side >= 16 else { button.fade.hide(immediately: true); continue }
            let x: CGFloat
            switch role {
            case .close: x = 5
            case .move: x = bounds.width - 5 - side
            case .dock: x = bounds.width - 5 - (count == 3 ? 2 : 1) * side
            }
            button.frame = CGRect(x: x, y: bounds.height - side - 5, width: side, height: side)
            button.bounds = CGRect(x: 0, y: 0, width: 24, height: 24)
            let available = !suppressed && (role != .move || count >= 3) && (role != .close || count >= 2)
            if available && hover { button.fade.show() }
            else { button.fade.hide(immediately: !available) }
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        // While controls fade away the image already owns clicks and drags.
        guard let hit = super.hitTest(point) else { return nil }
        return hover && !suppressed ? hit : self
    }

    override func draw(_ dirtyRect: NSRect) {
        let scale = min(bounds.width / bitmap.size.width, bounds.height / bitmap.size.height)
        let size = CGSize(width: bitmap.size.width * scale, height: bitmap.size.height * scale)
        let rect = CGRect(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2,
                          width: size.width, height: size.height)
        bitmap.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        if showCopiedFeedback && !suppressed && panel?.docked == true {
            let label = NSAttributedString(string: "已复制", attributes: [
                .font: NSFont.systemFont(ofSize: 12, weight: .semibold), .foregroundColor: NSColor.white
            ])
            let box = CGRect(x: bounds.midX - 30, y: bounds.midY - 12, width: 60, height: 24)
            NSColor.black.withAlphaComponent(0.7).setFill()
            NSBezierPath(roundedRect: box, xRadius: 12, yRadius: 12).fill()
            label.draw(at: CGPoint(x: box.midX - label.size().width / 2, y: box.midY - label.size().height / 2))
        }
    }

    func syncDockHover() {
        guard let panel, panel.docked else { return }
        hover = !suppressed && panel.frame.contains(NSEvent.mouseLocation)
        needsLayout = true
        layoutSubtreeIfNeeded()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited, .mouseMoved], owner: self)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) {
        guard !suppressed else { return }
        hover = true
        panel?.autoHide?.restart()
        refresh()
    }

    override func mouseExited(with event: NSEvent) {
        hover = false
        panel?.autoHide?.restart()
        refresh()
    }

    private func movePin(_ event: NSEvent) {
        guard let panel, let owner = panel.owner else { return }
        let point = panel.convertPoint(toScreen: event.locationInWindow)
        if let slot = panel.slot { panel.snap(to: slot.expanded) }
        let original = panel.frame
        var changed = false
        while let e = panel.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
            if e.type == .leftMouseUp { break }
            let cursor = panel.convertPoint(toScreen: e.locationInWindow)
            let dx = cursor.x - point.x, dy = cursor.y - point.y
            if !changed && hypot(dx, dy) < 3 { continue }
            if !changed { panel.detach(); changed = true }
            panel.setFrameOrigin(CGPoint(x: original.minX + dx, y: original.minY + dy))
        }
        guard changed else { return }
        if let screen = panel.screen {
            let area = screen.visibleFrame
            let corner = owner.corner
            let cursor = NSEvent.mouseLocation
            if abs(cursor.x - (corner.right ? area.maxX : area.minX)) < 36 &&
                abs(cursor.y - (corner.top ? area.maxY : area.minY)) < 100 { panel.redock(); return }
            let x = max(area.minX, min(area.maxX - panel.frame.width, panel.frame.minX))
            let y = max(area.minY, min(area.maxY - panel.frame.height, panel.frame.minY))
            panel.setFrameOrigin(CGPoint(x: x, y: y))
        }
        owner.arrange()
    }

    override func resetCursorRects() {
        for edge in PinEdge.all {
            for rect in edge.regions(in: bounds) {
                addCursorRect(rect, cursor: .frameResize(position: edge.position, directions: .all))
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        guard !suppressed else { return }
        let p = convert(event.locationInWindow, from: nil)
        if let panel, let edge = PinEdge.all.first(where: { $0.regions(in: bounds).contains { $0.contains(p) } }) {
            resizeStart = (edge, panel.convertPoint(toScreen: event.locationInWindow), panel.slot?.expanded ?? panel.frame)
            return
        }
        if event.clickCount == 2 { panel?.close(); return }
        press = event
    }
    override func rightMouseDown(with event: NSEvent) { if !suppressed { press = event } }
    override func mouseUp(with event: NSEvent) {
        if resizeStart != nil {
            resizeStart = nil
            panel?.owner?.arrange()
            return
        }
        guard press != nil, let panel else { return }
        press = nil
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(self)
        panel.owner?.select(panel, extending: event.modifierFlags.contains(.command))
    }
    override func rightMouseUp(with event: NSEvent) {
        guard press != nil, let panel else { return }
        press = nil
        let menu = NSMenu()
        for (name, action) in [("复制图片", #selector(panel.copyImage)), ("还原大小", #selector(panel.resetSize)),
                               (panel.docked ? "解除停靠" : "重新停靠", #selector(panel.toggleDock)), ("关闭贴图", #selector(panel.close))] {
            menu.addItem(withTitle: name, action: action, keyEquivalent: "").target = panel
        }
        panel.autoHide?.interacting = true
        NSMenu.popUpContextMenu(menu, with: event, for: self)
        panel.autoHide?.interacting = false
    }
    override func mouseDragged(with event: NSEvent) {
        guard let start = resizeStart, let panel else { export(event, copy: false); return }
        let cursor = panel.convertPoint(toScreen: event.locationInWindow)
        let delta = CGPoint(x: cursor.x - start.point.x, y: cursor.y - start.point.y)
        if panel.docked {
            guard hypot(delta.x, delta.y) >= 2 else { return }
            panel.snap(to: start.frame)
        }
        let scale = start.edge.ratio(in: start.frame, delta: delta) * start.frame.width / panel.referenceSize.width
        panel.fit(scale: scale, anchor: start.edge.anchor(in: start.frame), startingFrame: start.frame)
    }
    override func rightMouseDragged(with event: NSEvent) { export(event, copy: true) }

    private func export(_ event: NSEvent, copy: Bool) {
        guard let press, let panel, let owner = panel.owner, !owner.exporting else { return }
        let point = event.locationInWindow
        guard hypot(point.x - press.locationInWindow.x, point.y - press.locationInWindow.y) >= 4 else { return }
        self.press = nil
        keep = copy
        dragged = owner.dragMembers(for: panel)
        do {
            for member in dragged { files.append(try PinExport(member.pixels)) }
        } catch {
            clearExports(remove: true)
            NSSound.beep()
            return
        }
        let items = zip(files, dragged).map { file, member -> NSDraggingItem in
            let item = NSDraggingItem(pasteboardWriter: file.item)
            let size = member.referenceSize
            let factor = min(1, 200 / max(size.width, size.height))
            let rect = CGRect(x: point.x - size.width * factor / 2, y: point.y - size.height * factor / 2,
                              width: size.width * factor, height: size.height * factor)
            item.setDraggingFrame(rect, contents: NSImage(cgImage: member.pixels, size: rect.size))
            return item
        }
        dragOwner = owner
        owner.beginDrag()
        let session = beginDraggingSession(with: items, event: event, source: self)
        session.draggingFormation = .stack
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
    func ignoreModifierKeys(for session: NSDraggingSession) -> Bool { true }
    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        let members = dragged
        clearExports(remove: !operation.contains(.copy))
        dragOwner?.finishDrag(members, copy: keep, operation: operation)
        dragOwner = nil
    }
    private func clearExports(remove: Bool) {
        if remove { for file in files { try? FileManager.default.removeItem(at: file.url) } }
        files.removeAll()
        dragged.removeAll()
    }
    override func keyDown(with event: NSEvent) {
        guard let panel else { return }
        switch event.keyCode {
        case 53: panel.close()
        case 49: if !event.isARepeat { panel.owner?.showPreview(panel) }
        case 123, 126, 124, 125:
            panel.owner?.browse(panel, delta: [123, 126].contains(event.keyCode) ? 1 : -1, precise: false, time: event.timestamp)
        default: super.keyDown(with: event)
        }
    }
    override func keyUp(with event: NSEvent) {
        if event.keyCode == 49 { panel?.owner?.hidePreview() } else { super.keyUp(with: event) }
    }
    override func scrollWheel(with event: NSEvent) { panel?.scrollWheel(with: event) }
}

@MainActor private final class PinHandle: NSButton {
    lazy var fade = HoverFade(self)
    var docked = false
    var role: PinView.Handle = .close
    var light = false
    private var inside = false { didSet { needsDisplay = true } }
    private var pressed = false { didSet {
        needsDisplay = true
        guard !isGlass, let layer else { return }
        let scale: CGFloat = (pressed && !SnipMotion.reduceMotion) ? 0.90 : 1.0
        let cx = bounds.midX, cy = bounds.midY
        var t = CATransform3DIdentity
        if scale != 1.0 {
            t = CATransform3DTranslate(t, cx, cy, 0)
            t = CATransform3DScale(t, scale, scale, 1)
            t = CATransform3DTranslate(t, -cx, -cy, 0)
        }
        SnipAppKit.animateLayer(duration: pressed ? 0.07 : 0.14, timing: SnipMotion.microCurve) {
            layer.transform = t
        }
    } }
    private var tracking: NSTrackingArea?
    var adjust: ((NSEvent) -> Void)?

    // Sample once per pin. Screenshot brightness can differ from system appearance.
    static func lightBackdrop(_ image: CGImage) -> Bool {
        guard let sample = CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8,
                                     bytesPerRow: 1, space: CGColorSpaceCreateDeviceGray(),
                                     bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
        sample.interpolationQuality = .high
        sample.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return (sample.data?.load(as: UInt8.self) ?? 0) > 150
    }

    var isGlass = false

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: .zero, options: [.activeAlways, .inVisibleRect, .mouseEnteredAndExited], owner: self)
        addTrackingArea(area)
        tracking = area
    }
    override func mouseEntered(with event: NSEvent) { inside = true }
    override func mouseExited(with event: NSEvent) { inside = false }
    override func viewDidHide() {
        super.viewDidHide()
        inside = false
    }
    override func resetCursorRects() {
        addCursorRect(bounds, cursor: role == .move ? .openHand : .pointingHand)
    }

    override func draw(_ dirtyRect: NSRect) {
        let hot = inside || pressed || isHighlighted
        let destructive = hot && role == .close
        let highContrast = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        let opaque = highContrast || NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
        let line = 1 / (window?.backingScaleFactor ?? 2)
        let ink: NSColor
        if isGlass {
            if hot {
                (destructive ? NSColor.systemRed : NSColor.white.withAlphaComponent(0.18)).setFill()
                NSBezierPath(ovalIn: bounds.insetBy(dx: 4, dy: 4)).fill()
            }
            let symbol = "xmark"
            let config = NSImage.SymbolConfiguration(pointSize: 13, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [hot ? .white : .labelColor]))
            if let icon = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?.withSymbolConfiguration(config) {
                let rect = CGRect(x: bounds.midX - icon.size.width / 2, y: bounds.midY - icon.size.height / 2,
                                  width: icon.size.width, height: icon.size.height)
                icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            return
        } else {
            ink = destructive ? NSColor.white : NSColor(white: light ? 0.10 : 1, alpha: hot || highContrast ? 1 : 0.85)
            let fill = destructive ? NSColor(srgbRed: 0.88, green: 0.22, blue: 0.20, alpha: 1)
                : NSColor(white: light ? 0.99 : (hot ? 0.32 : 0.21), alpha: opaque || hot ? 1 : 0.84)
            let box = bounds.insetBy(dx: 3, dy: 3)
            let path = NSBezierPath(roundedRect: box, xRadius: 5.5, yRadius: 5.5)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.21)
            shadow.shadowBlurRadius = 2
            shadow.shadowOffset = NSSize(width: 0, height: -0.5)
            shadow.set()
            fill.setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
            let rim = NSBezierPath(roundedRect: box.insetBy(dx: line / 2, dy: line / 2), xRadius: 5, yRadius: 5)
            rim.lineWidth = line
            ink.withAlphaComponent(hot ? 0.34 : 0.18).setStroke()
            rim.stroke()
        }
        ink.set()
        let glyph = NSBezierPath()
        glyph.lineCapStyle = .round
        glyph.lineWidth = highContrast ? 1.65 : 1.35
        func stroke(_ x: CGFloat, _ y: CGFloat, _ u: CGFloat, _ v: CGFloat) {
            glyph.move(to: CGPoint(x: x, y: y))
            glyph.line(to: CGPoint(x: u, y: v))
        }
        switch role {
        case .close:
            stroke(9, 9, 15, 15)
            stroke(9, 15, 15, 9)
        case .move:
            for x in [9, 13] {
                for y in [7, 11, 15] {
                    NSBezierPath(ovalIn: CGRect(x: x, y: y, width: 2, height: 2)).fill()
                }
            }
        case .dock:
            glyph.lineJoinStyle = .round
            glyph.move(to: CGPoint(x: 9, y: 7.5))
            for p in [CGPoint(x: 15, y: 7.5), CGPoint(x: 14, y: 9), CGPoint(x: 14, y: 11),
                      CGPoint(x: 16, y: 13.5), CGPoint(x: 8, y: 13.5), CGPoint(x: 10, y: 11), CGPoint(x: 10, y: 9)] {
                glyph.line(to: p)
            }
            glyph.close()
            if docked { glyph.fill() }
            stroke(12, 13.5, 12, 17)
        }
        glyph.stroke()
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        pressed = true
        defer { pressed = false }
        if let adjust { adjust(event) } else { super.mouseDown(with: event) }
    }
}

/// Use the same eight hit regions for cursor feedback and mouse-down routing.
/// A corner extends along both edges without covering the buttons inside.
struct PinEdge {
    let position: NSCursor.FrameResizePosition
    let x: CGFloat
    let y: CGFloat

    static let all = [
        PinEdge(position: .topLeft, x: -1, y: 1), PinEdge(position: .topRight, x: 1, y: 1),
        PinEdge(position: .bottomLeft, x: -1, y: -1), PinEdge(position: .bottomRight, x: 1, y: -1),
        PinEdge(position: .top, x: 0, y: 1), PinEdge(position: .bottom, x: 0, y: -1),
        PinEdge(position: .left, x: -1, y: 0), PinEdge(position: .right, x: 1, y: 0)
    ]

    func regions(in b: CGRect) -> [CGRect] {
        let d = min(5, b.width / 5, b.height / 5)
        let c = min(14, b.width / 3, b.height / 3)
        let left = x < 0 ? b.minX : b.maxX - d
        let bottom = y < 0 ? b.minY : b.maxY - d
        if x == 0 { return [CGRect(x: b.minX + c, y: bottom, width: b.width - 2*c, height: d)] }
        if y == 0 { return [CGRect(x: left, y: b.minY + c, width: d, height: b.height - 2*c)] }
        return [CGRect(x: x < 0 ? b.minX : b.maxX - c, y: bottom, width: c, height: d),
                CGRect(x: left, y: y < 0 ? b.minY + d : b.maxY - c, width: d, height: c - d)]
    }

    func anchor(in frame: CGRect) -> CGPoint {
        CGPoint(x: frame.midX - x * frame.width / 2, y: frame.midY - y * frame.height / 2)
    }

    func ratio(in frame: CGRect, delta: CGPoint) -> CGFloat {
        let dx = frame.width * x, dy = frame.height * y
        return 1 + (delta.x * dx + delta.y * dy) / max(1, dx * dx + dy * dy)
    }
}
