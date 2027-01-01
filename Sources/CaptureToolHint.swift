import AppKit

/// The capture canvas hosts the hint directly. A scrolling capture needs a
/// separate, click-through panel outside its narrow toolbar window.
@MainActor final class CaptureToolHint {
    private final class Bubble: NSView {
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }

    private let bubble = Bubble()
    private let label = NSTextField(labelWithString: "")
    private let panel: NSPanel?
    private let screenFrame: CGRect?
    private lazy var fade = panel.map { HoverFade($0) } ?? HoverFade(bubble)
    private weak var owner: NSButton?
    private let intent = HoverIntent()

    init(screenFrame: CGRect? = nil) {
        self.screenFrame = screenFrame
        bubble.wantsLayer = true
        bubble.layer?.backgroundColor = SnipHighlight.hudFillColor.cgColor
        bubble.layer?.cornerRadius = SnipRadius.field
        bubble.layer?.cornerCurve = .continuous
        bubble.layer?.borderWidth = 1
        bubble.layer?.borderColor = SnipHighlight.hudBorderColor.cgColor
        SnipShadow.applyHUDShadow(to: bubble.layer)
        label.font = .systemFont(ofSize: 12, weight: .medium)
        label.textColor = .white
        bubble.addSubview(label)
        if screenFrame != nil {
            let window = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 1, height: 28),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            window.level = .screenSaver
            window.hidesOnDeactivate = false
            window.isReleasedWhenClosed = false
            window.isOpaque = false
            window.backgroundColor = .clear
            window.ignoresMouseEvents = true
            window.animationBehavior = .none
            bubble.autoresizingMask = [.width, .height]
            window.contentView = bubble
            panel = window
        } else {
            bubble.isHidden = true
            panel = nil
        }
    }

    func install(in canvas: NSView) { canvas.addSubview(bubble) }

    func enter(_ button: NSButton) {
        owner = button
        let following = panel?.isVisible ?? !bubble.isHidden
        if following { fade.show() }
        intent.schedule(following: following) { [weak self, weak button] in
            guard let self, let button, self.owner === button else { return }
            self.position(for: button, following: following)
        }
    }

    func leave(_ button: NSButton) {
        guard owner === button else { return }
        owner = nil
        intent.cancel()
        fade.hide(bridgeGap: true)
    }

    func refresh(_ button: NSButton) {
        if owner === button, panel?.isVisible == true { position(for: button, following: false) }
    }

    func dismiss() {
        owner = nil
        intent.cancel()
        fade.hide(immediately: true)
    }

    func close() {
        dismiss()
        panel?.close()
    }

    private func position(for button: NSButton, following: Bool) {
        guard let window = button.window, window.isVisible, !button.isHiddenOrHasHiddenAncestor,
              let title = button.accessibilityLabel(), !title.isEmpty else { dismiss(); return }
        label.stringValue = title
        let width = ceil(label.fittingSize.width) + 20
        let height: CGFloat = 28
        let bounds: CGRect
        let center: CGFloat
        let anchor: CGRect
        if let screenFrame {
            bounds = screenFrame
            center = window.convertToScreen(button.convert(button.bounds, to: nil)).midX
            anchor = window.frame
        } else if let canvas = bubble.superview {
            bounds = canvas.bounds.insetBy(dx: 0, dy: 8)
            anchor = button.convert(button.bounds, to: canvas)
            center = anchor.midX
        } else { return }
        func clampedX(_ midX: CGFloat) -> CGFloat {
            max(bounds.minX + 8, min(bounds.maxX - width - 8, midX - width / 2))
        }
        let x = clampedX(center)
        let y = anchor.maxY + height + 6 <= bounds.maxY ? anchor.maxY + 6 : anchor.minY - height - 6
        let frame = CGRect(x: x, y: y, width: width, height: height)
        label.frame = CGRect(x: 10, y: 5, width: width - 20, height: 18)
        let previous = panel?.frame ?? bubble.frame
        // Resize to the new label first. Only glide between nearby buttons on the same side.
        let glide = following && !SnipMotion.reduceMotion && previous.minY == y && abs(previous.midX - frame.midX) < 90
        let start = glide ? frame.offsetBy(dx: clampedX(previous.midX) - x, dy: 0) : frame
        if let panel { panel.setFrame(start, display: true) }
        else { bubble.frame = start }
        fade.show()
        if glide {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.11
                context.timingFunction = SnipMotion.microCurve
                if let panel { panel.animator().setFrame(frame, display: true) }
                else { bubble.animator().frame = frame }
            }
        }
    }
}
