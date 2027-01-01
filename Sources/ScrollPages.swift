import AppKit

enum CaptureFinish: Equatable {
    case standard, saveAs, pages(horizontal: Bool)
}

enum ScrollPages {
    static func items(_ pixels: [UInt8], width: Int, height: Int, horizontal: Bool) -> [NSPasteboardItem]? {
        guard let image = CaptureService.cgImage(pixels, width: width, height: height) else { return nil }
        let length = horizontal ? width : height
        let breadth = horizontal ? height : width
        // A quiet strip has few contrasting edges across the scroll axis.
        func activity(_ line: Int) -> Int {
            var score = 0
            let step = max(1, breadth / 768)
            let strideBytes = (horizontal ? width : 1) * 4 * step
            var i = (horizontal ? line : line * width) * 4
            for _ in stride(from: step, to: breadth, by: step) {
                let j = i + strideBytes
                for c in 0..<3 {
                    score += min(64, abs(Int(pixels[i+c]) - Int(pixels[j+c])))
                }
                i = j
            }
            return score
        }
        var items: [NSPasteboardItem] = []
        var start = 0
        while start < length {
            var end = length
            if length - start > 2304 {
                // Balance the final pair instead of leaving a narrow last page.
                let target = start + min(2048, (length - start + 80) / 2)
                let radius = 160
                let scores = ((target-radius-2)...(target+radius+2)).map(activity)
                var best = Int.max
                for offset in 0...(2 * radius) {
                    let cost = scores[offset...offset+4].reduce(0, +) + abs(offset - radius)
                    if cost < best {
                        best = cost
                        end = target + offset - radius
                    }
                }
            }
            let rect = horizontal
                ? CGRect(x: start, y: 0, width: end-start, height: height)
                : CGRect(x: 0, y: start, width: width, height: end-start)
            let item = NSPasteboardItem()
            guard autoreleasepool(invoking: {
                guard let crop = image.cropping(to: rect),
                      let data = NSBitmapImageRep(cgImage: crop).representation(using: .png, properties: [:])
                else { return false }
                return item.setData(data, forType: .png)
            }) else { return nil }
            items.append(item)
            if end == length { break }
            start = end - 80
        }
        return items
    }
}
