import AppKit
import ApplicationServices

/// Resolve an internal matching viewport: window chrome and the document do
/// not share a motion model. All rectangles here use AppKit screen coordinates.
@MainActor enum ScrollTarget {
    struct Window: Equatable {
        let id: CGWindowID
        let pid: pid_t
        let bounds: CGRect
    }
    struct Region {
        let rect: CGRect
        let source: String
    }

    static func nativeViewports(in window: NSWindow) -> [CGRect] {
        guard let root = window.contentView else { return [] }
        var result: [CGRect] = []
        func visit(_ view: NSView) {
            guard !view.isHiddenOrHasHiddenAncestor else { return }
            if let scroll = view as? NSScrollView, let document = scroll.documentView,
               (document.bounds.height > scroll.contentView.bounds.height + 1 ||
                document.bounds.width > scroll.contentView.bounds.width + 1) {
                let clip = scroll.contentView
                let visible = clip.visibleRect
                if !visible.isEmpty {
                    var viewport = window.convertToScreen(clip.convert(visible, to: nil))
                    // Overlay scrollers occupy clip-view pixels but do not move
                    // with its document. Keep their track out of both matching
                    // and the exported image, including while it is faded out.
                    for scroller in [scroll.verticalScroller, scroll.horizontalScroller].compactMap({ $0 }) {
                        let track = window.convertToScreen(scroller.convert(scroller.bounds, to: nil))
                        let overlap = viewport.intersection(track)
                        guard !overlap.isNull, !overlap.isEmpty else { continue }
                        if scroller === scroll.verticalScroller {
                            if track.midX > viewport.midX { viewport.size.width = max(0, track.minX - viewport.minX) }
                            else { viewport = CGRect(x: track.maxX, y: viewport.minY, width: max(0, viewport.maxX - track.maxX), height: viewport.height) }
                        } else if track.midY < viewport.midY {
                            viewport = CGRect(x: viewport.minX, y: track.maxY, width: viewport.width, height: max(0, viewport.maxY - track.maxY))
                        } else { viewport.size.height = max(0, track.minY - viewport.minY) }
                    }
                    // AppKit's clip can reach the window frame's one-point
                    // outline. That outline is fixed, not document content.
                    if window.styleMask.contains(.titled) { viewport = viewport.intersection(window.frame.insetBy(dx: 1, dy: 1)) }
                    if !viewport.isEmpty { result.append(viewport) }
                }
            }
            view.subviews.forEach(visit)
        }
        visit(root)
        return result
    }

    /// Bound registration evidence to the selection, without modifying that
    /// selection. Never guess between two independent scrolling panes.
    static func choose(selection: CGRect, viewports: [CGRect]) -> CGRect? {
        let center = CGPoint(x: selection.midX, y: selection.midY)
        let minimumArea = selection.width * selection.height * 0.25
        var candidates: [CGRect] = []
        for viewport in viewports where viewport.contains(center) {
            let crop = viewport.intersection(selection)
            if !crop.isNull && crop.width >= 64 && crop.height >= 64 && crop.width * crop.height >= minimumArea {
                candidates.append(crop)
            }
        }
        candidates.sort { $0.width * $0.height < $1.width * $1.height }
        guard let best = candidates.first else { return nil }
        guard candidates.allSatisfy({ $0.insetBy(dx: -1, dy: -1).contains(best) }) else { return nil }
        return best
    }

    static func resolve(selection: CGRect, retainedOwnWindowIDs: Set<CGWindowID>) -> Region? {
        let desktopTop = NSScreen.screens.first?.frame.maxY ?? 0
        let point = CGPoint(x: selection.midX, y: desktopTop - selection.midY)
        guard let window = window(at: point, retainedOwnWindowIDs: retainedOwnWindowIDs) else { return nil }
        let frame = CGRect(x: window.bounds.minX, y: desktopTop - window.bounds.maxY,
                           width: window.bounds.width, height: window.bounds.height)
        if window.pid == ProcessInfo.processInfo.processIdentifier {
            guard let native = NSApp.windows.first(where: { $0.windowNumber == Int(window.id) }),
                  let rect = choose(selection: selection, viewports: nativeViewports(in: native)) else { return nil }
            return Region(rect: rect, source: "appkit_clip_view")
        }
        guard MacCapabilities.accessibility.canRun else { return nil }
        if let rect = choose(selection: selection, viewports: accessibleViewports(pid: window.pid, windowFrame: frame, desktopTop: desktopTop)) {
            return Region(rect: rect, source: "accessibility_scroll_area")
        }
        return nil
    }

