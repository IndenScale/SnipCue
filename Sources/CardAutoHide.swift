import AppKit

extension Notification.Name {
    static let cardAutoHideChanged = Notification.Name("SnipCue.cardAutoHideChanged")
}

/// Only automatically created cards own a countdown. Docking is independent.
@MainActor final class CardAutoHide {
    private weak var window: NSWindow?
    private let busy: () -> Bool
    private let layout: () -> Void
    private var countdown: Task<Void, Never>?
    private(set) var hidden = false
    var interacting = false { didSet { restart() } }

    init(_ window: NSWindow, busy: @escaping () -> Bool, layout: @escaping () -> Void) {
        self.window = window
        self.busy = busy
        self.layout = layout
        restart()
    }

    deinit { countdown?.cancel() }

    func restart() {
        countdown?.cancel()
        guard !hidden else { return }
        if let window, window.alphaValue < 1 { window.alphaValue = 1 }
        guard Preferences.shared.autoHideCards, !interacting else { return }
        countdown = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(8))
                guard let self, let window = self.window else { return }
                guard try await SnipMotion.fadeIfIdle(window, busy: self.busy) else {
                    self.restart()
                    return
                }
                try Task.checkCancellation()
                self.hidden = true
                window.orderOut(nil)
                window.alphaValue = 1
                self.layout()
            } catch { return }
        }
    }

    func restore() {
        hidden = false
        restart()
    }

    func cancel() {
        countdown?.cancel()
        window?.alphaValue = 1
    }
}
