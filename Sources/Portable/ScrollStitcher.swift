import Foundation

enum ScrollAppendResult {
    case unchanged
    case rebased
    case stitched(Int)
    case noOverlap
    case limitReached
}
struct ScrollTrackingState {
    let frames: Int
    let position: Int
    let origin: Int
    let height: Int
    let reason: UInt32
    let width: Int
    let isHorizontal: Bool
    init(frames: Int, position: Int, origin: Int, height: Int, reason: UInt32,
         width: Int = 0, isHorizontal: Bool = false) {
        self.frames = frames; self.position = position; self.origin = origin
        self.height = height; self.reason = reason; self.width = width; self.isHorizontal = isHorizontal
    }
}

// Repeated grid lines can produce tied luminance scores even when the
// colours are unique. Accept only a unique, byte-exact overlapping strip.
private func exactStep(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int) -> Int? {
    guard height >= 96, width >= 32, a != b else { return nil }
    let row = width * 4
    let limit = min(64, height / 4)
    var match: Int?
    return a.withUnsafeBytes { old in
        b.withUnsafeBytes { new in
            for delta in -limit...limit where delta != 0 {
                let before = old.baseAddress! + max(0, delta) * row
                let after = new.baseAddress! + max(0, -delta) * row
                let bytes = (height - abs(delta)) * row
                guard memcmp(before + bytes / 2, after + bytes / 2, row) == 0,
                      memcmp(before, after, bytes) == 0 else { continue }
                if match != nil { return nil }
                match = delta
            }
            return match
        }
    }
}

/// Select the motion axis from pixel evidence on the first located movement.
/// Transposing the horizontal layer preserves all existing recovery, settlement,
/// coverage and memory-budget rules. Export restores the original orientation.
// Every access to mutable state is under lock, including freezing preview tiles.
final class ScrollStitcher: @unchecked Sendable {
    let width: Int
    let frameHeight: Int
    private var motionRegion: ScrollFrameRegion
    func selectedMotionRegion() -> ScrollFrameRegion {
        lock.lock(); defer { lock.unlock() }
        return motionRegion
    }
    private let lock = NSLock()
    private var content: ScrollContentStitcher
    private var context: [UInt8]
    private var axis: Bool? // true = horizontal; fixed after the first movement
    private var firstFrame: [UInt8]?
    private let discoverViewport: Bool
    // While the first small movement still fits a full-frame translation, keep
    // just the two visited extremes. A larger baseline can expose a fixed edge
    // that was indistinguishable from document whitespace on the first pair.
    private var earlyTop: (position: Int, pixels: [UInt8])?
    private var earlyBottom: (position: Int, pixels: [UInt8])?
    private var nextProbeDistance = 4
    private var candidate: (region: ScrollFrameRegion, position: Int)?
    private var matchWindow: ScrollFrameRegion?
    private var pendingSide: (side: ScrollCanvas.Sidebar, position: Int)?
    private var fixedSide: ScrollCanvas.Sidebar?

    private var active = true
    private let diagnostics: ScrollObserver?

    private var pages: CarouselPages?
    private var pageClick: (previous: Bool, time: TimeInterval)?
    var detectedHorizontal: Bool? { lock.withLock { axis } }
    var isCarousel: Bool { lock.withLock { pages != nil } }

    // An edge click may turn a page. Keep normal registration until there
    // is a change, and never replace a continuous canvas already in progress.
    func indicateDirection(previous: Bool) {
        lock.lock(); defer { lock.unlock() }
        if let pages { pages.indicateDirection(previous: previous) }
        else if axis == nil { pageClick = (previous, ProcessInfo.processInfo.systemUptime) }
    }

    private func startPages(_ frame: [UInt8], previous: Bool, now: TimeInterval) -> ScrollAppendResult {
        let layer = CarouselPages(context, width: width, height: frameHeight, observer: diagnostics)
        _ = layer.append(context, now: now)
        layer.indicateDirection(previous: previous)
        pages = layer
        motionRegion = ScrollFrameRegion(x: 0, y: 0, width: width, height: frameHeight)
        axis = true
        finishDiscovery()
        return layer.append(frame, now: now)
    }

    // AX often reports the entire Chrome web area, including sticky panes.
    // Only a strictly smaller intersection supplies an actual boundary.
    static func accessibilityRegion(_ region: ScrollFrameRegion?, width: Int, height: Int) -> ScrollFrameRegion? {
        guard let region, region.width < width || region.height < height else { return nil }
        return region
    }

    init(pixels: [UInt8], width: Int, height: Int, diagnostics: ScrollObserver? = nil,
         motionRegion: ScrollFrameRegion? = nil) {
        let region = motionRegion ?? ScrollFrameRegion(x: 0, y: 0, width: width, height: height)
        precondition(PixelSize(width, height)?.byteCount == pixels.count)
        precondition(region.width > 0 && region.height > 0 && region.x >= 0 && region.y >= 0
                     && region.x <= width - region.width && region.y <= height - region.height)
        self.width = width; self.frameHeight = height; self.motionRegion = region
        self.diagnostics = diagnostics
        discoverViewport = motionRegion == nil
        context = pixels
        content = ScrollContentStitcher(pixels: region.crop(pixels, frameWidth: width), width: region.width,
            height: region.height, diagnostics: diagnostics, outputWidth: width, extraRows: height - region.height)
    }
    private var horizontal: Bool { axis == true }
    private var canonicalRegion: ScrollFrameRegion {
        horizontal ? ScrollFrameRegion(x: motionRegion.y, y: motionRegion.x,
            width: motionRegion.height, height: motionRegion.width) : motionRegion
    }
    private func canonicalPixels(_ frame: [UInt8]) -> [UInt8] {
        motionRegion.crop(frame, frameWidth: width, transpose: horizontal)
    }

