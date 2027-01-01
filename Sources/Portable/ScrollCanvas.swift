import Foundation

/// A vertically tiled image in absolute document coordinates. Callers own the
/// lock, coverage interval and capture limits; this type never moves existing
/// pixels when the document grows above its starting point.
final class ScrollCanvas {
    struct Sidebar {
        let moving: Range<Int>
        let blankRow: Int
    }
    static let rowsPerBlock = 128
    let width: Int
    private let rowBytes: Int
    private let blockBytes: Int

    // A dictionary value must not copy an Array out before mutating it. A private
    // reference object gives each block one owner of its mutable byte storage.
    private final class Block {
        var pixels: [UInt8]
        var bestMargin: [Int32]
        var sourcePosition: [Int32]
        var hasOccludedRow: [Bool]
        // Lazy 2-bit per-pixel state: 0 = normal, 1 = occluded by overlay, 2 = cleaned.
        var states: [UInt8]?
        init(byteCount: Int) {
            pixels = [UInt8](repeating: 0, count: byteCount)
            bestMargin = [Int32](repeating: -1, count: ScrollCanvas.rowsPerBlock)
            sourcePosition = [Int32](repeating: 0, count: ScrollCanvas.rowsPerBlock)
            hasOccludedRow = [Bool](repeating: false, count: ScrollCanvas.rowsPerBlock)
        }
        @inline(__always) func ensureStates(width: Int) {
            if states == nil {
                states = [UInt8](repeating: 0, count: (width * ScrollCanvas.rowsPerBlock + 3) >> 2)
            }
        }
        @inline(__always) func state(localRow: Int, x: Int, width: Int) -> UInt8 {
            guard let states else { return 0 }
            let index = localRow * width + x
            return (states[index >> 2] >> ((index & 3) << 1)) & 3
        }
        @inline(__always) func setState(_ value: UInt8, localRow: Int, x: Int, width: Int) {
            ensureStates(width: width)
            let index = localRow * width + x
            let shift = (index & 3) << 1
            let byteIndex = index >> 2
            states![byteIndex] = (states![byteIndex] & ~(UInt8(3) << shift)) | ((value & 3) << shift)
        }
    }
    private var blocks: [Int: Block] = [:]

    var allocatedByteCount: Int { blocks.count * blockBytes }

    init(width: Int, pixels: [UInt8], height: Int) {
        precondition(width > 0 && width <= Int.max / (4 * Self.rowsPerBlock))
        precondition(height >= 0 && height <= Int.max / (width * 4))
        precondition(pixels.count == width * height * 4)
        self.width = width
        self.rowBytes = width * 4
        self.blockBytes = width * 4 * Self.rowsPerBlock
        if height > 0 {
            write(pixels, sourceRows: 0..<height, at: 0, framePosition: 0, frameHeight: height)
        }
    }

    /// Write rows into the canvas while recording viewport edge margin and
    /// overlay occlusion state. Newly uncovered rows always receive pixels so
    /// the canvas never leaves transparent holes; masked pixels are flagged as
    /// occluded so the first unmasked observation replaces them.
    func write(_ frame: [UInt8], sourceRows: Range<Int>, at documentY: Int,
               framePosition: Int, frameHeight: Int,
               overlayMask: [Bool] = [], overlayMaskHasRow: [Bool] = []) {
        validate(frame, sourceRows: sourceRows, documentY: documentY)
        guard !sourceRows.isEmpty else { return }
        let position32 = Int32(clamping: framePosition)
        frame.withUnsafeBufferPointer { source in
            var sourceRow = sourceRows.lowerBound
            var destinationRow = documentY
            var remaining = sourceRows.count
            while remaining > 0 {
                let key = Self.blockIndex(for: destinationRow)
                let localRow = destinationRow - key * Self.rowsPerBlock
                let rowCount = min(remaining, Self.rowsPerBlock - localRow)
                let block = blocks[key] ?? {
                    let created = Block(byteCount: blockBytes)
                    blocks[key] = created
                    return created
                }()
                block.pixels.withUnsafeMutableBufferPointer { destination in
                    destination.baseAddress!.advanced(by: localRow * rowBytes).update(
                        from: source.baseAddress!.advanced(by: sourceRow * rowBytes), count: rowCount * rowBytes)
                }
                for row in 0..<rowCount {
                    let sy = sourceRow + row
                    let lr = localRow + row
                    block.bestMargin[lr] = Int32(min(sy, frameHeight - 1 - sy))
                    block.sourcePosition[lr] = position32
                    if !overlayMask.isEmpty && (overlayMaskHasRow.isEmpty || overlayMaskHasRow[sy]) {
                        let base = sy * width
                        var occluded = false
                        for x in 0..<width {
                            if overlayMask[base + x] {
                                block.setState(1, localRow: lr, x: x, width: width)
                                occluded = true
                            } else if block.states != nil {
                                block.setState(0, localRow: lr, x: x, width: width)
                            }
                        }
                        block.hasOccludedRow[lr] = occluded
                    } else {
                        if block.states != nil {
                            for x in 0..<width { block.setState(0, localRow: lr, x: x, width: width) }
                        }
                        block.hasOccludedRow[lr] = false
                    }
                }
                sourceRow += rowCount
                destinationRow += rowCount
                remaining -= rowCount
            }
        }
    }

