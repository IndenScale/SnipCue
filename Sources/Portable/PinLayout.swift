import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

enum PinPlacement: String {
    case dock, original
    var alternate: Self { self == .dock ? .original : .dock }
}

enum PinCorner: String, CaseIterable {
    case topLeft, topRight, bottomLeft, bottomRight
    var right: Bool { self == .topRight || self == .bottomRight }
    var top: Bool { self == .topRight || self == .topLeft }
}

/// Work-area coordinates use an upward y-axis. The host maps screen space.
enum PinLayout {
    struct Slot {
        let index: Int
        let frame: CGRect
        let expanded: CGRect
    }

    static func slots(for sizes: [CGSize], in visible: CGRect, avoiding fixed: [CGRect],
                      corner: PinCorner, preferredWidth: CGFloat = 228) -> [Slot] {
        let area = visible.insetBy(dx: 16, dy: 16)
        let gap: CGFloat = 12
        let width = min(area.width, preferredWidth)
        let natural = sizes.map { size -> CGSize in
            let scale = min(1, width / size.width, area.height / size.height)
            return CGSize(width: max(1, round(size.width * scale)),
                          height: max(1, round(size.height * scale)))
        }
        guard !natural.isEmpty else { return [] }
        let column = CGRect(x: corner.right ? area.maxX - width : area.minX,
                            y: area.minY, width: width, height: area.height)
        // Use the largest contiguous interval clear of free windows.
        var intervals = [area.minY...area.maxY]
        for obstacle in fixed where column.intersects(obstacle.insetBy(dx: -gap, dy: -gap)) {
            intervals = intervals.flatMap { range -> [ClosedRange<CGFloat>] in
                var parts: [ClosedRange<CGFloat>] = []
                if obstacle.minY - gap > range.lowerBound {
                    parts.append(range.lowerBound...min(range.upperBound, obstacle.minY - gap))
                }
                if obstacle.maxY + gap < range.upperBound {
                    parts.append(max(range.lowerBound, obstacle.maxY + gap)...range.upperBound)
                }
                return parts
            }
        }
        let maxHeight = natural.map(\.height).max()!
        let usable = intervals.filter { $0.upperBound - $0.lowerBound >= maxHeight }
        let interval = usable.max { a, b in a.upperBound - a.lowerBound < b.upperBound - b.lowerBound }
            ?? area.minY...area.maxY
        var edge = corner.top ? interval.upperBound : interval.lowerBound
        // Keep the newest image against the chosen corner, even as older images reappear.
        var slots: [Slot] = []
        for i in natural.indices.reversed() {
            let size = natural[i]
            let remaining = corner.top ? edge - interval.lowerBound : interval.upperBound - edge
            guard size.height <= remaining else { break }
            let frame = CGRect(x: corner.right ? area.maxX - size.width : area.minX,
                               y: corner.top ? edge - size.height : edge,
                               width: size.width, height: size.height)
            slots.append(Slot(index: i, frame: frame, expanded: frame))
            edge += (corner.top ? -1 : 1) * (size.height + gap)
        }
        return slots.reversed()
    }
}
