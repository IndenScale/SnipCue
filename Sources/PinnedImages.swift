import AppKit

extension Notification.Name {
    static let pinCornerChanged = Notification.Name("SnipCue.pinCornerChanged")
}

@MainActor final class PinnedImages: NSObject, NSWindowDelegate {
    private(set) var panels: [PinnedImagePanel] = []
    private let preferences: Preferences
    private var suspended = false
    private var wheelDelta: CGFloat = 0
    private var lastWheel = -Double.infinity
    private var lastInput = -Double.infinity
    private var preview: NSPanel?
    private weak var previewSource: PinnedImagePanel?
    private(set) var exporting = false
    var onLayoutChanged: (() -> Void)?
    var corner: PinCorner { preferences.pinCorner }

    func occupiedDockedFrames(on screen: NSScreen) -> [CGRect] {
        group(on: screen).compactMap { panel in
            guard panel.isVisible else { return nil }
            return panel.slot?.frame ?? panel.frame
        }
    }

    init(preferences: Preferences? = nil) {
        self.preferences = preferences ?? .shared
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(arrange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(arrange),
            name: .pinCornerChanged, object: nil)
    }

    func updateTimers(restore: Bool) {
        for panel in panels {
            guard let timer = panel.autoHide else { continue }
            if restore { timer.restore() } else { timer.restart() }
        }
        if restore { arrange() }
    }

    func beginCapture(includePins: Bool) {
        hidePreview()
        suspended = true
        for panel in panels {
            panel.canvas.suppressed = true
            if let slot = panel.slot { panel.snap(to: slot.frame) }
            if !includePins { panel.orderOut(nil) }
        }
    }

    func endCapture() {
        guard suspended else { return }
        suspended = false
        for panel in panels {
            panel.autoHide?.restart()
            panel.canvas.suppressed = false
            if !panel.docked && !panel.isVisible { panel.orderFrontRegardless() }
        }
        arrange()
    }

    @discardableResult func show(_ image: CGImage, at rect: CGRect, placement: PinPlacement, automatic: Bool = false) -> PinnedImagePanel {
        let panel = PinnedImagePanel(image: image, at: rect)
        panel.delegate = self
        panels.append(panel)
        if automatic {
            panel.autoHide = CardAutoHide(panel, busy: { [weak self, weak panel] in
                guard let self, let panel else { return true }
                return self.suspended || self.exporting || panel.selected || self.previewSource === panel
            }, layout: { [weak self] in
                self?.layoutCards(animateNewFromSource: false, reflow: true)
            })
        }
        panel.docked = placement == .dock
        if placement == .dock && !SnipMotion.reduceMotion {
            // Start in pure frozen-capture appearance before morphing into a docked card.
            panel.canvas.cardMorph = 0
            panel.canvas.captureFrameGlow = 0
        }
        if !suspended {
            panel.orderFrontRegardless()
            if placement == .original {
                panel.playLandConfirmation()
            } else {
                panel.playCaptureFlash()
            }
        }
        layoutCards(animateNewFromSource: placement == .dock)
        return panel
    }

    private func group(on screen: NSScreen) -> [PinnedImagePanel] {
        panels.filter { $0.autoHide?.hidden != true && $0.docked && ($0.screen ?? NSScreen.main) == screen }
    }

    @objc func arrange() {
        layoutCards(animateNewFromSource: false)
    }

    private func layoutCards(animateNewFromSource: Bool, reflow: Bool = false) {
        guard !suspended, !exporting else { return }
        let fixed = panels.filter { !$0.docked }.map(\.frame)
        for screen in NSScreen.screens {
            let cards = group(on: screen)
            let sizes = cards.map { panel in
                CGSize(width: CGFloat(panel.pixels.width) / screen.backingScaleFactor,
                       height: CGFloat(panel.pixels.height) / screen.backingScaleFactor)
            }
            let slots = PinLayout.slots(for: sizes, in: screen.visibleFrame,
                                        avoiding: fixed, corner: corner, preferredWidth: SnipCardMetrics.width)
            let hidden = cards.count - slots.count
            for panel in cards.prefix(hidden) {
                panel.slot = nil
                panel.selected = false
                panel.orderOut(nil)
            }
            for slot in slots {
                let panel = cards[slot.index]
                panel.slot = slot
                if animateNewFromSource && slot.index == cards.count - 1 {
                    panel.flyToDock(to: slot.frame)
                } else if reflow && panel.isVisible && !SnipMotion.reduceMotion {
                    panel.move(to: slot.frame, duration: SnipMotion.cardReflowDuration)
                } else {
                    panel.snap(to: slot.frame)
                    if !panel.isVisible { panel.orderFrontRegardless() }
                    panel.canvas.syncDockHover()
                }
            }
        }
        onLayoutChanged?()
    }

