import Foundation

/// Accessed under ScrollStitcher's lock. Each committed page occupies one
/// image in the transposed canvas. Transitions never touch the canvas.
final class CarouselPages {
    private let width: Int
    private var pageWidth: Int
    private var offsets = [0: 0]
    private var end: Int
    var count: Int { signatures.count }
    private var lastViewport = [UInt8]()
    private let height: Int
    private let observer: ScrollObserver?
    private(set) var canvas: ScrollCanvas
    private var signatures = [Int: [UInt8]]()
    private var current = 0
    private var first = 0
    private var frames = 0
    private var reference: [UInt8]
    private var pending: (pixels: [UInt8], signature: [UInt8], since: TimeInterval)?
    private var rejected: [UInt8]?
    private var direction: Int?
    private var hint: (step: Int, time: TimeInterval)?
    static let settleTime = 0.16

    init(_ pixels: [UInt8], width: Int, height: Int, observer: ScrollObserver?) {
        self.width = width
        pageWidth = width
        end = width
        self.height = height
        self.observer = observer
        reference = ScrollPixels.transpose(pixels, width: width, height: height)
        canvas = ScrollCanvas(width: height, pixels: reference, height: width)
        lastViewport = sample(pixels)
        signatures[0] = lastViewport
    }

    var state: ScrollTrackingState {
        ScrollTrackingState(frames: frames, position: offsets[current]!, origin: offsets[first]!,
            height: height, reason: 1, width: end - offsets[first]!, isHorizontal: true)
    }

    func indicateDirection(previous: Bool) {
        hint = (previous ? -1 : 1, ProcessInfo.processInfo.systemUptime)
    }

    // Ignore the outside edge where hover controls appear. Use all RGB
    // channels so equally bright pages of different colours remain distinct.
    private func sample(_ pixels: [UInt8], strideWidth: Int? = nil, offset: Int = 0) -> [UInt8] {
        let width = strideWidth ?? self.width
        var result = [UInt8]()
        for y in stride(from: height / 24, to: height - height / 24, by: max(1, height / 96)) {
            for x in stride(from: width / 16, to: width - width / 16, by: max(1, width / 96)) {
                let i = (y * width + x + offset) * 4
                result.append(pixels[i])
                result.append(pixels[i+1])
                result.append(pixels[i+2])
            }
        }
        return result
    }

    private func same(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var changed = 0
        for i in a.indices where abs(Int(a[i]) - Int(b[i])) > 12 {
            changed += 1
            if changed > a.count / 200 { return false }
        }
        return true
    }

    // Inline galleries often snap the first card to the left and the last
    // to the right. Locate narrow, solid gutters with contrast on BOTH sides.
    // Ignore text columns, edge controls and a few rounded corner pixels.
    static func panels(_ pixels: [UInt8], width: Int, height: Int) -> [Range<Int>] {
        guard width >= 96, height >= 64 else { return [0..<width] }
        var edges = [Int]()
        let rows = Array(stride(from: height / 10, to: height - height / 10, by: max(1, height / 48)))
        for x in 1..<width {
            var hits = 0
            for y in rows {
                let i = (y * width + x) * 4
                if abs(Int(pixels[i]) - Int(pixels[i-4])) > 56 { hits += 1 }
            }
            if hits * 4 >= rows.count * 3 { edges.append(x) }
        }
        var result = [Range<Int>]()
        var start = 0
        for (left, right) in zip(edges, edges.dropFirst()) {
            guard left - start >= width / 12, width - right >= width / 12,
                  (2...max(4, width / 24)).contains(right - left) else { continue }
            let mid = (left + right) / 2
            let base = Int(pixels[(height / 2 * width + mid) * 4])
            var hits = 0
            for y in rows {
                let row = y * width
                let a = Int(pixels[(row + left - 1) * 4]) - base
                let b = Int(pixels[(row + right) * 4]) - base
                if abs(Int(pixels[(row + mid) * 4]) - base) < 12,
                   (a > 56 && b > 56) || (a < -56 && b < -56) { hits += 1 }
            }
            guard hits * 4 >= rows.count * 3 else { continue }
            result.append(start..<left)
            start = right
        }
        result.append(start..<width)
        return result
    }

    private func card(_ pixels: [UInt8], region: Range<Int>) -> [UInt8] {
        ScrollFrameRegion(x: region.lowerBound, y: 0, width: region.count, height: height).crop(pixels, frameWidth: width)
    }

