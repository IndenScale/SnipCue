import AppKit
import SwiftUI

func scrollCaptureIcon() -> NSImage {
    let image = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { _ in
        NSColor.black.setStroke()
        let frame = NSBezierPath()
        frame.lineWidth = 1.7
        frame.lineCapStyle = .round
        frame.lineJoinStyle = .round
        frame.move(to: CGPoint(x: 3, y: 14))
        frame.line(to: CGPoint(x: 3, y: 17))
        frame.curve(to: CGPoint(x: 5, y: 19), controlPoint1: CGPoint(x: 3, y: 18.2), controlPoint2: CGPoint(x: 3.8, y: 19))
        frame.line(to: CGPoint(x: 15, y: 19))
        frame.curve(to: CGPoint(x: 17, y: 17), controlPoint1: CGPoint(x: 16.2, y: 19), controlPoint2: CGPoint(x: 17, y: 18.2))
        frame.line(to: CGPoint(x: 17, y: 14))
        frame.move(to: CGPoint(x: 3, y: 6))
        frame.line(to: CGPoint(x: 3, y: 3))
        frame.curve(to: CGPoint(x: 5, y: 1), controlPoint1: CGPoint(x: 3, y: 1.8), controlPoint2: CGPoint(x: 3.8, y: 1))
        frame.line(to: CGPoint(x: 15, y: 1))
        frame.curve(to: CGPoint(x: 17, y: 3), controlPoint1: CGPoint(x: 16.2, y: 1), controlPoint2: CGPoint(x: 17, y: 1.8))
        frame.line(to: CGPoint(x: 17, y: 6))
        frame.move(to: CGPoint(x: 3, y: 10.6)); frame.line(to: CGPoint(x: 3, y: 9.4))
        frame.move(to: CGPoint(x: 17, y: 10.6)); frame.line(to: CGPoint(x: 17, y: 9.4))
        frame.move(to: CGPoint(x: 10, y: 5)); frame.line(to: CGPoint(x: 10, y: 15))
        frame.move(to: CGPoint(x: 7.4, y: 12.4)); frame.line(to: CGPoint(x: 10, y: 15)); frame.line(to: CGPoint(x: 12.6, y: 12.4))
        frame.move(to: CGPoint(x: 7.4, y: 7.6)); frame.line(to: CGPoint(x: 10, y: 5)); frame.line(to: CGPoint(x: 12.6, y: 7.6))
        frame.stroke()
        return true
    }
    image.isTemplate = true
    return image
}

extension EditTool {
    var label: String {
        switch self {
        case .select: "调整"; case .rectangle: "矩形"; case .ellipse: "椭圆"; case .arrow: "箭头"
        case .pencil: "画笔"; case .text: "文字"; case .mosaic: "马赛克"
        }
    }
    var symbol: String {
        switch self {
        case .select: "arrow.up.left.and.arrow.down.right"; case .rectangle: "square"
        case .ellipse: "circle"; case .arrow: "arrow.up.right"; case .pencil: "pencil"
        case .text: "textformat"; case .mosaic: "square.grid.3x3.fill"
        }
    }
}

private typealias Annotation = AnnotationMark<NSColor>