    private func finishDiscovery() {
        candidate = nil
        matchWindow = nil
        firstFrame = nil
        earlyTop = nil
        earlyBottom = nil
    }

    // Replay into a separate canvas. Publish the new layout only after it has
    // located the current frame and reproduced the already covered extremes.
    private func adopt(region: ScrollFrameRegion, horizontal: Bool, seedFrame: [UInt8],
                       current: [UInt8], expectedPosition: Int? = nil) -> ScrollAppendResult? {
        let selected = ScrollFrameRegion(x: motionRegion.x + region.x, y: motionRegion.y + region.y,
                                         width: region.width, height: region.height)
        func pixels(_ frame: [UInt8], region: ScrollFrameRegion, stride: Int) -> [UInt8] {
            region.crop(frame, frameWidth: stride, transpose: horizontal)
        }
        let seed = pixels(seedFrame, region: region, stride: motionRegion.width)
        let layerHeight = horizontal ? region.width : region.height
        let layer = ScrollContentStitcher(pixels: seed, width: horizontal ? region.height : region.width,
            height: layerHeight, diagnostics: diagnostics, outputWidth: horizontal ? frameHeight : width,
            extraRows: (horizontal ? width : frameHeight) - layerHeight, removeFixedOverlays: horizontal)
        _ = layer.append(seed)
        for anchor in [earlyTop, earlyBottom].compactMap({ $0 }) {
            _ = layer.append(pixels(anchor.pixels, region: selected, stride: width))
            guard layer.trackingState().position == anchor.position else { return nil }
        }
        let result = layer.append(pixels(current, region: selected, stride: width))
        let state = layer.trackingState()
        switch result {
        case .stitched, .unchanged:
            guard state.height > layerHeight, expectedPosition == nil || expectedPosition == state.position else { return nil }
        default: return nil
        }
        axis = horizontal
        motionRegion = selected
        content = layer
        diagnostics?.record("pixel_motion_region", ["x": selected.x, "y": selected.y,
            "width": selected.width, "height": selected.height])
        finishDiscovery()
        return .stitched(state.height)
    }

