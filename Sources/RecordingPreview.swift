import AppKit
import SwiftUI
import AVKit
import UniformTypeIdentifiers

private final class RecordingEditorWindow: NSWindow {
    var onConfirm: (() -> Void)?
    var onCopy: (() -> Void)?
    var onCancel: (() -> Void)?
    var onTogglePlay: (() -> Void)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, attachedSheet == nil, !(firstResponder is NSText) {
            let mods = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if mods.isEmpty {
                switch event.keyCode {
                case 53:
                    onCancel?()
                    return
                case 36, 76:
                    onConfirm?()
                    return
                case 49:
                    onTogglePlay?()
                    return
                default: break
                }
            } else if mods == .command && event.keyCode == 8 {
                onCopy?()
                return
            }
        }
        super.sendEvent(event)
    }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

@MainActor final class RecordingPreviewController: NSObject, NSWindowDelegate {
    let model: RecordingPreviewModel
    private(set) var thumbnail: NSPanel?
    private(set) var window: NSWindow?
    private static let hoverGrace: Duration = .milliseconds(1500)
    private var expiry: Task<Void, Never>?
    private var closed: (() -> Void)?
    var requiresConfirmation: Bool { !model.saved || model.busy }

    init(movie: RecordedMovie, board: NSPasteboard = .general, outputRoot: String? = nil,
         compression: RecordingCompression = .standard, closed: @escaping () -> Void) {
        model = RecordingPreviewModel(movie: movie, autoCopyTo: board, outputRoot: outputRoot, compression: compression)
        self.closed = closed
        super.init()
    }

    func showThumbnail(on screen: NSScreen) {
        guard model.saved, model.error.isEmpty else { showEditor(); return }
        let bounds = screen.visibleFrame.insetBy(dx: 18, dy: 18)
        let panel = NSPanel(contentRect: NSRect(x: bounds.maxX - 232, y: bounds.minY, width: 232, height: 158),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.isReleasedWhenClosed = false
        panel.animationBehavior = .none
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        let deadline = ContinuousClock.now + .seconds(7)
        thumbnail = panel
        scheduleExpiry(of: panel, at: deadline)
        panel.contentView = NSHostingView(rootView: RecordingThumbnail(model: model,
            open: { [weak self] in self?.showEditor() },
            close: { [weak self] in self?.dismissThumbnail() },
            hover: { [weak self, weak panel] inside in
                guard let self, let panel, self.thumbnail === panel else { return }
                self.expiry?.cancel()
                if inside {
                    if .now >= deadline { panel.alphaValue = 1 }
                } else {
                    self.scheduleExpiry(of: panel, at: max(deadline, .now + Self.hoverGrace))
                }
            }))
        if SnipMotion.reduceMotion {
            panel.orderFrontRegardless()
        } else {
            let finalFrame = panel.frame
            panel.setFrame(finalFrame.offsetBy(dx: 0, dy: -6), display: false)
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = SnipMotion.panelDuration
                ctx.timingFunction = SnipMotion.easeOut
                panel.animator().setFrame(finalFrame, display: true)
                panel.animator().alphaValue = 1
            }
        }
    }

