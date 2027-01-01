import AppKit
import AVFoundation
import ScreenCaptureKit
import SwiftUI

@MainActor final class RegionRecordingController: ObservableObject {
    enum Phase: Equatable { case ready, starting, live, pausing, paused, stopping, exporting, closed }
    @Published private(set) var phase: Phase = .ready
    @Published var options = RecordingOptions.load()
    @Published private(set) var elapsed: Double = 0
    @Published private(set) var level: Double = 0
    @Published private(set) var message = ""
    private let overlay: OverlayController
    let region: RecordingRegion
    private let displayID: CGDirectDisplayID
    private let originalFrame: CGRect
    private let directory: URL
    private let finished: (RecordedMovie?) -> Void
    private let controls: NSPanel
    var controlWindow: NSWindow { controls }
    private let guide: NSPanel
    private var part: RecordingSegment?
    private var files: [URL] = []
    private var duration: Double = 0
    private var startUptime: Double = 0
    private var clock: Timer?
    private var watchdog: Task<Void, Never>?
    private var pauseAtEnd = false

    init(overlay: OverlayController, selection: CGRect, finished: @escaping (RecordedMovie?) -> Void) throws {
        self.overlay = overlay
        let screen = overlay.captured.screen
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            throw RecordingFailure.missingDisplay
        }
        displayID = number.uint32Value
        originalFrame = screen.frame
        region = try RecordingRegion(selection: selection, screen: screen.frame,
            pixels: overlay.captured.pixelSize)
        self.finished = finished
        directory = try RecordedMovie.newDirectory()
        controls = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        guide = NSPanel(contentRect: region.screenRect.insetBy(dx: -2, dy: -2),
                         styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        for panel in [guide, controls] {
            panel.isReleasedWhenClosed = false
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.level = .screenSaver
            panel.hidesOnDeactivate = false
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .canJoinAllApplications]
        }
        controls.isMovableByWindowBackground = true
        guide.ignoresMouseEvents = true
        guide.hasShadow = false
        guide.contentView?.wantsLayer = true
        guide.contentView?.layer?.borderWidth = 2
        guide.contentView?.layer?.borderColor = NSColor.systemBlue.cgColor
    }

    func prepare(quick: Bool = false) {
        if quick {
            // Never start audio from a previous custom session.
            options = RecordingOptions(cursor: options.cursor, clicks: options.clicks)
        }
        AnnotationColorPanel.shared.dismiss(ownedBy: overlay.panel)
        overlay.panel.orderOut(nil)
        let host = NSHostingView(rootView: RecordingToolbar(model: self))
        controls.contentView = host
        let bounds = overlay.captured.screen.visibleFrame.insetBy(dx: 8, dy: 8)
        let box = region.screenRect
        let size = CGSize(width: min(bounds.width, 560), height: quick ? 88 : 124)
        let y = box.minY - size.height - 8 >= bounds.minY ? box.minY - size.height - 8 : box.maxY + 8
        controls.setFrame(NSRect(x: max(bounds.minX, min(bounds.maxX - size.width, box.midX - size.width/2)),
            y: max(bounds.minY, min(y, bounds.maxY - size.height)), width: size.width, height: size.height), display: true)
        revealControls()
        overlay.activatePreviousApp()
        if quick { begin() }
    }

    func revealControls() {
        guide.orderFrontRegardless()
        controls.orderFrontRegardless()
    }

    func begin() {
        guard phase == .ready || phase == .paused else { return }
        if phase == .ready && controls.frame.height > 96 {
            var frame = controls.frame
            frame.size.height = 88
            if SnipMotion.reduceMotion {
                controls.setFrame(frame, display: true)
            } else {
                NSAnimationContext.runAnimationGroup { ctx in
                    ctx.duration = SnipMotion.quickDuration
                    ctx.timingFunction = SnipMotion.easeOut
                    controls.animator().setFrame(frame, display: true)
                }
            }
        }
        phase = .starting
        message = ""
        Task { [self] in
            do {
                if options.microphone {
                    guard await AVCaptureDevice.requestAccess(for: .audio), AVCaptureDevice.default(for: .audio) != nil
                    else { throw RecordingFailure.microphone }
                }
                guard phase == .starting else { return }
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                guard phase == .starting else { return }
                guard let display = content.displays.first(where: { $0.displayID == displayID }),
                      NSScreen.screens.contains(where: {
                          ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == displayID
                          && $0.frame == originalFrame
                      }) else { throw RecordingFailure.missingDisplay }
                let filter = CaptureService.contentFilter(display: display, content: content, strict: true,
                    retainedOwnWindowIDs: overlay.captured.retainedOwnWindowIDs)
                let current = try RecordingSegment(directory: directory, filter: filter, region: region, options: options)
                part = current
                current.started = { [weak self, weak current] in
                    guard let self, let current, self.part === current, self.phase == .starting else { return }
                    self.watchdog?.cancel()
                    self.phase = .live
                    self.guide.contentView?.layer?.borderColor = NSColor.systemRed.cgColor
                    self.startUptime = ProcessInfo.processInfo.systemUptime
                    self.clock = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
                        MainActor.assumeIsolated {
                            if let self { self.elapsed = self.timestamp(ProcessInfo.processInfo.systemUptime) }
                        }
                    }
                }
                current.meter = { [weak self, weak current] value in
                    if let self, let current, self.part === current, self.phase == .live { self.level = value }
                }
                current.ended = { [weak self, weak current] success in
                    guard let self, let current, self.part === current else { return }
                    self.finishSegment(current, success: success)
                }
                armTimeout(current)
                try await current.start()
            } catch {
                if phase == .starting { fail(error as? RecordingFailure ?? .interrupted) }
            }
        }
    }

    private func timestamp(_ uptime: Double) -> Double { duration + max(0, uptime - startUptime) }

    private func detachInputs() {
        clock?.invalidate(); clock = nil
        level = 0
        guide.contentView?.layer?.borderColor = NSColor.systemBlue.cgColor
    }
    private func armTimeout(_ current: RecordingSegment) {
        watchdog?.cancel()
        watchdog = Task { [weak self, weak current] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, let self, let current, self.part === current else { return }
            self.fail(.timeout)
        }
    }
    func stop(pause: Bool = false) {
        if phase == .paused, !pause { assemble(); return }
        guard phase == .live, let current = part else { return }
        pauseAtEnd = pause
        phase = pause ? .pausing : .stopping
        detachInputs()
        armTimeout(current)
        Task {
            do { try await current.stop() }
            catch { if part === current { fail(.interrupted) } }
        }
    }
    private func finishSegment(_ current: RecordingSegment, success: Bool) {
        guard success else { fail(.interrupted); return }
        watchdog?.cancel()
        let pausing = phase == .pausing && pauseAtEnd
        phase = .stopping
        detachInputs()
        part = nil
        Task {
            let asset = AVURLAsset(url: current.url)
            guard let length = try? await asset.load(.duration), length.isNumeric, length.seconds > 0,
                  let tracks = try? await asset.loadTracks(withMediaType: .video), !tracks.isEmpty else {
                fail(.media); return
            }
            guard phase != .closed else { return }
            duration += length.seconds
            elapsed = duration
            files.append(current.url)
            if pausing { phase = .paused } else { assemble() }
        }
    }
    private func assemble() {
        phase = .exporting
        Task {
            do {
                let result = try await RecordedMovie.assemble(files, directory: directory)
                guard phase != .closed else { result.remove(); return }
                close(result)
            } catch { fail(.export) }
        }
    }
    // Keep cancellation separate from stop so no partial movie is copied.
    func confirmCancel() {
        let alert = NSAlert()
        alert.messageText = "丢弃本次录制？"
        alert.informativeText = "丢弃后将返回选区，剪贴板不会改变。"
        alert.addButton(withTitle: "保留录制")
        alert.addButton(withTitle: "丢弃")
        alert.window.level = NSWindow.Level(rawValue: controls.level.rawValue + 1)
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn { cancel() }
        else { overlay.activatePreviousApp() }
    }
    private func fail(_ error: RecordingFailure) {
        guard phase != .closed else { return }
        watchdog?.cancel()
        detachInputs()
        if let part { Task { try? await part.stop() } }
        part = nil
        phase = files.isEmpty ? .ready : .paused
        message = error.localizedDescription
    }
    func cancel() {
        guard phase != .closed else { return }
        if let part { Task { try? await part.stop() } }
        close(nil)
    }
    private func close(_ movie: RecordedMovie?) {
        phase = .closed
        watchdog?.cancel()
        part = nil
        detachInputs()
        controls.contentView = nil
        guide.close(); controls.close()
        if movie == nil { try? FileManager.default.removeItem(at: directory) }
        finished(movie)
    }
}