    /// Accumulate screen-space evidence of fixed overlays (including translucent,
    /// blurred, anti-aliased and fade-in controls) by comparing a moved viewport
    /// against previously committed canvas pixels. Whichever view is closer to
    /// the viewport edge is blamed when they disagree beyond subpixel shift and
    /// compositor jitter, and each screen row only accepts votes from distinct
    /// document rows so one static mismatch cannot confirm itself.
    func compareForOverlays(_ frame: [UInt8], sourceRows: Range<Int>, at documentY: Int,
                            frameHeight: Int, currentMask: [Bool],
                            hits: inout [UInt8], hitsRowActive: inout [Bool],
                            lastBlamedDocY: inout [Int32],
                            centerPriority: Bool,
                            newlyConfirmed: inout [Int]) {
        validate(frame, sourceRows: sourceRows, documentY: documentY)
        guard !sourceRows.isEmpty else { return }
        let diffThreshold = 10
        let decayThreshold = 5
        let subpixelMargin = 8
        let confirmHits: UInt8 = 3
        let trustedInterior = centerPriority ? Int32(0) : Int32(frameHeight / 4)
        var votedThisPass = [Bool](repeating: false, count: frameHeight)
        frame.withUnsafeBufferPointer { source in
            let srcBase = source.baseAddress!
            var sourceRow = sourceRows.lowerBound
            var destinationRow = documentY
            var remaining = sourceRows.count
            while remaining > 0 {
                let key = Self.blockIndex(for: destinationRow)
                let localRow = destinationRow - key * Self.rowsPerBlock
                let rowCount = min(remaining, Self.rowsPerBlock - localRow)
                if let block = blocks[key] {
                    block.pixels.withUnsafeBufferPointer { stored in
                        let dstBase = stored.baseAddress!
                        for row in 0..<rowCount {
                            let sy = sourceRow + row
                            let lr = localRow + row
                            let storedMargin = block.bestMargin[lr]
                            guard storedMargin >= 0 else { continue }
                            let docY = destinationRow + row
                            let oldScreenY = docY - Int(block.sourcePosition[lr])
                            if oldScreenY == sy { continue }
                            let curMargin = Int32(min(sy, frameHeight - 1 - sy))
                            let blameCurrent = curMargin <= storedMargin || curMargin < trustedInterior
                            let blameRow = blameCurrent ? sy : oldScreenY
                            guard blameRow >= 0 && blameRow < frameHeight else { continue }
                            if votedThisPass[blameRow] { continue }
                            let docY32 = Int32(clamping: docY)
                            if lastBlamedDocY[blameRow] == docY32 { continue }
                            let srcRow = srcBase.advanced(by: sy * rowBytes)
                            let dstRow = dstBase.advanced(by: lr * rowBytes)
                            if !hitsRowActive[blameRow] && memcmp(srcRow, dstRow, rowBytes) == 0 {
                                lastBlamedDocY[blameRow] = docY32
                                votedThisPass[blameRow] = true
                                continue
                            }
                            let dstAbove = lr > 0 ? dstBase.advanced(by: (lr - 1) * rowBytes) : nil
                            let dstBelow = lr + 1 < Self.rowsPerBlock ? dstBase.advanced(by: (lr + 1) * rowBytes) : nil
                            let srcAbove = sy > 0 ? srcBase.advanced(by: (sy - 1) * rowBytes) : nil
                            let srcBelow = sy + 1 < frameHeight ? srcBase.advanced(by: (sy + 1) * rowBytes) : nil
                            let blameBase = blameRow * width
                            let hasStates = block.states != nil
                            var rowStillActive = false
                            for x in 0..<width {
                                let blameIdx = blameBase + x
                                if hits[blameIdx] >= confirmHits { continue }
                                if blameCurrent && hasStates && block.state(localRow: lr, x: x, width: width) == 1 {
                                    if hits[blameIdx] > 0 { rowStillActive = true }
                                    continue
                                }
                                let p = x * 4
                                let sr = Int(srcRow[p]), sg = Int(srcRow[p + 1]), sb = Int(srcRow[p + 2])
                                let dr0 = Int(dstRow[p]), dg0 = Int(dstRow[p + 1]), db0 = Int(dstRow[p + 2])
                                let diff = max(abs(sr - dr0), max(abs(sg - dg0), abs(sb - db0)))
                                if diff > diffThreshold {
                                    // A subpixel or ±1px quantized shift along the scroll axis
                                    // stays within the adjacent rows' RGB envelope in at least
                                    // one frame; genuine fixed overlays fall outside both.
                                    var subpixelMatch = false
                                    if let dstAbove, let dstBelow {
                                        subpixelMatch =
                                            sr >= min(dr0, min(Int(dstAbove[p]), Int(dstBelow[p]))) - subpixelMargin &&
                                            sr <= max(dr0, max(Int(dstAbove[p]), Int(dstBelow[p]))) + subpixelMargin &&
                                            sg >= min(dg0, min(Int(dstAbove[p + 1]), Int(dstBelow[p + 1]))) - subpixelMargin &&
                                            sg <= max(dg0, max(Int(dstAbove[p + 1]), Int(dstBelow[p + 1]))) + subpixelMargin &&
                                            sb >= min(db0, min(Int(dstAbove[p + 2]), Int(dstBelow[p + 2]))) - subpixelMargin &&
                                            sb <= max(db0, max(Int(dstAbove[p + 2]), Int(dstBelow[p + 2]))) + subpixelMargin
                                    }
                                    if !subpixelMatch, let srcAbove, let srcBelow {
                                        let dstHasEdge: Bool
                                        if let dstAbove, let dstBelow {
                                            dstHasEdge =
                                                abs(dr0 - Int(dstAbove[p])) > 6 || abs(dr0 - Int(dstBelow[p])) > 6 ||
                                                abs(dg0 - Int(dstAbove[p + 1])) > 6 || abs(dg0 - Int(dstBelow[p + 1])) > 6 ||
                                                abs(db0 - Int(dstAbove[p + 2])) > 6 || abs(db0 - Int(dstBelow[p + 2])) > 6
                                        } else {
                                            dstHasEdge = true
                                        }
                                        if dstHasEdge {
                                            subpixelMatch =
                                                dr0 >= min(sr, min(Int(srcAbove[p]), Int(srcBelow[p]))) - subpixelMargin &&
                                                dr0 <= max(sr, max(Int(srcAbove[p]), Int(srcBelow[p]))) + subpixelMargin &&
                                                dg0 >= min(sg, min(Int(srcAbove[p + 1]), Int(srcBelow[p + 1]))) - subpixelMargin &&
                                                dg0 <= max(sg, max(Int(srcAbove[p + 1]), Int(srcBelow[p + 1]))) + subpixelMargin &&
                                                db0 >= min(sb, min(Int(srcAbove[p + 2]), Int(srcBelow[p + 2]))) - subpixelMargin &&
                                                db0 <= max(sb, max(Int(srcAbove[p + 2]), Int(srcBelow[p + 2]))) + subpixelMargin
                                        }
                                    }
                                    if subpixelMatch {
                                        if hits[blameIdx] > 0 { rowStillActive = true }
                                        continue
                                    }
                                    let nextHits = hits[blameIdx] &+ 1
                                    hits[blameIdx] = nextHits
                                    if nextHits >= confirmHits {
                                        newlyConfirmed.append(blameIdx)
                                    } else {
                                        rowStillActive = true
                                    }
                                } else if diff <= decayThreshold {
                                    let currentHits = hits[blameIdx]
                                    if currentHits > 1 {
                                        hits[blameIdx] = currentHits - 1
                                        rowStillActive = true
                                    } else if currentHits == 1 {
                                        hits[blameIdx] = 0
                                    }
                                } else if hits[blameIdx] > 0 {
                                    rowStillActive = true
                                }
                            }
                            hitsRowActive[blameRow] = rowStillActive
                            lastBlamedDocY[blameRow] = docY32
                            votedThisPass[blameRow] = true
                        }
                    }
                }
                sourceRow += rowCount
                destinationRow += rowCount
                remaining -= rowCount
            }
        }
    }

