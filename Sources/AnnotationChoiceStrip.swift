import AppKit

/// AppKit owns pointer feedback so hovering or selecting one sample does not
/// wait for SwiftUI to reconcile the surrounding settings form.
@MainActor final class AnnotationChoiceStrip: NSView {
    struct Choice {
        let title: String
        let draw: (CGRect) -> Void
    }
    private(set) var buttons: [SampleButton] = []
    var onSelect: ((Int) -> Void)?
    var selectsOnClick = true

    func update(choices: [Choice], selected: Int?) {
        if buttons.count != choices.count {
            buttons.forEach { $0.removeFromSuperview() }
            buttons = choices.indices.map { index in
                let button = SampleButton(frame: CGRect(x: index * 32, y: 0, width: 24, height: 24))
                button.tag = index
                button.target = self; button.action = #selector(selectChoice(_:))
                addSubview(button)
                return button
            }
            invalidateIntrinsicContentSize()
        }
        for (index, choice) in choices.enumerated() {
            let button = buttons[index]
            button.title = choice.title
            button.toolTip = choice.title
            button.setAccessibilityLabel(choice.title)
            button.drawSample = choice.draw
        }
        select(selected)
        needsLayout = true
    }
    private func select(_ index: Int?) {
        for (i, button) in buttons.enumerated() {
            button.state = i == index ? .on : .off
            button.needsDisplay = true
        }
    }
    @objc private func selectChoice(_ sender: NSButton) {
        if selectsOnClick {
            select(sender.tag)
            displayIfNeeded()
        }
        onSelect?(sender.tag)
    }
    override var intrinsicContentSize: NSSize {
        NSSize(width: max(0, buttons.count * 32 - 8), height: 24)
    }
    override func layout() {
        super.layout()
        let startX = max(0, bounds.width - intrinsicContentSize.width)
        for (index, button) in buttons.enumerated() {
            button.frame = CGRect(x: startX + CGFloat(index * 32), y: (bounds.height - 24) / 2, width: 24, height: 24)
        }
    }

    final class SampleButton: NSButton {
        var drawSample: ((CGRect) -> Void)?
        private(set) var isHovered = false
        private var isPressed = false { didSet { if oldValue != isPressed { updatePressTransform() } } }
        private var tracking: NSTrackingArea?
        override init(frame: CGRect) {
            super.init(frame: frame)
            setButtonType(.pushOnPushOff)
            isBordered = false
            focusRingType = .exterior
            wantsLayer = true
            layer?.cornerRadius = SnipRadius.chip
            layer?.cornerCurve = .continuous
        }
        required init?(coder: NSCoder) { fatalError() }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        private func updatePressTransform() {
            guard let layer else { return }
            let scale: CGFloat = (isPressed && !SnipMotion.reduceMotion) ? 0.91 : 1.0
            let cx = bounds.midX, cy = bounds.midY
            var t = CATransform3DIdentity
            if scale != 1.0 {
                t = CATransform3DTranslate(t, cx, cy, 0)
                t = CATransform3DScale(t, scale, scale, 1)
                t = CATransform3DTranslate(t, -cx, -cy, 0)
            }
            SnipAppKit.animateLayer(duration: isPressed ? 0.07 : 0.15, timing: SnipMotion.microCurve) {
                layer.transform = t
            }
        }
        override func updateTrackingAreas() {
            if let tracking { removeTrackingArea(tracking) }
            let tracking = NSTrackingArea(rect: .zero,
                options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self)
            addTrackingArea(tracking); self.tracking = tracking
            super.updateTrackingAreas()
        }
        override func mouseEntered(with event: NSEvent) { isHovered = true; needsDisplay = true }
        override func mouseExited(with event: NSEvent) { isHovered = false; needsDisplay = true }
        override func mouseDown(with event: NSEvent) {
            isPressed = true
            super.mouseDown(with: event)
            isPressed = false
        }
        override func draw(_ dirtyRect: NSRect) {
            let radius = SnipRadius.chip
            let box = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.75, dy: 0.75), xRadius: radius, yRadius: radius)
            let selected = state == .on
            if selected || isHovered || isHighlighted {
                let fillColor: NSColor = isHighlighted
                    ? .controlAccentColor.withAlphaComponent(0.22)
                    : selected ? .controlAccentColor.withAlphaComponent(0.14)
                    : .labelColor.withAlphaComponent(0.08)
                fillColor.setFill()
                box.fill()
            }
            drawSample?(bounds.insetBy(dx: 3, dy: 3))
            if selected || isHovered {
                (selected ? NSColor.controlAccentColor : NSColor.labelColor.withAlphaComponent(0.22)).setStroke()
                box.lineWidth = selected ? 1.5 : 0.75
                box.stroke()
            }
        }
        override var focusRingMaskBounds: NSRect { bounds }
        override func drawFocusRingMask() {
            NSBezierPath(roundedRect: bounds, xRadius: SnipRadius.chip, yRadius: SnipRadius.chip).fill()
        }
    }
}