    private func scheduleExpiry(of panel: NSPanel, at deadline: ContinuousClock.Instant) {
        expiry = Task { [weak self, weak panel] in
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
                guard let panel, self?.thumbnail === panel else { return }
                // Pointer tracking can arrive a frame after the cursor crosses the edge.
                while !(try await SnipMotion.fadeIfIdle(panel)) {
                    try await Task.sleep(for: Self.hoverGrace)
                }
                guard !Task.isCancelled, self?.thumbnail === panel else { return }
                self?.dismissThumbnail()
            } catch {}
        }
    }

    private func hideThumbnail() {
        expiry?.cancel()
        expiry = nil
        let panel = thumbnail
        thumbnail = nil
        panel?.close()
    }
    func dismissThumbnail() { if thumbnail != nil { dismiss() } }

    func showEditor() {
        guard closed != nil, window == nil else { return }
        hideThumbnail()
        let editor = RecordingEditorWindow(contentRect: NSRect(x: 0, y: 0, width: 780, height: 550),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window = editor
        editor.title = "SnipCue · 裁剪录制"
        editor.minSize = NSSize(width: 580, height: 380)
        editor.isReleasedWhenClosed = false
        editor.delegate = self
        editor.onConfirm = { [weak self] in self?.confirmAndClose() }
        editor.onCopy = { [weak self] in self?.model.output() }
        editor.onCancel = { [weak self] in self?.cancelEditor() }
        editor.onTogglePlay = { [weak self] in self?.model.togglePlayback() }
        model.save = { [weak self] in self?.saveMovie() }
        model.confirm = { [weak self] in self?.confirmAndClose() }
        model.cancel = { [weak self] in self?.cancelEditor() }
        editor.contentView = NSHostingView(rootView: RecordingPreview(model: model))
        editor.center()
        editor.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func confirmAndClose() {
        guard !model.busy else { return }
        model.output { [weak self] in
            self?.dismiss()
        }
    }
    func cancelEditor() {
        guard !model.busy else { return }
        if model.saved {
            dismiss()
        } else {
            window?.performClose(nil)
        }
    }
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard !model.busy else { return false }
        guard !model.saved else { return true }
        let alert = NSAlert()
        alert.messageText = "丢弃未保存的原片？"
        alert.informativeText = "关闭后将删除临时原片。可先恢复全片并另存。"
        alert.addButton(withTitle: "继续查看")
        alert.addButton(withTitle: "丢弃")
        alert.beginSheetModal(for: sender) { reply in
            if reply == .alertSecondButtonReturn { sender.close() }
        }
        return false
    }
    func windowWillClose(_ notification: Notification) { dismiss() }
    func dismiss() {
        guard let completion = closed else { return }
        closed = nil
        hideThumbnail()
        window?.delegate = nil
        window?.close()
        window = nil
        model.stop()
        model.movie.remove()
        completion()
    }
    private func saveMovie() {
        guard let window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.directoryURL = try? CaptureStorage.prepareDirectory(root: Preferences.shared.saveDirectory)
        panel.nameFieldStringValue = model.trimmed ? model.clipName : model.filename
        panel.beginSheetModal(for: window) { [weak self] reply in
            guard reply == .OK, let url = panel.url else { return }
            self?.model.output(saveTo: url)
        }
    }
}

@MainActor final class RecordingPreviewModel: ObservableObject {
    let movie: RecordedMovie
    let player: AVPlayer
    let filename = "SnipCue-\(Int(Date().timeIntervalSince1970 * 1000)).mp4"
    var clipName: String { String(filename.dropLast(4)) + "-裁剪.mp4" }
    let root: String
    let compression: RecordingCompression
    private let board: NSPasteboard
    private var original: URL?
    private var observer: Any?
    private var loading: Task<Void, Never>?
    private var exporting: Task<Void, Never>?
    var dragOrigin: Double?
    var save: () -> Void = {}
    var confirm: () -> Void = {}
    var cancel: () -> Void = {}
    @Published var status = ""
    @Published var error = ""
    @Published var busy = false
    @Published var duration = 0.0
    @Published var start = 0.0
    @Published var end = 0.0
    @Published var position = 0.0
    @Published var playing = false
    @Published var frames: [NSImage] = []
    var saved: Bool { original != nil }
    var trimmed: Bool { start > 0 || end < duration }