    /// Check whether a canvas pixel previously written under an overlay differs
    /// significantly from a candidate clean observation.
    func occludedPixelDiffers(_ pixel: UnsafePointer<UInt8>, x: Int, at documentY: Int, threshold: Int) -> Bool {
        let key = Self.blockIndex(for: documentY)
        guard let block = blocks[key] else { return false }
        let localRow = documentY - key * Self.rowsPerBlock
        guard block.hasOccludedRow[localRow], block.state(localRow: localRow, x: x, width: width) == 1 else {
            return false
        }
        let offset = localRow * rowBytes + x * 4
        return block.pixels.withUnsafeBufferPointer { stored in
            let p = stored.baseAddress!.advanced(by: offset)
            let d = max(abs(Int(pixel[0]) - Int(p[0])),
                        max(abs(Int(pixel[1]) - Int(p[1])), abs(Int(pixel[2]) - Int(p[2]))))
            return d > threshold
        }
    }

    /// Upgrade entering rows as they move closer to the viewport center (erasing
    /// entering-edge overlays before they are even confirmed) and clean any
    /// previously occluded or overlay-sourced pixels with unmasked observations.
    /// Never lets exiting-edge pixels overwrite cleaner interior captures.
    func updateOverlap(_ frame: [UInt8], sourceRows: Range<Int>, at documentY: Int,
                       framePosition: Int, frameHeight: Int,
                       overlayMask: [Bool], overlayMaskHasRow: [Bool],
                       centerPriority: Bool) -> Bool {
        validate(frame, sourceRows: sourceRows, documentY: documentY)
        guard !sourceRows.isEmpty else { return false }
        let position32 = Int32(clamping: framePosition)
        let safeMargin = Int32(frameHeight / 3)
        // Only refresh entire rows when the central overlap is pixel-aligned.
        // A rounded fractional translation must not repaint crisp text.
        let interior = sourceRows.clamped(to: (frameHeight / 3)..<(frameHeight - frameHeight / 3))
        let refreshBand = !centerPriority && !interior.isEmpty &&
            matches(frame, sourceRows: interior, at: documentY + interior.lowerBound - sourceRows.lowerBound)
        let trustedInterior = centerPriority ? Int32(0) : Int32(frameHeight / 4)
        var changed = false
        frame.withUnsafeBufferPointer { source in
            let srcBase = source.baseAddress!
            var sourceRow = sourceRows.lowerBound
            var destinationRow = documentY
            var remaining = sourceRows.count
            while remaining > 0 {
                let key = Self.blockIndex(for: destinationRow)
                let localRow = destinationRow - key * Self.rowsPerBlock
                let rowCount = min(remaining, Self.rowsPerBlock - localRow)
                if let block = blocks[key] {
                    block.pixels.withUnsafeMutableBufferPointer { destination in
                        let dstBase = destination.baseAddress!
                        for row in 0..<rowCount {
                            let sy = sourceRow + row
                            let lr = localRow + row
                            let docY = destinationRow + row
                            let curMargin = Int32(min(sy, frameHeight - 1 - sy))
                            let storedMargin = block.bestMargin[lr]
                            let milestoneStep = max(Int32(16), storedMargin / 2)
                            // Keep the entering vertical band coherent, including any fixed
                            // footer. As it moves inward each row is replaced in full until
                            // it reaches the trusted interior. Per-pixel mask votes alone
                            // leave stripes when the scroll step is smaller than the footer.
                            if refreshBand && storedMargin < trustedInterior && curMargin > storedMargin {
                                let src = srcBase.advanced(by: sy * rowBytes)
                                let dst = dstBase.advanced(by: lr * rowBytes)
                                if memcmp(src, dst, rowBytes) != 0 {
                                    dst.update(from: src, count: rowBytes)
                                    changed = true
                                }
                                block.bestMargin[lr] = curMargin
                                block.sourcePosition[lr] = position32
                                // The row now has a single source. Its current mask can be
                                // looked up via sourcePosition on the next observation.
                                if block.states != nil {
                                    for x in 0..<width { block.setState(0, localRow: lr, x: x, width: width) }
                                }
                                block.hasOccludedRow[lr] = false
                                continue
                            }
                            let upgradeRow = centerPriority && (storedMargin < 0 ||
                                (storedMargin < safeMargin &&
                                 (curMargin >= safeMargin || curMargin >= storedMargin + milestoneStep)))
                            let prevScreenY = docY - Int(block.sourcePosition[lr])
                            let prevHasMask = !overlayMask.isEmpty && prevScreenY >= 0 && prevScreenY < frameHeight &&
                                (overlayMaskHasRow.isEmpty || overlayMaskHasRow[prevScreenY])
                            let rowMayNeedClean = block.hasOccludedRow[lr] || prevHasMask
                            if !upgradeRow && !rowMayNeedClean { continue }

                            let srcRow = srcBase.advanced(by: sy * rowBytes)
                            let dstRow = dstBase.advanced(by: lr * rowBytes)
                            let curHasMask = !overlayMask.isEmpty && (overlayMaskHasRow.isEmpty || overlayMaskHasRow[sy])

                            if upgradeRow {
                                if !curHasMask {
                                    if memcmp(dstRow, srcRow, rowBytes) != 0 {
                                        // Only replace a previously committed row when it shows a
                                        // genuine non-subpixel difference (such as an entering-edge
                                        // overlay clearing out), never for mid-animation subpixel blur.
                                        let dstAbove = lr > 0 ? dstBase.advanced(by: (lr - 1) * rowBytes) : nil
                                        let dstBelow = lr + 1 < Self.rowsPerBlock ? dstBase.advanced(by: (lr + 1) * rowBytes) : nil
                                        let srcAbove = sy > 0 ? srcBase.advanced(by: (sy - 1) * rowBytes) : nil
                                        let srcBelow = sy + 1 < frameHeight ? srcBase.advanced(by: (sy + 1) * rowBytes) : nil
                                        var realDiff = block.hasOccludedRow[lr] || prevHasMask
                                        if !realDiff {
                                            for x in 0..<width {
                                                let p = x * 4
                                                let sr = Int(srcRow[p]), sg = Int(srcRow[p + 1]), sb = Int(srcRow[p + 2])
                                                let dr0 = Int(dstRow[p]), dg0 = Int(dstRow[p + 1]), db0 = Int(dstRow[p + 2])
                                                if max(abs(sr - dr0), max(abs(sg - dg0), abs(sb - db0))) <= 10 { continue }
                                                var subpixel = false
                                                if let dstAbove, let dstBelow {
                                                    subpixel =
                                                        sr >= min(dr0, min(Int(dstAbove[p]), Int(dstBelow[p]))) - 8 &&
                                                        sr <= max(dr0, max(Int(dstAbove[p]), Int(dstBelow[p]))) + 8 &&
                                                        sg >= min(dg0, min(Int(dstAbove[p + 1]), Int(dstBelow[p + 1]))) - 8 &&
                                                        sg <= max(dg0, max(Int(dstAbove[p + 1]), Int(dstBelow[p + 1]))) + 8 &&
                                                        sb >= min(db0, min(Int(dstAbove[p + 2]), Int(dstBelow[p + 2]))) - 8 &&
                                                        sb <= max(db0, max(Int(dstAbove[p + 2]), Int(dstBelow[p + 2]))) + 8
                                                }
                                                if !subpixel, let srcAbove, let srcBelow {
                                                    subpixel =
                                                        dr0 >= min(sr, min(Int(srcAbove[p]), Int(srcBelow[p]))) - 8 &&
                                                        dr0 <= max(sr, max(Int(srcAbove[p]), Int(srcBelow[p]))) + 8 &&
                                                        dg0 >= min(sg, min(Int(srcAbove[p + 1]), Int(srcBelow[p + 1]))) - 8 &&
                                                        dg0 <= max(sg, max(Int(srcAbove[p + 1]), Int(srcBelow[p + 1]))) + 8 &&
                                                        db0 >= min(sb, min(Int(srcAbove[p + 2]), Int(srcBelow[p + 2]))) - 8 &&
                                                        db0 <= max(sb, max(Int(srcAbove[p + 2]), Int(srcBelow[p + 2]))) + 8
                                                }
                                                if !subpixel { realDiff = true; break }
                                            }
                                        }
                                        if realDiff {
                                            dstRow.update(from: srcRow, count: rowBytes)
                                            changed = true
                                            if block.states != nil {
                                                for x in 0..<width { block.setState(0, localRow: lr, x: x, width: width) }
                                            }
                                            block.hasOccludedRow[lr] = false
                                            block.bestMargin[lr] = min(curMargin, safeMargin)
                                            block.sourcePosition[lr] = position32
                                        } else {
                                            block.bestMargin[lr] = min(curMargin, safeMargin)
                                        }
                                    } else {
                                        if block.states != nil {
                                            for x in 0..<width { block.setState(0, localRow: lr, x: x, width: width) }
                                        }
                                        block.hasOccludedRow[lr] = false
                                        block.bestMargin[lr] = min(curMargin, safeMargin)
                                        block.sourcePosition[lr] = position32
                                    }
                                } else {
                                    let curMaskBase = sy * width
                                    var stillOccluded = false
                                    for x in 0..<width {
                                        if overlayMask[curMaskBase + x] {
                                            let st = block.state(localRow: lr, x: x, width: width)
                                            if st == 1 {
                                                stillOccluded = true
                                            } else if prevHasMask && st == 0 && overlayMask[prevScreenY * width + x] {
                                                block.setState(1, localRow: lr, x: x, width: width)
                                                stillOccluded = true
                                            } else {
                                                // Preserved from an earlier clean frame; detach from new sourcePosition.
                                                block.setState(2, localRow: lr, x: x, width: width)
                                            }
                                        } else {
                                            let p = x * 4
                                            if dstRow[p] != srcRow[p] || dstRow[p + 1] != srcRow[p + 1] ||
                                               dstRow[p + 2] != srcRow[p + 2] || dstRow[p + 3] != srcRow[p + 3] {
                                                dstRow.advanced(by: p).update(from: srcRow.advanced(by: p), count: 4)
                                                changed = true
                                            }
                                            if block.states != nil {
                                                block.setState(0, localRow: lr, x: x, width: width)
                                            }
                                        }
                                    }
                                    block.hasOccludedRow[lr] = stillOccluded
                                    block.bestMargin[lr] = min(curMargin, safeMargin)
                                    block.sourcePosition[lr] = position32
                                }
                            } else {
                                // Only replace pixels that were occluded or came from a now-confirmed overlay.
                                let curMaskBase = sy * width
                                let prevMaskBase = prevScreenY * width
                                var stillOccluded = false
                                for x in 0..<width {
                                    let st = block.state(localRow: lr, x: x, width: width)
                                    let needsClean = (st == 1) || (st == 0 && prevHasMask && overlayMask[prevMaskBase + x])
                                    if !needsClean { continue }
                                    if curHasMask && overlayMask[curMaskBase + x] {
                                        if st == 0 { block.setState(1, localRow: lr, x: x, width: width) }
                                        stillOccluded = true
                                        continue
                                    }
                                    let p = x * 4
                                    if dstRow[p] != srcRow[p] || dstRow[p + 1] != srcRow[p + 1] ||
                                       dstRow[p + 2] != srcRow[p + 2] || dstRow[p + 3] != srcRow[p + 3] {
                                        dstRow.advanced(by: p).update(from: srcRow.advanced(by: p), count: 4)
                                        changed = true
                                    }
                                    if curMargin >= trustedInterior {
                                        block.setState(2, localRow: lr, x: x, width: width)
                                    } else {
                                        block.setState(1, localRow: lr, x: x, width: width)
                                        stillOccluded = true
                                    }
                                }
                                block.hasOccludedRow[lr] = stillOccluded
                            }
                        }
                    }
                }
                sourceRow += rowCount
                destinationRow += rowCount
                remaining -= rowCount
            }
        }
        return changed
    }