    func append(_ frame: [UInt8]) -> ScrollAppendResult {
        guard frame.count == width * frameHeight * 4 else { return .unchanged }
        lock.lock(); defer { lock.unlock() }
        guard active else { return .unchanged }
        if let pages { return pages.append(frame, now: ProcessInfo.processInfo.systemUptime) }
        let input = canonicalPixels(frame)
        let layout = axis == nil ? firstFrame.flatMap { seed in
            input == seed ? nil : ScrollPixels.layout(seed, input, width: motionRegion.width,
                                                       height: motionRegion.height, discover: discoverViewport)
        } : nil
        if axis == nil, let click = pageClick, let firstFrame, input != firstFrame {
            let now = ProcessInfo.processInfo.systemUptime
            pageClick = nil
            if now - click.time < 1.5, layout?.horizontal != false {
                return startPages(frame, previous: click.previous, now: now)
            }
        }
        if axis == nil, layout == nil, let firstFrame, input != firstFrame,
           motionRegion.width >= 96, motionRegion.height >= 32 {
            let w = motionRegion.width, h = motionRegion.height
            let rotatedSeed = ScrollPixels.transpose(firstFrame, width: w, height: h)
            let rotatedInput = ScrollPixels.transpose(input, width: w, height: h)
            if let step = exactStep(rotatedSeed, rotatedInput, width: h, height: w),
               let result = adopt(region: ScrollFrameRegion(x: 0, y: 0, width: w, height: h),
                                  horizontal: true, seedFrame: firstFrame, current: frame, expectedPosition: step) {
                diagnostics?.record("scroll_axis", ["axis": "horizontal", "exact": true])
                return outputResult(result)
            }
        }
        if axis == nil, let firstFrame, let layout {
            let full = ScrollFrameRegion(x: 0, y: 0, width: motionRegion.width, height: motionRegion.height)
            if layout.horizontal || layout.region != full {
                // Check the complete pair before the crop loses neighbouring rows
                // at its boundaries and a filtered edge looks like new content.
                if ScrollPixels.isResampled(firstFrame, input, width: motionRegion.width, height: motionRegion.height) {
                    return outputResult(content.append(input))
                }
                if layout.horizontal {
                    guard let result = adopt(region: layout.region, horizontal: true,
                                             seedFrame: firstFrame, current: frame) else { return .noOverlap }
                    diagnostics?.record("scroll_axis", ["axis": "horizontal"])
                    return outputResult(result)
                }
                // Match inside the candidate without cropping the canvas. A
                // second distinct displacement must reproduce its boundaries.
                matchWindow = layout.region
                nextProbeDistance = 1
            }
        }
        let side: ScrollCanvas.Sidebar?
        if discoverViewport, let seed = firstFrame, !horizontal, seed != frame,
           ScrollQuality.changedAcrossBands(seed, frame, width: width, height: frameHeight) {
            side = ScrollQuality.sidebar(seed, frame, width: width, height: frameHeight)
        } else { side = nil }
        if let side {
            let r = side.moving
            matchWindow = ScrollFrameRegion(x: r.lowerBound + 8, y: 8, width: r.count - 16, height: frameHeight - 16)
        }
        var result = content.append(input, matching: matchWindow)
        if axis == nil, content.trackingState().position != 0 {
            axis = false
            diagnostics?.record("scroll_axis", ["axis": "vertical"])
            if !discoverViewport { finishDiscovery() }
        }
        if case .rebased = result {
            context = frame
            firstFrame = input
        } else if axis == nil, case .stitched = result {
            // A settled repaint before the first movement is the new seed.
            firstFrame = content.snapshot().0
            context = frame
        } else if axis == false, let firstFrame {
            let position = content.trackingState().position
            if let side, position != 0 {
                if let previous = pendingSide, previous.side.moving == side.moving, previous.position != position {
                    fixedSide = side
                    pendingSide = nil
                    let matching = matchWindow
                    finishDiscovery()
                    matchWindow = matching
                    diagnostics?.record("fixed_sidebar", ["x": side.moving.lowerBound, "width": side.moving.count])
                } else { pendingSide = (side, position) }
            } else if abs(position) >= nextProbeDistance {
                let region = ScrollPixels.verticalRegion(firstFrame, frame, width: width, height: frameHeight,
                                                         displacement: position)
                if region.width < width && content.mixedMotion {
                    // A moving pane and a sticky pane do not define a reliable
                    // crop. Keep the full selection, using only the moving
                    // columns to register subsequent frames.
                    finishDiscovery()
                    matchWindow = region
                } else if region != motionRegion, candidate?.region == region,
                   candidate?.position != position,
                   let refined = adopt(region: region, horizontal: false, seedFrame: firstFrame,
                                       current: frame, expectedPosition: position) {
                    result = refined
                } else if region != motionRegion && abs(position) < frameHeight / 2 {
                    candidate = (region, position)
                    matchWindow = region
                    nextProbeDistance = abs(position) + 1
                } else {
                    candidate = nil
                    matchWindow = nil
                    if abs(position) >= frameHeight / 4 { finishDiscovery() }
                    else { nextProbeDistance = 2 * abs(position) }
                }
            }
            if self.firstFrame != nil {
                if position < (earlyTop?.position ?? 0) { earlyTop = (position, frame) }
                if position > (earlyBottom?.position ?? 0) { earlyBottom = (position, frame) }
            }
        }
        return outputResult(result)
    }
    func observeIdle() -> ScrollAppendResult {
        lock.lock(); defer { lock.unlock() }
        guard active else { return .unchanged }
        if let pages { return pages.settle(now: ProcessInfo.processInfo.systemUptime) }
        let result = content.observeIdle()
        if axis == nil, case .stitched = result {
            firstFrame = content.snapshot().0
            if motionRegion.width == width && motionRegion.height == frameHeight, let firstFrame { context = firstFrame }
        }
        return outputResult(result)
    }
    private func outputResult(_ result: ScrollAppendResult) -> ScrollAppendResult {
        if case .stitched(let length) = result {
            return .stitched(horizontal ? frameHeight : length + frameHeight - motionRegion.height)
        }
        return result
    }
    func trackingState() -> ScrollTrackingState {
        lock.lock(); defer { lock.unlock() }
        return canvasState()
    }
    private func canvasState() -> ScrollTrackingState {
        if let pages { return pages.state }
        let state = content.trackingState()
        return ScrollTrackingState(frames: state.frames, position: state.position, origin: state.origin,
            height: horizontal ? frameHeight : state.height + frameHeight - motionRegion.height,
            reason: state.reason, width: horizontal ? state.height + width - motionRegion.width : width,
            isHorizontal: horizontal)
    }
    func stop() {
        lock.lock(); defer { lock.unlock() }
        active = false
        content.stop()
    }
    func snapshot() -> ([UInt8], Int, Int) {
        lock.lock(); defer { lock.unlock() }
        return snapshotLocked()
    }

    func checkedSnapshot() -> (image: ([UInt8], Int, Int), warning: String?) {
        lock.lock()
        let image = snapshotLocked()
        let state = canvasState()
        let region = canonicalRegion
        let suspect = pages == nil && content.suspectJoin
        let lost = pages == nil && content.unlocatedFrames >= 3
        lock.unlock()
        let warning = lost ? "连续丢失滚动位置，长图可能不完整" : ScrollQuality.inspect(image.0, width: image.1, height: image.2,
            horizontal: state.isHorizontal, region: region, suspectJoin: suspect)
        if let warning { diagnostics?.record("export_warning", ["reason": warning]) }
        return (image, warning)
    }

    private func snapshotLocked() -> ([UInt8], Int, Int) {
        let result: ([UInt8], Int, Int)
        if let fixedSide {
            let state = content.trackingState()
            return content.freeze().withSidebar(fixedSide, context: context, origin: state.origin,
                height: state.height, size: nil, follow: false)
        }
        if let pages {
            let state = pages.state
            result = (pages.canvas.snapshot(origin: state.origin, height: state.width), frameHeight, state.width)
        } else if motionRegion.width == width && motionRegion.height == frameHeight {
            result = content.snapshot()
        } else {
            let composed = content.composite(context: horizontal ? ScrollPixels.transpose(context, width: width, height: frameHeight) : context,
                frameWidth: horizontal ? frameHeight : width, frameHeight: horizontal ? width : frameHeight,
                region: canonicalRegion, previewSize: nil)
            result = composed
        }
        return horizontal ? (ScrollPixels.transpose(result.0, width: result.1, height: result.2), result.2, result.1) : result
    }
    // Copy only immutable tile references and geometry under the capture
    // lock. The sampler and CGImage creation run independently of append().
    private func freezePreview() -> (ScrollTrackingState, ScrollCanvas.Raster, ScrollFrameRegion, [UInt8]?, ScrollCanvas.Sidebar?) {
        lock.lock(); defer { lock.unlock() }
        let full = motionRegion.width == width && motionRegion.height == frameHeight
        return (canvasState(), pages?.canvas.freeze() ?? content.freeze(), canonicalRegion, full && fixedSide == nil ? nil : context, fixedSide)
    }