private struct RecordingToolbar: View {
    @ObservedObject var model: RegionRecordingController
    @Namespace private var resolutionNamespace
    @Namespace private var compressionNamespace
    @StateObject private var pulseState = UIStateBox(false)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var isLive: Bool { model.phase == .live }
    private var ready: Bool { model.phase == .ready }
    private var paused: Bool { model.phase == .paused }
    private var hint: String {
        if !model.message.isEmpty { return model.message }
        if ready {
            let spec = "\(model.options.resolution.rawValue) · \(model.options.compression.rawValue)（\(model.options.compression.codecLabel)，\(model.options.compression.fps) 帧）"
            return model.options.systemAudio
                ? "\(spec) · 系统声音会包含选区外应用的声音 · Return 开始 · Esc 取消"
                : "\(spec) · 工具栏不会录入 · Return 开始 · Esc 取消"
        }
        if paused { return "已暂停 · 空格继续 · R 结束并复制 · Esc 取消" }
        if isLive { return "R 结束并复制 · 空格暂停 · Esc 取消 · 输入文字时用 ⌃⌥R 结束" }
        return model.phase == .starting ? "正在准备录制…" : "正在整理录制片段…"
    }
    var body: some View {
        VStack(spacing: 8) {
            if ready {
                HStack(spacing: 8) {
                    option(model.options.microphone ? "mic.fill" : "mic.slash", "麦克风", $model.options.microphone)
                    option(model.options.systemAudio ? "speaker.wave.2.fill" : "speaker.slash", "系统声音", $model.options.systemAudio)
                    option("cursorarrow", "指针", $model.options.cursor)
                    option("cursorarrow.click", "点击", $model.options.clicks)
                    Spacer(minLength: 1)
                    Button("取消") { model.cancel() }.keyboardShortcut(.cancelAction)
                    Button("开始录制") { model.options.store(); model.begin() }.buttonStyle(.borderedProminent)
                }.frame(height: 34)
                HStack(spacing: 12) {
                    segmented("分辨率", selection: $model.options.resolution, cases: RecordingResolution.allCases,
                              namespace: resolutionNamespace, label: \.rawValue)
                    segmented("压缩率", selection: $model.options.compression, cases: RecordingCompression.allCases,
                              namespace: compressionNamespace, label: \.rawValue)
                    Spacer(minLength: 0)
                }.frame(height: 26)
            } else {
                HStack(spacing: 8) {
                    ZStack {
                        if isLive && !reduceMotion {
                            Circle()
                                .fill(Color.red.opacity(pulseState.value ? 0.14 : 0.34))
                                .frame(width: pulseState.value ? 16 : 11, height: pulseState.value ? 16 : 11)
                        }
                        Circle()
                            .fill(isLive ? Color.red : .secondary)
                            .frame(width: 8.5, height: 8.5)
                            .opacity(isLive && pulseState.value && !reduceMotion ? 0.72 : 1)
                    }
                    .frame(width: 16, height: 16)
                    .onAppear {
                        guard isLive && !reduceMotion else { return }
                        withAnimation(.easeInOut(duration: SnipMotion.breathDuration / 2).repeatForever(autoreverses: true)) {
                            pulseState.value = true
                        }
                    }
                    .onChange(of: isLive) { _, live in
                        if live && !reduceMotion {
                            withAnimation(.easeInOut(duration: SnipMotion.breathDuration / 2).repeatForever(autoreverses: true)) {
                                pulseState.value = true
                            }
                        } else {
                            withAnimation(reduceMotion ? nil : SnipMotion.micro) { pulseState.value = false }
                        }
                    }
                    Text(String(format:"%02d:%02d", Int(model.elapsed)/60, Int(model.elapsed)%60))
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                    if model.options.microphone {
                        Image(systemName: "mic.fill")
                        ProgressView(value: model.level).progressViewStyle(.linear).frame(width: 60)
                    }
                    if model.options.systemAudio { Image(systemName: "speaker.wave.2.fill") }
                    Spacer()
                    Button(paused ? "继续" : "暂停") { if paused { model.begin() } else { model.stop(pause: true) } }
                        .frame(width: 62).disabled(!isLive && !paused)
                    Button("结束录制") { model.stop() }.buttonStyle(.borderedProminent).tint(.red)
                        .disabled(!isLive && !paused)
                }.frame(height: 30)
            }
            Text(hint).font(.caption).lineLimit(2).foregroundStyle(model.message.isEmpty ? Color.secondary : .red)
                .frame(maxWidth: .infinity, minHeight: 28, alignment: .leading)
        }
        .padding(.horizontal, 16).frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: SnipRadius.panel, style: .continuous))
        .surfaceRim(radius: SnipRadius.panel, opacity: 0.24)
    }
    private func option(_ icon: String, _ name: String, _ value: Binding<Bool>) -> some View {
        RecordingOptionButton(icon: icon, name: name, isOn: value)
    }
    private func segmented<T: Equatable & Hashable>(
        _ title: String,
        selection: Binding<T>,
        cases: [T],
        namespace: Namespace.ID,
        label: @escaping (T) -> String
    ) -> some View {
        HStack(spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 2) {
                ForEach(cases, id: \.self) { item in
                    let active = selection.wrappedValue == item
                    Button {
                        withAnimation(reduceMotion ? nil : SnipMotion.snappy) {
                            selection.wrappedValue = item
                        }
                    } label: {
                        Text(label(item)).font(.caption.weight(active ? .semibold : .regular))
                            .padding(.horizontal, 8).frame(height: 22)
                            .foregroundStyle(active ? Color.white : Color.primary)
                            .background {
                                if active {
                                    RoundedRectangle(cornerRadius: SnipRadius.chip, style: .continuous)
                                        .fill(Color.accentColor)
                                        .matchedGeometryEffect(id: "seg", in: namespace)
                                }
                            }
                            .contentShape(RoundedRectangle(cornerRadius: SnipRadius.chip, style: .continuous))
                    }.buttonStyle(TactileButtonStyle(pressedScale: 0.96))
                }
            }
            .padding(2)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: SnipRadius.field, style: .continuous))
            .animation(reduceMotion ? nil : SnipMotion.snappy, value: selection.wrappedValue)
        }
    }
}