    func append(_ pixels: [UInt8], now: TimeInterval) -> ScrollAppendResult {
        frames += 1
        let signature = sample(pixels)
        if frames == 1 {
            let firstCard = Self.panels(pixels, width: width, height: height).max { $0.count < $1.count }!
            pageWidth = firstCard.count
            end = pageWidth
            let image = card(pixels, region: firstCard)
            reference = ScrollPixels.transpose(image, width: pageWidth, height: height)
            canvas = ScrollCanvas(width: height, pixels: reference, height: pageWidth)
            lastViewport = signature
            signatures[0] = sample(image, strideWidth: pageWidth)
            record()
            return .rebased
        }
        if let rejected, same(signature, rejected) { return .unchanged }
        rejected = nil
        if same(signature, lastViewport) {
            pending = nil
            direction = nil
            return .unchanged
        }
        if let pending, same(signature, pending.signature) {
            // The last few pixels of a smooth snap can move only the gutter,
            // below the signature threshold. Keep the latest raster.
            self.pending = (pixels, signature, pending.since)
            return settle(now: now)
        }
        if direction == nil && pageWidth == width {
            let shift = displacement(pixels)
            if shift != Int32.min && shift != 0 { direction = shift < 0 ? -1 : 1 }
        }
        pending = (pixels, signature, now)
        return .unchanged
    }

    private func displacement(_ pixels: [UInt8]) -> Int32 {
        let rotated = ScrollPixels.transpose(pixels, width: width, height: height)
        return ScrollPixels.estimate(reference, rotated, width: height, height: width, phase: nil).displacement
    }

    func settle(now: TimeInterval) -> ScrollAppendResult {
        guard let candidate = pending, now - candidate.since >= Self.settleTime else { return .unchanged }
        pending = nil
        let regions = Self.panels(candidate.pixels, width: width, height: height)
        // In a row the centre image may have a different aspect ratio.
        // A single-image selection must never silently become a pair of fragments.
        var region = regions.max { $0.count < $1.count }!
        guard pageWidth == width ? regions.count == 1 :
                regions.count > 1 && region.count * 5 >= pageWidth * 4 else {
            direction = nil
            hint = nil
            rejected = candidate.signature
            return .noOverlap
        }
        if abs(region.count - pageWidth) <= 3 {
            let left = min(region.lowerBound, width - pageWidth)
            region = left..<(left + pageWidth)
        }
        let image = card(candidate.pixels, region: region)
        let signature = sample(image, strideWidth: region.count)
        // A blank loading screen or a swipe held part way across is not a page.
        let base = Array(signature.prefix(3))
        guard signature.indices.contains(where: { abs(Int(signature[$0]) - Int(base[$0 % 3])) > 12 }) else {
            return .unchanged
        }
        var known = signatures.first { same(signature, $0.value) }?.key
        if known == nil, pageWidth != width, region.count >= 64 {
            // Chrome can round the same snap point to adjacent backing pixels.
            for dx in [-1, 1, -2, 2, -3, 3] {
                let shifted = sample(image, strideWidth: region.count, offset: dx)
                known = signatures.first { same(shifted, $0.value) }?.key
                if known != nil { break }
            }
        }
        if known == nil && pageWidth == width {
            let shift = displacement(candidate.pixels)
            if shift != Int32.min && shift != 0 { return .unchanged }
        }
        let step = hint.flatMap { now - $0.time < 2 ? $0.step : nil } ?? direction ?? 1
        direction = nil
        hint = nil
        let rotated = ScrollPixels.transpose(image, width: region.count, height: height)
        if let known {
            current = known
        } else {
            let length = state.width + region.count
            guard length <= 30_000, length * height * 4 <= 256 * 1024 * 1024 else { return .limitReached }
            let offset = step < 0 ? offsets[first]! - region.count : end
            end = max(end, offset + region.count)
            current = step < 0 ? first - 1 : first + signatures.count
            offsets[current] = offset
            first = min(first, current)
            signatures[current] = signature
            canvas.write(rotated, sourceRows: 0..<region.count, at: offset,
                         framePosition: offset, frameHeight: region.count)
        }
        lastViewport = candidate.signature
        reference = rotated
        record()
        return .stitched(height)
    }

    private func record() {
        observer?.record("carousel_page", ["page": current - first + 1, "count": signatures.count,
                                          "width": state.width, "height": height])
    }
}
