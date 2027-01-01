import AppKit
import QuartzCore
import SwiftUI

/// Unified visual & micro-interaction tokens for SnipCue.
/// Kept restrained and physics-consistent: continuous G2 corners, concentric nesting,
/// single overhead light source, subtle hairline specular highlights, and crisp springs.
enum SnipRadius {
    static let panel: CGFloat = 16       // Floating glass bars & overlays
    static let card: CGFloat = 14        // Snippet cards, hover summaries, thumbnails
    static let subpanel: CGFloat = 12    // Secondary parameter bar, preview cards
    static let control: CGFloat = 10     // Interactive cards & previews
    static let button: CGFloat = 8       // Toolbar buttons, segmented tracks, badges
    static let field: CGFloat = 7        // Inputs, bubbles, compact chips
    static let chip: CGFloat = 5         // Concentric inner pills (e.g. 8 - 3 = 5)
    static let micro: CGFloat = 4        // Tiny swatches & trim handles

    /// Concentric inner radius for nested rounded surfaces: outer - padding, clamped cleanly.
    static func concentric(outer: CGFloat, padding: CGFloat) -> CGFloat {
        max(micro, outer - padding)
    }
}

/// Unified compact card metrics for docked Pin cards (images, long screenshots, text snippets).
/// Fixed geometry eliminates chaotic aspect-ratio stacks, reserves header space for controls,
/// and maximizes pixel efficiency for previewing actual content.
enum SnipCardMetrics {
    static let width: CGFloat = 228
    static let height: CGFloat = 128
    static let size = CGSize(width: width, height: height)
    static let headerHeight: CGFloat = 28
    static let margin: CGFloat = 16
    static let gap: CGFloat = 10
    static let cornerRadius: CGFloat = SnipRadius.card
}

enum SnipMotion {
    // MARK: - AppKit / CoreAnimation Curves
    // Fast-out, smooth settle (iOS/macOS natural deceleration, no sluggish tail).
    static let easeOut = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
    // Crisp micro-interaction curve for hover, press, and toggle states.
    static let microCurve = CAMediaTimingFunction(controlPoints: 0.2, 0.9, 0.3, 1.0)
    // Smooth symmetrical transition for subtle opacity/color crossfades.
    static let smooth = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.2, 1.0)

    // Durations (short, decisive, never theatrical)
    static let microDuration: CFTimeInterval = 0.14
    static let quickDuration: CFTimeInterval = 0.18
    static let panelDuration: CFTimeInterval = 0.22
    static let cardFadeDuration: CFTimeInterval = 0.45
    static let cardReflowDuration: CFTimeInterval = 0.24
    static let breathDuration: Double = 1.8

    // MARK: - SwiftUI Springs
    /// Tactile response for segmented sliders, switches, and selection changes.
    static var snappy: Animation {
        .spring(response: 0.26, dampingFraction: 0.84, blendDuration: 0.08)
    }
    /// Immediate micro-feedback for hover and press states.
    static var micro: Animation {
        .spring(response: 0.20, dampingFraction: 0.86, blendDuration: 0.05)
    }
    /// Smooth entrance/exit for cards, steps, and subtle layout shifts.
    static var gentle: Animation {
        .timingCurve(0.22, 1.0, 0.36, 1.0, duration: 0.22)
    }

    static var reduceMotion: Bool {
        NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    }

    /// Keep opacity in the cancellable countdown. An interrupted fade must
    /// never finish after the user has returned to the window.
    @MainActor static func fadeIfIdle(_ window: NSWindow, busy: () -> Bool = { false }) async throws -> Bool {
        let start = CACurrentMediaTime()
        let animated = window.isVisible && !reduceMotion
        while true {
            try Task.checkCancellation()
            if busy() || (window.isVisible && window.frame.contains(NSEvent.mouseLocation)) {
                window.alphaValue = 1
                return false
            }
            guard animated else { return true }
            let t = min(1, (CACurrentMediaTime() - start) / cardFadeDuration)
            window.alphaValue = 1 - t * t * (3 - 2 * t)
            if t >= 1 { return true }
            try await Task.sleep(for: .milliseconds(16))
        }
    }

    /// Critically-damped spring progress for frame-driven window moves (t in 0...1).
    /// Starts fast, settles asymptotically without overshoot.
    static func springSettle(_ t: Double, stiffness: Double = 9.5) -> CGFloat {
        let clamped = max(0, min(1, t))
        if clamped >= 1 { return 1 }
        let raw = 1 - (1 + stiffness * clamped) * exp(-stiffness * clamped)
        let end = 1 - (1 + stiffness) * exp(-stiffness)
        return CGFloat(raw / end)
    }

    /// Exact cubic-bezier easing evaluator (Newton-Raphson) for frame-driven animations.
    static func cubicBezier(_ t: Double, x1: Double, y1: Double, x2: Double, y2: Double) -> CGFloat {
        let clamped = max(0, min(1, t))
        if clamped <= 0 { return 0 }
        if clamped >= 1 { return 1 }
        let cx = 3 * x1
        let bx = 3 * (x2 - x1) - cx
        let ax = 1 - cx - bx
        let cy = 3 * y1
        let by = 3 * (y2 - y1) - cy
        let ay = 1 - cy - by
        func sampleX(_ u: Double) -> Double { ((ax * u + bx) * u + cx) * u }
        func sampleDX(_ u: Double) -> Double { (3 * ax * u + 2 * bx) * u + cx }
        func sampleY(_ u: Double) -> Double { ((ay * u + by) * u + cy) * u }

        var u = clamped
        for _ in 0..<6 {
            let dx = sampleDX(u)
            if abs(dx) < 1e-6 { break }
            u -= (sampleX(u) - clamped) / dx
            u = max(0, min(1, u))
        }
        return CGFloat(sampleY(u))
    }

    /// Asymmetric S-curve for archive fly-in: gentle acceleration out of freeze,
    /// smooth mid-flight glide, long decelerated settle into the corner slot.
    static func archiveGlide(_ t: Double) -> CGFloat {
        cubicBezier(t, x1: 0.36, y1: 0.0, x2: 0.18, y2: 1.0)
    }
}