    // The point and window bounds use Quartz screen coordinates.
    static func window(at point: CGPoint, retainedOwnWindowIDs: Set<CGWindowID>,
                       unobscuredArea: CGRect? = nil) -> Window? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return window(at: point, retainedOwnWindowIDs: retainedOwnWindowIDs, unobscuredArea: unobscuredArea,
                      frontToBack: windows)
    }

    static func window(at point: CGPoint, retainedOwnWindowIDs: Set<CGWindowID>,
                       unobscuredArea: CGRect?, frontToBack windows: [[String: Any]]) -> Window? {
        let ownPID = ProcessInfo.processInfo.processIdentifier
        // Use the foremost captured window at the selection's center. Capture
        // panels and excluded own windows must never become the scrolling target.
        for info in windows {
            guard let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value,
                  let id = (info[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  let layer = (info[kCGWindowLayer as String] as? NSNumber)?.intValue,
                  // Dock can own a transparent display-sized window at layer 20.
                  layer >= 0, layer < Int(CGWindowLevelForKey(.dockWindow)),
                  (info[kCGWindowAlpha as String] as? NSNumber)?.doubleValue != 0,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let quartz = CGRect(dictionaryRepresentation: bounds as CFDictionary),
                  quartz.contains(point) || unobscuredArea?.intersects(quartz) == true else { continue }
            if pid == ownPID && !retainedOwnWindowIDs.contains(id) { continue }
            if pid != ownPID, let bundleID = Bundle.main.bundleIdentifier,
               NSRunningApplication(processIdentifier: pid)?.bundleIdentifier == bundleID { continue }
            if quartz.contains(point) { return Window(id: id, pid: pid, bounds: quartz) }
            // A different window has covered part of the moving area.
            if unobscuredArea != nil { return nil }
        }
        return nil
    }

    private static func accessibleViewports(pid: pid_t, windowFrame: CGRect, desktopTop: CGFloat) -> [CGRect] {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.025)
        let deadline = ProcessInfo.processInfo.systemUptime + 0.15
        func attribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
            guard ProcessInfo.processInfo.systemUptime < deadline else { return nil }
            var value: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
            return value
        }
        func rect(_ element: AXUIElement) -> CGRect? {
            guard let position = attribute(element, kAXPositionAttribute), CFGetTypeID(position) == AXValueGetTypeID(),
                  let size = attribute(element, kAXSizeAttribute), CFGetTypeID(size) == AXValueGetTypeID() else { return nil }
            var p = CGPoint.zero, s = CGSize.zero
            guard AXValueGetValue(position as! AXValue, .cgPoint, &p),
                  AXValueGetValue(size as! AXValue, .cgSize, &s) else { return nil }
            return CGRect(x: p.x, y: desktopTop - p.y - s.height, width: s.width, height: s.height)
        }
        let windows = attribute(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
        guard let target = windows.first(where: {
            guard let r = rect($0) else { return false }
            return abs(r.minX - windowFrame.minX) < 3 && abs(r.minY - windowFrame.minY) < 3 &&
                abs(r.width - windowFrame.width) < 3 && abs(r.height - windowFrame.height) < 3
        }) else { return [] }
        var queue = [target], index = 0, result: [CGRect] = []
        while index < queue.count && index < 256 && ProcessInfo.processInfo.systemUptime < deadline {
            let element = queue[index]; index += 1
            if attribute(element, kAXRoleAttribute) as? String == kAXScrollAreaRole,
               let r = rect(element), windowFrame.intersects(r) {
                result.append(r.intersection(windowFrame))
            }
            let children = attribute(element, kAXChildrenAttribute) as? [AXUIElement] ?? []
            queue.append(contentsOf: children.prefix(max(0, 256 - queue.count)))
        }
        return result
    }
}