    /// The first source row is placed at documentY. Negative document rows are
    /// ordinary coordinates; rows outside the replaced interval are preserved.
    func replace(_ frame: [UInt8], sourceRows: Range<Int>, at documentY: Int, excluding mask: [Bool] = []) {
        validate(frame, sourceRows: sourceRows, documentY: documentY)
        guard !sourceRows.isEmpty else { return }
        frame.withUnsafeBufferPointer { source in
            var sourceRow = sourceRows.lowerBound
            var destinationRow = documentY
            var remaining = sourceRows.count
            while remaining > 0 {
                let key = Self.blockIndex(for: destinationRow)
                let localRow = destinationRow - key * Self.rowsPerBlock
                let rowCount = min(remaining, Self.rowsPerBlock - localRow)
                let block: Block
                if let existing = blocks[key] {
                    block = existing
                } else {
                    block = Block(byteCount: blockBytes)
                    blocks[key] = block
                }
                block.pixels.withUnsafeMutableBufferPointer { destination in
                    if mask.isEmpty {
                        destination.baseAddress!.advanced(by: localRow * rowBytes).update(
                            from: source.baseAddress!.advanced(by: sourceRow * rowBytes), count: rowCount * rowBytes)
                    } else {
                        for row in 0..<rowCount { for x in 0..<width where !mask[(sourceRow+row)*width+x] {
                            destination.baseAddress!.advanced(by: (localRow+row)*rowBytes+x*4).update(
                                from: source.baseAddress!.advanced(by: (sourceRow+row)*rowBytes+x*4), count: 4)
                        }}
                    }
                }
                sourceRow += rowCount
                destinationRow += rowCount
                remaining -= rowCount
            }
        }
    }