enum SnipShadow {
    struct Layer {
        let color: Color
        let radius: CGFloat
        let y: CGFloat
    }

    // Unified overhead light source: soft contact shadow + gentle ambient spread.
    static let cardRest = Layer(color: .black.opacity(0.08), radius: 5, y: 2)
    static let cardHover = Layer(color: .black.opacity(0.14), radius: 10, y: 4)
    static let floatingHUD = Layer(color: .black.opacity(0.24), radius: 10, y: 4)
    static let badge = Layer(color: .black.opacity(0.18), radius: 4, y: 1.5)

    static func applyHUDShadow(to layer: CALayer?) {
        guard let layer else { return }
        layer.shadowColor = NSColor.black.cgColor
        layer.shadowOpacity = 0.24
        layer.shadowRadius = 8
        layer.shadowOffset = CGSize(width: 0, height: -2.5)
    }
}

enum SnipHighlight {
    /// Subtle hairline border for dark floating HUD pills & tooltips.
    static let hudBorderColor = NSColor.white.withAlphaComponent(0.14)
    static let hudFillColor = NSColor(white: 0.11, alpha: 0.92)

    /// SwiftUI hairline inner highlight gradient (overhead light source: brighter top edge).
    static func topRimGradient(opacity: Double = 0.22) -> LinearGradient {
        LinearGradient(
            colors: [
                Color.white.opacity(opacity),
                Color.white.opacity(opacity * 0.28),
                Color.white.opacity(0.04)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

// MARK: - AppKit Helpers

@MainActor enum SnipAppKit {
    /// Draw a crisp HUD pill with continuous corners, soft overhead shadow, and 1px hairline rim.
    static func drawHUDPill(
        text: NSAttributedString,
        at origin: CGPoint,
        padding: CGSize = CGSize(width: 10, height: 4),
        cornerRadius: CGFloat = SnipRadius.field,
        fill: NSColor = SnipHighlight.hudFillColor
    ) {
        let textSize = text.size()
        let rect = CGRect(
            x: origin.x,
            y: origin.y,
            width: ceil(textSize.width + padding.width * 2),
            height: ceil(textSize.height + padding.height * 2)
        )
        let path = NSBezierPath(roundedRect: rect, xRadius: cornerRadius, yRadius: cornerRadius)

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.26)
        shadow.shadowBlurRadius = 6
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.set()
        fill.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        let rim = NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5),
                               xRadius: max(1, cornerRadius - 0.5),
                               yRadius: max(1, cornerRadius - 0.5))
        rim.lineWidth = 1
        SnipHighlight.hudBorderColor.setStroke()
        rim.stroke()

        text.draw(at: CGPoint(
            x: rect.minX + padding.width,
            y: rect.minY + (rect.height - textSize.height) / 2
        ))
    }

    /// Animate an AppKit layer scale with crisp spring-like settle.
    static func setLayerScale(_ layer: CALayer?, scale: CGFloat, duration: CFTimeInterval = SnipMotion.microDuration) {
        guard let layer else { return }
        let target = CATransform3DMakeScale(scale, scale, 1)
        if SnipMotion.reduceMotion {
            layer.transform = target
            return
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(SnipMotion.microCurve)
        layer.transform = target
        CATransaction.commit()
    }

    /// Animate layer background/border color smoothly without jarring snaps.
    static func animateLayer(duration: CFTimeInterval = SnipMotion.microDuration,
                             timing: CAMediaTimingFunction = SnipMotion.microCurve,
                             changes: () -> Void) {
        if SnipMotion.reduceMotion {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            changes()
            CATransaction.commit()
            return
        }
        CATransaction.begin()
        CATransaction.setAnimationDuration(duration)
        CATransaction.setAnimationTimingFunction(timing)
        changes()
        CATransaction.commit()
    }
}

// MARK: - SwiftUI Micro-Interaction Primitives

/// Restrained tactile press style: subtle 0.97 scale with crisp spring recovery.
struct TactileButtonStyle: ButtonStyle {
    var pressedScale: CGFloat = 0.965
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? pressedScale : 1)
            .opacity(configuration.isPressed ? 0.90 : 1)
            .animation(reduceMotion ? nil : SnipMotion.micro, value: configuration.isPressed)
    }
}

