import AppKit
import SwiftUI

/// All coordinates are AppKit screen coordinates, including screens with
/// negative origins. Never clamp a panel back over the selected pixels.
enum RecognitionPanelLayout {
    static func frame(selection: CGRect, screen: CGRect, preferred: CGSize,
                      minimum: CGSize = CGSize(width: 280, height: 130)) -> CGRect? {
        let safe = screen.insetBy(dx: 12, dy: 12)
        let gap: CGFloat = 16
        let spaces = [
            CGRect(x: selection.maxX + gap, y: safe.minY, width: max(0, safe.maxX - selection.maxX - gap), height: safe.height),
            CGRect(x: safe.minX, y: safe.minY, width: max(0, selection.minX - gap - safe.minX), height: safe.height),
            CGRect(x: safe.minX, y: selection.maxY + gap, width: safe.width, height: max(0, safe.maxY - selection.maxY - gap)),
            CGRect(x: safe.minX, y: safe.minY, width: safe.width, height: max(0, selection.minY - gap - safe.minY))
        ].map { $0.intersection(safe) }
        let candidates = spaces.enumerated().compactMap { index, space -> CGRect? in
            guard !space.isNull, space.width >= minimum.width, space.height >= minimum.height else { return nil }
            let size = CGSize(width: min(preferred.width, space.width), height: min(preferred.height, space.height))
            let x = index == 0 ? space.minX : index == 1 ? space.maxX - size.width
                : min(max(selection.midX - size.width / 2, space.minX), space.maxX - size.width)
            let y = index == 2 ? space.minY : index == 3 ? space.maxY - size.height
                : min(max(selection.maxY - size.height, space.minY), space.maxY - size.height)
            return CGRect(origin: CGPoint(x: x, y: y), size: size)
        }
        return candidates.max { $0.width * $0.height < $1.width * $1.height }
    }
}

private final class RecognitionFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor final class RecognitionPanelController: NSWindowController, NSWindowDelegate {
    let model: RecognitionModel
    let usesComparison: Bool
    private var onDismiss: (() -> Void)?
    private var onPin: ((RecognitionModel, CGRect?, Bool) -> Void)?
    private var handedOffToPin = false
    private var autoPinTask: Task<Void, Never>?
    private var isHovering = false

    init(image: CGImage, selection: CGRect, screen: CGRect,
         model: RecognitionModel? = nil,
         recognize: @escaping RecognitionOperation = TextRecognitionService.recognizeStreaming,
         reselect: @escaping () -> Void,
         onPin: ((RecognitionModel, CGRect?, Bool) -> Void)? = nil,
         onDismiss: @escaping () -> Void) {
        self.model = model ?? RecognitionModel()
        let placement = RecognitionPanelLayout.frame(selection: selection, screen: screen,
            preferred: CGSize(width: 420, height: 280),
            minimum: CGSize(width: 300, height: 180))
        usesComparison = placement == nil
        self.onPin = onPin
        self.onDismiss = onDismiss
        let frame = placement ?? CGRect(x: screen.midX - min(880, screen.width - 24) / 2,
            y: screen.midY - min(520, screen.height - 24) / 2,
            width: min(880, screen.width - 24), height: min(520, screen.height - 24))
        let window = RecognitionFloatingPanel(contentRect: frame, styleMask: [.borderless, .resizable, .nonactivatingPanel],
                                              backing: .buffered, defer: false)
        window.title = "文字提取"
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = true
        window.minSize = CGSize(width: usesComparison ? 600 : 300, height: 180)
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        window.animationBehavior = .none
        window.hidesOnDeactivate = false
        super.init(window: window)
        window.delegate = self

        let dismissAction: () -> Void = { [weak self] in self?.dismiss() }
        let pinAction: (() -> Void)? = onPin == nil ? nil : { [weak self] in self?.pinNow() }
        let hoverAction: (Bool) -> Void = { [weak self] hovering in self?.handleHover(hovering) }
        let hosting = NSHostingView(rootView: RecognitionView(image: image,
            showSource: usesComparison, model: self.model, recognize: recognize,
            reselect: reselect, pin: pinAction, close: dismissAction, onHoverChange: hoverAction))
        hosting.sizingOptions = []
        let glass = CaptureGlassView(content: hosting, cornerRadius: 16)
        window.contentView = glass
        window.setFrame(frame, display: false)

        self.model.addRecognitionFinishedObserver { [weak self] in
            self?.scheduleAutoPinIfEligible()
        }

        // Kick off OCR immediately instead of waiting for SwiftUI .task mount.
        if self.model.recognizing {
            self.model.startRecognition(image, using: recognize)
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    func show() {
        // Never activate the whole app, otherwise background SnipCue windows
        // (such as Settings) get pulled in front of the user's active workspace.
        guard let window else { return }
        if SnipMotion.reduceMotion || window.isVisible {
            window.alphaValue = 1
            window.orderFrontRegardless()
        } else {
            window.alphaValue = 0
            window.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = SnipMotion.quickDuration
                ctx.timingFunction = SnipMotion.easeOut
                window.animator().alphaValue = 1
            }
        }
    }

    func pinNow(automatic: Bool = false) {
        guard !handedOffToPin, let pinCallback = onPin else { return }
        handedOffToPin = true
        autoPinTask?.cancel()
        autoPinTask = nil
        onPin = nil
        let sourceFrame = window?.frame
        pinCallback(model, sourceFrame, automatic)
        close()
    }

    private func handleHover(_ hovering: Bool) {
        isHovering = hovering
        if hovering {
            autoPinTask?.cancel()
            autoPinTask = nil
        } else {
            scheduleAutoPinIfEligible()
        }
    }

    private func scheduleAutoPinIfEligible() {
        guard onPin != nil, !handedOffToPin, !isHovering, !model.recognizing else { return }
        guard model.message == nil, !model.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        autoPinTask?.cancel()
        autoPinTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3.5))
            guard !Task.isCancelled else { return }
            self?.pinNow(automatic: true)
        }
    }

    func dismiss(restore: Bool = true) {
        autoPinTask?.cancel()
        autoPinTask = nil
        if !restore { onDismiss = nil }
        close()
    }

    func windowWillClose(_ notification: Notification) {
        autoPinTask?.cancel()
        autoPinTask = nil
        if !handedOffToPin { model.cancel() }
        let callback = onDismiss
        onDismiss = nil
        callback?()
    }
}

