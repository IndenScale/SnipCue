import AppKit

/// Skip brief passes. Once the user is reading, switch neighbours promptly
/// without flashing the labels of every control crossed along the way.
@MainActor final class HoverIntent {
    private var pending: Task<Void, Never>?

    deinit { pending?.cancel() }

    func schedule(following: Bool, reveal: @escaping () -> Void) {
        cancel()
        pending = Task {
            try? await Task.sleep(for: .milliseconds(following ? 35 : 130))
            if !Task.isCancelled { reveal() }
        }
    }

    func cancel() {
        pending?.cancel()
        pending = nil
    }
}

/// A single reversible transition per hover surface. Moving between neighbours
/// cancels the pending dismissal without replaying the entrance.
@MainActor final class HoverFade {
    private var dismissal: Task<Void, Never>?
    private var presented = false
    private var fadingOut = false
    private let setPresented: (Bool) -> Void
    private let setAlpha: (CGFloat, Bool) -> Void

    init(_ view: NSView) {
        setPresented = { [weak view] in view?.isHidden = !$0 }
        setAlpha = { [weak view] alpha, animated in
            if animated { view?.animator().alphaValue = alpha }
            else { view?.alphaValue = alpha }
        }
    }

    init(_ panel: NSPanel) {
        setPresented = { [weak panel] visible in
            if visible { panel?.orderFrontRegardless() }
            else { panel?.orderOut(nil) }
        }
        setAlpha = { [weak panel] alpha, animated in
            if animated { panel?.animator().alphaValue = alpha }
            else { panel?.alphaValue = alpha }
        }
    }

    deinit { dismissal?.cancel() }

    func show() {
        dismissal?.cancel()
        dismissal = nil
        guard !presented || fadingOut else { return }
        let animated = !SnipMotion.reduceMotion
        if !presented {
            setAlpha(animated ? 0 : 1, false)
            presented = true
            setPresented(true)
        }
        fadingOut = false
        guard animated else { setAlpha(1, false); return }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = SnipMotion.microDuration
            context.timingFunction = SnipMotion.easeOut
            setAlpha(1, true)
        }
    }

    func hide(immediately: Bool = false, bridgeGap: Bool = false) {
        guard presented else { return }
        if immediately || (!bridgeGap && SnipMotion.reduceMotion) {
            dismissal?.cancel()
            finish()
            return
        }
        guard dismissal == nil else { return }
        dismissal = Task { [weak self] in
            if bridgeGap { try? await Task.sleep(for: .milliseconds(70)) }
            guard !Task.isCancelled, let self else { return }
            if SnipMotion.reduceMotion { self.finish(); return }
            self.fadingOut = true
            await NSAnimationContext.runAnimationGroup { context in
                context.duration = SnipMotion.microDuration
                context.timingFunction = SnipMotion.smooth
                self.setAlpha(0, true)
            }
            if !Task.isCancelled { self.finish() }
        }
    }

    private func finish() {
        dismissal = nil
        presented = false
        fadingOut = false
        setPresented(false)
    }
}
