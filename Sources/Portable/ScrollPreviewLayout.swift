import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Places the stitched preview beside the user's selection. Its width stays
/// steady while there is room to grow vertically; only the screen edge forces
/// the long image to shrink.
struct ScrollPreviewLayout {
    private let screen: CGRect
    private let selection: CGRect
    private let gap: CGFloat = 8
    private let onLeft: Bool
    private let besideSelection: Bool
    private let widthLimit: CGFloat
    private var previousFrame: CGRect?
    private var previousOrigin = 0
    private var previousEnd = 0
    private var horizontalFrame: CGRect?
    private var horizontalOrigin = 0
    private var horizontalEnd = 0

    init(screen: CGRect, selection: CGRect) {
        self.screen = screen
        self.selection = selection
        let leftSpace = max(0, selection.minX - screen.minX - 16)
        let rightSpace = max(0, screen.maxX - selection.maxX - 16)
        onLeft = leftSpace > rightSpace
        besideSelection = max(leftSpace, rightSpace) >= 80
        widthLimit = besideSelection
            ? max(leftSpace, rightSpace)
            : min(280, max(80, selection.width / 3), screen.width - 16)
    }

    /// Fixed transparent panel while driving downward. The image grows from
    /// the top inside this frame, then follows the bottom of the document.
    /// Its horizontal position and scale do not depend on the canvas length.
    func followingFrame(imageWidth: Int, initialHeight: Int) -> CGRect {
        let top = min(screen.maxY - gap, max(screen.minY + gap + 1, selection.maxY)).rounded(.down)
        let room = max(1, top - screen.minY - gap)
        let width = max(1, min(280, widthLimit, selection.width,
                               room * CGFloat(imageWidth) / CGFloat(initialHeight)).rounded(.down))
        return CGRect(x: x(for: width).rounded(), y: top - room, width: width, height: room)
    }

    func followingHorizontalFrame(imageHeight: Int, initialWidth: Int) -> CGRect {
        let above = screen.maxY - selection.maxY - 2 * gap
        let below = selection.minY - screen.minY - 2 * gap
        let left = max(screen.minX + gap, min(selection.minX, screen.maxX - gap - selection.width)).rounded()
        let room = max(1, screen.maxX - gap - left)
        let height = max(1, min(160, selection.height, max(40, above, below),
                                room * CGFloat(imageHeight) / CGFloat(initialWidth)).rounded(.down))
        let y = above >= below ? selection.maxY + gap : selection.minY - gap - height
        return CGRect(x: left, y: max(screen.minY + gap, min(screen.maxY - gap - height, y)),
                      width: room, height: height)
    }

    mutating func frame(imageWidth: Int, imageHeight: Int, origin: Int, initialHeight: Int, horizontal: Bool = false) -> CGRect {
        precondition(imageWidth > 0 && imageHeight > 0 && initialHeight > 0)
        if horizontal { return frameHorizontal(imageWidth: imageWidth, imageHeight: imageHeight, origin: origin) }
        let imageWidth = CGFloat(imageWidth)
        let imageHeight = CGFloat(imageHeight)
        let end = origin + Int(imageHeight)
        let frame: CGRect
        if let previousFrame {
            let addedAbove = max(0, previousOrigin - origin)
            let addedBelow = max(0, end - previousEnd)
            guard addedAbove > 0 || addedBelow > 0 else { return previousFrame }
            let growsUp = addedAbove > addedBelow
            // Preserve the opposite horizontal edge, including when the user
            // changes scroll direction after extending both ends of the canvas.
            let anchor = growsUp ? previousFrame.minY : previousFrame.maxY
            let room = growsUp ? screen.maxY - gap - anchor : anchor - screen.minY - gap
            let width = min(previousFrame.width, max(1, room) * imageWidth / imageHeight)
            let height = width * imageHeight / imageWidth
            frame = CGRect(x: x(for: width), y: growsUp ? anchor : anchor - height,
                           width: width, height: height)
        } else {
            // Show a copy of the selected region immediately. Fit its width to
            // the side (or corner) and its height to the original selection.
            let top = max(screen.minY + gap + 1, min(selection.maxY, screen.maxY - gap))
            let availableHeight = max(1, min(selection.height, top - screen.minY - gap))
            // The first overview can be requested only after a long automatic run.
            let width = min(widthLimit, selection.width,
                            availableHeight * imageWidth / CGFloat(initialHeight),
                            max(1, top - screen.minY - gap) * imageWidth / imageHeight)
            let height = width * imageHeight / imageWidth
            frame = CGRect(x: x(for: width), y: top - height,
                           width: width, height: height)
        }
        previousFrame = frame
        previousOrigin = origin
        previousEnd = end
        return frame
    }

    private mutating func frameHorizontal(imageWidth: Int, imageHeight: Int, origin: Int) -> CGRect {
        let end = origin + imageWidth
        let ratio = CGFloat(imageWidth) / CGFloat(imageHeight)
        let below = max(0, selection.minY - screen.minY - 2 * gap)
        let above = max(0, screen.maxY - selection.maxY - 2 * gap)
        let onBottom = below >= above
        let room = max(below, above)
        let heightLimit = min(160, room >= 40 ? room : max(40, selection.height / 3))
        let frame: CGRect
        if let previous = horizontalFrame {
            let addedLeft = max(0, horizontalOrigin - origin)
            let addedRight = max(0, end - horizontalEnd)
            guard addedLeft > 0 || addedRight > 0 else { return previous }
            let growsLeft = addedLeft > addedRight
            let anchor = growsLeft ? previous.maxX : previous.minX
            let available = growsLeft ? anchor - screen.minX - gap : screen.maxX - gap - anchor
            let height = min(previous.height, max(1, available) / ratio)
            let width = height * ratio
            frame = CGRect(x: growsLeft ? anchor - width : anchor,
                           y: onBottom ? previous.maxY - height : previous.minY,
                           width: width, height: height)
        } else {
            let height = min(heightLimit, (screen.width - 2 * gap) / ratio)
            let width = height * ratio
            let x = max(screen.minX + gap, min(selection.minX, screen.maxX - gap - width))
            let y = room >= 40 ? (onBottom ? selection.minY - gap - height : selection.maxY + gap)
                : max(screen.minY + gap, min(selection.minY + gap, screen.maxY - gap - height))
            frame = CGRect(x: x, y: y, width: width, height: height)
        }
        horizontalFrame = frame
        horizontalOrigin = origin
        horizontalEnd = end
        return frame
    }

    private func x(for width: CGFloat) -> CGFloat {
        if besideSelection {
            return onLeft ? selection.minX - width - gap : selection.maxX + gap
        }
        return max(screen.minX + gap,
                   min(screen.maxX - width - gap, selection.maxX - width - gap))
    }
}
