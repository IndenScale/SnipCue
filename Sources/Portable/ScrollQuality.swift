import Foundation

enum ScrollQuality {

    // Require a continuous separator, stationary textured content on its
    // outer side, and a genuinely empty row suitable for extending the margin.
    static func sidebar(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int) -> ScrollCanvas.Sidebar? {
        guard width >= 320, height >= 160 else { return nil }
        let samples = stride(from: 10, to: height-10, by: max(1, height/64))
        for x in 48..<(width-48) {
            let i = (height/2 * width + x) * 4 + 1
            let edge = Int(a[i])
            let left = x < width/2
            let near = left ? 1 : -1
            if abs(edge - Int(a[i+4*near])) < 18 { continue }
            guard samples.allSatisfy({ y in
                let j = (y*width+x)*4+1
                return abs(Int(a[j])-edge) <= 3 && abs(Int(b[j])-edge) <= 3 &&
                    abs(Int(a[j+near*4])-edge) > 12
            }) else { continue }
            let outer = left ? 8..<(x-6) : (x+6)..<(width-8)
            var changes = 0, texture = 0, count = 0
            for y in samples {
                for col in stride(from: outer.lowerBound, to: outer.upperBound, by: max(1, outer.count/80)) {
                    let j = (y*width+col)*4+1
                    if abs(Int(a[j])-Int(b[j])) > 12 { changes += 1 }
                    if abs(Int(a[j])-Int(a[j+width*4])) > 12 { texture += 1 }
                    count += 1
                }
            }
            guard changes * 200 < count, texture >= 16 else { continue }
            let margin = left ? 0..<(x-6) : (x+6)..<width
            for y in 8..<(height-8) {
                let start = (y*width + margin.lowerBound)*4
                if margin.allSatisfy({ col in
                    let j = (y*width+col)*4
                    return (0..<4).allSatisfy { abs(Int(a[j+$0])-Int(a[start+$0])) <= 3 }
                }) {
                    return ScrollCanvas.Sidebar(moving: left ? (x+1)..<width : 0..<x, blankRow: y)
                }
            }
        }
        return nil
    }

    static func changedAcrossBands(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int) -> Bool {
        guard width >= 256, height >= 160 else { return false }
        var active = 0
        for band in 0..<6 {
            var changes = 0
            for y in stride(from: 0, to: height, by: max(1, height / 64)) {
                for x in stride(from: band * width / 6, to: (band+1) * width / 6, by: max(1, width / 96)) {
                    let i = (y * width + x) * 4
                    if abs(Int(a[i+1]) - Int(b[i+1])) > 24 { changes += 1 }
                }
            }
            if changes >= 12 { active += 1 }
        }
        return active >= 3
    }

    // Independent votes from six disjoint strips, avoiding sticky toolbars
    // and the bottom edge where new content is often still loading.
    static func consensus(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int) -> ScrollPixels.Estimate? {
        guard width >= 256, height >= 160 else { return nil }
        var votes = [Int32: Int]()
        var best: ScrollPixels.Estimate?
        var sparse = false
        for index in 0..<6 {
            let inset = min(8, width / 64)
            let band = ScrollFrameRegion(x: index * width / 6 + inset, y: height / 10,
                                         width: width / 6 - 2 * inset, height: height * 7 / 10)
            let match = ScrollPixels.estimate(band.crop(a, frameWidth: width), band.crop(b, frameWidth: width),
                                              width: band.width, height: band.height, phase: nil)
            let d = match.displacement
            if match.reason == 3 { sparse = true }
            if d == 0 {
                votes[0, default: 0] += 1
            } else if d != Int32.min, abs(Int(d)) <= height / 2,
                      match.quality >= 0.95, match.agreeing_rows >= 16 {
                votes[d, default: 0] += 1
                if votes[d] == 4 { return match }
                if votes[d] == 3 { best = match }
            }
            if (votes.values.max() ?? 0) + 5 - index < 3 { return nil }
        }
        // Only relax the majority for blank gutters. Never break a tie
        // between two moving panes or a stationary and a moving half.
        guard sparse, let best, votes[0, default: 0] < 3,
              votes.keys.allSatisfy({ $0 == 0 || $0 == best.displacement }) else { return nil }
        return best
    }

    // Compare sampled overlap beside each new seam. Do not call a blank
    // or low-contrast margin a mismatch on the strength of a few pixels.
    static func badJoin(_ a: [UInt8], _ b: [UInt8], width: Int, height: Int, step: Int, join: Int) -> Bool {
        let overlap = height - abs(step)
        if overlap < min(12, height / 8) { return true }
        var checked = 0, different = 0
        for y in max(0, join - 12)..<min(height, join + 12) where (0..<height).contains(y + step) {
            for x in stride(from: 0, to: width, by: max(1, width / 96)) {
                let i = (y * width + x) * 4, j = i + step * width * 4
                checked += 1
                if (0..<3).contains(where: { abs(Int(a[j+$0]) - Int(b[i+$0])) > 42 }) { different += 1 }
            }
        }
        return checked >= 64 && different * 2 > checked
    }

    static func inspect(_ pixels: [UInt8], width: Int, height: Int, horizontal: Bool,
                        region: ScrollFrameRegion, suspectJoin: Bool) -> String? {
        let cross = horizontal ? height : width, length = horizontal ? width : height
        guard pixels.count == width * height * 4, region.maxX <= cross else { return "图像尺寸异常" }
        // Fixed context is deliberately drawn only once. Inspect the moving
        // strip separately, and flag disproportionately wide empty margins.
        var rows = [UInt64]()
        var empty = 0
        for y in 0..<length {
            var hash: UInt64 = 5381
            var gap = 0
            for x in stride(from: region.x, to: region.maxX, by: max(1, region.width / 128)) {
                let i = (horizontal ? x * width + y : y * width + x) * 4
                if pixels[i+3] == 0 { gap += 1 } else { gap = 0 }
                if gap >= 8 { return "画面可能有透明缺口" }
                hash = hash &* 33 &+ UInt64(pixels[i]) &* 65536 &+ UInt64(pixels[i+1]) &* 256 &+ UInt64(pixels[i+2])
            }
            rows.append(hash)
            if region.width * 2 < cross {
                let x = region.x > cross - region.maxX ? 0 : cross - 1
                if pixels[(horizontal ? x * width + y : y * width + x) * 4 + 3] == 0 { empty += 1 }
            }
        }
        if empty > 8 { return "固定区域过宽，长图可能有空白" }
        if suspectJoin { return "滚动位移过大或接缝不一致" }
        // Look for adjacent copies with varied scanlines. Repeated solid
        // backgrounds and ruled paper should not trigger a warning.
        var last = [UInt64: Int]()
        for i in rows.indices {
            let previous = last.updateValue(i, forKey: rows[i])
            guard let j = previous, i - j >= 24, i - j <= 512, i + (i-j) <= length,
                  rows[j..<i].elementsEqual(rows[i..<(i+i-j)]),
                  Set(rows[j..<i]).count >= 16 else { continue }
            return "检测到疑似重复内容"
        }
        return nil
    }
}
