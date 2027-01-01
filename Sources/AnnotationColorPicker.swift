import AppKit
import SwiftUI

/// The same compact palette is used in settings and in the capture editor.
struct AnnotationColorPicker: NSViewRepresentable {
    @ObservedObject var preferences: Preferences
    static let width: CGFloat = 248
    static let colors: [(name: String, color: NSColor)] = [
        ("蓝色", .systemCyan), ("绿色", .systemGreen), ("黄色", .systemYellow),
        ("黑色", .black), ("灰色", .gray), ("白色", .white), ("红色", .systemRed)
    ]
    static func matches(_ first: NSColor, _ second: NSColor) -> Bool {
        guard let a = first.usingColorSpace(.sRGB), let b = second.usingColorSpace(.sRGB) else { return false }
        return abs(a.redComponent - b.redComponent) < 0.005 && abs(a.greenComponent - b.greenComponent) < 0.005 &&
            abs(a.blueComponent - b.blueComponent) < 0.005 && abs(a.alphaComponent - b.alphaComponent) < 0.005
    }
    func makeNSView(context: Context) -> AnnotationChoiceStrip { AnnotationChoiceStrip() }
    func updateNSView(_ strip: AnnotationChoiceStrip, context: Context) {
        let color = preferences.color
        let selected = Self.colors.firstIndex { Self.matches(color, $0.color) }
        var choices = Self.colors.map { swatch in
            AnnotationChoiceStrip.Choice(title: swatch.name) { rect in
                let swatchPath = NSBezierPath(roundedRect: rect, xRadius: 3.5, yRadius: 3.5)
                swatch.color.setFill()
                swatchPath.fill()
                NSColor.labelColor.withAlphaComponent(0.16).setStroke()
                let strokePath = NSBezierPath(roundedRect: rect.insetBy(dx: 0.35, dy: 0.35), xRadius: 3.2, yRadius: 3.2)
                strokePath.lineWidth = 0.7
                strokePath.stroke()
            }
        }
        choices.append(AnnotationChoiceStrip.Choice(title: "调色盘 · 自定义颜色") { rect in
            if selected == nil {
                color.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 3.5, yRadius: 3.5).fill()
            }
            let rgb = color.usingColorSpace(.sRGB)
            let brightness = rgb.map { 0.2126 * $0.redComponent + 0.7152 * $0.greenComponent + 0.0722 * $0.blueComponent } ?? 1
            let ink: NSColor = selected == nil ? (brightness > 0.55 ? .black : .white) : .labelColor
            let config = NSImage.SymbolConfiguration(paletteColors: [ink])
            NSImage(systemSymbolName: "paintpalette", accessibilityDescription: "调色盘")?
                .withSymbolConfiguration(config)?.draw(in: rect)
        })
        strip.update(choices: choices, selected: selected ?? Self.colors.count)
        strip.onSelect = { [weak strip] index in
            if index == Self.colors.count {
                // Opening the panel does not itself change the chosen color.
                let current = Self.colors.firstIndex { Self.matches(preferences.color, $0.color) }
                strip?.update(choices: choices, selected: current ?? Self.colors.count)
                AnnotationColorPanel.shared.present(for: preferences, owner: strip?.window)
            } else {
                AnnotationColorPanel.shared.dismiss(for: preferences)
                preferences.setColor(Self.colors[index].color)
            }
        }
    }
}

/// The full system picker is only created by the explicit palette button.
/// Keep it above the capture panel, and close it with its owning window/session.
@MainActor final class AnnotationColorPanel: NSObject {
    static let shared = AnnotationColorPanel()
    private weak var preferences: Preferences?
    private weak var owner: NSWindow?
    private var panel: NSColorPanel?
    private var closeObserver: NSObjectProtocol?

    func present(for preferences: Preferences, owner: NSWindow?) {
        dismiss()
        self.preferences = preferences
        self.owner = owner
        let panel = NSColorPanel.shared
        self.panel = panel
        panel.showsAlpha = false
        panel.color = preferences.color
        panel.isContinuous = true
        panel.setTarget(self)
        panel.setAction(#selector(colorChanged(_:)))
        panel.level = NSWindow.Level(rawValue: max(NSWindow.Level.floating.rawValue, (owner?.level.rawValue ?? 0) + 1))
        if let owner {
            closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: owner, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.dismiss() }
            }
        }
        panel.orderFront(nil)
    }
    func dismiss(for preferences: Preferences) {
        if self.preferences === preferences { dismiss() }
    }
    func dismiss(ownedBy window: NSWindow) {
        if owner === window { dismiss() }
    }
    private func dismiss() {
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
        panel?.orderOut(nil)
        panel?.setTarget(nil)
        panel?.setAction(nil)
        panel?.level = .floating
        panel = nil; preferences = nil; owner = nil
    }
    @objc private func colorChanged(_ sender: NSColorPanel) { preferences?.setColor(sender.color) }
}