    func previewSnapshot(followingBottom: Bool = false,
                         fitting backingSize: (ScrollTrackingState) -> (width: Int, height: Int))
        -> (pixels: [UInt8], width: Int, height: Int) {
        let (state, canvas, region, background, side) = freezePreview()
        let target = backingSize(state)
        let rotated = state.isHorizontal
        let follow = followingBottom
        let size = rotated ? (target.height, target.width) : (target.width, target.height)
        let result: ([UInt8], Int, Int)
        let length = rotated ? state.width : state.height
        if let side, let background {
            let rendered = canvas.withSidebar(side, context: background, origin: state.origin,
                height: length, size: size, follow: follow)
            return (rendered.0, rendered.1, rendered.2)
        }
        if let background {
            let frameLength = rotated ? width : frameHeight
            let composed = canvas.composite(
                context: rotated ? ScrollPixels.transpose(background, width: width, height: frameHeight) : background,
                frameWidth: rotated ? frameHeight : width, frameHeight: frameLength, region: region,
                origin: state.origin, height: length - frameLength + region.height, previewSize: size, follow: follow)
            result = (composed.0, composed.1, composed.2)
        } else {
            result = canvas.preview(origin: state.origin, height: length, maxWidth: size.0, maxHeight: size.1, follow: follow)
        }
        return rotated ? (ScrollPixels.transpose(result.0, width: result.1, height: result.2), result.2, result.1) : result
    }
}

private final class ScrollContentStitcher {
    let width: Int
    let frameHeight: Int
    private let lock = NSLock()
    private var canvas: ScrollCanvas
    private var height: Int
    private var active = true
    private var sawStreamFrame = false
    private var reference: [UInt8] = []
    private var lastLocatedFrame: [UInt8] = []
    private var history: [(position: Int, pixels: [UInt8])] = []
    private var referencePosition = 0
    private var position = 0
    // Document coordinates are relative to the first frame, NOT the page top.
    // The canvas covers [origin, origin + height), and can grow in either direction.
    private var origin = 0
    private var settledSince: TimeInterval = 0
    private var settledFrames = 0
    private var pendingFrame: [UInt8]?
    private var frameCount = 0
    private var lastReason: UInt32 = 1
    private(set) var suspectJoin = false
    private(set) var unlocatedFrames = 0
    private(set) var mixedMotion = false
    /// Thin-line telemetry. Only the primary registration contributes a sample.
    private var phaseState: Int64 = 0
    private let diagnostics: ScrollObserver?
    private let outputWidth: Int
    private let extraRows: Int
    private let centerPriorityOverlays: Bool
    private var fixedPixels: [Bool] = []
    private var fixedRowHasMask: [Bool] = []
    private var overlayHits: [UInt8] = []
    private var hitsRowActive: [Bool] = []
    private var lastBlamedDocY: [Int32] = []
    private var newlyConfirmedOverlays: [Int] = []
    private var lastVotePosition = 0
    private var hasFixedOverlay = false

    private func remember(_ pixels: [UInt8], at position: Int) {
        guard pixels.count <= 32 * 1024 * 1024,
              history.allSatisfy({ abs($0.position - position) >= max(1, frameHeight / 4) }) else { return }
        history.append((position, pixels))
        let limit = min(6, max(1, 32 * 1024 * 1024 / pixels.count))
        while history.count > limit {
            // Retain the initial location plus recent anchors, so a return to
            // the start can recover even after the latest viewport lost overlap.
            history.remove(at: history.count > 1 ? 1 : 0)
        }
    }

    init(pixels: [UInt8], width: Int, height: Int, diagnostics: ScrollObserver? = nil, outputWidth: Int,
         extraRows: Int, removeFixedOverlays: Bool = false) {
        self.canvas = ScrollCanvas(width: width, pixels: pixels, height: height)
        self.width = width
        self.frameHeight = height
        self.height = height
        self.diagnostics = diagnostics
        self.outputWidth = outputWidth
        self.extraRows = extraRows
        self.centerPriorityOverlays = removeFixedOverlays
    }

    private func ensureOverlayBuffers() {
        guard fixedPixels.isEmpty else { return }
        let pixelCount = width * frameHeight
        fixedPixels = [Bool](repeating: false, count: pixelCount)
        fixedRowHasMask = [Bool](repeating: false, count: frameHeight)
        overlayHits = [UInt8](repeating: 0, count: pixelCount)
        hitsRowActive = [Bool](repeating: false, count: frameHeight)
        lastBlamedDocY = [Int32](repeating: Int32.min, count: frameHeight)
    }

    private func resetOverlayState() {
        fixedPixels.removeAll(keepingCapacity: false)
        fixedRowHasMask.removeAll(keepingCapacity: false)
        overlayHits.removeAll(keepingCapacity: false)
        hitsRowActive.removeAll(keepingCapacity: false)
        lastBlamedDocY.removeAll(keepingCapacity: false)
        newlyConfirmedOverlays.removeAll(keepingCapacity: false)
        lastVotePosition = 0
        hasFixedOverlay = false
    }

