import AppKit

/// A process-directed event bypasses WindowServer's normal hit test. Seed
/// AppKit's window number and window-relative point as well as the pixel fields.
/// Only the finished scrollWheel is delivered, never a pointer movement.
@MainActor final class AutoScrollDestination {
    private let target: ScrollTarget.Window
    private let point: CGPoint
    private let area: CGRect
    private let source: CGEventSource
    private let desktopTop: CGFloat
    private let foregroundPID: pid_t
    private let retained: Set<CGWindowID>
    private static let marker: Int64 = 0x534E4950435545

    init?(target: ScrollTarget.Window, point: CGPoint, area: CGRect, retained: Set<CGWindowID>) {
        guard target.bounds.contains(point), target.id != kCGNullWindowID, target.pid > 0,
              let foregroundPID = NSWorkspace.shared.frontmostApplication?.processIdentifier,
              let desktopTop = NSScreen.screens.first?.frame.maxY,
              let source = CGEventSource(stateID: .privateState) else { return nil }
        source.localEventsSuppressionInterval = 0
        self.source = source
        self.target = target
        self.point = point
        self.area = area.intersection(target.bounds)
        self.desktopTop = desktopTop
        self.retained = retained
        self.foregroundPID = foregroundPID
    }

    static func isOurWheel(_ event: NSEvent) -> Bool {
        event.type == .scrollWheel && event.cgEvent?.getIntegerValueField(.eventSourceUserData) == marker
    }

    func isCurrent() -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == foregroundPID &&
            NSScreen.screens.first?.frame.maxY == desktopTop &&
            ScrollTarget.window(at: point, retainedOwnWindowIDs: retained, unobscuredArea: area) == target
    }

    func send(_ points: Int32, horizontal: Bool = false) -> Bool {
        guard points > 0, let wheel = CGEvent(scrollWheelEvent2Source: source, units: .pixel,
            wheelCount: horizontal ? 2 : 1, wheel1: horizontal ? 0 : -points, wheel2: horizontal ? -points : 0, wheel3: 0) else { return false }
        let local: CGPoint
        if target.pid == getpid() {
            guard let window = NSApp.window(withWindowNumber: Int(target.id)) else { return false }
            local = window.convertPoint(fromScreen: CGPoint(x: point.x, y: desktopTop - point.y))
        } else {
            // AppKit cannot resolve a foreign NSWindow. It flips against the
            // primary screen; after conversion the receiver needs its local
            // top-left coordinates. Setting CGEvent.location later loses them.
            local = CGPoint(x: point.x - target.bounds.minX, y: desktopTop - (point.y - target.bounds.minY))
        }
        guard let seed = NSEvent.mouseEvent(with: .mouseMoved, location: local, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: Int(target.id),
                context: nil, eventNumber: 0, clickCount: 0, pressure: 0),
              let event = seed.cgEvent?.copy() else { return false }
        event.type = .scrollWheel
        event.setSource(source)
        event.flags = []
        for field: CGEventField in [.scrollWheelEventDeltaAxis1, .scrollWheelEventFixedPtDeltaAxis1,
                                    .scrollWheelEventPointDeltaAxis1, .scrollWheelEventDeltaAxis2,
                                    .scrollWheelEventFixedPtDeltaAxis2, .scrollWheelEventPointDeltaAxis2,
                                    .scrollWheelEventIsContinuous] {
            event.setIntegerValueField(field, value: wheel.getIntegerValueField(field))
        }
        event.setIntegerValueField(.eventSourceUserData, value: Self.marker)
        guard NSEvent(cgEvent: event)?.windowNumber == Int(target.id) else { return false }
        event.postToPid(target.pid)
        return true
    }
}
