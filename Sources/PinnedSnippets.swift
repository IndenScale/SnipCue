import AppKit
import SwiftUI

private final class SnippetFloatingPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

@MainActor final class PinnedSnippets: NSObject, NSWindowDelegate {
    private(set) var items: [SnippetPinController] = []
    private let preferences: Preferences
    private var hoverPanel: NSPanel?
    private var hoverFade: HoverFade?
    private let hoverIntent = HoverIntent()
    private weak var hoverContent: NSHostingView<SnippetHoverSummaryView>?
    private weak var hoverOwner: SnippetPinController?
    private(set) var collapsed = false
    var occupiedFramesProvider: ((NSScreen) -> [CGRect])?
    var onLayoutChanged: (() -> Void)?

    func count(on screen: NSScreen) -> Int {
        items.filter { $0.autoHide?.hidden != true && ($0.targetScreen ?? NSScreen.main) == screen }.count
    }

    func occupiedFrames(on screen: NSScreen) -> [CGRect] {
        items.filter { $0.autoHide?.hidden != true && ($0.targetScreen ?? NSScreen.main) == screen && $0.panel.isVisible }.map { $0.panel.frame }
    }

    func updateTimers(restore: Bool) {
        for item in items {
            guard let timer = item.autoHide else { continue }
            if restore && timer.hidden {
                timer.restore()
                item.panel.orderFrontRegardless()
            } else { timer.restart() }
        }
        if restore { arrange() }
    }

    func setCollapsed(_ next: Bool) {
        guard collapsed != next else { return }
        collapsed = next
        for item in items { item.compact.value = next }
        arrange()
    }

    func closeAll() {
        hideHoverSummary()
        collapsed = false
        let copy = items
        items.removeAll()
        for item in copy {
            item.cancelAnimation()
            item.model.cancel()
            item.panel.orderOut(nil)
            item.panel.close()
        }
        onLayoutChanged?()
    }

    init(preferences: Preferences? = nil) {
        self.preferences = preferences ?? .shared
        super.init()
        NotificationCenter.default.addObserver(self, selector: #selector(arrange),
            name: NSApplication.didChangeScreenParametersNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(arrange),
            name: .pinCornerChanged, object: nil)
    }