    /// Dilate confirmed screen-space overlay pixels by ~4px to include subtle
    /// anti-aliased fringes and outer drop shadows, then close enclosed holes
    /// (such as a white arrow glyph inside a dark circular button over a white
    /// background whose colour temporarily matched the page).
    private func dilateConfirmedOverlays() {
        guard !newlyConfirmedOverlays.isEmpty else { return }
        let radius = 4
        let radiusSq = 18
        var minY = frameHeight, maxY = -1, minX = width, maxX = -1
        for idx in newlyConfirmedOverlays {
            let cy = idx / width
            let cx = idx % width
            let yMin = max(0, cy - radius), yMax = min(frameHeight - 1, cy + radius)
            let xMin = max(0, cx - radius), xMax = min(width - 1, cx + radius)
            minY = min(minY, yMin); maxY = max(maxY, yMax)
            minX = min(minX, xMin); maxX = max(maxX, xMax)
            for ny in yMin...yMax {
                let dy = ny - cy
                let dy2 = dy * dy
                let rowBase = ny * width
                var marked = false
                for nx in xMin...xMax {
                    let dx = nx - cx
                    if dx * dx + dy2 <= radiusSq {
                        fixedPixels[rowBase + nx] = true
                        marked = true
                    }
                }
                if marked { fixedRowHasMask[ny] = true }
            }
        }
        // Close interior holes bounded on all four sides within `closeSpan` pixels.
        let closeSpan = 18
        let fillY0 = max(0, minY - closeSpan), fillY1 = min(frameHeight - 1, maxY + closeSpan)
        let fillX0 = max(0, minX - closeSpan), fillX1 = min(width - 1, maxX + closeSpan)
        var filled: [Int] = []
        for y in fillY0...fillY1 {
            guard fixedRowHasMask[y] else { continue }
            let rowBase = y * width
            for x in fillX0...fillX1 where !fixedPixels[rowBase + x] {
                var left = false, right = false
                var d = 1
                while d <= closeSpan && x - d >= 0 {
                    if fixedPixels[rowBase + x - d] { left = true; break }
                    d += 1
                }
                guard left else { continue }
                d = 1
                while d <= closeSpan && x + d < width {
                    if fixedPixels[rowBase + x + d] { right = true; break }
                    d += 1
                }
                guard right else { continue }
                var up = false, down = false
                d = 1
                while d <= closeSpan && y - d >= 0 {
                    if fixedPixels[(y - d) * width + x] { up = true; break }
                    d += 1
                }
                guard up else { continue }
                d = 1
                while d <= closeSpan && y + d < frameHeight {
                    if fixedPixels[(y + d) * width + x] { down = true; break }
                    d += 1
                }
                if down { filled.append(rowBase + x) }
            }
        }
        for idx in filled {
            fixedPixels[idx] = true
            fixedRowHasMask[idx / width] = true
        }
        hasFixedOverlay = true
        newlyConfirmedOverlays.removeAll(keepingCapacity: true)
    }

    /// When a directional carousel control disappears at the start or end of a
    /// strip, release its mask component once boundary-crossing pixels prove
    /// rigid translation with no remaining overlay interference.
    private func releaseDisappearedOverlays(previous: [UInt8], current: [UInt8], delta: Int, position: Int) {
        guard hasFixedOverlay, abs(delta) >= 4, abs(delta) < frameHeight / 2 else { return }
        var visited = [Bool](repeating: false, count: fixedPixels.count)
        var queue: [Int] = []
        var anyRemaining = false
        previous.withUnsafeBufferPointer { prev in current.withUnsafeBufferPointer { cur in
            let prevBase = prev.baseAddress!
            let curBase = cur.baseAddress!
            for y in 0..<frameHeight where fixedRowHasMask[y] {
                let rowBase = y * width
                for x in 0..<width {
                    let start = rowBase + x
                    guard fixedPixels[start], !visited[start] else { continue }
                    queue.removeAll(keepingCapacity: true)
                    queue.append(start)
                    visited[start] = true
                    var cursor = 0
                    var cleanMatch = 0
                    var cleanTextured = 0
                    var activeEvidence = 0
                    var hasOccludedChange = false
                    while cursor < queue.count {
                        let p = queue[cursor]; cursor += 1
                        let py = p / width, px = p % width
                        let ci = p * 4
                        let statDiff = max(abs(Int(curBase[ci]) - Int(prevBase[ci])),
                                           max(abs(Int(curBase[ci + 1]) - Int(prevBase[ci + 1])),
                                               abs(Int(curBase[ci + 2]) - Int(prevBase[ci + 2]))))
                        let prevY = py + delta
                        if prevY >= 0 && prevY < frameHeight {
                            let prevIdx = prevY * width + px
                            if !fixedPixels[prevIdx] {
                                let pi = prevIdx * 4
                                let moveDiff = max(abs(Int(curBase[ci]) - Int(prevBase[pi])),
                                                   max(abs(Int(curBase[ci + 1]) - Int(prevBase[pi + 1])),
                                                       abs(Int(curBase[ci + 2]) - Int(prevBase[pi + 2]))))
                                if moveDiff > 12 { activeEvidence += 1 }
                                else if moveDiff <= 3 {
                                    cleanMatch += 1
                                    if statDiff > 12 { cleanTextured += 1 }
                                }
                            }
                        }
                        let nextY = py - delta
                        if nextY >= 0 && nextY < frameHeight {
                            let nextIdx = nextY * width + px
                            if !fixedPixels[nextIdx] {
                                let ni = nextIdx * 4
                                let moveDiff = max(abs(Int(curBase[ni]) - Int(prevBase[ci])),
                                                   max(abs(Int(curBase[ni + 1]) - Int(prevBase[ci + 1])),
                                                       abs(Int(curBase[ni + 2]) - Int(prevBase[ci + 2]))))
                                if moveDiff > 12 { activeEvidence += 1 }
                                else if moveDiff <= 3 {
                                    cleanMatch += 1
                                    if statDiff > 12 { cleanTextured += 1 }
                                }
                            }
                        }
                        if !hasOccludedChange && canvas.occludedPixelDiffers(curBase + ci, x: px, at: position + py, threshold: 12) {
                            hasOccludedChange = true
                        }
                        if py > 0 {
                            let q = p - width
                            if fixedPixels[q] && !visited[q] { visited[q] = true; queue.append(q) }
                        }
                        if py + 1 < frameHeight {
                            let q = p + width
                            if fixedPixels[q] && !visited[q] { visited[q] = true; queue.append(q) }
                        }
                        if px > 0 {
                            let q = p - 1
                            if fixedPixels[q] && !visited[q] { visited[q] = true; queue.append(q) }
                        }
                        if px + 1 < width {
                            let q = p + 1
                            if fixedPixels[q] && !visited[q] { visited[q] = true; queue.append(q) }
                        }
                    }
                    if activeEvidence == 0 && (cleanTextured >= 12 || (cleanMatch >= 24 && hasOccludedChange)) {
                        for p in queue {
                            fixedPixels[p] = false
                            overlayHits[p] = 0
                        }
                    } else {
                        anyRemaining = true
                    }
                }
            }
        }}
        hasFixedOverlay = anyRemaining
        if anyRemaining {
            for y in 0..<frameHeight where fixedRowHasMask[y] {
                let rowBase = y * width
                var has = false
                for x in 0..<width where fixedPixels[rowBase + x] { has = true; break }
                fixedRowHasMask[y] = has
            }
        } else {
            for y in 0..<frameHeight { fixedRowHasMask[y] = false }
        }
    }

