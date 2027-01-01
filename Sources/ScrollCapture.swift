import AppKit
import ScreenCaptureKit
import CoreMedia
import CoreVideo
import ApplicationServices
import QuartzCore

final class ScrollSelectionView: NSView {
    let selection: CGRect
    var pixelSize: CGSize { didSet {
        if oldValue != pixelSize {
            setNeedsDisplay(CGRect(x: 0, y: max(0, selection.minY - 24), width: bounds.width, height: 38))
        }
    } }
    static let preparing = "正在准备高速采集…"
    var status: String? = ScrollSelectionView.preparing { didSet {
        if oldValue != status {
            setNeedsDisplay(CGRect(x: selection.minX, y: selection.minY, width: bounds.width, height: 36))
        }
    } }
    init(frame: CGRect, selection: CGRect, pixelSize: CGSize) {
        self.selection = selection
        self.pixelSize = pixelSize
        super.init(frame: frame)
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.systemBlue.setStroke()
        let outline = NSBezierPath(rect: selection)
        outline.lineWidth = 2
        outline.stroke()
        NSGraphicsContext.saveGraphicsState()
        let handleShadow = NSShadow()
        handleShadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
        handleShadow.shadowBlurRadius = 2.5
        handleShadow.shadowOffset = NSSize(width: 0, height: -0.5)
        handleShadow.set()
        NSColor.white.setFill()
        let points = [CGPoint(x: selection.minX, y: selection.minY),
                      CGPoint(x: selection.midX, y: selection.minY),
                      CGPoint(x: selection.maxX, y: selection.minY),
                      CGPoint(x: selection.minX, y: selection.midY),
                      CGPoint(x: selection.maxX, y: selection.midY),
                      CGPoint(x: selection.minX, y: selection.maxY),
                      CGPoint(x: selection.midX, y: selection.maxY),
                      CGPoint(x: selection.maxX, y: selection.maxY)]
        for point in points {
            NSBezierPath(ovalIn: CGRect(x: point.x - 4, y: point.y - 4, width: 8, height: 8)).fill()
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor.systemBlue.withAlphaComponent(0.65).setStroke()
        for point in points {
            let ring = NSBezierPath(ovalIn: CGRect(x: point.x - 3.75, y: point.y - 3.75, width: 7.5, height: 7.5))
            ring.lineWidth = 0.75
            ring.stroke()
        }
        let label = NSAttributedString(
            string: "\(Int(pixelSize.width)) × \(Int(pixelSize.height)) px",
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.95),
                .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
            ]
        )
        let labelWidth = ceil(label.size().width) + 18
        let labelHeight = ceil(label.size().height) + 8
        SnipAppKit.drawHUDPill(
            text: label,
            at: CGPoint(x: max(8, min(bounds.width - labelWidth - 8, selection.minX)),
                        y: max(8, selection.minY - labelHeight - 6)),
            padding: CGSize(width: 9, height: 4),
            cornerRadius: SnipRadius.field
        )
        if let status {
            let statusAttr = NSAttributedString(
                string: status,
                attributes: [
                    .foregroundColor: NSColor.white.withAlphaComponent(0.95),
                    .font: NSFont.systemFont(ofSize: 12, weight: .medium)
                ]
            )
            SnipAppKit.drawHUDPill(
                text: statusAttr,
                at: CGPoint(x: selection.minX + 8, y: selection.minY + 8),
                padding: CGSize(width: 10, height: 4),
                cornerRadius: SnipRadius.field
            )
        }
    }
}

final class ScrollPreviewView: NSView {
    var followsBottom = false
    var followsRight = false
    var image: CGImage? { didSet { needsDisplay = true } }
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        guard let image, let context = NSGraphicsContext.current?.cgContext else { return }
        let scale = window?.backingScaleFactor ?? 1
        var visible = bounds
        if followsRight {
            visible.size.width = min(bounds.width, CGFloat(image.width) / scale)
        } else if followsBottom {
            visible.size.height = min(bounds.height, CGFloat(image.height) / scale)
        }
        let backing = convertToBacking(visible)
        let size = CGSize(width: image.width, height: image.height)
        // AppKit rounds the panel's edges. Center the prepared raster on the
        // backing grid so a one-point layout adjustment never blurs every glyph.
        let rounding = scale
        var target = visible
        if abs(size.width - backing.width) <= rounding && abs(size.height - backing.height) <= rounding {
            target = convertFromBacking(CGRect(x: (backing.midX - size.width / 2).rounded(),
                                               y: (backing.midY - size.height / 2).rounded(),
                                               width: size.width, height: size.height))
        }
        context.saveGState()
        context.clear(bounds)
        context.interpolationQuality = .high
        context.setBlendMode(.copy)
        context.translateBy(x: target.minX, y: target.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: target.size))
        context.restoreGState()
        NSColor.systemBlue.setStroke()
        let outline = NSBezierPath(rect: visible.insetBy(dx: 1, dy: 1))
        outline.lineWidth = 2
        outline.stroke()
    }
}