final class CapturePanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if let canvas = firstResponder as? OverlayCanvas,
           event.modifierFlags.intersection([.command,.control,.option,.shift]) == .command,
           event.charactersIgnoringModifiers == "a" {
            canvas.keyDown(with: event)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

final class OverlayToolButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    weak var hint: CaptureToolHint?
    var isSelectedTool = false { didSet { if oldValue != isSelectedTool { updateAppearance(animated: true) } } }
    var tintColor: NSColor = .labelColor { didSet { updateAppearance(animated: false) } }
    private var isHovered = false { didSet { if oldValue != isHovered { updateAppearance(animated: true) } } }
    private var isPressed = false { didSet { if oldValue != isPressed { updatePressTransform() } } }
    private var hoverTrackingArea: NSTrackingArea?

    private func updateAppearance(animated: Bool) {
        let background: NSColor = isSelectedTool
            ? .controlAccentColor.withAlphaComponent(isHovered ? 0.24 : 0.18)
            : isHovered ? .labelColor.withAlphaComponent(0.11) : .clear
        let borderColor: NSColor = isSelectedTool
            ? .controlAccentColor.withAlphaComponent(0.32)
            : isHovered ? .white.withAlphaComponent(0.14) : .clear
        let apply = {
            self.layer?.backgroundColor = background.cgColor
            self.layer?.borderWidth = (self.isSelectedTool || self.isHovered) ? 0.5 : 0
            self.layer?.borderColor = borderColor.cgColor
        }
        if animated {
            SnipAppKit.animateLayer(duration: SnipMotion.microDuration, timing: SnipMotion.microCurve, changes: apply)
        } else {
            SnipAppKit.animateLayer(duration: 0, changes: apply)
        }
        contentTintColor = isSelectedTool ? .controlAccentColor : tintColor
    }

    private func updatePressTransform() {
        guard let layer else { return }
        let scale: CGFloat = (isPressed && !SnipMotion.reduceMotion) ? 0.93 : 1.0
        let cx = bounds.midX, cy = bounds.midY
        var t = CATransform3DIdentity
        if scale != 1.0 {
            t = CATransform3DTranslate(t, cx, cy, 0)
            t = CATransform3DScale(t, scale, scale, 1)
            t = CATransform3DTranslate(t, -cx, -cy, 0)
        }
        SnipAppKit.animateLayer(duration: isPressed ? 0.08 : 0.16, timing: SnipMotion.microCurve) {
            layer.transform = t
        }
    }

    override func updateTrackingAreas() {
        if let hoverTrackingArea { removeTrackingArea(hoverTrackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverTrackingArea = area
        super.updateTrackingAreas()
    }
    override func mouseEntered(with event: NSEvent) { isHovered = true; hint?.enter(self) }
    override func mouseExited(with event: NSEvent) { isHovered = false; hint?.leave(self) }
    override func mouseDown(with event: NSEvent) {
        hint?.dismiss()
        isPressed = true
        super.mouseDown(with: event)
        isPressed = false
    }
}

func captureToolbarButton(symbol: String, title: String, target: AnyObject, action: Selector) -> OverlayToolButton {
    let button = OverlayToolButton(frame: CGRect(x: 0, y: 0, width: 38, height: 30))
    let configuration = NSImage.SymbolConfiguration(pointSize: 18, weight: .medium)
    if let source = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?.withSymbolConfiguration(configuration) {
        let icon = NSImage(size: NSSize(width: 20, height: 20), flipped: false) { canvas in
            let size = source.size
            guard size.width > 0, size.height > 0 else { return false }
            let scale = min(20 / size.width, 20 / size.height)
            let width = size.width * scale, height = size.height * scale
            source.draw(in: CGRect(x: (canvas.width - width) / 2, y: (canvas.height - height) / 2,
                                   width: width, height: height))
            return true
        }
        icon.isTemplate = true
        button.image = icon
    }
    button.imagePosition = .imageOnly
    button.imageScaling = .scaleNone
    button.setAccessibilityLabel(title)
    button.isBordered = false
    button.contentTintColor = .labelColor
    button.wantsLayer = true
    button.layer?.cornerRadius = SnipRadius.button
    button.layer?.cornerCurve = .continuous
    button.layer?.backgroundColor = NSColor.clear.cgColor
    button.widthAnchor.constraint(equalToConstant: 38).isActive = true
    button.heightAnchor.constraint(equalToConstant: 30).isActive = true
    button.target = target
    button.action = action
    return button
}

@MainActor final class OverlayController: NSObject {
    let captured: CapturedScreen
    private let previousApp: NSRunningApplication?
    let panel: CapturePanel
    let canvas: OverlayCanvas
    private(set) var recognitionPanel: RecognitionPanelController?
    private var textModel: RecognitionModel?
    private let textPasteboard: NSPasteboard
    private let textRecognizer: RecognitionOperation
    var onComplete: (([UInt8], Int, Int, CaptureFinish) -> Void)?
    var onPin: ((CGImage, CGRect, PinPlacement) -> Void)?
    var onPinText: ((RecognitionModel, NSScreen, CGRect?, Bool) -> Void)?
    var onCancel: (() -> Void)?
    var screenSelectionFrame: CGRect? {
        guard let selection = canvas.selection else { return nil }
        return panel.convertToScreen(canvas.convert(selection, to: nil))
    }
    var onRecord: ((CGRect, Bool) -> Void)?
    var onBackgroundRecord: ((CapturedWindow) -> Void)?
    enum ScrollMode { case manual, automatic }
    var onScroll: ((CGRect, ScrollMode) -> Void)?
    init(captured: CapturedScreen, mode: CaptureMode, textPasteboard: NSPasteboard = .general,
         textRecognizer: ((CGImage) async throws -> String)? = nil,
         textStream: @escaping RecognitionOperation = TextRecognitionService.recognizeStreaming) {
        self.captured = captured
        self.textPasteboard = textPasteboard
        if let textRecognizer { self.textRecognizer = { image, _ in try await textRecognizer(image) } }
        else { self.textRecognizer = textStream }
        self.previousApp = NSWorkspace.shared.frontmostApplication
        // Editing uses a nonactivating panel. Initial keyboard focus is deferred
        // separately below, because even a nonactivating key panel closes menus.
        panel = CapturePanel(contentRect: captured.screen.frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        let screenSize = captured.screen.frame.size
        canvas = OverlayCanvas(frame: CGRect(origin: .zero, size: screenSize), captured: captured, mode: mode)
        super.init()
        canvas.controller = self
        panel.contentView = canvas
        panel.level = .screenSaver
        // Join the current Stage Manager set instead of switching app sets.
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .stationary, .ignoresCycle]
        panel.animationBehavior = .none
        panel.isOpaque = captured.image != nil
        panel.backgroundColor = captured.image == nil ? .clear : .black
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        // Even a nonactivating panel dismisses an NSMenu when made key. Show
        // the selection panel without taking keyboard focus; claim it only when
        // the user starts selecting/editing. The event tap forwards initial
        // keyboard actions (including Escape) to this panel.
        panel.orderFrontRegardless()
        panel.makeFirstResponder(canvas)
    }
    func activatePreviousApp() {
        // Restore focus only when SnipCue owns it. A click or app switch during
        // capture must not be undone when the user later closes the session.
        if previousApp?.bundleIdentifier != Bundle.main.bundleIdentifier,
           NSWorkspace.shared.frontmostApplication?.processIdentifier == getpid() {
            previousApp?.activate(options: [])
        }
    }
    func close(restorePreviousApp: Bool = true) {
        canvas.toolHint.dismiss()
        canvas.cancelSampling()
        textModel?.cancel(); textModel = nil
        dismissRecognition(restore: false)
        AnnotationColorPanel.shared.dismiss(ownedBy: panel)
        panel.orderOut(nil); panel.close()
        if restorePreviousApp { activatePreviousApp() }
    }
    func cancel() { close(); onCancel?() }
    func finish(saveAs: Bool = false) {
        guard canvas.mode != .text else { extractSelectedText(); return }
        canvas.commitText()
        if canvas.needsSample {
            canvas.sample { [weak self] in self?.finish(saveAs: saveAs) }
            return
        }
        guard let result = canvas.renderedRGBA() else { NSSound.beep(); return }
        onComplete?(result.0, result.1, result.2, saveAs ? .saveAs : .standard)
    }
    func extractSelectedText() {
        if canvas.needsSample {
            canvas.sample { [weak self] in self?.extractSelectedText() }
            return
        }
        guard recognitionPanel == nil, canvas.cropImage() != nil else { return }
        let model = RecognitionModel(pasteboard: textPasteboard)
        textModel = model
        canvas.extractingText = true
        showOCR(model: model)
    }
    func showOCR(model: RecognitionModel? = nil) {
        canvas.commitText()
        if canvas.needsSample {
            canvas.sample { [weak self] in self?.showOCR(model: model) }
            return
        }
        guard let crop = canvas.cropImage(), let selection = canvas.selection else { return }
        dismissRecognition()
        let exitOverlay = canvas.mode == .text || Preferences.shared.ocrOverlayBehavior == .exitOverlay
        let screenSelection = panel.convertToScreen(canvas.convert(selection, to: nil))
        let result = RecognitionPanelController(image: crop,
            selection: screenSelection, screen: captured.screen.visibleFrame, model: model, recognize: textRecognizer,
            reselect: { [weak self] in
                guard let self else { return }
                if exitOverlay {
                    self.cancel()
                    return
                }
                self.dismissRecognition(restore: false)
                self.canvas.prepareForReselection()
                self.panel.makeKeyAndOrderFront(nil)
                self.panel.makeFirstResponder(self.canvas)
            },
            onPin: onPinText == nil ? nil : { [weak self] pinnedModel, sourceFrame, automatic in
                guard let self else { return }
                self.recognitionPanel = nil
                self.textModel = nil
                self.canvas.extractingText = false
                self.onPinText?(pinnedModel, self.captured.screen, sourceFrame, automatic)
            },
            onDismiss: { [weak self] in
                guard let self else { return }
                self.recognitionPanel = nil; self.textModel = nil; self.canvas.extractingText = false
                if exitOverlay { self.cancel(); return }
                self.panel.makeKeyAndOrderFront(nil)
                self.panel.makeFirstResponder(self.canvas)
            })
        result.model.addRecognitionFinishedObserver { [weak self] in
            self?.canvas.extractingText = false
        }
        recognitionPanel = result
        textModel = result.model; canvas.extractingText = result.model.recognizing
        if result.usesComparison || exitOverlay { panel.orderOut(nil) }
        result.show()
    }
    func dismissRecognition(restore: Bool = true) {
        recognitionPanel?.dismiss(restore: restore)
        recognitionPanel = nil
        textModel = nil; canvas.extractingText = false
    }
}

@MainActor final class OverlayCanvas: NSView, NSTextViewDelegate {
    weak var controller: OverlayController?
    let captured: CapturedScreen
    let mode: CaptureMode
    var extractingText = false { didSet { needsDisplay = true } }
    private(set) var imageRect: CGRect
    private var frozen: CGImage? { didSet { needsDisplay = true } }
    private var sampling: Task<Void, Never>?
    private var sampleError: String?
    private(set) var originalCount = 0
    private var fetchingOriginals = false
    var needsSample: Bool { captured.image == nil && frozen == nil && !isStitched }

    func cancelSampling() {
        sampling?.cancel()
        sampling = nil
        fetchingOriginals = false
        sampleError = nil
        needsDisplay = true
    }

    func sample(then action: @escaping @MainActor () -> Void) {
        guard needsSample, sampling == nil, dragKind == 0, selectionReady, let rect = selection,
              rect.width >= 2, rect.height >= 2 else { return }
        sampleError = nil
        needsDisplay = true
        let surface = captured
        sampling = Task { [weak self] in
            do {
                let frame = try await CaptureService.sample(surface, rect: rect)
                guard !Task.isCancelled, let self, self.selection == rect else { return }
                self.sampling = nil
                self.frozen = frame
                action()
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.sampling = nil
                self.sampleError = MacCapabilities.screenCapture.canRun ? "采集失败，请重试" : "请允许屏幕录制后重试"
                self.needsDisplay = true
            }
        }
    }

    private func toggleFreeze() {
        guard captured.image == nil, !isStitched, selectionReady else { return }
        if frozen == nil { sample {} }
        else {
            controller?.dismissRecognition()
            frozen = nil
            activateTool(.select)
        }
    }

    private func startScroll(_ mode: OverlayController.ScrollMode) {
        guard !isStitched, selectionReady, let selection, sampling == nil, dragKind == 0 else { return }
        let screen = captured.screen.frame
        let point = CGPoint(x: screen.minX + selection.midX,
                            y: (NSScreen.screens.first?.frame.maxY ?? 0) - screen.maxY + selection.midY)
        guard let target = ScrollTarget.window(at: point, retainedOwnWindowIDs: captured.retainedOwnWindowIDs),
              NSRunningApplication(processIdentifier: target.pid)?.bundleIdentifier == "com.google.Chrome" else {
            startContinuousScroll(mode)
            return
        }
        guard AXIsProcessTrusted() else {
            startContinuousScroll(mode)
            return
        }
        fetchingOriginals = true
        sampleError = nil
        needsDisplay = true
        sampling = Task { [weak self] in
            let result: OriginalPhotos.Result
            do {
                result = try await OriginalPhotos.load(pid: target.pid, point: point)
            } catch {
                guard !Task.isCancelled, let self, self.selection == selection else { return }
                self.cancelSampling()
                if case OriginalPhotos.Failure.ordinaryPage = error {
                    self.startContinuousScroll(mode)
                } else if case OriginalPhotos.Failure.tooLarge = error {
                    self.sampleError = "原图总面积超过 4000 万像素，无法拼接"
                } else {
                    self.sampleError = "未能取得完整原图，请检查网络并将选区中心对准图片后重试"
                }
                return
            }
            guard !Task.isCancelled, let self, self.selection == selection else { return }
            self.cancelSampling()
            self.showStitchedImage(result.image)
            self.originalCount = result.count
            self.window?.makeKeyAndOrderFront(nil)
        }
    }

    private func startContinuousScroll(_ mode: OverlayController.ScrollMode) {
        if needsSample { sample { [weak self] in self?.startContinuousScroll(mode) }; return }
        if let selection { controller?.onScroll?(selection, mode) }
    }

    private var stitchedImage: CGImage?
    private var isStitched: Bool { stitchedImage != nil }
    var selection: CGRect? {
        didSet {
            needsDisplay = true
            if oldValue != selection {
                cancelSampling()
                frozen = nil
                controller?.dismissRecognition()
            }
        }
    }
    private var annotations: [Annotation] = []
    private var redoStack: [Annotation] = []
    private var current: Annotation?
    private var tool: EditTool = .select
    private var dragStart: CGPoint = .zero
    private var initialSelection: CGRect = .zero
    private var dragKind = 0 // 1 new, 2 move, 3...10 resize, 11 annotate, 12 move annotation, 13 pending area click/drag
    private var movingAnnotation = -1
    private var initialPoints: [CGPoint] = []
    private var windowCandidate: CGRect?
    private var selectedWindow: CapturedWindow?
    private var textEditor: NSTextView?
    private var toolbar = NSStackView()
    private var parameterBar = NSStackView()
    private lazy var toolbarSurface = CaptureGlassView(content: toolbar, cornerRadius: 16)
    private lazy var parameterSurface = CaptureGlassView(content: parameterBar, cornerRadius: 12)
    private var selectionReady = false
    private var toolButtons: [EditTool: OverlayToolButton] = [:]
    private var recordButton: OverlayToolButton?
    private var backgroundRecordButton: OverlayToolButton?
    private var scrollButton: OverlayToolButton?
    private var colorPicker: NSHostingView<AnnotationColorPicker>!
    private var presetPicker: NSHostingView<AnnotationPresetPicker>!
    private let parameterLabel = NSTextField(labelWithString: "粗细")
    fileprivate let toolHint = CaptureToolHint()
    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    init(frame: CGRect, captured: CapturedScreen, mode: CaptureMode) {
        self.captured = captured; self.mode = mode; self.imageRect = CGRect(origin: .zero, size: frame.size)
        super.init(frame: frame)
        if mode == .screen { selection = imageRect; selectionReady = true }
        setupToolbar()
        layoutToolbar()
    }
    required init?(coder: NSCoder) { fatalError() }

    func prepareForReselection() {
        commitText()
        annotations.removeAll(); redoStack.removeAll(); current = nil
        originalCount = 0
        stitchedImage = nil; recordButton?.isEnabled = true; scrollButton?.isEnabled = true
        imageRect = bounds
        tool = .select; selectionReady = false; selection = nil
        windowCandidate = nil; selectedWindow = nil
        layoutToolbar()
    }
    private func setupToolbar() {
        toolbar.orientation = .horizontal; toolbar.spacing = 7
        toolbar.alignment = .centerY
        toolbar.edgeInsets = NSEdgeInsets(top: 10, left: 10, bottom: 10, right: 10)
        for t in EditTool.allCases where t != .select {
            toolButtons[t] = addButton(t.symbol, "\(t.label) \(t.rawValue)", tag: t.rawValue, target: #selector(selectTool(_:)))
        }
        separator()
        scrollButton = addButton("rectangle.stack", "自动滚动 L · 手动滚动 ⇧L", tag: 22, target: #selector(actionPressed(_:)))
        scrollButton?.image = scrollCaptureIcon()
        recordButton = addButton("record.circle", "静音快录 R · 录制选项 ⇧R", tag: 28, target: #selector(actionPressed(_:)))
        backgroundRecordButton = addButton("waveform.and.mic", "后台录制 B · 应用声音与分片", tag: 30, target: #selector(actionPressed(_:)))
        backgroundRecordButton?.isHidden = true
        addButton("text.viewfinder", "文字提取 O", tag: 20, target: #selector(actionPressed(_:)))
        addButton("pin", Preferences.shared.pinPlacement == .dock ? "智能贴图 P · 原位贴图 ⇧P" : "原位贴图 P · 智能贴图 ⇧P", tag: 29, target: #selector(actionPressed(_:)))
        separator()
        addButton("arrow.uturn.backward", "撤销 ⌘Z", tag: 23, target: #selector(actionPressed(_:)))
        addButton("arrow.uturn.forward", "重做 ⇧⌘Z", tag: 24, target: #selector(actionPressed(_:)))
        addButton("square.and.arrow.down", "另存为 ⌘S", tag: 25, target: #selector(actionPressed(_:)))
        addButton("xmark", "取消 Esc", tag: 26, target: #selector(actionPressed(_:))).tintColor = .systemRed
        addButton("checkmark", "完成 Return", tag: 27, target: #selector(actionPressed(_:))).tintColor = .systemGreen
        addSubview(toolbarSurface)
        parameterBar.orientation = .horizontal; parameterBar.spacing = 7
        parameterBar.edgeInsets = NSEdgeInsets(top: 4, left: 8, bottom: 4, right: 8)
        parameterBar.addArrangedSubview(parameterLabel)
        presetPicker = NSHostingView(rootView: AnnotationPresetPicker(preferences: .shared, kind: .line))
        presetPicker.widthAnchor.constraint(equalToConstant: AnnotationPresetPicker.width).isActive = true
        presetPicker.heightAnchor.constraint(equalToConstant: 28).isActive = true
        parameterBar.addArrangedSubview(presetPicker)
        colorPicker = NSHostingView(rootView: AnnotationColorPicker(preferences: .shared))
        colorPicker.widthAnchor.constraint(equalToConstant: AnnotationColorPicker.width).isActive = true
        colorPicker.heightAnchor.constraint(equalToConstant: 28).isActive = true
        parameterBar.addArrangedSubview(colorPicker)
        addSubview(parameterSurface)
        toolHint.install(in: self)
        toolbarSurface.wantsLayer = true
        parameterSurface.wantsLayer = true
        toolbarSurface.isHidden = true; parameterSurface.isHidden = true
        updateToolButtons()
    }
    @discardableResult private func addButton(_ symbol: String, _ title: String, tag: Int, target: Selector) -> OverlayToolButton {
        let button = captureToolbarButton(symbol: symbol, title: title, target: self, action: target)
        button.hint = toolHint
        button.tag = tag
        toolbar.addArrangedSubview(button)
        return button
    }
    private func separator() {
        let line = NSBox(); line.boxType = .separator
        line.widthAnchor.constraint(equalToConstant: 1).isActive = true
        line.heightAnchor.constraint(equalToConstant: 22).isActive = true
        toolbar.addArrangedSubview(line)
    }
    private func updateToolButtons() {
        for (buttonTool, button) in toolButtons {
            button.isSelectedTool = buttonTool == tool
        }
    }
    func showStitchedImage(_ image: CGImage) {
        guard selection != nil else { return }
        commitText()
        // The stitched document has its own coordinate system. Fit it uniformly
        // with room for both toolbars and export at the original pixel size.
        let available = bounds.insetBy(dx: 24, dy: 78)
        let scale = min(available.width / CGFloat(image.width), available.height / CGFloat(image.height),
                        1 / captured.screen.backingScaleFactor)
        let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
        annotations.removeAll(); redoStack.removeAll(); current = nil
        stitchedImage = image
        imageRect = CGRect(x: available.midX - size.width / 2, y: available.midY - size.height / 2 - 38,
                           width: size.width, height: size.height)
        selection = imageRect
        selectionReady = true
        scrollButton?.isEnabled = false
        recordButton?.isEnabled = false
        selectedWindow = nil
        backgroundRecordButton?.isHidden = true
        activateTool(.select)
        needsDisplay = true
    }

    private func recordSelection(quick: Bool) {
        guard sampling == nil, !isStitched, let selection, selectionReady else { return }
        commitText()
        controller?.onRecord?(selection, quick)
    }
    private func startBackgroundRecord() {
        guard sampling == nil, !isStitched, selectionReady, let window = selectedWindow else { return }
        commitText()
        controller?.onBackgroundRecord?(window)
    }
    private func pinSelection(alternate: Bool = false) {
        guard selectionReady, mode != .text, !extractingText, let selection,
              let controller, controller.recognitionPanel == nil,
              let pin = controller.onPin, let window else { return }
        commitText()
        if needsSample {
            sample { [weak self] in self?.pinSelection(alternate: alternate) }
            return
        }
        // Match the exported image, including all redactions. The canvas is flipped.
        guard let (bytes, width, height) = renderedRGBA(),
              let image = CaptureService.cgImage(bytes, width: width, height: height)
        else { NSSound.beep(); return }
        let frame = window.convertToScreen(convert(selection, to: nil))
        controller.cancel()
        let placement = Preferences.shared.pinPlacement
        pin(image, frame, alternate ? placement.alternate : placement)
    }
    func layoutToolbar() {
        toolHint.dismiss()
        if mode == .text {
            toolbarSurface.isHidden = true; parameterSurface.isHidden = true; return
        }
        guard selectionReady, let rect = selection, rect.width >= 2, rect.height >= 2 else {
            toolbarSurface.isHidden = true; parameterSurface.isHidden = true; return
        }
        let toolbarWasHidden = toolbarSurface.isHidden
        let parameterWasHidden = parameterSurface.isHidden
        toolbarSurface.isHidden = false
        backgroundRecordButton?.isHidden = selectedWindow == nil || isStitched
        parameterSurface.isHidden = tool == .select
        colorPicker.isHidden = ![.rectangle, .ellipse, .arrow, .pencil, .text].contains(tool)
        toolbar.layoutSubtreeIfNeeded(); parameterBar.layoutSubtreeIfNeeded()
        let width = toolbar.fittingSize.width, height = toolbar.fittingSize.height
        let viewport = bounds
        let x = max(viewport.minX + 8, min(viewport.maxX - width - 8, rect.maxX - width))
        let y = rect.maxY + height + 12 < bounds.height ? rect.maxY + 8 : max(8, rect.minY - height - 8)
        toolbarSurface.frame = CGRect(x: x, y: y, width: width, height: height)
        if toolbarWasHidden && !SnipMotion.reduceMotion {
            toolbarSurface.alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = SnipMotion.quickDuration
                ctx.timingFunction = SnipMotion.easeOut
                toolbarSurface.animator().alphaValue = 1
            }
        } else {
            toolbarSurface.alphaValue = 1
        }
        let pw = parameterBar.fittingSize.width, ph = parameterBar.fittingSize.height
        if !parameterSurface.isHidden {
            let parameterY = y + height + ph + 12 < viewport.maxY ? y + height + 6 : max(viewport.minY + 8, y - ph - 6)
            let targetFrame = CGRect(x: max(viewport.minX + 8, min(viewport.maxX - pw - 8, x)), y: parameterY, width: pw, height: ph)
            if parameterWasHidden && !SnipMotion.reduceMotion {
                parameterSurface.frame = targetFrame.offsetBy(dx: 0, dy: parameterY > y ? -4 : 4)
                parameterSurface.alphaValue = 0
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = SnipMotion.quickDuration
                    ctx.timingFunction = SnipMotion.easeOut
                    parameterSurface.animator().frame = targetFrame
                    parameterSurface.animator().alphaValue = 1
                }
            } else {
                parameterSurface.frame = targetFrame
                parameterSurface.alphaValue = 1
            }
        }
    }
    private func activateTool(_ nextTool: EditTool) {
        if nextTool != .select && needsSample {
            sample { [weak self] in self?.activateTool(nextTool) }
            return
        }
        commitText(); tool = nextTool
        parameterLabel.stringValue = tool == .text ? "字号" : tool == .mosaic ? "笔刷" : "粗细"
        presetPicker.rootView = AnnotationPresetPicker(preferences: .shared,
            kind: tool == .text ? .text : tool == .mosaic ? .brush : .line)
        updateToolButtons(); layoutToolbar()
    }
    @objc private func selectTool(_ sender: NSButton) {
        guard !fetchingOriginals else { return }
        let selected = EditTool(rawValue: sender.tag) ?? .select
        activateTool(tool == selected ? .select : selected)
    }
    @objc private func actionPressed(_ sender: NSButton) {
        guard !fetchingOriginals || sender.tag == 26 else { return }
        switch sender.tag {
        case 20: controller?.showOCR()
        case 22: startScroll(.automatic)
        case 23: undo()
        case 24: redo()
        case 25: controller?.finish(saveAs: true)
        case 26: controller?.cancel()
        case 27: controller?.finish()
        case 28: recordSelection(quick: true)
        case 29: pinSelection()
        case 30: startBackgroundRecord()
        default: break
        }
    }
    private func undo() { commitText(); if let last = annotations.popLast() { redoStack.append(last); needsDisplay = true } }
    private func redo() { if let last = redoStack.popLast() { annotations.append(last); needsDisplay = true } }

    override func mouseMoved(with event: NSEvent) {
        if (mode == .window || mode == .area) && selection == nil && dragKind == 0 {
            let point = convert(event.locationInWindow, from: nil)
            windowCandidate = windowAt(point)
            needsDisplay = true
        }
    }
    private func windowAt(_ point: CGPoint) -> CGRect? {
        captured.windows.first(where: { $0.contains(point) })?.intersection(bounds)
    }
    private func windowTargetAt(_ point: CGPoint) -> CapturedWindow? {
        captured.windowTargets.first(where: { $0.rect.contains(point) })
    }
    override func mouseDown(with event: NSEvent) {
        guard !extractingText else { return }
        if fetchingOriginals { cancelSampling() }
        commitText()
        let point = convert(event.locationInWindow, from: nil)
        dragStart = point
        if mode == .window && selection == nil {
            if let candidate = windowAt(point) {
                selectedWindow = windowTargetAt(point)
                selection = candidate
                selectionReady = true
                layoutToolbar()
            } else { controller?.cancel() }
            return
        }
        if let rect = selection {
            if !isStitched {
                let handles = handleRects(rect)
                if let index = handles.firstIndex(where: { $0.insetBy(dx: -4, dy: -4).contains(point) }) {
                    initialSelection = rect; dragKind = index + 3; selectionReady = false; layoutToolbar(); return
                }
            }
            if tool == .select {
                if let index = annotations.indices.reversed().first(where: { annotations[$0].bounds.insetBy(dx: -8, dy: -8).contains(point) }) {
                    if event.clickCount == 2 && annotations[index].tool == .text {
                        let annotation = annotations.remove(at: index)
                        beginText(at: annotation.points[0], initialText: annotation.text)
                        return
                    }
                    movingAnnotation = index; initialPoints = annotations[index].points; dragKind = 12; return
                }
                if rect.contains(point) {
                    if !isStitched { initialSelection = rect; dragKind = 2; selectionReady = false; layoutToolbar() }
                    return
                }
            } else if rect.contains(point) {
                if tool == .text { beginText(at: point); return }
                let width = tool == .mosaic ? Preferences.shared.mosaicSize : Preferences.shared.lineWidth
                current = Annotation(tool: tool, points: [point, point], color: Preferences.shared.color,
                                     width: CGFloat(width), mosaicBlock: Int(Preferences.shared.mosaicStrength))
                dragKind = 11; needsDisplay = true; return
            }
        }
        if selectionReady {
            controller?.cancel()
            return
        }
        if mode == .area {
            // Wait until the gesture is clearly a drag. A click selects the
            // frontmost window under the pointer instead of a zero-size area.
            windowCandidate = windowAt(point)
            dragKind = 13
            return
        }
        selectionReady = false; selection = CGRect(origin: point, size: .zero); dragKind = 1
        layoutToolbar()
    }
    override func mouseDragged(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let dx = point.x - dragStart.x, dy = point.y - dragStart.y
        switch dragKind {
        case 13:
            guard hypot(dx, dy) >= 3 else { return }
            windowCandidate = nil
            selectedWindow = nil
            selectionReady = false
            dragKind = 1
            selection = CGRect(x: min(dragStart.x, point.x), y: min(dragStart.y, point.y),
                               width: abs(dx), height: abs(dy)).intersection(bounds)
            layoutToolbar()
        case 1: selectedWindow = nil; selection = CGRect(x: min(dragStart.x, point.x), y: min(dragStart.y, point.y),
                                  width: abs(dx), height: abs(dy)).intersection(bounds)
        case 2: selectedWindow = nil; selection = initialSelection.offsetBy(dx: max(-initialSelection.minX, min(dx, bounds.maxX - initialSelection.maxX)),
                                                      dy: max(-initialSelection.minY, min(dy, bounds.maxY - initialSelection.maxY)))
        case 3...10:
            selectedWindow = nil
            let i = dragKind - 3
            var r = initialSelection
            if [0, 3, 5].contains(i) { r.origin.x += dx; r.size.width -= dx }
            if [2, 4, 7].contains(i) { r.size.width += dx }
            if [0, 1, 2].contains(i) { r.origin.y += dy; r.size.height -= dy }
            if [5, 6, 7].contains(i) { r.size.height += dy }
            if r.width >= 8 && r.height >= 8 { selection = r.intersection(bounds) }
        case 11:
            guard var item = current else { return }
            if item.tool == .pencil || item.tool == .mosaic { item.points.append(point) }
            else { item.points[1] = point }
            current = item; needsDisplay = true
        case 12:
            if movingAnnotation >= 0 && movingAnnotation < annotations.count {
                annotations[movingAnnotation].points = initialPoints.map { CGPoint(x: $0.x + dx, y: $0.y + dy) }
                needsDisplay = true
            }
        default: break
        }
    }
    override func mouseUp(with event: NSEvent) {
        guard !extractingText else { return }
        if dragKind == 13 {
            let point = convert(event.locationInWindow, from: nil)
            if let candidate = windowAt(point) {
                selectedWindow = windowTargetAt(point)
                selection = candidate
                selectionReady = true
            }
            windowCandidate = nil
        }
        if dragKind == 11, let item = current { annotations.append(item); redoStack.removeAll(); current = nil }
        if (1...10).contains(dragKind) { selectionReady = true }
        if dragKind == 1, let rect = selection, rect.width < 2 || rect.height < 2 {
            selection = nil
            selectionReady = false
        }
        if selectionReady, captured.image == nil, !isStitched, let rect = selection {
            let scale = captured.screen.backingScaleFactor
            let x = ceil(rect.minX * scale), y = ceil(rect.minY * scale)
            let w = floor(rect.maxX * scale) - x, h = floor(rect.maxY * scale) - y
            selectionReady = w >= 2 * scale && h >= 2 * scale
            selection = selectionReady ? CGRect(x: x / scale, y: y / scale, width: w / scale, height: h / scale) : nil
            if frozen == nil && tool != .select { activateTool(.select) }
        }
        dragKind = 0; needsDisplay = true
        layoutToolbar()
        if mode == .text, selectionReady { controller?.extractSelectedText() }
    }
    override func keyDown(with event: NSEvent) {
        let command = event.modifierFlags.contains(.command)
        if fetchingOriginals {
            if event.keyCode == 53 { cancelSampling() }
            return
        }
        if event.keyCode == 53 {
            if textEditor != nil { commitText(); return }
            if tool != .select { activateTool(.select); return }
            controller?.cancel(); return
        }
        if mode == .text { return }
        if command && event.charactersIgnoringModifiers == "a" && !isStitched && dragKind == 0 {
            selection = imageRect; selectionReady = true; windowCandidate = nil
            activateTool(.select); return
        }
        if command && event.charactersIgnoringModifiers == "z" {
            if event.modifierFlags.contains(.shift) { redo() } else { undo() }; return
        }
        if command && event.charactersIgnoringModifiers == "s" { controller?.finish(saveAs: true); return }
        if command && event.keyCode == 36 { controller?.finish(); return }
        guard event.modifierFlags.intersection([.command, .option, .control]).isEmpty else { super.keyDown(with: event); return }
        if event.keyCode == 36 || event.keyCode == 76 { controller?.finish(); return }
        if let digit = event.charactersIgnoringModifiers?.first?.wholeNumberValue,
           (1..<EditTool.allCases.count).contains(digit),
           let selected = EditTool(rawValue: digit) {
            activateTool(tool == selected ? .select : selected); return
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "f": if !event.isARepeat && textEditor == nil { toggleFreeze() }
        case "r":
            if !event.isARepeat && textEditor == nil {
                recordSelection(quick: !event.modifierFlags.contains(.shift))
            }
        case "b":
            if !event.isARepeat && textEditor == nil && selectedWindow != nil {
                startBackgroundRecord()
            }
        case "p":
            if !event.isARepeat && textEditor == nil {
                pinSelection(alternate: event.modifierFlags.contains(.shift))
            }
        case "o": controller?.showOCR()
        case "l":
            if !event.isARepeat {
                startScroll(event.modifierFlags.contains(.shift) ? .manual : .automatic)
            }
        default: super.keyDown(with: event)
        }
    }
    private func handleRects(_ r: CGRect) -> [CGRect] {
        let centers = [CGPoint(x: r.minX,y: r.minY), CGPoint(x: r.midX,y: r.minY), CGPoint(x: r.maxX,y: r.minY),
                       CGPoint(x: r.minX,y: r.midY), CGPoint(x: r.maxX,y: r.midY),
                       CGPoint(x: r.minX,y: r.maxY), CGPoint(x: r.midX,y: r.maxY), CGPoint(x: r.maxX,y: r.maxY)]
        return centers.map { CGRect(x: $0.x - 4, y: $0.y - 4, width: 8, height: 8) }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current?.imageInterpolation = .none
        if let image = captured.image {
            NSImage(cgImage: image, size: bounds.size).draw(in: bounds)
        } else {
            // A transparent panel still needs a hit-testable surface.
            NSColor.black.withAlphaComponent(0.01).setFill()
            bounds.fill(using: .copy)
            if let frozen, let selection {
                NSImage(cgImage: frozen, size: selection.size).draw(in: selection)
            }
        }
        if let stitchedImage {
            // Transparent padding below shorter originals must not show the live page.
            NSColor(white: 0.12, alpha: 1).setFill()
            imageRect.fill()
            NSGraphicsContext.current?.imageInterpolation = .high
            NSImage(cgImage: stitchedImage, size: imageRect.size).draw(in: imageRect)
        }
        NSGraphicsContext.restoreGraphicsState()
        guard let r = selection, r.width > 1, r.height > 1 else {
            if captured.image == nil && selection == nil {
                let hint = NSAttributedString(
                    string: "拖动框选或点按窗口  ·  ⌘A 全屏  ·  Esc 取消",
                    attributes: [
                        .foregroundColor: NSColor.white.withAlphaComponent(0.95),
                        .font: NSFont.systemFont(ofSize: 12.5, weight: .medium)
                    ]
                )
                let pillWidth = ceil(hint.size().width) + 28
                SnipAppKit.drawHUDPill(
                    text: hint,
                    at: CGPoint(x: bounds.midX - pillWidth / 2, y: 38),
                    padding: CGSize(width: 14, height: 6),
                    cornerRadius: SnipRadius.button
                )
            }
            if let w = windowCandidate { outline(w, color: .systemBlue) }
            return
        }
        let mosaicActions = annotations.filter { $0.tool == .mosaic } + (current?.tool == .mosaic ? [current!] : [])
        if needsSample && !mosaicActions.isEmpty {
            // Keep redactions visible while no image is available to pixelate.
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: r).addClip()
            NSColor.black.setStroke()
            for mark in mosaicActions {
                let path = NSBezierPath()
                path.lineWidth = mark.width
                path.lineCapStyle = .round
                path.lineJoinStyle = .round
                if let first = mark.points.first { path.move(to: first) }
                for point in mark.points.dropFirst() { path.line(to: point) }
                path.stroke()
            }
            NSGraphicsContext.restoreGraphicsState()
        }
        if !mosaicActions.isEmpty, let crop = cropImage(), var pixels = CaptureService.rgba(crop) {
            for mark in mosaicActions {
                guard mark.applyMosaic(to: &pixels, width: crop.width, height: crop.height, selection: r) else { return }
            }
            if let preview = CaptureService.cgImage(pixels, width: crop.width, height: crop.height) {
                NSImage(cgImage: preview, size: r.size).draw(in: r)
            }
        }
        outline(r, color: .systemBlue)
        if !isStitched {
            NSGraphicsContext.saveGraphicsState()
            let handleShadow = NSShadow()
            handleShadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
            handleShadow.shadowBlurRadius = 2.5
            handleShadow.shadowOffset = NSSize(width: 0, height: -0.5)
            handleShadow.set()
            NSColor.white.setFill()
            for h in handleRects(r) {
                let dot = NSBezierPath(ovalIn: h)
                dot.fill()
            }
            NSGraphicsContext.restoreGraphicsState()
            NSColor.systemBlue.withAlphaComponent(0.65).setStroke()
            for h in handleRects(r) {
                let ring = NSBezierPath(ovalIn: h.insetBy(dx: 0.25, dy: 0.25))
                ring.lineWidth = 0.75
                ring.stroke()
            }
        }
        let pixels = stitchedImage.map { CGSize(width: $0.width, height: $0.height) } ?? captured.pixelSize
        let pxWidth = Int((r.width / imageRect.width * pixels.width).rounded())
        let pxHeight = Int((r.height / imageRect.height * pixels.height).rounded())
        let source = originalCount > 0 ? "  ·  原图 \(originalCount) 张 · PNG" : ""
        let baseText = extractingText ? "正在提取文字…" : "\(pxWidth) × \(pxHeight) px\(source)"
        let state = sampleError ?? (fetchingOriginals ? "正在读取 Chrome 图片原图…" : sampling != nil ? "采集中…" : frozen == nil ? "" : "已冻结 · F 恢复")
        let labelString = captured.image == nil && !isStitched && !extractingText && !state.isEmpty ? baseText + "  ·  " + state : baseText
        let label = NSAttributedString(
            string: labelString,
            attributes: [
                .foregroundColor: NSColor.white.withAlphaComponent(0.95),
                .font: NSFont.monospacedSystemFont(ofSize: 11.5, weight: .medium)
            ]
        )
        let pillWidth = ceil(label.size().width) + 18
        let pillHeight = ceil(label.size().height) + 8
        SnipAppKit.drawHUDPill(
            text: label,
            at: CGPoint(x: max(8, min(bounds.width - pillWidth - 8, r.minX)), y: max(8, r.minY - pillHeight - 6)),
            padding: CGSize(width: 9, height: 4),
            cornerRadius: SnipRadius.field
        )
        for annotation in annotations where annotation.tool != .mosaic { drawAnnotation(annotation) }
        if let current, current.tool != .mosaic { drawAnnotation(current) }
    }
    private func outline(_ rect: CGRect, color: NSColor) {
        color.setStroke(); let path = NSBezierPath(rect: rect); path.lineWidth = 2; path.stroke()
    }
    private func drawAnnotation(_ item: Annotation) {
        guard let first = item.points.first else { return }
        item.color.setStroke(); item.color.setFill()
        if item.tool == .text {
            (item.text as NSString).draw(at: first, withAttributes: [.font: NSFont.systemFont(ofSize: item.width), .foregroundColor: item.color]); return
        }
        if item.tool == .mosaic {
            NSColor.gray.withAlphaComponent(0.7).setStroke()
        }
        let path = NSBezierPath(); path.lineWidth = item.width; path.lineCapStyle = .round; path.lineJoinStyle = .round
        let last = item.points.last ?? first
        switch item.tool {
        case .rectangle: path.appendRect(CGRect(x: min(first.x,last.x),y: min(first.y,last.y),width: abs(last.x-first.x),height: abs(last.y-first.y)))
        case .ellipse: path.appendOval(in: CGRect(x: min(first.x,last.x),y: min(first.y,last.y),width: abs(last.x-first.x),height: abs(last.y-first.y)))
        case .arrow:
            path.move(to: first); path.line(to: last)
            let angle = atan2(last.y-first.y,last.x-first.x), size = max(12,item.width*4)
            for offset in [-CGFloat.pi/6, CGFloat.pi/6] {
                path.move(to: last); path.line(to: CGPoint(x: last.x - cos(angle+offset)*size,y: last.y - sin(angle+offset)*size))
            }
        case .pencil, .mosaic:
            path.move(to: first); for p in item.points.dropFirst() { path.line(to: p) }
        default: break
        }
        path.stroke()
    }
    private func beginText(at point: CGPoint, initialText: String = "") {
        let view = AnnotationTextView(frame: CGRect(x: point.x,y: point.y,width: 260,height: 100))
        view.onEscape = { [weak self] in self?.commitText() }
        view.string = initialText
        view.font = .systemFont(ofSize: Preferences.shared.fontSize)
        view.textColor = Preferences.shared.color
        view.backgroundColor = NSColor.white.withAlphaComponent(0.9)
        view.isRichText = false; view.delegate = self
        addSubview(view); textEditor = view; window?.makeFirstResponder(view)
    }
    func commitText() {
        guard let view = textEditor else { return }
        if !view.string.isEmpty {
            annotations.append(Annotation(tool: .text, points: [view.frame.origin], text: view.string,
                                          color: Preferences.shared.color, width: CGFloat(Preferences.shared.fontSize)))
            redoStack.removeAll()
        }
        view.removeFromSuperview(); textEditor = nil; needsDisplay = true
        window?.makeFirstResponder(self)
    }
    func cropImage() -> CGImage? {
        if let stitchedImage { return stitchedImage }
        guard let selection, selection.width > 1, selection.height > 1 else { return nil }
        guard let image = captured.image else { return frozen }
        return CaptureService.crop(image,
                                   rect: selection.offsetBy(dx: -imageRect.minX, dy: -imageRect.minY),
                                   viewSize: imageRect.size)
    }
    func renderedRGBA() -> ([UInt8], Int, Int)? {
        guard let selection, let crop = cropImage(), var pixels = CaptureService.rgba(crop) else { return nil }
        let width = crop.width, height = crop.height
        let sx = CGFloat(width) / selection.width, sy = CGFloat(height) / selection.height
        for mark in annotations where mark.tool == .mosaic {
            guard mark.applyMosaic(to: &pixels, width: width, height: height, selection: selection) else { return nil }
        }
        pixels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(data: bytes.baseAddress,width: width,height: height,bitsPerComponent: 8,
                                          bytesPerRow: width*4,space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue) else { return }
            for item in annotations where item.tool != .mosaic {
                guard let first = item.points.first else { continue }
                let p = CGPoint(x: (first.x-selection.minX)*sx,y: CGFloat(height)-(first.y-selection.minY)*sy)
                context.setStrokeColor(item.color.cgColor); context.setFillColor(item.color.cgColor)
                context.setLineWidth(item.width*sx); context.setLineCap(.round); context.setLineJoin(.round)
                let last = item.points.last ?? first
                let q = CGPoint(x: (last.x-selection.minX)*sx,y: CGFloat(height)-(last.y-selection.minY)*sy)
                switch item.tool {
                case .rectangle: context.stroke(CGRect(x: min(p.x,q.x),y: min(p.y,q.y),width: abs(q.x-p.x),height: abs(q.y-p.y)))
                case .ellipse: context.strokeEllipse(in: CGRect(x: min(p.x,q.x),y: min(p.y,q.y),width: abs(q.x-p.x),height: abs(q.y-p.y)))
                case .arrow:
                    context.move(to:p); context.addLine(to:q); context.strokePath()
                    let angle = atan2(q.y-p.y,q.x-p.x), size = max(12,item.width*4)*sx
                    for offset in [-CGFloat.pi/6,CGFloat.pi/6] {
                        context.move(to:q); context.addLine(to: CGPoint(x:q.x-cos(angle+offset)*size,y:q.y-sin(angle+offset)*size)); context.strokePath()
                    }
                case .pencil:
                    context.move(to:p)
                    for point in item.points.dropFirst() { context.addLine(to: CGPoint(x:(point.x-selection.minX)*sx,y:CGFloat(height)-(point.y-selection.minY)*sy)) }
                    context.strokePath()
                case .text:
                    let font = NSFont.systemFont(ofSize: item.width*sx)
                    for (lineIndex, text) in item.text.components(separatedBy: "\n").enumerated() {
                        let line = CTLineCreateWithAttributedString(NSAttributedString(string:text, attributes:[.font:font,.foregroundColor:item.color]))
                        context.textPosition = CGPoint(x:p.x,y:p.y-item.width*sx*CGFloat(lineIndex+1)*1.25)
                        CTLineDraw(line,context)
                    }
                default: break
                }
            }
        }
        return (pixels,width,height)
    }
}

import CoreText

final class AnnotationTextView: NSTextView {
    var onEscape: (() -> Void)?
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { onEscape?() } else { super.keyDown(with: event) }
    }
}
