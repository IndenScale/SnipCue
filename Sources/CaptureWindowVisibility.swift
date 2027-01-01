import AppKit

/// Hide normal app windows for the complete capture session, then restore
/// their ordering on completion, cancellation or failure. Tool panels are
/// excluded separately by the capture filter and never enter this list.
@MainActor final class CaptureWindowVisibility {
    private var hiddenWindows: [NSWindow] = []

    func begin(hiding: Bool, windows: [NSWindow]? = nil) {
        guard hiding, hiddenWindows.isEmpty else { return }
        hiddenWindows = (windows ?? NSApp.orderedWindows).filter { $0.isVisible && $0.styleMask.contains(.titled) }
        for window in hiddenWindows { window.orderOut(nil) }
    }

    func restore() {
        let windows = hiddenWindows
        hiddenWindows.removeAll()
        for window in windows.reversed() { window.orderFront(nil) }
    }
}