/// Lightweight ObservableObject state container for direct swiftc builds
/// (avoids external SwiftUIMacros dependency for @State on newer SDKs).
@MainActor final class UIStateBox<Value>: ObservableObject {
    @Published var value: Value
    init(_ value: Value) { self.value = value }
}

/// Circular or squircle icon button with quiet hover lift and tactile press.
struct QuietIconButton: View {
    let systemName: String
    var size: CGFloat = 22
    var iconSize: CGFloat = 10
    var tint: Color = .secondary
    var destructive: Bool = false
    var helpText: String? = nil
    var accessibilityTitle: String
    let action: () -> Void

    @StateObject private var hoverState = UIStateBox(false)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let hovered = hoverState.value
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: iconSize, weight: .semibold))
                .foregroundStyle(hovered && destructive ? Color.white : (hovered ? Color.primary : tint))
                .frame(width: size, height: size)
                .background(
                    Circle().fill(
                        hovered && destructive
                            ? Color.red.opacity(0.86)
                            : Color.primary.opacity(hovered ? 0.14 : 0.075)
                    )
                )
                .overlay(
                    Circle().strokeBorder(
                        Color.white.opacity(hovered ? 0.18 : 0.08),
                        lineWidth: 0.5
                    )
                )
                .contentShape(Circle())
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.92))
        .onHover { inside in
            withAnimation(reduceMotion ? nil : SnipMotion.micro) {
                hoverState.value = inside
            }
        }
        .help(helpText ?? accessibilityTitle)
        .accessibilityLabel(accessibilityTitle)
    }
}

/// Subtle overhead hairline rim for cards and floating glass panels.
struct SurfaceRimModifier: ViewModifier {
    let radius: CGFloat
    var opacity: Double = 0.22
    var lineWidth: CGFloat = 0.75

    func body(content: Content) -> some View {
        content.overlay(
            RoundedRectangle(cornerRadius: radius, style: .continuous)
                .strokeBorder(SnipHighlight.topRimGradient(opacity: opacity), lineWidth: lineWidth)
                .allowsHitTesting(false)
        )
    }
}

extension View {
    func surfaceRim(radius: CGFloat, opacity: Double = 0.22, lineWidth: CGFloat = 0.75) -> some View {
        modifier(SurfaceRimModifier(radius: radius, opacity: opacity, lineWidth: lineWidth))
    }
}