    @discardableResult func pin(model: RecognitionModel, screen: NSScreen? = nil, from sourceFrame: CGRect? = nil, automatic: Bool = false) -> SnippetPinController {
        let targetScreen = screen ?? NSScreen.main ?? NSScreen.screens.first
        let controller = SnippetPinController(
            model: model,
            screen: targetScreen,
            onHoverChange: { [weak self] item, hovering in
                self?.handleHover(item: item, hovering: hovering)
            },
            onClose: { [weak self] item in
                self?.remove(item)
            }
        )
        items.append(controller)
        let targetFrame = targetFrameFor(controller)
        if let sourceFrame, !SnipMotion.reduceMotion {
            controller.panel.setFrame(sourceFrame, display: true)
            controller.panel.alphaValue = 0.96
            controller.panel.orderFrontRegardless()
            controller.animateFrame(to: targetFrame, hold: 0.11, duration: 0.44)
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = SnipMotion.quickDuration
                ctx.timingFunction = SnipMotion.easeOut
                controller.panel.animator().alphaValue = 1
            }
            layoutItems(excluding: controller)
        } else {
            controller.panel.setFrame(targetFrame, display: true)
            if SnipMotion.reduceMotion {
                controller.panel.alphaValue = 1
                controller.panel.orderFrontRegardless()
            } else {
                controller.panel.alphaValue = 0
                controller.panel.orderFrontRegardless()
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = SnipMotion.quickDuration
                    ctx.timingFunction = SnipMotion.easeOut
                    controller.panel.animator().alphaValue = 1
                }
            }
            arrange()
        }
        if automatic {
            controller.autoHide = CardAutoHide(controller.panel, busy: { [weak controller] in
                (controller?.panel.contentView as? SnippetDragContainerView)?.dragging == true
            }, layout: { [weak self] in
                if self?.hoverOwner?.autoHide?.hidden == true { self?.hideHoverSummary() }
                self?.arrange()
            })
        }
        return controller
    }

    func remove(_ item: SnippetPinController) {
        if hoverOwner === item { hideHoverSummary() }
        item.cancelAnimation()
        item.model.cancel()
        item.panel.orderOut(nil)
        item.panel.close()
        items.removeAll { $0 === item }
        arrange()
    }

    private func targetFrameFor(_ item: SnippetPinController) -> CGRect {
        let screen = item.targetScreen ?? NSScreen.main ?? NSScreen.screens.first
        guard let screen else { return CGRect(origin: .zero, size: SnipCardMetrics.size) }
        let frames = computedFrames(on: screen)
        return frames[ObjectIdentifier(item)] ?? CGRect(origin: .zero, size: SnipCardMetrics.size)
    }

    private func computedFrames(on screen: NSScreen) -> [ObjectIdentifier: CGRect] {
        let cardSize = collapsed
            ? CGSize(width: SnipCardMetrics.width, height: 34)
            : SnipCardMetrics.size
        let margin = SnipCardMetrics.margin
        let gap: CGFloat = collapsed ? 8 : SnipCardMetrics.gap
        let corner = preferences.pinCorner
        let visible = screen.visibleFrame
        let screenItems = items.filter { $0.autoHide?.hidden != true && ($0.targetScreen ?? NSScreen.main) == screen }
        guard !screenItems.isEmpty else { return [:] }

        let x: CGFloat = corner.right
            ? visible.maxX - margin - cardSize.width
            : visible.minX + margin

        // Start cleanly after any docked image cards occupying the same corner column.
        let occupied = occupiedFramesProvider?(screen) ?? []
        var startY: CGFloat
        if corner.top {
            let lowestOccupied = occupied.map(\.minY).min()
            startY = lowestOccupied.map { $0 - gap - cardSize.height } ?? (visible.maxY - margin - cardSize.height)
        } else {
            let highestOccupied = occupied.map(\.maxY).max()
            startY = highestOccupied.map { $0 + gap } ?? (visible.minY + margin)
        }

        var result: [ObjectIdentifier: CGRect] = [:]
        for (index, item) in screenItems.enumerated() {
            let offset = CGFloat(index) * (cardSize.height + gap)
            let rawY: CGFloat = corner.top ? startY - offset : startY + offset
            let clampedY = max(visible.minY + margin, min(visible.maxY - margin - cardSize.height, rawY))
            result[ObjectIdentifier(item)] = CGRect(x: x, y: clampedY, width: cardSize.width, height: cardSize.height)
        }
        return result
    }

    @objc func arrange() {
        layoutItems(excluding: nil)
    }

    private func layoutItems(excluding excluded: SnippetPinController?) {
        for screen in NSScreen.screens {
            let frames = computedFrames(on: screen)
            let screenItems = items.filter { $0.autoHide?.hidden != true && ($0.targetScreen ?? NSScreen.main) == screen }
            for item in screenItems where item !== excluded {
                guard let frame = frames[ObjectIdentifier(item)] else { continue }
                if item.panel.isVisible && !SnipMotion.reduceMotion {
                    item.animateFrame(to: frame, duration: SnipMotion.cardReflowDuration)
                } else {
                    item.panel.setFrame(frame, display: true)
                }
            }
        }
        onLayoutChanged?()
    }

    private func handleHover(item: SnippetPinController, hovering: Bool) {
        item.autoHide?.restart()
        let dragging = (item.panel.contentView as? SnippetDragContainerView)?.dragging == true
        if hovering && !dragging {
            hoverOwner = item
            let following = hoverPanel?.isVisible == true
            if following { hoverFade?.show() }
            hoverIntent.schedule(following: following) { [weak self, weak item] in
                guard let self, let item, self.hoverOwner === item, item.panel.isVisible else { return }
                self.showHoverSummary(for: item)
            }
        } else if hoverOwner === item {
            hideHoverSummary(immediately: dragging)
        }
    }

    private func showHoverSummary(for item: SnippetPinController) {
        let text = item.model.original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { hideHoverSummary(); return }

        let screen = (item.targetScreen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let width: CGFloat = 300
        let height: CGFloat = min(220, max(84, CGFloat(text.components(separatedBy: "\n").count) * 19 + 46))
        let cardFrame = item.panel.frame
        let gap: CGFloat = 10
        let placeLeft = cardFrame.maxX + gap + width > screen.maxX - 12
        let x = placeLeft ? max(screen.minX + 12, cardFrame.minX - gap - width) : cardFrame.maxX + gap
        let y = min(max(cardFrame.maxY - height, screen.minY + 12), screen.maxY - height - 12)
        let frame = CGRect(x: x, y: y, width: width, height: height)

        let panel = hoverPanel ?? {
            let p = SnippetFloatingPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel],
                                         backing: .buffered, defer: false)
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hasShadow = true
            p.ignoresMouseEvents = true
            p.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 2)
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle]
            p.animationBehavior = .none
            p.hidesOnDeactivate = false
            hoverPanel = p
            hoverFade = HoverFade(p)
            return p
        }()

        let summary = SnippetHoverSummaryView(text: text, recognizing: item.model.recognizing)
        if let hoverContent {
            hoverContent.rootView = summary
        } else {
            let hosting = NSHostingView(rootView: summary)
            hosting.sizingOptions = []
            panel.contentView = CaptureGlassView(content: hosting, cornerRadius: SnipRadius.card)
            hoverContent = hosting
        }
        let adjacent = panel.isVisible && abs(panel.frame.minX - frame.minX) < 1
            && abs(panel.frame.maxY - frame.maxY) <= SnipCardMetrics.height + SnipCardMetrics.gap
        if adjacent && !SnipMotion.reduceMotion {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = SnipMotion.microDuration
                context.timingFunction = SnipMotion.microCurve
                panel.animator().setFrame(frame, display: true)
            }
        } else {
            panel.setFrame(frame, display: true)
        }
        hoverFade?.show()
    }

    private func hideHoverSummary(immediately: Bool = true) {
        hoverIntent.cancel()
        if immediately { hoverOwner = nil }
        hoverFade?.hide(immediately: immediately, bridgeGap: true)
    }
}