@MainActor final class ScrollCapture: NSObject {
    let overlay: OverlayController
    let selection: CGRect
    private let stitcher: ScrollStitcher
    private let diagnostics: ScrollDiagnostics
    private let width: Int
    private let frameHeight: Int
    private let sourceRect: CGRect
    private let guidePanel: NSPanel
    private let toolbarPanel: CapturePanel
    private let previewPanel: NSPanel
    private let toolHint: CaptureToolHint
    private let autoScrollButton = OverlayToolButton()
    private let directionButton = OverlayToolButton()
    private let previewImage = ScrollPreviewView()
    private var previewLayout: ScrollPreviewLayout
    private let selectionOnScreen: CGRect
    private let screenFrame: CGRect
    private let autoScrollPoint: CGPoint
    private let autoScrollWindow: ScrollTarget.Window?
    private let autoScrollArea: CGRect
    private var stream: SCStream?
    private var streamOutput: ScrollFrameOutput?
    private var streamTask: Task<Void, Never>?
    private var destination: AutoScrollDestination?
    private var autoScrollRequested: Bool { destination != nil }
    private var displayLink: CADisplayLink?
    private var pacer: AutoScrollPacer?
    private var driveHorizontal = true
    private var preferredHorizontal: Bool?
    private var triedAlternateAxis = false
    private let previewQueue = DispatchQueue(label: "SnipCue.scroll.preview", qos: .userInitiated)
    private var previewScheduled: DispatchWorkItem?
    private var renderingPreview = false
    private var previewDirty = false
    private var previewRevision = 0
    private var lastPreviewUpdate: TimeInterval = 0
    private var clearStatusOnRecovery = false
    private var clickMonitor: Any?
    private var localMonitor: Any?
    private let verification: Bool
    private var active = true
    private(set) var isReady = false
    var verificationDiagnostics: URL { diagnostics.directory }
    func verificationSnapshot() -> ([UInt8], Int, Int) { stitcher.snapshot() }
    func verificationTracking() -> ScrollTrackingState { stitcher.trackingState() }
    var verificationMotionRegion: ScrollFrameRegion { stitcher.selectedMotionRegion() }
    var verificationPreviewImage: CGImage? { previewImage.image }
    var verificationPreviewView: NSView { previewImage }
    var verificationPreviewBackingSize: CGSize { previewImage.convertToBacking(previewImage.bounds).size }
    var verificationSourceRect: CGRect { sourceRect }
    var verificationGuideSelection: CGRect? { (guidePanel.contentView as? ScrollSelectionView)?.selection }
    var verificationAutoScroll: Bool { autoScrollRequested }
    var verificationAutoButton: NSButton { autoScrollButton }
    var verificationDirectionButton: NSButton { directionButton }
    var verificationDriveHorizontal: Bool { driveHorizontal }
    var verificationStatus: String? { (guidePanel.contentView as? ScrollSelectionView)?.status }
    var onEdit: ((CGImage) -> Void)?
    var onComplete: (([UInt8], Int, Int, CaptureFinish) -> Void)?
    var onCancel: (() -> Void)?
    init?(overlay: OverlayController, selection: CGRect, verificationDirectory: URL? = nil) {
        let screen = overlay.captured.screen.frame
        let requested = CGRect(x: screen.minX + selection.minX, y: screen.maxY - selection.maxY,
                               width: selection.width, height: selection.height)
        let target = ScrollTarget.resolve(selection: requested, retainedOwnWindowIDs: overlay.captured.retainedOwnWindowIDs)
        let targetRect = target?.rect ?? requested
        let scrollPoint = CGPoint(x: requested.midX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - requested.midY)
        autoScrollPoint = scrollPoint
        autoScrollWindow = ScrollTarget.window(at: scrollPoint, retainedOwnWindowIDs: overlay.captured.retainedOwnWindowIDs)
        autoScrollArea = CGRect(x: targetRect.minX, y: (NSScreen.screens.first?.frame.maxY ?? 0) - targetRect.maxY,
                                width: targetRect.width, height: targetRect.height)
        // Align the capture rectangle to the source pixel grid. Fractional
        // selection edges otherwise resample every stream frame into a truncated
        // crop size, turning integer document motion into fractional drift.
        let pixels = overlay.captured.pixelSize
        let sx = pixels.width / screen.width
        let sy = pixels.height / screen.height
        let scaled = CGRect(x: selection.minX * sx, y: selection.minY * sy,
                            width: selection.width * sx, height: selection.height * sy).integral
        let clipped = scaled.intersection(CGRect(origin: .zero, size: pixels))
        guard !clipped.isNull, clipped.width >= 16, clipped.height >= 32 else { return nil }
        sourceRect = CGRect(x: clipped.minX / sx, y: clipped.minY / sy,
                            width: clipped.width / sx, height: clipped.height / sy)
        // Pixel-grid normalization is private to sampling. Never assign the
        // detected viewport (or rounded sampling rect) back to the user's box.
        let initial = overlay.captured.image?.cropping(to: clipped) ?? overlay.canvas.cropImage()
        guard let crop = initial, crop.width == Int(clipped.width), crop.height == Int(clipped.height), let rgba = CaptureService.rgba(crop) else { return nil }
        let candidatePixels = CGRect(x: (targetRect.minX - screen.minX) * sx,
            y: (screen.maxY - targetRect.maxY) * sy, width: targetRect.width * sx,
            height: targetRect.height * sy).integral.intersection(clipped)
        let motionPixels = !candidatePixels.isNull && candidatePixels.width >= 16 && candidatePixels.height >= 32
            ? candidatePixels : clipped
        let region = ScrollFrameRegion(x: Int(motionPixels.minX - clipped.minX), y: Int(motionPixels.minY - clipped.minY),
            width: Int(motionPixels.width), height: Int(motionPixels.height))
        self.overlay = overlay; self.selection = selection
        let isVerification = CommandLine.arguments.contains("--verify-scroll") || CommandLine.arguments.contains("--verify-settings-scroll")
        verification = isVerification
        self.diagnostics = ScrollDiagnostics(width: crop.width, height: crop.height, directory: verificationDirectory,
                                             recordPixels: isVerification)
        self.diagnostics.record("scroll_target", ["source": target?.source ?? "selection",
            "requested": NSStringFromRect(requested), "matching_viewport": NSStringFromRect(targetRect),
            "selection_preserved": true])
        self.stitcher = ScrollStitcher(pixels: rgba, width: crop.width, height: crop.height,
            diagnostics: diagnostics, motionRegion: ScrollStitcher.accessibilityRegion(
                target != nil && motionPixels == candidatePixels ? region : nil, width: crop.width, height: crop.height))
        self.width = crop.width; self.frameHeight = crop.height
        screenFrame = screen
        selectionOnScreen = CGRect(x: screen.minX + selection.minX,
                                   y: screen.maxY - selection.maxY,
                                   width: selection.width, height: selection.height)
        previewLayout = ScrollPreviewLayout(screen: screen, selection: selectionOnScreen)
        guidePanel = NSPanel(contentRect: screen, styleMask: [.borderless, .nonactivatingPanel],
                             backing: .buffered, defer: false)
        let toolbarWidth: CGFloat = 358, toolbarHeight: CGFloat = 50
        let toolbarX = max(screen.minX + 8, min(screen.maxX - toolbarWidth - 8,
                                                selectionOnScreen.maxX - toolbarWidth))
        let toolbarY = selectionOnScreen.minY - toolbarHeight - 8 >= screen.minY + 8
            ? selectionOnScreen.minY - toolbarHeight - 8
            : min(screen.maxY - toolbarHeight - 8, selectionOnScreen.maxY + 8)
        toolbarPanel = CapturePanel(contentRect: CGRect(x: toolbarX, y: toolbarY,
                                                        width: toolbarWidth, height: toolbarHeight),
                                    styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        previewPanel = NSPanel(contentRect: CGRect(x: 0, y: 0, width: 1, height: max(1, selection.height)),
                               styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        toolHint = CaptureToolHint(screenFrame: screen)
        super.init()
        guidePanel.isOpaque = false
        guidePanel.backgroundColor = .clear
        guidePanel.hasShadow = false
        guidePanel.ignoresMouseEvents = true
        guidePanel.hidesOnDeactivate = false
        guidePanel.level = .screenSaver
        guidePanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        guidePanel.isReleasedWhenClosed = false
        guidePanel.contentView = ScrollSelectionView(frame: CGRect(origin: .zero, size: screen.size),
                                                     selection: selection,
                                                     pixelSize: CGSize(width: crop.width, height: crop.height))
        toolbarPanel.level = .screenSaver
        toolbarPanel.hidesOnDeactivate = false
        toolbarPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        toolbarPanel.isReleasedWhenClosed = false
        toolbarPanel.isOpaque = false
        toolbarPanel.backgroundColor = .clear
        let toolbar = NSStackView(frame: CGRect(x: 0, y: 0, width: toolbarWidth, height: toolbarHeight))
        toolbar.orientation = .horizontal
        toolbar.alignment = .centerY
        toolbar.spacing = 7
        toolbar.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        autoScrollButton.isBordered = false
        autoScrollButton.font = .systemFont(ofSize: 13, weight: .medium)
        autoScrollButton.wantsLayer = true
        autoScrollButton.layer?.cornerRadius = SnipRadius.button
        autoScrollButton.layer?.cornerCurve = .continuous
        autoScrollButton.widthAnchor.constraint(equalToConstant: 90).isActive = true
        autoScrollButton.heightAnchor.constraint(equalToConstant: 30).isActive = true
        autoScrollButton.target = self
        autoScrollButton.action = #selector(toggleAutoScroll)
        updateAutoScrollButton()
        directionButton.isBordered = false
        directionButton.font = .systemFont(ofSize: 12, weight: .medium)
        directionButton.wantsLayer = true
        directionButton.layer?.cornerRadius = SnipRadius.button
        directionButton.layer?.cornerCurve = .continuous
        directionButton.widthAnchor.constraint(equalToConstant: 60).isActive = true
        directionButton.heightAnchor.constraint(equalToConstant: 30).isActive = true
        directionButton.target = self
        directionButton.action = #selector(toggleDirection)
        updateDirectionButton()
        let editButton = captureToolbarButton(symbol: "pencil", title: "编辑拼接截图 ⌘E",
                                               target: self, action: #selector(editPressed))
        let saveAsButton = captureToolbarButton(symbol: "square.and.arrow.down", title: "另存为 ⌘S",
                                                 target: self, action: #selector(saveAsPressed))
        let cancelButton = captureToolbarButton(symbol: "xmark", title: "取消 Esc",
                                                 target: self, action: #selector(cancelPressed))
        let completeButton = captureToolbarButton(symbol: "checkmark", title: "完成 Return · 分页复制 Shift + Return",
                                                   target: self, action: #selector(completePressed))
        for button in [autoScrollButton, directionButton, editButton, saveAsButton, cancelButton, completeButton] {
            button.hint = toolHint
            toolbar.addArrangedSubview(button)
        }
        toolbarPanel.contentView = CaptureGlassView(content: toolbar, cornerRadius: 16)
        previewPanel.level = .screenSaver
        previewPanel.hidesOnDeactivate = false
        previewPanel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        previewPanel.isReleasedWhenClosed = false
        previewPanel.isOpaque = false
        previewPanel.hasShadow = false
        previewPanel.animationBehavior = .none
        previewPanel.backgroundColor = .clear
        previewPanel.ignoresMouseEvents = true
        previewImage.autoresizingMask = [.width, .height]
        previewPanel.contentView = previewImage
        requestPreview(immediate: true)
        AnnotationColorPanel.shared.dismiss(ownedBy: overlay.panel)
        overlay.panel.orderOut(nil)
        guidePanel.orderFrontRegardless()
        toolbarPanel.orderFrontRegardless()
        // Fixture verification drives its own windows and must not be ended by
        // unrelated pointer activity in the user's desktop session.
        if !isVerification { startOutsideClickMonitor() }
        streamTask = Task { [weak self] in await self?.startStream() }
    }
    private func startOutsideClickMonitor() {
        guard clickMonitor == nil, active, !verification else { return }
        let events: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown,
            .leftMouseDragged, .rightMouseDragged, .otherMouseDragged, .scrollWheel]
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] event in
            self?.handleInput(event, local: false)
        }
        localMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.handleInput(event, local: true)
            return event
        }
    }
    private func handleInput(_ event: NSEvent, local: Bool) {
        guard active, !AutoScrollDestination.isOurWheel(event) else { return }
        // Let the toolbar handle its own mouse-down/up pair. In particular,
        // pausing on down and toggling again on up would immediately restart.
        if local && event.window === toolbarPanel && event.type != .scrollWheel { return }
        if autoScrollRequested {
            stopAutoScroll(status: "已暂停自动滚动", reason: "user_input")
            if event.type != .leftMouseDown || !selectionOnScreen.contains(NSEvent.mouseLocation) { return }
        }
        guard !local, event.type == .leftMouseDown || event.type == .rightMouseDown else { return }
        let point = NSEvent.mouseLocation
        let edgeDistance = abs(point.x - selectionOnScreen.midX)
        if event.type == .leftMouseDown, edgeDistance >= selectionOnScreen.width * 0.25,
           edgeDistance <= selectionOnScreen.width * 0.5 + 80 {
            let screenPoint = CGPoint(x: point.x, y: (NSScreen.screens.first?.frame.maxY ?? 0) - point.y)
            if let target = autoScrollWindow,
               ScrollTarget.window(at: screenPoint, retainedOwnWindowIDs: [])?.id == target.id,
               point.y >= selectionOnScreen.minY, point.y <= selectionOnScreen.maxY {
                stitcher.indicateDirection(previous: point.x < selectionOnScreen.midX)
                return
            }
        }
        if !selectionOnScreen.contains(point) && !toolbarPanel.frame.contains(point) {
            close()
            onCancel?()
        }
    }
    private func stopOutsideClickMonitor() {
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor); self.clickMonitor = nil }
        if let localMonitor { NSEvent.removeMonitor(localMonitor); self.localMonitor = nil }
    }
    func close() {
        guard active else { return }
        active = false
        toolHint.close()
        previewScheduled?.cancel()
        previewScheduled = nil
        stopAutoScroll()
        diagnostics.record("closed")
        diagnostics.flush()
        stitcher.stop()
        streamTask?.cancel(); streamTask = nil
        if let stream {
            let output = streamOutput
            Task { try? await stream.stopCapture(); _ = output }
        }
        stream = nil; streamOutput = nil
        stopOutsideClickMonitor()
        guidePanel.close(); toolbarPanel.close(); previewPanel.close()
    }
    private var acknowledgedRisk: String?

