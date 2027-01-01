import AppKit
import SwiftUI

enum AnnotationPresetKind: CaseIterable {
    case line, text, brush, mosaic
    var title: String {
        switch self { case .line: "线条粗细"; case .text: "文字大小"; case .brush: "马赛克笔刷"; case .mosaic: "马赛克强度" }
    }
    var values: [Double] {
        switch self {
        case .line: [1, 3, 6, 10]
        case .text: [16, 24, 36, 48]
        case .brush: [12, 24, 40, 64]
        case .mosaic: [6, 12, 20, 32]
        }
    }
    func label(for value: Double) -> String {
        guard let index = values.firstIndex(of: value) else { return "当前" }
        switch self {
        case .text: return ["小号", "标准", "大号", "特大"][index]
        case .mosaic: return ["轻", "标准", "强", "很强"][index]
        case .line, .brush: return ["细", "标准", "粗", "特粗"][index]
        }
    }
    @MainActor func value(in preferences: Preferences) -> Double {
        switch self {
        case .line: preferences.lineWidth
        case .text: preferences.fontSize
        case .brush: preferences.mosaicSize
        case .mosaic: preferences.mosaicStrength
        }
    }
    @MainActor func select(_ value: Double, in preferences: Preferences) {
        switch self {
        case .line: preferences.lineWidth = value
        case .text: preferences.fontSize = value
        case .brush: preferences.mosaicSize = value
        case .mosaic: preferences.mosaicStrength = value
        }
    }
}

/// Shared by settings and the editor: choose the rendered result directly.
struct AnnotationPresetPicker: NSViewRepresentable {
    @ObservedObject var preferences: Preferences
    let kind: AnnotationPresetKind
    static let width: CGFloat = 120

    func makeNSView(context: Context) -> AnnotationChoiceStrip { AnnotationChoiceStrip() }
    func updateNSView(_ strip: AnnotationChoiceStrip, context: Context) {
        let selected = kind.value(in: preferences)
        var values = kind.values
        if !values.contains(selected), let index = values.indices.min(by: { abs(values[$0] - selected) < abs(values[$1] - selected) }) {
            values[index] = selected
        }
        strip.update(choices: values.map { value in
            AnnotationChoiceStrip.Choice(title: "\(kind.title) · \(kind.label(for: value))") { rect in
                Self.draw(kind: kind, value: value, in: rect)
            }
        }, selected: values.firstIndex(of: selected))
        strip.onSelect = { index in kind.select(values[index], in: preferences) }
    }
    private static func draw(kind: AnnotationPresetKind, value: Double, in rect: CGRect) {
        NSColor.labelColor.setFill(); NSColor.labelColor.setStroke()
        switch kind {
        case .line:
            let path = NSBezierPath()
            path.move(to: CGPoint(x: rect.minX + 2, y: rect.midY))
            path.curve(to: CGPoint(x: rect.maxX - 2, y: rect.midY),
                controlPoint1: CGPoint(x: rect.minX + rect.width * 0.3, y: rect.maxY - 3),
                controlPoint2: CGPoint(x: rect.minX + rect.width * 0.7, y: rect.minY + 3))
            path.lineWidth = min(5, max(1, value * 0.5)); path.lineCapStyle = .round
            path.stroke()
        case .text:
            let text = "字" as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: min(20, max(8, value * 0.42))), .foregroundColor: NSColor.labelColor]
            let size = text.size(withAttributes: attributes)
            text.draw(at: CGPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
        case .brush:
            let size = min(18, max(3, value / 3.5))
            NSBezierPath(ovalIn: CGRect(x: rect.midX - size/2, y: rect.midY - size/2, width: size, height: size)).fill()
        case .mosaic:
            NSGraphicsContext.current?.imageInterpolation = .none
            AnnotationSampleImage.mosaic(block: Int(value)).draw(in: rect)
        }
    }
}

struct AnnotationSettingsControls: View {
    @ObservedObject var preferences: Preferences
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text("线条颜色").frame(width: 96, alignment: .leading)
                Spacer(minLength: 0)
                AnnotationColorPicker(preferences: preferences)
                    .frame(width: 256, height: 24, alignment: .trailing)
            }
            .frame(height: 36)
            .overlay(alignment: .bottom) { Divider() }
            ForEach(AnnotationPresetKind.allCases, id: \.self) { kind in
                HStack(spacing: 12) {
                    Text(kind.title).frame(width: 96, alignment: .leading)
                    Spacer(minLength: 0)
                    AnnotationPresetPicker(preferences: preferences, kind: kind)
                        .frame(width: 256, height: 24, alignment: .trailing)
                }
                .frame(height: 36)
                .overlay(alignment: .bottom) {
                    if kind != .mosaic { Divider() }
                }
            }
        }
    }
}

@MainActor private enum AnnotationSampleImage {
    private static var cache: [Int: NSImage] = [:]
    static func mosaic(block: Int) -> NSImage {
        if let image = cache[block] { return image }
        let width = 168, height = 120
        // A fixed, non-private scene. Each option runs the actual mosaic
        // renderer on identical pixels, so the samples express real strength.
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let i = (y * width + x) * 4
                let hill = y > 62 + Int(15 * sin(Double(x) / 27))
                let sun = (x - 122) * (x - 122) + (y - 25) * (y - 25) < 14 * 14
                let stripe = (x / 8 + y / 8) % 2 == 0
                pixels[i] = sun ? 250 : hill ? (stripe ? 53 : 75) : 70
                pixels[i+1] = sun ? 196 : hill ? (stripe ? 125 : 154) : UInt8(142 + y / 3)
                pixels[i+2] = sun ? 67 : hill ? 94 : 209
            }
        }
        _ = PixelCore.mosaic(&pixels, width: width, height: height, x: 0, y: 0, w: width, h: height, block: max(1, block))
        let image = NSImage(cgImage: CaptureService.cgImage(pixels, width: width, height: height)!, size: NSSize(width: 84, height: 60))
        cache[block] = image
        return image
    }
}