@MainActor final class SnippetPinController: NSObject {
    let model: RecognitionModel
    var autoHide: CardAutoHide?
    let panel: NSPanel
    let compact = UIStateBox(false)
    weak var targetScreen: NSScreen?
    private let onHoverChange: (SnippetPinController, Bool) -> Void
    private let onClose: (SnippetPinController) -> Void
    private var motionTimer: Timer?

    init(model: RecognitionModel, screen: NSScreen?,
         onHoverChange: @escaping (SnippetPinController, Bool) -> Void,
         onClose: @escaping (SnippetPinController) -> Void) {
        self.model = model
        self.targetScreen = screen
        self.onHoverChange = onHoverChange
        self.onClose = onClose
        let initial = CGRect(origin: .zero, size: SnipCardMetrics.size)
        let window = SnippetFloatingPanel(contentRect: initial, styleMask: [.borderless, .nonactivatingPanel],
                                          backing: .buffered, defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications, .ignoresCycle]
        window.animationBehavior = .none
        window.hidesOnDeactivate = false
        self.panel = window
        super.init()

        let cardView = SnippetPinCardView(
            model: model,
            compact: compact,
            onHover: { [weak self] hovering in
                guard let self else { return }
                self.onHoverChange(self, hovering)
            },
            onClose: { [weak self] in
                guard let self else { return }
                self.onClose(self)
            },
            onDropComplete: { [weak self] keep in
                guard let self, !keep else { return }
                self.onClose(self)
            }
        )
        let hosting = NSHostingView(rootView: cardView)
        hosting.sizingOptions = []
        let container = SnippetDragContainerView(
            content: CaptureGlassView(content: hosting, cornerRadius: SnipCardMetrics.cornerRadius),
            textProvider: { [weak model] in model?.original ?? "" },
            onHover: { [weak self] hovering in
                guard let self else { return }
                self.onHoverChange(self, hovering)
            },
            onDropComplete: { [weak self] keep in
                guard let self, !keep else { return }
                self.onClose(self)
            }
        )
        window.contentView = container
    }

    func cancelAnimation() {
        motionTimer?.invalidate()
        motionTimer = nil
    }