    func composite(context: [UInt8], frameWidth: Int, frameHeight: Int, region: ScrollFrameRegion,
                   previewSize: (width: Int, height: Int)?) -> ([UInt8], Int, Int) {
        lock.lock(); defer { lock.unlock() }
        let result = canvas.composite(context: context, frameWidth: frameWidth, frameHeight: frameHeight,
            region: region, origin: origin, height: height, previewSize: previewSize)
        return (result.0, result.1, result.2)
    }

    func trackingState() -> ScrollTrackingState {
        lock.lock(); defer { lock.unlock() }
        return ScrollTrackingState(frames: frameCount, position: position, origin: origin, height: height, reason: lastReason)
    }

    func stop() {
        lock.lock()
        active = false
        lock.unlock()
    }

    func snapshot() -> ([UInt8], Int, Int) {
        lock.lock()
        defer { lock.unlock() }
        return (canvas.snapshot(origin: origin, height: height), width, height)
    }

    func freeze() -> ScrollCanvas.Raster {
        lock.lock(); defer { lock.unlock() }
        return canvas.freeze()
    }

    // ScreenCaptureKit may send idle notifications rather than duplicate complete
    // frames. An idle observation confirms the pending viewport is still current.
    func observeIdle() -> ScrollAppendResult {
        lock.lock()
        defer { lock.unlock() }
        guard active, sawStreamFrame, settledSince > 0, let pendingFrame,
              ProcessInfo.processInfo.systemUptime - settledSince >= 0.15 else { return .unchanged }
        guard position >= origin, position + frameHeight <= origin + height else { return .unchanged }
        lastLocatedFrame = pendingFrame
        reference = pendingFrame
        referencePosition = position
        remember(pendingFrame, at: position)
        let excludeMask = hasFixedOverlay ? fixedPixels : []
        guard !canvas.matches(pendingFrame, sourceRows: 0..<frameHeight, at: position, excluding: excludeMask) else {
            return .unchanged
        }
        canvas.replace(pendingFrame, sourceRows: 0..<frameHeight, at: position, excluding: excludeMask)
        settledSince = 0
        return .stitched(height)
    }