    private func reviewedImage() -> ([UInt8], Int, Int)? {
        let (image, warning) = stitcher.checkedSnapshot()
        if let warning {
            let key = "\(image.1)x\(image.2):\(warning)"
            if acknowledgedRisk != key {
                acknowledgedRisk = key
                showStatus("\(warning)，请检查预览，再按一次继续")
                return nil
            }
        }
        acknowledgedRisk = nil
        return image
    }

    @objc private func editPressed() {
        guard active else { return }
        stopAutoScroll()
        guard let (pixels, width, height) = reviewedImage() else { return }
        guard let image = CaptureService.cgImage(pixels, width: width, height: height) else { return }
        close()
        onEdit?(image)
    }
    @objc private func completePressed() { finish(.standard) }

    func reportPageCopyFailure() { showStatus("分页复制失败，请重试", untilProgress: false) }

    private func finish(_ mode: CaptureFinish) {
        guard active else { return }
        stopAutoScroll()
        guard let (pixels, width, height) = reviewedImage() else { return }
        stopOutsideClickMonitor()
        onComplete?(pixels, width, height, mode)
        startOutsideClickMonitor()
    }
    @objc private func saveAsPressed() {
        guard active else { return }
        stopAutoScroll()
        guard let (pixels, width, height) = reviewedImage() else { return }
        stopOutsideClickMonitor()
        NSApp.activate(ignoringOtherApps: true)
        onComplete?(pixels, width, height, .saveAs)
        if active { overlay.activatePreviousApp() }
        startOutsideClickMonitor()
    }
    @objc private func cancelPressed() {
        guard active else { return }
        close()
        onCancel?()
    }
    func handleKeyboardAction(_ action: ScrollCaptureKeyAction) {
        switch action {
        case .cancel: cancelPressed()
        case .edit: editPressed()
        case .complete: completePressed()
        case .copyPages: finish(.pages(horizontal: stitcher.detectedHorizontal ?? false))
        case .saveAs: saveAsPressed()
        case .toggleAutoScroll: toggleAutoScroll()
        }
    }
    @objc func toggleAutoScroll() {
        guard active, autoScrollButton.isEnabled else { return }
        if autoScrollRequested {
            stopAutoScroll(status: "已暂停自动滚动", reason: "paused")
            return
        }
        guard let autoScrollWindow else {
            showStatus("选区中央没有可滚动的窗口")
            return
        }
        guard MacCapabilities.directedScroll.canRun else {
            showStatus("自动滚动需要辅助功能权限，可手动滚动")
            return
        }
        guard let route = AutoScrollDestination(target: autoScrollWindow, point: autoScrollPoint,
                area: autoScrollArea, retained: overlay.captured.retainedOwnWindowIDs), route.isCurrent() else {
            showStatus("请让滚动区域保持可见，或手动滚动")
            return
        }
        destination = route
        updateAutoScrollButton()
        requestPreview(immediate: true)
        startAutoScrollIfReady()
    }
    private func updateAutoScrollButton() {
        let title = autoScrollRequested ? "暂停滚动" : "自动滚动"
        let hint = "\(title) ⇧L"
        autoScrollButton.title = title
        autoScrollButton.setAccessibilityLabel(hint)
        autoScrollButton.isSelectedTool = autoScrollRequested
        toolHint.refresh(autoScrollButton)
    }
    @objc func toggleDirection() {
        guard active, stitcher.detectedHorizontal == nil else { return }
        let next = !(preferredHorizontal ?? driveHorizontal)
        preferredHorizontal = next
        driveHorizontal = next
        triedAlternateAxis = true
        updateDirectionButton()
        if autoScrollRequested, let frame = streamOutput?.latestFeedback {
            pacer = AutoScrollPacer(height: driveHorizontal ? autoScrollArea.width : autoScrollArea.height,
                                    position: frame.state.position, now: ProcessInfo.processInfo.systemUptime,
                                    initialFrame: frame.state.frames)
            diagnostics.record("auto_axis_manual", ["horizontal": driveHorizontal])
            showStatus(driveHorizontal ? "已切换为横向自动滚动" : "已切换为纵向自动滚动", untilProgress: true)
        } else {
            showStatus(driveHorizontal ? "下次自动滚动将优先横向" : "下次自动滚动将优先纵向", untilProgress: true)
        }
    }
    private func updateDirectionButton() {
        let locked = stitcher.detectedHorizontal
        let horizontal = locked ?? preferredHorizontal ?? driveHorizontal
        directionButton.title = horizontal ? "↔ 横向" : "↕ 纵向"
        directionButton.isEnabled = locked == nil
        let hint: String
        if let locked {
            hint = locked ? "已锁定横向滚动" : "已锁定纵向滚动"
        } else {
            hint = horizontal ? "当前横向优先 · 点击切换为纵向" : "当前纵向 · 点击切换为横向"
        }
        directionButton.setAccessibilityLabel(hint)
        directionButton.isSelectedTool = preferredHorizontal != nil
        toolHint.refresh(directionButton)
    }
    private func startAutoScrollIfReady() {
        guard active, isReady, autoScrollRequested, displayLink == nil,
              let frame = streamOutput?.latestFeedback else { return }
        driveHorizontal = stitcher.detectedHorizontal ?? preferredHorizontal ?? true
        triedAlternateAxis = preferredHorizontal != nil
        updateDirectionButton()
        let probeLimit: TimeInterval = (!triedAlternateAxis && stitcher.detectedHorizontal == nil) ? 0.24 : 0.85
        let driver = AutoScrollPacer(height: driveHorizontal ? autoScrollArea.width : autoScrollArea.height, position: frame.state.position,
                                     now: ProcessInfo.processInfo.systemUptime, initialFrame: frame.state.frames,
                                     initialStallLimit: probeLimit)
        pacer = driver
        diagnostics.record("auto_started", ["horizontal": driveHorizontal, "points_per_second": driver.speed, "position": frame.state.position])
        showStatus(driveHorizontal ? "正在横向自动滚动…" : "正在纵向自动滚动…", untilProgress: false)
        let link = overlay.captured.screen.displayLink(target: self, selector: #selector(advance(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        displayLink = link
        link.add(to: .main, forMode: .common)
    }

    @objc private func advance(_ link: CADisplayLink) {
        guard active, link === displayLink, let destination, let frame = streamOutput?.latestFeedback,
              var driver = pacer else { return }
        if stitcher.detectedHorizontal != nil && directionButton.isEnabled {
            updateDirectionButton()
        }
        guard destination.isCurrent() else {
            stopAutoScroll(status: "滚动目标已变化", reason: "target_changed")
            return
        }
        let step = driver.tick(now: ProcessInfo.processInfo.systemUptime, feedback: frame)
        pacer = driver
        switch step {
        case .wait: break
        case .unlocated: stopAutoScroll(status: "暂时无法确定位置，请稍停或回滚", reason: "unlocated")
        case .stopped:
            // Only try the other axis before the first movement. Reaching
            // the end of a tracked document must never turn a corner.
            if !triedAlternateAxis, stitcher.detectedHorizontal == nil, driver.events > 0 {
                triedAlternateAxis = true
                driveHorizontal.toggle()
                updateDirectionButton()
                showStatus(driveHorizontal ? "正在横向自动滚动…" : "正在纵向自动滚动…", untilProgress: false)
                pacer = AutoScrollPacer(height: driveHorizontal ? autoScrollArea.width : autoScrollArea.height,
                                        position: frame.state.position, now: ProcessInfo.processInfo.systemUptime,
                                        initialFrame: frame.state.frames)
                diagnostics.record("auto_axis_retry", ["horizontal": driveHorizontal])
                return
            }
            stopAutoScroll(status: "页面已停住，可手动继续或完成截图", reason: "no_progress")
        case .send(let points):
            if !destination.send(points, horizontal: driveHorizontal) {
                stopAutoScroll(status: "无法自动滚动，可手动继续", reason: "unsupported")
            }
        }
    }

    private func stopAutoScroll(status: String? = nil, reason: String = "finished") {
        let wasRequested = autoScrollRequested
        displayLink?.invalidate()
        displayLink = nil
        destination = nil
        if wasRequested {
            diagnostics.record("auto_stopped", ["reason": reason, "events": pacer?.events ?? 0,
                "sent_points": pacer?.points ?? 0, "position": streamOutput?.latestFeedback?.state.position ?? 0])
            updateAutoScrollButton()
            requestPreview(immediate: true)
        }
        pacer = nil
        if wasRequested || status != nil {
            // Keep explicit pauses and target changes visible despite a late
            // in-flight frame. Retire a transient warning on successful recovery.
            let recoverable = ["no_progress", "unlocated", "unsupported", "frame_size"].contains(reason)
            showStatus(status, untilProgress: recoverable)
        }
    }
    private func disableAutoScroll(status: String) {
        stopAutoScroll(status: status)
        autoScrollButton.isEnabled = false
    }
    // At most one render plus one bit of pending work. A mode change invalidates
    // the old result, but an ordinary extension must not starve a slow renderer.
    private func requestPreview(immediate: Bool = false) {
        guard active else { return }
        if immediate {
            previewRevision += 1
            previewScheduled?.cancel()
            previewScheduled = nil
            lastPreviewUpdate = 0
        }
        previewDirty = true
        guard !renderingPreview, previewScheduled == nil else { return }
        let interval = autoScrollRequested ? 1.0 / 30 : 0.15
        let delay = max(0, lastPreviewUpdate + interval - ProcessInfo.processInfo.systemUptime)
        let item = DispatchWorkItem { [weak self] in self?.renderPreview() }
        previewScheduled = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func renderPreview() {
        previewScheduled = nil
        guard active else { return }
        previewDirty = false
        renderingPreview = true
        lastPreviewUpdate = ProcessInfo.processInfo.systemUptime
        let revision = previewRevision
        let scale = overlay.captured.screen.backingScaleFactor
        let following = autoScrollRequested
        let layout = previewLayout
        previewQueue.async { [weak self, stitcher, frameHeight] in
            let result = ScrollPreviewFrame.render(stitcher: stitcher, initialHeight: frameHeight,
                layout: layout, scale: scale, following: following)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active else { return }
                self.renderingPreview = false
                if revision == self.previewRevision, let result {
                    self.previewLayout = result.layout
                    self.previewImage.followsBottom = result.following && !result.horizontal
                    self.previewImage.followsRight = result.following && result.horizontal
                    if self.previewPanel.frame != result.frame {
                        self.previewPanel.setFrame(result.frame, display: false)
                    }
                    self.previewImage.image = result.image
                    if !self.previewPanel.isVisible {
                        self.previewPanel.order(.below, relativeTo: self.toolbarPanel.windowNumber)
                    }
                }
                if self.previewDirty { self.requestPreview() }
            }
        }
    }
    private func startStream() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard active else { return }
            guard let id = overlay.captured.screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber,
                  let display = content.displays.first(where: { $0.displayID == id.uint32Value }) else {
                throw CaptureError.noDisplay
            }
            let filter = CaptureService.contentFilter(display: display, content: content, strict: true, diagnostics: diagnostics,
                retainedOwnWindowIDs: overlay.captured.retainedOwnWindowIDs)
            let config = SCStreamConfiguration()
            config.sourceRect = sourceRect
            config.width = width
            config.height = frameHeight
            config.preservesAspectRatio = false
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.colorSpaceName = CGColorSpace.sRGB
            config.minimumFrameInterval = CMTime(value: 1, timescale: 60)
            // Keep capture buffering bounded for Retina/4K selections. A deep
            // queue cannot compensate for a processor slower than the stream.
            let bytesPerFrame = width * frameHeight * 4
            config.queueDepth = max(3, min(8, 96 * 1024 * 1024 / max(1, bytesPerFrame)))
            config.showsCursor = false
            diagnostics.record("stream_configuration", ["source_rect": NSStringFromRect(sourceRect),
                "screen_rect": NSStringFromRect(screenFrame), "width": width, "height": frameHeight,
                "point_pixel_scale": filter.pointPixelScale, "display_id": display.displayID,
                "queue_depth": config.queueDepth, "requested_fps": 60])
            let output = ScrollFrameOutput(stitcher: stitcher,
                onStitched: { [weak self] newHeight in
                    Task { @MainActor [weak self] in self?.didStitch(height: newHeight) }
                }, onRebased: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.active else { return }
                        self.isReady = true
                        self.requestPreview(immediate: true)
                        // The user may have paused or switched apps before the
                        // first frame came in. Do not overwrite that status or
                        // bring the previous application back to the foreground.
                        if let guide = self.guidePanel.contentView as? ScrollSelectionView,
                           guide.status == ScrollSelectionView.preparing { guide.status = nil }
                        self.startAutoScrollIfReady()
                    }
                }, onNoOverlap: { [weak self] in
                    Task { @MainActor [weak self] in
                        guard let self, self.active else { return }
                        if self.stitcher.isCarousel { self.showStatus("图片未完整显示，请框选整排图片") }
                        else { self.stopAutoScroll(status: "暂时无法确定位置，请稍停或回滚", reason: "unlocated") }
                    }
                }, onLimit: { [weak self] in
                    Task { @MainActor [weak self] in self?.disableAutoScroll(status: "已达到截图长度或内存上限") }
                }, onIncompatibleFrame: { [weak self] in
                    Task { @MainActor [weak self] in self?.stopAutoScroll(status: "高速采集画面尺寸异常", reason: "frame_size") }
                }, onStopped: { [weak self] error in
                    Task { @MainActor [weak self] in self?.disableAutoScroll(status: "高速采集已中断") }
                    NSLog("SnipCue scroll stream stopped: %@", String(describing: error))
                }, diagnostics: diagnostics)
            let stream = SCStream(filter: filter, configuration: config, delegate: output)
            let queue = DispatchQueue(label: "SnipCue.scroll.frames", qos: .userInitiated)
            try stream.addStreamOutput(output, type: .screen, sampleHandlerQueue: queue)
            self.stream = stream; self.streamOutput = output
            output.startPageTimer(on: queue)
            try await stream.startCapture()
            if !active {
                try? await stream.stopCapture()
            }
        } catch {
            guard active else { return }
            disableAutoScroll(status: "高速采集启动失败")
            NSLog("SnipCue scroll stream failed: %@", String(describing: error))
        }
    }
    private func showStatus(_ message: String?, untilProgress: Bool = true) {
        guard active else { return }
        clearStatusOnRecovery = untilProgress && message != nil
        (guidePanel.contentView as? ScrollSelectionView)?.status = message
    }
    private func didStitch(height: Int) {
        guard active else { return }
        if let guide = guidePanel.contentView as? ScrollSelectionView,
           let frame = streamOutput?.latestFeedback {
            guide.pixelSize = CGSize(width: frame.state.width, height: frame.state.height)
            if clearStatusOnRecovery && frame.unlocatedSince == nil { showStatus(nil) }
        }
        requestPreview()
    }
}