    func browse(_ source: PinnedImagePanel, delta: CGFloat, precise: Bool, time: Double) {
        guard !exporting, !suspended, let screen = source.screen, delta != 0 else { return }
        let cards = group(on: screen)
        guard cards.count > 1 else { return }
        if time - lastInput > 0.35 || wheelDelta * delta < 0 { wheelDelta = 0 }
        lastInput = time
        wheelDelta += delta
        guard !precise || (abs(wheelDelta) >= 26 && time - lastWheel >= 0.16) else { return }
        lastWheel = time
        wheelDelta = 0
        let shifted = delta > 0 ? [cards.last!] + Array(cards.dropLast()) : Array(cards.dropFirst()) + [cards.first!]
        for (index, panel) in zip(panels.indices.filter({ cards.contains(panels[$0]) }), shifted) {
            panels[index] = panel
        }
        arrange()
    }

    func select(_ item: PinnedImagePanel, extending: Bool) {
        let active = !item.selected
        if !extending { panels.forEach { $0.selected = false } }
        item.selected = active
    }

    func dragMembers(for source: PinnedImagePanel) -> [PinnedImagePanel] {
        source.selected ? panels.filter(\.selected).sorted { $0.created < $1.created } : [source]
    }

    func beginDrag() {
        hidePreview()
        exporting = true
    }

    func finishDrag(_ members: [PinnedImagePanel], copy: Bool, operation: NSDragOperation) {
        if !copy && operation.contains(.copy) { members.forEach { $0.close() } }
        exporting = false
        members.forEach { $0.autoHide?.restart() }
        arrange()
    }