    /// Compare only the requested viewport, without flattening the long image.
    func matches(_ frame: [UInt8], sourceRows: Range<Int>, at documentY: Int, excluding mask: [Bool] = []) -> Bool {
        validate(frame, sourceRows: sourceRows, documentY: documentY)
        guard !sourceRows.isEmpty else { return true }
        return frame.withUnsafeBufferPointer { source in
            var sourceRow = sourceRows.lowerBound
            var destinationRow = documentY
            var remaining = sourceRows.count
            while remaining > 0 {
                let key = Self.blockIndex(for: destinationRow)
                let localRow = destinationRow - key * Self.rowsPerBlock
                let rowCount = min(remaining, Self.rowsPerBlock - localRow)
                let count = rowCount * rowBytes
                let input = source.baseAddress!.advanced(by: sourceRow * rowBytes)
                if let block = blocks[key] {
                    let equal = block.pixels.withUnsafeBufferPointer { stored in
                        if mask.isEmpty {
                            return memcmp(stored.baseAddress!.advanced(by: localRow * rowBytes), input, count) == 0
                        }
                        let dstBase = stored.baseAddress!
                        for row in 0..<rowCount {
                            let sy = sourceRow + row
                            let dstRow = dstBase.advanced(by: (localRow + row) * rowBytes)
                            let srcRow = source.baseAddress!.advanced(by: sy * rowBytes)
                            let maskBase = sy * width
                            for x in 0..<width where !mask[maskBase + x] {
                                let p = x * 4
                                if dstRow[p] != srcRow[p] || dstRow[p + 1] != srcRow[p + 1] ||
                                   dstRow[p + 2] != srcRow[p + 2] || dstRow[p + 3] != srcRow[p + 3] {
                                    return false
                                }
                            }
                        }
                        return true
                    }
                    if !equal { return false }
                } else if mask.isEmpty {
                    for i in 0..<count where input[i] != 0 { return false }
                } else {
                    for row in 0..<rowCount {
                        let sy = sourceRow + row
                        let srcRow = source.baseAddress!.advanced(by: sy * rowBytes)
                        let maskBase = sy * width
                        for x in 0..<width where !mask[maskBase + x] {
                            let p = x * 4
                            if srcRow[p] != 0 || srcRow[p + 1] != 0 || srcRow[p + 2] != 0 || srcRow[p + 3] != 0 {
                                return false
                            }
                        }
                    }
                }
                sourceRow += rowCount
                destinationRow += rowCount
                remaining -= rowCount
            }
            return true
        }
    }