private struct RecordingOptionButton: View {
    let icon: String
    let name: String
    @Binding var isOn: Bool
    @StateObject private var hoverState = UIStateBox(false)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let hovered = hoverState.value
        Button {
            withAnimation(reduceMotion ? nil : SnipMotion.micro) {
                isOn.toggle()
            }
        } label: {
            VStack(spacing: 2) {
                Image(systemName: icon)
                    .frame(height: 14)
                    .contentTransition(.symbolEffect(.replace))
                Text(name).font(.caption2)
            }
            .frame(width: 54, height: 34)
            .foregroundStyle(isOn ? Color.accentColor : (hovered ? Color.primary : .secondary))
            .background(
                RoundedRectangle(cornerRadius: SnipRadius.button, style: .continuous)
                    .fill(isOn ? Color.accentColor.opacity(hovered ? 0.18 : 0.13) : (hovered ? Color.primary.opacity(0.07) : Color.clear))
            )
            .overlay(
                RoundedRectangle(cornerRadius: SnipRadius.button, style: .continuous)
                    .strokeBorder(isOn ? Color.accentColor.opacity(0.24) : Color.clear, lineWidth: 0.5)
            )
            .contentShape(RoundedRectangle(cornerRadius: SnipRadius.button, style: .continuous))
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.95))
        .onHover { inside in
            withAnimation(reduceMotion ? nil : SnipMotion.micro) { hoverState.value = inside }
        }
        .help(name + (isOn ? "已开启" : "已关闭"))
        .accessibilityValue(isOn ? "开" : "关")
    }
}
