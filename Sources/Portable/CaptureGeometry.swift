import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// All positions here are top-left relative to the selected surface.
/// Only a native adapter maps display origins or flips a screen y-axis.
enum CaptureGeometry {
    /// Legacy still-image behaviour truncates the origin and size independently.
    static func stillCrop(_ rect: CGRect, in view: CGSize, width: Int, height: Int) -> CGRect? {
        guard view.width.isFinite, view.height.isFinite, view.width > 0, view.height > 0,
              width > 0, height > 0, rect.width > 0, rect.height > 0,
              let left = Int(exactly: (rect.minX / view.width * CGFloat(width)).rounded(.towardZero)),
              let top = Int(exactly: (rect.minY / view.height * CGFloat(height)).rounded(.towardZero)),
              let w = Int(exactly: (rect.width / view.width * CGFloat(width)).rounded(.towardZero)),
              let h = Int(exactly: (rect.height / view.height * CGFloat(height)).rounded(.towardZero)) else { return nil }
        let x = max(0, left), y = max(0, top)
        guard x < width, y < height else { return nil }
        return CGRect(x: x, y: y, width: min(width - x, max(1, w)), height: min(height - y, max(1, h)))
    }
}

/// Inward sampling prevents an adjacent column from entering a recording.
/// Even dimensions and caps apply only to the encoded video, not the source.
struct VideoCrop {
    let sourceRect: CGRect
    let width: Int
    let height: Int

    init?(selection: CGRect, surface: CGSize, pixels: CGSize) {
        guard surface.width > 0, surface.height > 0,
              selection.minX.isFinite, selection.minY.isFinite,
              selection.width.isFinite, selection.height.isFinite else { return nil }
        let sx = pixels.width / surface.width, sy = pixels.height / surface.height
        let box = selection.intersection(CGRect(origin: .zero, size: surface))
        guard !box.isNull, sx.isFinite, sy.isFinite, sx > 0, sy > 0 else { return nil }
        let x = ceil(box.minX * sx), y = ceil(box.minY * sy)
        let w = floor(box.maxX * sx) - x, h = floor(box.maxY * sy) - y
        guard w.isFinite, h.isFinite, w >= 32, h >= 32 else { return nil }
        sourceRect = CGRect(x: x/sx, y: y/sy, width: w/sx, height: h/sy)
        let factor = min(1.0, 4096 / max(w, h), 2304 / min(w, h))
        width = Int(w * factor) & ~1
        height = Int(h * factor) & ~1
        guard width > 0, height > 0 else { return nil }
    }
}

/// OCR engines operate on overlapping crops. Each result belongs to exactly
/// one half-open interval on the image's longer axis, regardless of backend.
struct RecognitionTile {
    let rect: CGRect
    let vertical: Bool
    let ownership: Range<Int>

    static func plan(width: Int, height: Int) -> [Self] {
        guard width > 0, height > 0 else { return [] }
        let vertical = height >= width, length = max(width, height)
        let step = 3072
        return stride(from: 0, to: length, by: step).map { start in
            let end = start + min(step, length - start)
            let lo = max(0, start - 128), hi = end + min(128, length - end)
            let rect = vertical ? CGRect(x: 0, y: lo, width: width, height: hi - lo)
                                : CGRect(x: lo, y: 0, width: hi - lo, height: height)
            return Self(rect: rect, vertical: vertical, ownership: start..<end)
        }
    }

    func owns(normalizedCenter: CGPoint) -> Bool {
        let center = vertical ? rect.minY + normalizedCenter.y * rect.height
                              : rect.minX + normalizedCenter.x * rect.width
        return center >= CGFloat(ownership.lowerBound) && center < CGFloat(ownership.upperBound)
    }
}