    init(movie: RecordedMovie, autoCopyTo board: NSPasteboard, outputRoot: String? = nil,
         compression: RecordingCompression = .standard) {
        self.movie = movie
        self.board = board
        self.compression = compression
        root = outputRoot ?? Preferences.shared.saveDirectory
        player = AVPlayer(url: movie.url)
        copyFile(to: board)
        let asset = AVURLAsset(url: movie.url)
        loading = Task { [weak self] in
            guard let seconds = try? await asset.load(.duration).seconds, seconds.isFinite, seconds > 0 else {
                self?.error = "无法载入画面，请另存原片。"; return
            }
            guard !Task.isCancelled else { return }
            self?.end = seconds
            self?.duration = seconds
            let generator = AVAssetImageGenerator(asset: asset)
            generator.maximumSize = CGSize(width: 480, height: 270)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.1, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = generator.requestedTimeToleranceBefore
            for index in 0..<12 {
                guard !Task.isCancelled else { return }
                let time = CMTime(seconds: seconds * (Double(index) + 0.5) / 12, preferredTimescale: 600)
                if let frame = try? await generator.image(at: time).image {
                    self?.frames.append(NSImage(cgImage: frame, size: .zero))
                }
            }
        }
    }
    func observePlayback() {
        guard observer == nil else { return }
        observer = player.addPeriodicTimeObserver(forInterval: CMTime(value: 1, timescale: 30),
            queue: .main) { [weak self] time in
                MainActor.assumeIsolated {
                    guard let self, self.playing, time.isNumeric else { return }
                    self.position = time.seconds
                    if time.seconds >= self.end - 0.001 || self.player.timeControlStatus == .paused {
                        self.playing = false
                    }
                }
            }
    }
    func stop() {
        loading?.cancel()
        exporting?.cancel()
        if let observer { player.removeTimeObserver(observer); self.observer = nil }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }
    func seek(_ seconds: Double) {
        player.pause()
        playing = false
        position = min(end, max(start, seconds))
        let time = CMTime(seconds: min(position, max(0, duration - 0.001)), preferredTimescale: 60000)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero)
    }
    func togglePlayback() {
        if playing { player.pause(); playing = false; return }
        if position >= end - 0.02 || position < start { seek(start) }
        player.currentItem?.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 60000)
        playing = true
        player.play()
    }
    func adjust(left: Bool, seconds: Double) {
        let minimum = min(duration, 0.1)
        if left { start = max(0, min(seconds, end - minimum)) }
        else { end = min(duration, max(start + minimum, seconds)) }
        player.currentItem?.forwardPlaybackEndTime = .invalid
        seek(left ? start : end)
        status = ""
    }
    func reset() {
        start = 0; end = duration; status = ""
        player.currentItem?.forwardPlaybackEndTime = .invalid
        seek(0)
    }
    @discardableResult
    private func publish(_ url: URL, board: NSPasteboard) -> Bool {
        board.clearContents()
        if board.writeObjects([url as NSURL]) {
            status = trimmed ? "已复制裁剪片段" : "已复制原片"
            error = ""
            return true
        } else {
            error = "已保存，复制失败，请重试。"
            return false
        }
    }
    private func destination(_ name: String) throws -> URL {
        let folder = try CaptureStorage.prepareDirectory(root: root)
        let url = folder.appendingPathComponent(name)
        return FileManager.default.fileExists(atPath: url.path)
            ? folder.appendingPathComponent("SnipCue-\(UUID()).mp4") : url
    }
    @discardableResult
    private func copyFile(to board: NSPasteboard) -> Bool {
        do {
            if let original, FileManager.default.fileExists(atPath: original.path) {
                return publish(original, board: board)
            }
            let url = try destination(filename)
            try FileManager.default.copyItem(at: movie.url, to: url)
            original = url
            return publish(url, board: board)
        } catch {
            self.error = "自动保存失败，请另存原片后重试。"
            return false
        }
    }
    func output(saveTo target: URL? = nil, onSuccess: (() -> Void)? = nil) {
        guard !busy else { return }
        if !trimmed && target == nil {
            if copyFile(to: board) { onSuccess?() }
            return
        }
        if trimmed, let target, target.standardizedFileURL == original?.standardizedFileURL {
            error = "请换个文件名，保留原片。"; return
        }
        busy = true; error = ""; status = "正在导出…"
        exporting = Task {
            let fm = FileManager.default
            defer { busy = false; exporting = nil }
            do {
                let url = try target ?? destination(clipName)
                let partial = url.deletingLastPathComponent().appendingPathComponent(".snipcue-\(UUID()).mp4")
                defer { try? fm.removeItem(at: partial) }
                if trimmed { try await movie.trim(from: start, to: end, into: partial, compression: compression) }
                else { try fm.copyItem(at: movie.url, to: partial) }
                try Task.checkCancellation()
                if target != nil && fm.fileExists(atPath: url.path) {
                    _ = try fm.replaceItemAt(url, withItemAt: partial)
                } else { try fm.moveItem(at: partial, to: url) }
                if !trimmed && original == nil { original = url }
                if target == nil {
                    if publish(url, board: board) { onSuccess?() }
                } else {
                    status = "已保存 " + url.lastPathComponent
                    onSuccess?()
                }
            } catch {
                status = ""
                self.error = "导出失败，请检查空间或换个目录。"
            }
        }
    }
}