    func append(_ next: [UInt8], matching window: ScrollFrameRegion? = nil) -> ScrollAppendResult {
        guard next.count == width * frameHeight * 4, width >= 16, frameHeight >= 32 else { return .unchanged }
        lock.lock()
        defer { lock.unlock() }
        guard active else { return .unchanged }
        frameCount += 1
        if !sawStreamFrame {
            sawStreamFrame = true
            canvas = ScrollCanvas(width: width, pixels: next, height: frameHeight)
            resetOverlayState()
            reference = next
            lastLocatedFrame = next
            remember(next, at: 0)
            diagnostics?.record("first_frame", ["bytes": next.count])
            diagnostics?.captureFrame(next, label: "first", width: width, height: frameHeight)
            return .rebased
        }
        if ScrollPixels.isResampled(lastLocatedFrame, next, width: width, height: frameHeight) {
            settledFrames = 0
            settledSince = 0
            pendingFrame = nil
            lastReason = 1
            diagnostics?.record("retained_viewport", ["frame": frameCount, "position": position])
            return .unchanged
        }
        func register(_ oldFrame: [UInt8], phase: UnsafeMutablePointer<Int64>? = nil) -> ScrollPixels.Estimate {
            if let window {
                let local = ScrollPixels.estimate(window.crop(oldFrame, frameWidth: width),
                    window.crop(next, frameWidth: width), width: window.width, height: window.height, phase: nil)
                if local.displacement != Int32.min && local.displacement != 0 { return local }
            }
            return ScrollPixels.estimate(oldFrame, next, width: width, height: frameHeight, phase: phase)
        }
        let observation = register(reference, phase: &phaseState)
        var estimate = observation
        var basePosition = referencePosition
        var recoveredFromLastFrame = false
        // Prefer an overlapping original anchor to keep keyframe rounding from
        // accumulating. The local and absolute explanations must stay close;
        // this also corrects the final integer frame after fractional animation.
        if estimate.displacement != Int32.min, let initial = history.first,
           initial.position != referencePosition {
            let absolute = register(initial.pixels)
            let localLocation = basePosition + Int(estimate.displacement)
            if absolute.displacement != Int32.min,
               abs(initial.position + Int(absolute.displacement) - localLocation) <= max(2, frameHeight / 12) {
                let absoluteLocation = initial.position + Int(absolute.displacement)
                recoveredFromLastFrame = absoluteLocation != localLocation
                estimate = absolute
                basePosition = initial.position
                diagnostics?.record("absolute_anchor", ["position": absoluteLocation])
            }
        }
        // An older anchor can lose overlap during acceleration while consecutive
        // frames still overlap. Retry the most recent reliably located viewport.
        if estimate.displacement == Int32.min && referencePosition != position {
            let anchorReason = estimate.reason
            let fallback = register(lastLocatedFrame)
            diagnostics?.record("adjacent_fallback", ["anchor_reason": anchorReason,
                "reason": fallback.reason, "delta": fallback.displacement, "match_ms": fallback.elapsed_ms])
            if fallback.displacement != Int32.min {
                estimate = fallback
                basePosition = position
                recoveredFromLastFrame = true
            }
        }
        if estimate.displacement == Int32.min,
           let step = exactStep(lastLocatedFrame, next, width: width, height: frameHeight) {
            estimate.displacement = Int32(step)
            estimate.reason = 0
            basePosition = position
            recoveredFromLastFrame = true
        }
        // A second pane can move independently, then stick. Only recover
        // rejected matches or a stationary pane outvoting a moving one.
        // Do not override an ambiguous periodic match or a byte-identical frame.
        let rejected = estimate.displacement == Int32.min && [4, 6].contains(estimate.reason)
        let stalled = estimate.displacement == 0 && estimate.evidence_rows > 0 &&
            basePosition == position && ScrollQuality.changedAcrossBands(lastLocatedFrame, next, width: width, height: frameHeight)
        if rejected || stalled,
           let local = ScrollQuality.consensus(lastLocatedFrame, next, width: width, height: frameHeight) {
            estimate = local
            mixedMotion = true
            recoveredFromLastFrame = true
            basePosition = position
            diagnostics?.record("strip_consensus", ["step": local.displacement])
        }
        if estimate.displacement == Int32.min {
            var matches: [(ScrollPixels.Estimate, Int)] = []
            for anchor in history.reversed() where anchor.position != referencePosition && anchor.position != position {
                let recovered = register(anchor.pixels)
                // Stationary sidebar pixels can match every historical frame.
                // Never jump back on that evidence alone in a mixed viewport.
                if mixedMotion && recovered.displacement == 0 &&
                    ScrollQuality.changedAcrossBands(anchor.pixels, next, width: width, height: frameHeight) { continue }
                if recovered.displacement != Int32.min { matches.append((recovered, anchor.position)) }
            }
            if let (recovered, base) = matches.first {
                let location = base + Int(recovered.displacement)
                // Different historical explanations must agree in document
                // coordinates. Repeated content cannot silently relocate us.
                if matches.allSatisfy({ abs($0.1 + Int($0.0.displacement) - location) <= 1 }) {
                    estimate = recovered
                    basePosition = base
                    recoveredFromLastFrame = true
                    diagnostics?.record("history_recovery", ["position": location, "anchors": matches.count])
                }
            }
        }
        let delta = estimate.displacement
        let priorReason = lastReason
        lastReason = estimate.reason
        diagnostics?.record("registration", ["frame": frameCount, "delta": delta, "reason": estimate.reason,
            "quality": estimate.quality, "alternative": estimate.alternative_quality,
            "evidence_rows": estimate.evidence_rows, "agreeing_rows": estimate.agreeing_rows,
            "candidates": estimate.candidate_count, "overlap_rows": estimate.overlap_rows,
            "match_ms": estimate.elapsed_ms, "position_before": position, "anchor_position": basePosition,
            "origin": origin, "height_before": height,
            "phase_residual": observation.phase_residual, "phase_frames": observation.phase_frames,
            "frame_phase": observation.frame_phase])
        guard delta != Int32.min else {
            unlocatedFrames += 1
            settledFrames = 0
            settledSince = 0
            pendingFrame = nil
            if diagnostics?.recordPixels == true && (priorReason <= 1 || frameCount % 60 == 0) {
                diagnostics?.captureFrame(reference + next, label: "rejected-pair-\(frameCount)", width: width, height: frameHeight * 2)
            }
            // Preserve the last reliable reference so scrolling back can recover.
            return .noOverlap
        }
        let newPosition = basePosition + Int(delta)
        // Negative coordinates mean content above the initial viewport. Direction
        // alone is not evidence of rubber-banding. Only reject disconnected ranges.
        let oldEnd = origin + height
        guard newPosition + frameHeight > origin, newPosition < oldEnd else {
            unlocatedFrames += 1
            settledSince = 0
            return .noOverlap
        }
        unlocatedFrames = 0
        let newOrigin = min(origin, newPosition)
        let newEnd = max(oldEnd, newPosition + frameHeight)
        let newHeight = newEnd - newOrigin
        let blockRows = ScrollCanvas.rowsPerBlock
        let firstBlock = Int(floor(Double(newOrigin) / Double(blockRows)))
        let lastBlock = Int(floor(Double(newEnd - 1) / Double(blockRows)))
        let canvasBytes = (lastBlock - firstBlock + 1) * blockRows * width * 4
        guard newHeight + extraRows <= 30_000, canvasBytes <= 256 * 1024 * 1024,
              (newHeight + extraRows) * outputWidth * 4 <= 256 * 1024 * 1024 else {
            return .limitReached
        }
        var repaintedOverlap = false
        let adjacentDelta = newPosition - position
        if newHeight > height, !suspectJoin {
            let step = newPosition - position
            // Check the actual join against the preceding viewport, independent
            // of the older anchor used for registration. History jumps can
            // legitimately have no adjacent overlap when revisiting old rows.
            if abs(step) < frameHeight {
                let join = newOrigin < origin ? origin - newPosition : oldEnd - newPosition
                suspectJoin = ScrollQuality.badJoin(lastLocatedFrame, next, width: width,
                    height: frameHeight, step: step, join: join)
            }
        }
        if adjacentDelta != 0 {
            let first = max(0, origin - newPosition), end = min(frameHeight, oldEnd - newPosition)
            if first < end {
                let voteStride = max(8, min(16, frameHeight / 64))
                if abs(newPosition - lastVotePosition) >= voteStride {
                    ensureOverlayBuffers()
                    canvas.compareForOverlays(next, sourceRows: first..<end, at: newPosition + first,
                                              frameHeight: frameHeight, currentMask: fixedPixels,
                                              hits: &overlayHits, hitsRowActive: &hitsRowActive,
                                              lastBlamedDocY: &lastBlamedDocY,
                                              centerPriority: centerPriorityOverlays,
                                              newlyConfirmed: &newlyConfirmedOverlays)
                    lastVotePosition = newPosition
                    if !newlyConfirmedOverlays.isEmpty {
                        dilateConfirmedOverlays()
                    }
                }
                if hasFixedOverlay {
                    releaseDisappearedOverlays(previous: lastLocatedFrame, current: next, delta: adjacentDelta, position: newPosition)
                }
                let mask = hasFixedOverlay ? fixedPixels : []
                let rowMask = hasFixedOverlay ? fixedRowHasMask : []
                repaintedOverlap = canvas.updateOverlap(next, sourceRows: first..<end, at: newPosition + first,
                                                        framePosition: newPosition, frameHeight: frameHeight,
                                                        overlayMask: mask, overlayMaskHasRow: rowMask,
                                                        centerPriority: centerPriorityOverlays)
            }
        }
        if newPosition == position {
            // GPU/compositor output may dither by a colour level even when layout
            // has settled. Do not require byte-identical repeated frames, and do
            // not average away a meaningful change in a small text region.
            let changed: Bool
            if let pendingFrame, pendingFrame.count == next.count {
                changed = pendingFrame.withUnsafeBufferPointer { before in
                    next.withUnsafeBufferPointer { after in
                        for i in 0..<after.count where i % 4 != 3 {
                            if abs(Int(before[i]) - Int(after[i])) > 2 { return true }
                        }
                        return false
                    }
                }
            } else { changed = true }
            let now = ProcessInfo.processInfo.systemUptime
            if changed { settledFrames = 0; settledSince = now }
            else { settledFrames += 1 }
            pendingFrame = next
            // Keep the motion anchor until settling. Replacing it on every
            // rounded-zero subpixel frame would erase slow cumulative motion.
            // Only replace an already located viewport after repeated identical
            // observations. Loading/layout motion never increases canvas height.
            if settledFrames >= 2 && now - settledSince >= 0.15 {
                lastLocatedFrame = next
                reference = next
                referencePosition = position
                remember(next, at: position)
                let excludeMask = hasFixedOverlay ? fixedPixels : []
                if !canvas.matches(next, sourceRows: 0..<frameHeight, at: position, excluding: excludeMask) {
                    canvas.replace(next, sourceRows: 0..<frameHeight, at: position, excluding: excludeMask)
                    return .stitched(height)
                }
            }
            return .unchanged
        }
        settledFrames = 0
        settledSince = ProcessInfo.processInfo.systemUptime
        lastLocatedFrame = next
        position = newPosition
        // Absolute displacement from a retained keyframe avoids accumulating
        // rounded subpixel errors on every display frame. Rotate while substantial
        // overlap still exists, or at an explicitly stable viewport.
        if recoveredFromLastFrame || abs(position - referencePosition) >= frameHeight / 3 {
            reference = next
            referencePosition = position
            remember(next, at: position)
        }
        pendingFrame = next
        if newHeight == height { return repaintedOverlap ? .stitched(height) : .unchanged }
        // Keep document order irrespective of acquisition order. An upward frame
        // contributes its TOP rows; a downward frame contributes its BOTTOM rows.
        let writeMask = hasFixedOverlay ? fixedPixels : []
        let writeRowMask = hasFixedOverlay ? fixedRowHasMask : []
        if newOrigin < origin {
            canvas.write(next, sourceRows: 0..<(origin - newOrigin), at: newOrigin,
                         framePosition: newPosition, frameHeight: frameHeight,
                         overlayMask: writeMask, overlayMaskHasRow: writeRowMask)
        }
        if newEnd > oldEnd {
            canvas.write(next, sourceRows: (oldEnd - newPosition)..<frameHeight, at: oldEnd,
                         framePosition: newPosition, frameHeight: frameHeight,
                         overlayMask: writeMask, overlayMaskHasRow: writeRowMask)
        }
        origin = newOrigin
        height = newHeight
        diagnostics?.record("canvas_extended", ["position": position, "origin": origin, "height": height,
            "allocated_bytes": canvas.allocatedByteCount])
        return .stitched(height)
    }

}
