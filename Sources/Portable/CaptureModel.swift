import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Raw values also decode existing preferences. Only area owns a global shortcut.
enum CaptureMode: String, CaseIterable, Identifiable, Codable {
    case screen, window, area, text, interpretation
    static let primaryModes: [CaptureMode] = [.area]
    var isPrimaryMode: Bool { Self.primaryModes.contains(self) }
    var id: String { rawValue }
    static let commandModes: [CaptureMode] = [.screen, .window, .area, .text]
    init?(command: String) {
        guard let mode = Self(rawValue: command), Self.commandModes.contains(mode) else { return nil }
        self = mode
    }
}

enum ImageFormat: String, CaseIterable, Identifiable { case png = "PNG", jpeg = "JPEG"; var id: String { rawValue } }

enum EditTool: Int, CaseIterable {
    case select, rectangle, ellipse, arrow, pencil, text, mosaic
}

/// Coordinates are in the editor’s top-left logical space. Ink is supplied by
/// the renderer so the native editor can keep dynamic and wide-gamut colours.
struct AnnotationMark<Ink> {
    var tool: EditTool
    var points: [CGPoint]
    var text: String = ""
    var color: Ink
    var width: CGFloat
    var mosaicBlock: Int = 12
    var bounds: CGRect {
        guard let first = points.first else { return .zero }
        if tool == .text {
            return CGRect(x: first.x, y: first.y, width: max(30, CGFloat(text.count) * width * 0.7), height: width * 1.5)
        }
        let xs = points.map(\.x), ys = points.map(\.y)
        return CGRect(x: xs.min() ?? first.x, y: ys.min() ?? first.y,
                      width: (xs.max() ?? first.x) - (xs.min() ?? first.x),
                      height: (ys.max() ?? first.y) - (ys.min() ?? first.y)).insetBy(dx: -width / 2, dy: -width / 2)
    }
}

enum ScrollCaptureKeyAction: Equatable {
    case cancel, edit, complete, copyPages, saveAs, toggleAutoScroll
}

extension AnnotationMark {
    /// Preserve the existing edge-clamped brush. Never export a partial
    /// redaction when the native buffer or the brush itself is invalid.
    func applyMosaic(to pixels: inout [UInt8], width: Int, height: Int, selection: CGRect) -> Bool {
        guard tool == .mosaic, self.width.isFinite, self.width > 0,
              selection.width > 0, selection.height > 0 else { return false }
        let sx = CGFloat(width) / selection.width, sy = CGFloat(height) / selection.height
        let radius = self.width / 2
        guard let brushWidth = Int(exactly: (self.width * sx).rounded(.towardZero)),
              let brushHeight = Int(exactly: (self.width * sy).rounded(.towardZero)) else { return false }
        for point in points {
            guard let left = Int(exactly: ((point.x - radius - selection.minX) * sx).rounded(.towardZero)),
                  let top = Int(exactly: ((point.y - radius - selection.minY) * sy).rounded(.towardZero)) else { return false }
            let x = max(0, left), y = max(0, top)
            if x >= width || y >= height { continue }
            let w = min(width - x, max(1, brushWidth))
            let h = min(height - y, max(1, brushHeight))
            guard PixelCore.mosaic(&pixels, width: width, height: height, x: x, y: y, w: w, h: h, block: mosaicBlock) else {
                return false
            }
        }
        return true
    }
}