    func showPreview(_ panel: PinnedImagePanel) {
        guard !suspended, let screen = panel.screen else { return }
        hidePreview()
        let area = screen.visibleFrame.insetBy(dx: 16, dy: 16)
        let size = panel.referenceSize
        let scale = min(1, area.width / size.width, area.height / size.height)
        let w = size.width * scale, h = size.height * scale
        let x = panel.frame.midX > area.midX ? panel.frame.minX - w - 12 : panel.frame.maxX + 12
        let rect = CGRect(x: max(area.minX, min(area.maxX - w, x)), y: max(area.minY, min(area.maxY - h, panel.frame.midY - h / 2)), width: w, height: h)
        let window = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.level = .floating
        window.ignoresMouseEvents = true
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        let imageView = NSImageView(image: NSImage(cgImage: panel.pixels, size: rect.size))
        imageView.wantsLayer = true
        imageView.layer?.cornerRadius = SnipRadius.button
        imageView.layer?.cornerCurve = .continuous
        imageView.layer?.masksToBounds = true
        imageView.layer?.borderWidth = 0.5
        imageView.layer?.borderColor = NSColor.white.withAlphaComponent(0.24).cgColor
        window.contentView = imageView
        if SnipMotion.reduceMotion {
            window.alphaValue = 1
            window.orderFrontRegardless()
        } else {
            window.alphaValue = 0
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = SnipMotion.microDuration
                ctx.timingFunction = SnipMotion.easeOut
                window.animator().alphaValue = 1
            }
        }
        preview = window
        previewSource = panel
    }

    func hidePreview() {
        preview?.orderOut(nil)
        preview = nil
        previewSource?.autoHide?.restart()
        previewSource = nil
    }

    func windowDidResignKey(_ notification: Notification) {
        if notification.object as? PinnedImagePanel === previewSource { hidePreview() }
    }

    func windowWillClose(_ notification: Notification) {
        guard let panel = notification.object as? PinnedImagePanel else { return }
        if previewSource === panel { hidePreview() }
        panel.detach()
        panels.removeAll { $0 === panel }
        arrange()
    }
}
@MainActor final class PinnedImagePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    let referenceSize: CGSize
    var readingSize: CGSize {
        guard referenceSize.height > referenceSize.width * 3 else { return referenceSize }
        // The stitched editor may have fit a very tall bitmap into a narrow sliver.
        let scale = screen?.backingScaleFactor ?? 2
        return CGSize(width: CGFloat(pixels.width) / scale, height: CGFloat(pixels.height) / scale)
    }
    var docked = false { didSet { if oldValue != docked { canvas.refresh() } } }
    let created = ContinuousClock.now
    var slot: PinLayout.Slot?
    var owner: PinnedImages? { delegate as? PinnedImages }
    var canvas: PinView { contentView as! PinView }
    var autoHide: CardAutoHide?
    var selected = false { didSet {
        if oldValue != selected { autoHide?.restart() }
        canvas.refresh()
    } }
    private var motion: Timer?
    private var target: CGRect?
    private var zoomTask: Task<Void, Never>?
    let pixels: CGImage

    func detach() {
        autoHide?.cancel()
        autoHide = nil
        zoomTask?.cancel()
        motion?.invalidate()
        motion = nil
        target = nil
        docked = false
        slot = nil
        canvas.cardMorph = 1
        canvas.captureFrameGlow = 0
        canvas.refresh()
    }

    func snap(to rect: CGRect) {
        motion?.invalidate()
        motion = nil
        target = rect
        canvas.cardMorph = docked ? 1 : 0
        canvas.captureFrameGlow = 0
        setFrame(rect, display: true)
    }

    /// Three-stage archive choreography:
    /// 1) Freeze & frame hold (0.16s): keep raw capture crisp, reveal bright framing border & subtle lift.
    /// 2) Asymmetric S-curve glide (0.46s): gentle ease-in departure, smooth mid-flight morph into card,
    ///    long decelerated settle into the corner slot.
    func flyToDock(to end: CGRect) {
        motion?.invalidate()
        motion = nil
        target = end
        let start = frame
        guard start != end else {
            canvas.cardMorph = 1
            canvas.captureFrameGlow = 0
            return
        }
        if SnipMotion.reduceMotion {
            canvas.cardMorph = 1
            canvas.captureFrameGlow = 0
            setFrame(end, display: true)
            return
        }
        let holdDuration: CFTimeInterval = 0.16
        let glideDuration: CFTimeInterval = 0.46
        let liftedStart = start
        let began = CACurrentMediaTime()
        canvas.cardMorph = 0
        canvas.captureFrameGlow = 0

        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let elapsed = CACurrentMediaTime() - began
                if elapsed < holdDuration {
                    // Stage 1: Freeze & reveal frame border with a subtle lift off the screen.
                    let ht = elapsed / holdDuration
                    let liftProgress = SnipMotion.cubicBezier(ht, x1: 0.22, y1: 1.0, x2: 0.36, y2: 1.0)
                    func blendHold(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * liftProgress }
                    self.canvas.cardMorph = 0
                    self.canvas.captureFrameGlow = liftProgress
                    self.setFrame(
                        CGRect(
                            x: blendHold(start.minX, liftedStart.minX),
                            y: blendHold(start.minY, liftedStart.minY),
                            width: blendHold(start.width, liftedStart.width),
                            height: blendHold(start.height, liftedStart.height)
                        ),
                        display: true
                    )
                } else {
                    // Stage 2 & 3: Asymmetric S-curve glide + progressive card morph.
                    let gt = min(1, (elapsed - holdDuration) / glideDuration)
                    let posProgress = SnipMotion.archiveGlide(gt)
                    let morphProgress = SnipMotion.cubicBezier(gt, x1: 0.42, y1: 0.0, x2: 0.22, y2: 1.0)
                    func blend(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * posProgress }
                    self.canvas.cardMorph = morphProgress
                    self.canvas.captureFrameGlow = max(0, 1 - CGFloat(gt) * 1.45)
                    self.setFrame(
                        CGRect(
                            x: blend(liftedStart.minX, end.minX),
                            y: blend(liftedStart.minY, end.minY),
                            width: blend(liftedStart.width, end.width),
                            height: blend(liftedStart.height, end.height)
                        ),
                        display: true
                    )
                    if gt >= 1 {
                        timer.invalidate()
                        self.motion = nil
                        self.canvas.cardMorph = 1
                        self.canvas.captureFrameGlow = 0
                        self.canvas.refresh()
                    }
                }
            }
        }
        motion = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    // Interpolate from the actual window frame so a drag or another layout can interrupt safely.
    func move(to end: CGRect, duration: CFTimeInterval = 0.26) {
        guard target != end || motion == nil else { return }
        motion?.invalidate()
        motion = nil
        target = end
        canvas.cardMorph = docked ? 1 : 0
        canvas.captureFrameGlow = 0
        let start = frame
        guard start != end else { return }
        if SnipMotion.reduceMotion {
            setFrame(end, display: true)
            return
        }
        let began = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let t = min(1, (CACurrentMediaTime() - began) / duration)
                let p = SnipMotion.archiveGlide(t)
                func blend(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * p }
                self.setFrame(CGRect(x: blend(start.minX, end.minX), y: blend(start.minY, end.minY),
                                     width: blend(start.width, end.width), height: blend(start.height, end.height)),
                              display: true)
                if t >= 1 {
                    timer.invalidate()
                    self.motion = nil
                    self.canvas.syncDockHover()
                }
            }
        }
        motion = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    func playCaptureFlash() {
        guard !SnipMotion.reduceMotion, let hostLayer = contentView?.layer else { return }
        let flash = CALayer()
        flash.frame = hostLayer.bounds
        flash.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        flash.backgroundColor = NSColor.white.cgColor
        flash.opacity = 0.34
        hostLayer.addSublayer(flash)

        CATransaction.begin()
        CATransaction.setCompletionBlock { flash.removeFromSuperlayer() }
        let anim = CABasicAnimation(keyPath: "opacity")
        anim.fromValue = 0.34
        anim.toValue = 0.0
        anim.duration = 0.16
        anim.timingFunction = SnipMotion.easeOut
        anim.fillMode = .forwards
        anim.isRemovedOnCompletion = false
        flash.add(anim, forKey: "captureFlash")
        CATransaction.commit()
    }

    func playLandConfirmation() {
        guard !SnipMotion.reduceMotion, let layer = contentView?.layer else { return }
        let cx = contentView?.bounds.midX ?? 0
        let cy = contentView?.bounds.midY ?? 0
        var shrink = CATransform3DIdentity
        shrink = CATransform3DTranslate(shrink, cx, cy, 0)
        shrink = CATransform3DScale(shrink, 0.985, 0.985, 1)
        shrink = CATransform3DTranslate(shrink, -cx, -cy, 0)
        layer.transform = shrink
        SnipAppKit.animateLayer(duration: 0.20, timing: SnipMotion.easeOut) {
            layer.transform = CATransform3DIdentity
        }
    }

    init(image: CGImage, at rect: CGRect) {
        referenceSize = rect.size
        pixels = image
        super.init(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                   backing: .buffered, defer: false)
        title = "SnipCue 贴图"
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle]
        animationBehavior = .none
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        acceptsMouseMovedEvents = true
        allowsToolTipsWhenApplicationIsInactive = true
        let view = PinView(image: image, size: rect.size)
        contentView = view
        makeFirstResponder(view)
        fit(scale: 1, anchor: CGPoint(x: rect.midX, y: rect.midY))
    }

    // Keep the same image point under the pointer, including on displays with negative origins.
    func fit(scale: CGFloat, anchor: CGPoint, startingFrame: CGRect? = nil) {
        detach()
        guard let visible = (screen ?? NSScreen.screens.first(where: { $0.frame.contains(anchor) }) ?? NSScreen.main)?.visibleFrame else { return }
        let limit = min(visible.width / referenceSize.width, visible.height / referenceSize.height)
        let factor = min(limit, max(min(1, 64 / max(referenceSize.width, referenceSize.height)), scale))
        // AppKit rounds fractional dimensions outwards. Align once and always
        // derive the opposite edge from the original mouse-down frame.
        let base = startingFrame ?? frame
        let pixelsPerPoint = backingScaleFactor
        func align(_ v: CGFloat) -> CGFloat { (v * pixelsPerPoint).rounded() / pixelsPerPoint }
        let size = CGSize(width: max(1, align(referenceSize.width * factor)),
                          height: max(1, align(referenceSize.height * factor)))
        let x = align(anchor.x + (base.minX - anchor.x) * size.width / max(1, base.width))
        let y = align(anchor.y + (base.minY - anchor.y) * size.height / max(1, base.height))
        let origin = CGPoint(x: min(visible.maxX - size.width, max(visible.minX, x)),
                             y: min(visible.maxY - size.height, max(visible.minY, y)))
        setFrame(CGRect(origin: origin, size: size), display: true)
    }

    override func scrollWheel(with event: NSEvent) {
        guard event.scrollingDeltaY != 0, event.momentumPhase.isEmpty, !canvas.suppressed else { return }
        guard selected else {
            owner?.browse(self, delta: event.scrollingDeltaY, precise: event.hasPreciseScrollingDeltas, time: event.timestamp)
            return
        }
        let speed: CGFloat = event.hasPreciseScrollingDeltas ? 0.005 : 0.09
        fit(scale: frame.width / referenceSize.width * exp(event.scrollingDeltaY * speed),
            anchor: convertPoint(toScreen: event.locationInWindow))
        zoomTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(220))
            if !Task.isCancelled { self?.owner?.arrange() }
        }
    }

    @objc func resetSize() {
        fit(scale: 1, anchor: CGPoint(x: frame.midX, y: frame.midY))
        owner?.arrange()
    }

    @objc func toggleDock() {
        if !docked { redock(); return }
        if let slot { snap(to: slot.expanded) }
        detach()
        owner?.arrange()
    }

    @objc func redock() {
        selected = false
        docked = true
        owner?.arrange()
    }

    @objc func copyImage() {
        let image = NSImage(cgImage: pixels, size: NSSize(width: pixels.width, height: pixels.height))
        NSPasteboard.general.clearContents()
        NSPasteboard.general.writeObjects([image])
        canvas.flashCopied()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command {
            switch event.charactersIgnoringModifiers {
            case "c": copyImage(); return true
            case "w": close(); return true
            default: break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}