    /// Export exactly this covered interval. Unwritten rows are transparent zero.
    /// Flattening happens for export, not on each captured frame or preview.
    func snapshot(origin: Int, height: Int) -> [UInt8] {
        validateInterval(origin: origin, height: height)
        guard height > 0 else { return [] }
        var output = [UInt8](repeating: 0, count: height * rowBytes)
        output.withUnsafeMutableBufferPointer { destination in
            var outputRow = 0
            while outputRow < height {
                let documentRow = origin + outputRow
                let key = Self.blockIndex(for: documentRow)
                let localRow = documentRow - key * Self.rowsPerBlock
                let rowCount = min(height - outputRow, Self.rowsPerBlock - localRow)
                if let block = blocks[key] {
                    block.pixels.withUnsafeBufferPointer { source in
                        destination.baseAddress!.advanced(by: outputRow * rowBytes).update(
                            from: source.baseAddress!.advanced(by: localRow * rowBytes),
                            count: rowCount * rowBytes)
                    }
                }
                outputRow += rowCount
            }
        }
        return output
    }

    func preview(origin: Int, height: Int, maxWidth: Int = 320, maxHeight: Int = 900)
        -> ([UInt8], Int, Int) {
        validateInterval(origin: origin, height: height)
        return freeze().preview(origin: origin, height: height, maxWidth: maxWidth, maxHeight: maxHeight)
    }