    func animateFrame(to end: CGRect, hold: CFTimeInterval = 0, duration: CFTimeInterval = 0.30) {
        motionTimer?.invalidate()
        motionTimer = nil
        let start = panel.frame
        guard start != end else { return }
        if SnipMotion.reduceMotion {
            panel.setFrame(end, display: true)
            return
        }
        let liftedStart = hold > 0 ? start.insetBy(dx: -2, dy: -2) : start
        let began = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 120, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self else { timer.invalidate(); return }
                let elapsed = CACurrentMediaTime() - began
                if hold > 0 && elapsed < hold {
                    let ht = elapsed / hold
                    let lp = SnipMotion.cubicBezier(ht, x1: 0.22, y1: 1.0, x2: 0.36, y2: 1.0)
                    func blendHold(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * lp }
                    self.panel.setFrame(
                        CGRect(x: blendHold(start.minX, liftedStart.minX), y: blendHold(start.minY, liftedStart.minY),
                               width: blendHold(start.width, liftedStart.width), height: blendHold(start.height, liftedStart.height)),
                        display: true
                    )
                } else {
                    let t = min(1, (elapsed - hold) / duration)
                    let p = SnipMotion.archiveGlide(t)
                    func blend(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * p }
                    self.panel.setFrame(
                        CGRect(x: blend(liftedStart.minX, end.minX), y: blend(liftedStart.minY, end.minY),
                               width: blend(liftedStart.width, end.width), height: blend(liftedStart.height, end.height)),
                        display: true
                    )
                    if t >= 1 { timer.invalidate(); self.motionTimer = nil }
                }
            }
        }
        motionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }
}

private final class SnippetDragContainerView: NSView, NSDraggingSource {
    private let textProvider: () -> String
    private let onHover: (Bool) -> Void
    private let onDropComplete: (Bool) -> Void
    private var tracking: NSTrackingArea?
    private var dragOrigin: CGPoint?
    private(set) var dragging = false
    private var keepOnDrop = false