private struct ScrollPreviewFrame {
    let image: CGImage
    let frame: CGRect
    let following: Bool
    let horizontal: Bool
    let layout: ScrollPreviewLayout

    static func render(stitcher: ScrollStitcher, initialHeight: Int, layout: ScrollPreviewLayout,
                       scale: CGFloat, following: Bool) -> Self? {
        var next = layout
        var frame = CGRect.zero
        var horizontal = false
        let preview = stitcher.previewSnapshot(followingBottom: following) { state in
            horizontal = state.isHorizontal
            if following && horizontal {
                frame = next.followingHorizontalFrame(imageHeight: state.height, initialWidth: stitcher.width)
            } else if following {
                frame = next.followingFrame(imageWidth: state.width, initialHeight: initialHeight)
            } else {
                frame = next.frame(imageWidth: state.width, imageHeight: state.height,
                    origin: state.origin, initialHeight: initialHeight, horizontal: state.isHorizontal)
            }
            return (max(1, Int(ceil(frame.width * scale))), max(1, Int(ceil(frame.height * scale))))
        }
        guard let image = CaptureService.cgImage(preview.pixels, width: preview.width, height: preview.height) else { return nil }
        return Self(image: image, frame: frame, following: following, horizontal: horizontal, layout: next)
    }
}