struct RecognitionView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let image: CGImage
    var showSource = false
    @ObservedObject var model: RecognitionModel
    var recognize: RecognitionOperation = TextRecognitionService.recognizeStreaming
    let reselect: () -> Void
    var pin: (() -> Void)? = nil
    var close: () -> Void = {}
    var onHoverChange: (Bool) -> Void = { _ in }

    var body: some View {
        HStack(spacing: 0) {
            if showSource {
                Image(nsImage: NSImage(cgImage: image, size: CGSize(width: image.width, height: image.height)))
                    .resizable().scaledToFit().padding(14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .accessibilityLabel("截图原图")
                Divider().opacity(0.45)
            }
            VStack(alignment: .leading, spacing: 8) {
                header
                Divider().opacity(0.35)
                if let message = model.message {
                    Text(message)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                RecognitionTextEditor(text: $model.original, editable: !model.recognizing, streaming: model.recognizing)
                    .accessibilityIdentifier("recognition-preview")
                if let error = model.copyError {
                    Text(error).font(.caption).foregroundStyle(.orange)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: showSource ? 380 : .infinity, maxHeight: .infinity)
        }
        .onHover { hovering in onHoverChange(hovering) }
        .task {
            if model.recognizing { model.startRecognition(image, using: recognize); await model.waitForRecognition() }
        }
        .onExitCommand { reselect() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            if model.recognizing {
                ProgressView().controlSize(.mini).accessibilityLabel("正在提取文字")
                Text("提取中…").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            } else if model.message != nil {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .transition(.opacity.combined(with: .scale(scale: 0.88)))
                Text("文字提取").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            } else if !model.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Image(systemName: "checkmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(PermissionControls.successColor)
                    .transition(.opacity.combined(with: .scale(scale: 0.88)))
                Text("已复制").font(.caption.weight(.medium)).foregroundStyle(.primary)
            } else {
                Text("文字提取").font(.caption.weight(.medium)).foregroundStyle(.secondary)
            }
            Spacer(minLength: 8)
            if let pin {
                QuietIconButton(
                    systemName: "pin",
                    size: 22,
                    iconSize: 10,
                    helpText: "收纳到贴图角",
                    accessibilityTitle: "收纳为文字贴图",
                    action: pin
                )
            }
            QuietIconButton(
                systemName: "xmark",
                size: 22,
                iconSize: 10,
                destructive: true,
                helpText: "关闭 (Esc)",
                accessibilityTitle: "关闭",
                action: close
            )
        }
        .animation(reduceMotion ? nil : SnipMotion.snappy, value: model.recognizing)
        .frame(height: 22)
    }
}

/// Unlike SwiftUI's macOS TextEditor, explicitly autohide the native scroller
/// when the text fits, even with the system's "always show scroll bars" setting.
struct RecognitionTextEditor: NSViewRepresentable {
    @Binding var text: String
    var editable = true
    var streaming = false
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay
        scroll.drawsBackground = false
        let editor = NSTextView()
        editor.isRichText = false
        editor.allowsUndo = true
        editor.font = .systemFont(ofSize: 13.5)
        editor.textColor = .labelColor
        editor.drawsBackground = false
        editor.textContainerInset = NSSize(width: 0, height: 2)
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.minSize = .zero
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        editor.autoresizingMask = [.width]
        editor.textContainer?.widthTracksTextView = true
        editor.textContainer?.lineFragmentPadding = 0
        editor.delegate = context.coordinator
        context.coordinator.attach(editor)
        editor.setAccessibilityLabel("识别文本")
        scroll.documentView = editor
        return scroll
    }
    func updateNSView(_ view: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let editor = view.documentView as? NSTextView else { return }
        editor.isEditable = editable
        if editor.string != text {
            let following = editor.visibleRect.maxY >= editor.bounds.maxY - 24
            editor.string = text
            if streaming && following { editor.scrollRangeToVisible(NSRange(location: (text as NSString).length, length: 0)) }
        }
    }
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RecognitionTextEditor
        private let edits = UndoManager()
        private weak var editor: NSTextView?
        private var undoObservers: [NSObjectProtocol] = []
        func attach(_ editor: NSTextView) {
            self.editor = editor
            for name in [Notification.Name.NSUndoManagerDidUndoChange, Notification.Name.NSUndoManagerDidRedoChange] {
                undoObservers.append(NotificationCenter.default.addObserver(forName: name, object: edits, queue: .main) { [weak self] _ in
                    guard let self, let editor = self.editor else { return }
                    self.parent.text = editor.string
                })
            }
        }
        deinit { for observer in undoObservers { NotificationCenter.default.removeObserver(observer) } }
        func undoManager(for view: NSTextView) -> UndoManager? { edits }
        init(_ parent: RecognitionTextEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            parent.text = editor.string
        }
    }
}