    init(content: NSView, textProvider: @escaping () -> String,
         onHover: @escaping (Bool) -> Void, onDropComplete: @escaping (Bool) -> Void) {
        self.textProvider = textProvider
        self.onHover = onHover
        self.onDropComplete = onDropComplete
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: topAnchor),
            content.bottomAnchor.constraint(equalTo: bottomAnchor)
        ])
    }
    required init?(coder: NSCoder) { fatalError() }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(rect: bounds, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { onHover(true) }
    override func mouseExited(with event: NSEvent) { onHover(false) }

    override func mouseDown(with event: NSEvent) {
        dragOrigin = convert(event.locationInWindow, from: nil)
        keepOnDrop = false
        super.mouseDown(with: event)
    }

    override func rightMouseDown(with event: NSEvent) {
        dragOrigin = convert(event.locationInWindow, from: nil)
        keepOnDrop = true
    }

    override func mouseDragged(with event: NSEvent) { beginTextDragIfNeeded(with: event) }
    override func rightMouseDragged(with event: NSEvent) { beginTextDragIfNeeded(with: event) }

    private func beginTextDragIfNeeded(with event: NSEvent) {
        guard let origin = dragOrigin else { return }
        let current = convert(event.locationInWindow, from: nil)
        guard hypot(current.x - origin.x, current.y - origin.y) >= 6 else { return }
        let text = textProvider().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        dragOrigin = nil
        dragging = true
        onHover(false)

        let item = NSDraggingItem(pasteboardWriter: text as NSString)
        let preview = NSImage(size: bounds.size)
        if let rep = bitmapImageRepForCachingDisplay(in: bounds) {
            cacheDisplay(in: bounds, to: rep)
            preview.addRepresentation(rep)
        }
        item.setDraggingFrame(bounds, contents: preview)
        beginDraggingSession(with: [item], event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : .copy
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        dragging = false
        onHover(false)
        if operation.contains(.copy) {
            onDropComplete(keepOnDrop)
        }
    }
}

@MainActor private final class SnippetCopyFeedback: ObservableObject {
    @Published var copied = false
    @Published var hovering = false
    private var clearTask: Task<Void, Never>?

    func flashCopied() {
        copied = true
        clearTask?.cancel()
        clearTask = Task {
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            copied = false
        }
    }
}

private struct SnippetPinCardView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var model: RecognitionModel
    @ObservedObject var compact: UIStateBox<Bool>
    @ObservedObject private var feedback = SnippetCopyFeedback()
    let onHover: (Bool) -> Void
    let onClose: () -> Void
    let onDropComplete: (Bool) -> Void

    private var denseExcerpt: String {
        let lines = model.original
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        let joined = lines.prefix(6).joined(separator: "\n")
        if joined.count <= 140 { return joined }
        return String(joined.prefix(140)) + "…"
    }

    private var charCount: Int {
        model.original.trimmingCharacters(in: .whitespacesAndNewlines).count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Dedicated 28pt header bar: kind badge + count on left, fixed control slots on right.
            HStack(spacing: 6) {
                if model.recognizing {
                    ProgressView().controlSize(.mini)
                    Text("文字 · 提取中").font(.system(size: 10.5, weight: .medium)).foregroundStyle(.secondary)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                            .fill(feedback.copied ? PermissionControls.successColor.opacity(0.18) : Color.accentColor.opacity(0.18))
                        Image(systemName: feedback.copied ? "checkmark" : "doc.text.fill")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(feedback.copied ? PermissionControls.successColor : Color.accentColor)
                            .contentTransition(.symbolEffect(.replace))
                    }
                    .frame(width: 17, height: 17)
                    Text(feedback.copied ? "已复制" : "文字 · \(charCount) 字")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(feedback.copied ? PermissionControls.successColor : Color.secondary)
                        .lineLimit(1)
                        .animation(reduceMotion ? nil : SnipMotion.micro, value: feedback.copied)
                }
                Spacer(minLength: 4)
                if feedback.hovering && !model.recognizing && charCount > 0 {
                    QuietIconButton(
                        systemName: "doc.on.doc",
                        size: 19,
                        iconSize: 8.5,
                        helpText: "复制全文",
                        accessibilityTitle: "复制全文"
                    ) {
                        if model.copy(model.original) { feedback.flashCopied() }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.9)))
                }
                QuietIconButton(
                    systemName: "xmark",
                    size: 19,
                    iconSize: 8.5,
                    destructive: true,
                    helpText: "关闭",
                    accessibilityTitle: "关闭片段",
                    action: onClose
                )
            }
            .padding(.horizontal, 8)
            .frame(height: compact.value ? 34 : SnipCardMetrics.headerHeight)

            if !compact.value {
                Divider().opacity(0.25)

                // High-density readable content body filling the remaining card area.
                Group {
                    if model.recognizing {
                        Text(denseExcerpt.isEmpty ? "正在接收内容…" : denseExcerpt)
                            .foregroundStyle(.secondary)
                    } else if let message = model.message {
                        Text(message)
                            .foregroundStyle(.orange)
                    } else {
                        Text(denseExcerpt)
                            .foregroundStyle(.primary.opacity(0.90))
                    }
                }
                .font(.system(size: 11.5, weight: .regular))
                .lineSpacing(2.5)
                .lineLimit(5)
                .truncationMode(.tail)
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
        .onHover { inside in
            withAnimation(SnipMotion.reduceMotion ? nil : SnipMotion.micro) {
                feedback.hovering = inside
            }
        }
        .onTapGesture {
            guard !model.recognizing, !model.original.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
            if model.copy(model.original) { feedback.flashCopied() }
        }
    }
}

private struct SnippetHoverSummaryView: View {
    let text: String
    let recognizing: Bool

    private var summary: String {
        let lines = text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        let clippedLines = lines.prefix(8).joined(separator: "\n")
        if clippedLines.count > 260 {
            return String(clippedLines.prefix(260)) + "…"
        }
        return lines.count > 8 ? clippedLines + "\n…" : clippedLines
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "doc.text")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(recognizing ? "识别进度" : "文本摘要")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
                if !recognizing {
                    Text("点击复制 · 拖动投放")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Divider().opacity(0.35)
            Text(summary)
                .font(.system(size: 12))
                .foregroundStyle(.primary)
                .lineLimit(9)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