    func composite(context: [UInt8], frameWidth: Int, frameHeight: Int, region: ScrollFrameRegion,
                   origin: Int, height: Int, previewSize: (width: Int, height: Int)? = nil) -> ([UInt8], Int, Int, Int) {
        validateInterval(origin: origin, height: height)
        return freeze().composite(context: context, frameWidth: frameWidth, frameHeight: frameHeight,
            region: region, origin: origin, height: height, previewSize: previewSize)
    }

    // Snapshot just the array references while holding the stitcher's lock.
    // Mutable block objects never escape. A writer copies only a changed tile.
    func freeze() -> Raster {
        Raster(width: width, blocks: blocks.mapValues { $0.pixels })
    }

    struct Raster: Sendable {
        let width: Int
        fileprivate let blocks: [Int: [UInt8]]

        func preview(origin: Int, height: Int, maxWidth: Int, maxHeight: Int,
                     follow: Bool = false) -> ([UInt8], Int, Int) {
            ScrollCanvas.render(width: width, height: height, previewSize: (maxWidth, maxHeight), follow: follow) { y, emit in
                withRow(at: origin + y) { emit(0, width, $0) }
            }
        }

        // Render a verified stationary pane once. Beyond its actual height
        // extend only a sampled blank background row, never glyph fragments.
        func withSidebar(_ side: ScrollCanvas.Sidebar, context: [UInt8], origin: Int, height: Int,
                         size: (Int, Int)?, follow: Bool) -> ([UInt8], Int, Int) {
            let body = side.moving
            let frameHeight = context.count / (4 * width)
            return context.withUnsafeBufferPointer { buffer in
                ScrollCanvas.render(width: width, height: height, previewSize: size, follow: follow) { y, emit in
                    let doc = y + origin
                    let row = buffer.baseAddress! + (doc >= 0 && doc < frameHeight ? doc : side.blankRow) * width * 4
                    if body.lowerBound > 0 { emit(0, body.lowerBound, row) }
                    withRow(at: doc) { emit(body.lowerBound, body.count, $0 + body.lowerBound * 4) }
                    if body.upperBound < width { emit(body.upperBound, width - body.upperBound, row + body.upperBound * 4) }
                }
            }
        }

        /// Both export and preview consume the same spans, including fixed
        /// margins only where captured. Tail sampling uses full image coordinates.
        func composite(context: [UInt8], frameWidth: Int, frameHeight: Int, region: ScrollFrameRegion,
                       origin: Int, height: Int, previewSize: (width: Int, height: Int)? = nil,
                       follow: Bool = false) -> ([UInt8], Int, Int, Int) {
            precondition(region.width == width && region.x >= 0 && region.maxX <= frameWidth)
            precondition(region.height >= 0 && region.y >= 0 && region.maxY <= frameHeight)
            precondition(context.count == frameWidth * frameHeight * 4)
            let outputHeight = frameHeight - region.height + height
            let result = context.withUnsafeBufferPointer { background in
                ScrollCanvas.render(width: frameWidth, height: outputHeight, previewSize: previewSize, follow: follow) { y, emit in
                    if y < region.y || y >= region.y + height {
                        let backgroundY = y < region.y ? y : y - height + region.height
                        emit(0, frameWidth, background.baseAddress! + backgroundY * frameWidth * 4)
                        return
                    }
                    let documentY = origin + (y - region.y)
                    if (0..<region.height).contains(documentY) {
                        let row = background.baseAddress! + (region.y + documentY) * frameWidth * 4
                        if region.x > 0 { emit(0, region.x, row) }
                        if region.maxX < frameWidth { emit(region.maxX, frameWidth - region.maxX, row + region.maxX * 4) }
                    }
                    withRow(at: documentY) { emit(region.x, width, $0) }
                }
            }
            return (result.0, result.1, result.2, outputHeight)
        }