private func stamp(_ time: Double) -> String {
    let n = Int((time * 100).rounded())
    return String(format: "%02d:%02d.%02d", n / 6000, n / 100 % 60, n % 100)
}

private struct RecordingThumbnail: View {
    @ObservedObject var model: RecordingPreviewModel
    let open: () -> Void
    let close: () -> Void
    let hover: (Bool) -> Void
    @StateObject private var hoverState = UIStateBox(false)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        let hovered = hoverState.value
        ZStack(alignment: .topTrailing) {
            Button(action: open) {
                VStack(spacing: 0) {
                    ZStack(alignment: .bottomTrailing) {
                        Color.black
                        if let frame = model.frames.first {
                            Image(nsImage: frame).resizable().scaledToFit()
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        Text(stamp(model.duration)).font(.caption.monospacedDigit().weight(.medium))
                            .padding(.horizontal, 6).padding(.vertical, 3)
                            .foregroundStyle(.white)
                            .background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: SnipRadius.chip, style: .continuous))
                            .overlay(RoundedRectangle(cornerRadius: SnipRadius.chip, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5))
                            .padding(6)
                    }
                    HStack {
                        Label("已复制", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(PermissionControls.successColor)
                        Spacer()
                        Label("裁剪", systemImage: "scissors")
                            .foregroundStyle(Color.accentColor)
                            .offset(x: hovered && !reduceMotion ? 1.5 : 0)
                    }.padding(.horizontal, 12).frame(height: 36)
                }.contentShape(Rectangle())
            }.buttonStyle(TactileButtonStyle(pressedScale: 0.985)).accessibilityLabel("已复制视频，点击裁剪")
            QuietIconButton(
                systemName: "xmark",
                size: 22,
                iconSize: 9.5,
                tint: .white,
                destructive: true,
                helpText: "关闭缩略图",
                accessibilityTitle: "关闭缩略图",
                action: close
            )
            .background(Circle().fill(Color.black.opacity(0.55)))
            .padding(6)
        }
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: SnipRadius.card, style: .continuous))
        .surfaceRim(radius: SnipRadius.card, opacity: hovered ? 0.34 : 0.24)
        .onHover { inside in
            hover(inside)
            withAnimation(reduceMotion ? nil : SnipMotion.micro) { hoverState.value = inside }
        }
    }
}

private struct PlaybackView: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.controlsStyle = .none
        view.player = player
        return view
    }
    func updateNSView(_ nsView: AVPlayerView, context: Context) {}
}