@MainActor final class RecognitionModel: ObservableObject {
    @Published var original = ""
    @Published var recognizing = true {
        didSet {
            if !recognizing {
                let callbacks = finishedObservers
                finishedObservers.removeAll()
                callbacks.forEach { $0() }
            }
        }
    }
    @Published var message: String?
    @Published var copyError: String?
    private var finishedObservers: [() -> Void] = []
    private var recognitionTask: Task<Void, Never>?
    private var recognitionGeneration = 0
    private(set) var active = true
    private let pasteboard: NSPasteboard
    init(pasteboard: NSPasteboard = .general) { self.pasteboard = pasteboard }

    func addRecognitionFinishedObserver(_ observer: @escaping () -> Void) {
        if !recognizing { observer() }
        else { finishedObservers.append(observer) }
    }

    func cancel() { active = false; recognitionTask?.cancel(); recognitionGeneration += 1 }

    @discardableResult func copy(_ text: String) -> Bool {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        pasteboard.clearContents()
        let copied = pasteboard.setString(text, forType: .string)
        copyError = copied ? nil : "未能写入剪贴板。"
        return copied
    }
    func startRecognition(_ image: CGImage, using operation: @escaping RecognitionOperation) {
        guard active, recognitionTask == nil, recognizing else { return }
        recognitionTask = Task { [weak self] in await self?.recognizeStreaming(image, using: operation) }
    }
    func waitForRecognition() async { await recognitionTask?.value }
    func recognize(_ image: CGImage, using operation: (CGImage) async throws -> String = CaptureService.recognize) async {
        await recognizeStreaming(image) { image, _ in try await operation(image) }
    }
    func recognizeStreaming(_ image: CGImage, using operation: RecognitionOperation = TextRecognitionService.recognizeStreaming) async {
        recognitionGeneration += 1
        let generation = recognitionGeneration
        do {
            let result = try await operation(image) { [weak self] text in
                guard let self, self.active, self.recognizing, self.recognitionGeneration == generation else { return }
                self.original = text
            }
            guard active, recognitionGeneration == generation, !Task.isCancelled else { return }
            original = result
            recognizing = false
            if result.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                message = "未发现文字，请重新选区。"
            } else {
                copy(result)
            }
        } catch {
            guard active, recognitionGeneration == generation, !Task.isCancelled else { return }
            recognizing = false
            if let visionError = error as? OpenAIVisionError, let detail = visionError.errorDescription {
                message = detail
            } else {
                message = "未能提取文字，请重新选区。"
            }
        }
    }
}