        private func withRow(at y: Int, _ body: (UnsafePointer<UInt8>) -> Void) {
            let key = ScrollCanvas.blockIndex(for: y)
            guard let bytes = blocks[key] else { return }
            let offset = (y - key * ScrollCanvas.rowsPerBlock) * width * 4
            bytes.withUnsafeBufferPointer { body($0.baseAddress! + offset) }
        }
    }

    /// Read a row as nonoverlapping RGBA spans (x, pixel count, source bytes).
    private typealias Span = (Int, Int, UnsafePointer<UInt8>) -> Void

    private static func render(width: Int, height: Int, previewSize: (width: Int, height: Int)?,
                               follow: Bool = false, readRow: (Int, Span) -> Void) -> ([UInt8], Int, Int) {
        let limit = previewSize ?? (width, height)
        if previewSize != nil { precondition(limit.width > 0 && limit.height > 0) }
        guard height > 0 else { return ([], 0, 0) }
        let w: Int, h: Int
        if follow {
            w = min(width, limit.width)
            h = min(limit.height, max(1, height * w / width))
        } else if width <= limit.width && height <= limit.height {
            (w, h) = (width, height)
        } else if Double(limit.width) / Double(width) <= Double(limit.height) / Double(height) {
            (w, h) = (limit.width, max(1, height * limit.width / width))
        } else {
            (w, h) = (max(1, width * limit.height / height), limit.height)
        }
        // A fixed sampling ratio keeps rows stationary while growing. Once
        // full, pin the last sample to the newest row. No offscreen rows are read.
        let span = follow ? min(width, height * w) : height
        let units = follow ? w : h
        let start = follow && h == limit.height ? max(0, height * units - h * span) : 0
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        pixels.withUnsafeMutableBufferPointer { bytes in
            let output = bytes.baseAddress!
            if w == width && h == height {
                for y in 0..<height {
                    readRow(y) { x, count, source in
                        (output + (y * width + x) * 4).update(from: source, count: count * 4)
                    }
                }
                return
            }

            // Integrate premultiplied RGBA on one grid across all tile edges.
            // A channel accumulates at most 255 * area + floor(area / 2)
            // including rounding. Thus 24 bits of area fit in 32-bit lanes.
            let area = width * span
            func sample<T: SIMDScalar & FixedWidthInteger & UnsignedInteger>(using _: T.Type) {
                let divisor = T(area)
                var sums = [SIMD4<T>](repeating: .zero, count: width)
                for y in 0..<h {
                    sums.withUnsafeMutableBufferPointer { columns in
                        columns.update(repeating: .zero)
                        let top = start + y * span, bottom = top + span
                        for sy in (top / units)...((bottom - 1) / units) {
                            let weight = T(min(bottom, (sy + 1) * units) - max(top, sy * units))
                            readRow(sy) { x, count, source in
                                let row = UnsafeRawPointer(source)
                                let column = columns.baseAddress! + x
                                for i in 0..<count {
                                    let rgba = row.loadUnaligned(fromByteOffset: i * 4, as: SIMD4<UInt8>.self)
                                    column[i] &+= SIMD4<T>(truncatingIfNeeded: rgba) &* weight
                                }
                            }
                        }
                        for x in 0..<w {
                            let left = x * width, right = left + width
                            var sum = SIMD4<T>.zero
                            for sx in (left / w)...((right - 1) / w) {
                                let weight = T(min(right, (sx + 1) * w) - max(left, sx * w))
                                sum &+= columns[sx] &* weight
                            }
                            let rounded = (sum &+ (divisor / 2)) / divisor
                            let rgba = SIMD4<UInt8>(truncatingIfNeeded: rounded)
                            UnsafeMutableRawPointer(output).storeBytes(of: rgba, toByteOffset: (y * w + x) * 4, as: SIMD4<UInt8>.self)
                        }
                    }
                }
            }
            if area <= (1 << 24) { sample(using: UInt32.self) }
            else { sample(using: UInt64.self) }
        }
        return (pixels, w, h)
    }

    private func validate(_ frame: [UInt8], sourceRows: Range<Int>, documentY: Int) {
        precondition(sourceRows.lowerBound >= 0 && sourceRows.upperBound <= frame.count / rowBytes)
        precondition(frame.count % rowBytes == 0)
        precondition(!documentY.addingReportingOverflow(sourceRows.count).overflow)
    }

    private func validateInterval(origin: Int, height: Int) {
        precondition(height >= 0 && height <= Int.max / rowBytes)
        precondition(!origin.addingReportingOverflow(height).overflow)
    }

    private static func blockIndex(for row: Int) -> Int {
        // Swift integer division truncates toward zero. Floor division is needed
        // so rows -128...-1 share block -1 and never map into the initial block.
        row >= 0 ? row / rowsPerBlock : (row + 1) / rowsPerBlock - 1
    }
}