private struct TrimStrip: View {
    @ObservedObject var model: RecordingPreviewModel
    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width - 36)
            let scale = width / max(0.001, model.duration)
            let a = model.start * scale, b = model.end * scale
            ZStack(alignment: .leading) {
                HStack(spacing: 0) {
                    ForEach(0..<12, id: \.self) { i in
                        ZStack {
                            Color.black
                            if i < model.frames.count {
                                Image(nsImage: model.frames[i]).resizable().scaledToFill()
                            }
                        }.frame(width: width / 12, height: 52).clipped()
                    }
                }.offset(x: 18)
                Color.black.opacity(0.65).frame(width: a).offset(x: 18)
                Color.black.opacity(0.65).frame(width: max(0, width - b)).offset(x: b + 18)
                Rectangle().strokeBorder(.yellow, lineWidth: 3).frame(width: max(0, b - a)).offset(x: a + 18)
                RoundedRectangle(cornerRadius: 1, style: .continuous)
                    .fill(.white)
                    .frame(width: 2.5, height: 52)
                    .shadow(color: .black.opacity(0.45), radius: 2, y: 0.5)
                    .offset(x: model.position * scale + 16.75)
                Color.clear.contentShape(Rectangle()).gesture(DragGesture(minimumDistance: 0).onChanged {
                    model.seek(($0.location.x - 18) / scale)
                })
                handle(true, scale: scale).offset(x: a)
                handle(false, scale: scale).offset(x: b + 18)
            }.frame(width: geo.size.width, height: 52, alignment: .leading)
        }.frame(height: 52)
    }
    private func handle(_ left: Bool, scale: Double) -> some View {
        let time = left ? model.start : model.end
        let title = left ? "起点" : "终点"
        return Image(systemName: left ? "chevron.left" : "chevron.right")
            .font(.caption.bold()).foregroundStyle(.black.opacity(0.85)).frame(width: 18, height: 52)
            .background(.yellow, in: RoundedRectangle(cornerRadius: SnipRadius.chip, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: SnipRadius.chip, style: .continuous)
                    .strokeBorder(.white.opacity(0.28), lineWidth: 0.5)
            )
            .shadow(color: .black.opacity(0.22), radius: 3, y: 1)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global).onChanged { value in
                if model.dragOrigin == nil { model.dragOrigin = time }
                model.adjust(left: left, seconds: (model.dragOrigin ?? time) + value.translation.width / scale)
            }.onEnded { _ in model.dragOrigin = nil })
            .help("拖动调整" + title).accessibilityLabel(title).accessibilityValue(stamp(time))
            .accessibilityAdjustableAction { direction in
                model.adjust(left: left, seconds: time + (direction == .increment ? 0.1 : -0.1))
            }
    }
}

struct RecordingPreview: View {
    @ObservedObject var model: RecordingPreviewModel
    var body: some View {
        VStack(spacing: 0) {
            PlaybackView(player: model.player).frame(maxWidth: .infinity, maxHeight: .infinity)
            VStack(spacing: 12) {
                HStack {
                    Button { model.togglePlayback() } label: {
                        Image(systemName: model.playing ? "pause.fill" : "play.fill").frame(width: 20)
                    }.accessibilityLabel(model.playing ? "暂停" : "播放选段")
                    Text(stamp(model.position)).monospacedDigit()
                    Spacer()
                    Text(stamp(model.start) + " – " + stamp(model.end)).monospacedDigit().foregroundStyle(.secondary)
                    Button("恢复全片") { model.reset() }.disabled(!model.trimmed)
                }.disabled(model.duration <= 0)
                TrimStrip(model: model).disabled(model.duration <= 0)
                HStack {
                    Text(String(format: "%.2f 秒", model.end - model.start)).monospacedDigit().bold()
                    Text(model.error.isEmpty ? (model.status.isEmpty ? "Return 完成并覆盖剪贴板 · Esc 取消" : model.status) : model.error)
                        .foregroundStyle(model.error.isEmpty ? Color.secondary : .red).lineLimit(2).font(.caption)
                    Spacer()
                    Button("另存为…", action: model.save).keyboardShortcut("s")
                    Button("取消") { model.cancel() }
                    Button(model.trimmed ? "完成裁剪" : "完成") { model.confirm() }
                        .buttonStyle(.borderedProminent)
                }
            }.padding(16).disabled(model.busy)
        }.onAppear { model.observePlayback() }
    }
}
