import AppKit
import SwiftUI

@MainActor final class BackgroundRecordingSetupController: NSObject {
    private let panel: NSPanel
    private let target: CapturedWindow
    private let onStart: (BackgroundRecordingOptions) -> Void
    private let onCancel: () -> Void

    init(target: CapturedWindow, on screen: NSScreen,
         onStart: @escaping (BackgroundRecordingOptions) -> Void,
         onCancel: @escaping () -> Void) {
        self.target = target
        self.onStart = onStart
        self.onCancel = onCancel

        let width: CGFloat = 390
        let height: CGFloat = 308
        let visible = screen.visibleFrame
        let frame = NSRect(
            x: visible.midX - width / 2,
            y: visible.midY - height / 2,
            width: width,
            height: height
        )
        panel = NSPanel(
            contentRect: frame,
            styleMask: [.titled, .closable, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        super.init()
        panel.title = "后台录制"
        panel.level = .floating
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: BackgroundSetupView(
            target: target,
            initialOptions: BackgroundRecordingOptions.load(),
            onStart: { [weak self] opts in
                opts.store()
                self?.close()
                self?.onStart(opts)
            },
            onCancel: { [weak self] in
                self?.close()
                self?.onCancel()
            }
        ))
    }

    func show() {
        panel.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func close() {
        panel.orderOut(nil)
        panel.close()
    }
}

private struct BackgroundSetupView: View {
    @MainActor final class Draft: ObservableObject {
        @Published var options: BackgroundRecordingOptions
        init(_ options: BackgroundRecordingOptions) { self.options = options }
    }
    let target: CapturedWindow
    @StateObject private var draft: Draft
    let onStart: (BackgroundRecordingOptions) -> Void
    let onCancel: () -> Void

    init(target: CapturedWindow, initialOptions: BackgroundRecordingOptions,
         onStart: @escaping (BackgroundRecordingOptions) -> Void,
         onCancel: @escaping () -> Void) {
        self.target = target
        _draft = StateObject(wrappedValue: Draft(initialOptions))
        self.onStart = onStart
        self.onCancel = onCancel
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "waveform.and.mic")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 32, height: 32)
                    .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: SnipRadius.button, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: SnipRadius.button, style: .continuous).strokeBorder(Color.accentColor.opacity(0.18), lineWidth: 0.5))
                VStack(alignment: .leading, spacing: 2) {
                    Text(target.appName)
                        .font(.headline)
                        .lineLimit(1)
                    Text(target.title.isEmpty ? "窗口 #\(target.windowID)" : target.title)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Toggle("仅录目标应用声音（隔离其他应用音频）", isOn: $draft.options.captureAppAudio)
                Toggle("同时录制麦克风（独立音轨）", isOn: $draft.options.microphone)

                HStack {
                    Text("压缩档位")
                    Spacer()
                    Picker("", selection: $draft.options.preset) {
                        ForEach(BackgroundRecordingPreset.allCases, id: \.self) { preset in
                            Text(preset.title).tag(preset)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }
                Text(draft.options.preset.summary)
                    .font(.caption)
                    .foregroundColor(.secondary)

                HStack {
                    Text("自动分片")
                    Spacer()
                    Picker("", selection: Binding(
                        get: { max(15, draft.options.segmentSeconds / 60) },
                        set: { draft.options.segmentSeconds = $0 * 60 }
                    )) {
                        ForEach(BackgroundRecordingOptions.allowedSegmentMinutes, id: \.self) { m in
                            Text("每 \(m) 分钟").tag(m)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }

                HStack {
                    Text("静音提醒")
                    Spacer()
                    Picker("", selection: $draft.options.silenceAlertMinutes) {
                        Text("关闭").tag(0)
                        ForEach(BackgroundRecordingOptions.allowedSilenceMinutes.filter { $0 > 0 }, id: \.self) { m in
                            Text("静音 \(m) 分钟提醒").tag(m)
                        }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                }
            }

            Spacer(minLength: 4)

            HStack {
                Text("开始后不遮挡桌面，可继续 ⇧⌘5 截图")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
                Button("取消") { onCancel() }
                    .keyboardShortcut(.cancelAction)
                Button("开始后台录制") { onStart(draft.options) }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
            }
        }
        .padding(18)
        .frame(width: 390, height: 308)
    }
}

/// Independent menu bar item for active background meeting recordings.
@MainActor final class BackgroundRecordingStatusController: NSObject, NSMenuDelegate {
    private let manager: BackgroundRecordingManager
    private var statusItem: NSStatusItem?
    private let menu = NSMenu()
    private var switchTargets: [CGWindowID: MeetingWindowCandidate] = [:]

    init(manager: BackgroundRecordingManager? = nil) {
        self.manager = manager ?? .shared
        super.init()
        menu.delegate = self
        self.manager.onStateChanged = { [weak self] in self?.refresh() }
        MeetingNotifier.shared.onStopRequested = { [weak self] in
            Task { await self?.manager.stop(reason: "notification_action") }
        }
        MeetingNotifier.shared.onOpenDirectoryRequested = { [weak self] in
            self?.openSessionDirectory()
        }
    }

    func refresh() {
        guard manager.isActive else {
            if let statusItem {
                NSStatusBar.system.removeStatusItem(statusItem)
                self.statusItem = nil
            }
            return
        }
        if statusItem == nil {
            let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            item.menu = menu
            statusItem = item
        }
        guard let button = statusItem?.button else { return }
        let prefix = manager.state == .paused ? "⏸" : "●"
        let alertBadge = manager.latestAlert != nil ? " !" : ""
        button.title = "\(prefix) \(formatDuration(manager.elapsedSeconds))\(alertBadge)"
        button.contentTintColor = manager.state == .paused ? .systemOrange : .systemRed
        let appName = manager.metadata?.target.appName ?? "会议"
        let status = manager.state == .paused ? "已暂停" : "后台录制"
        let warning = manager.latestAlert.map { "\n" + $0 } ?? ""
        let detail = "SnipCue \(status) · \(appName) · 第 \(max(1, manager.currentSegmentIndex)) 段 · \(formatBytes(manager.totalBytes))"
        button.toolTip = detail + warning
        button.setAccessibilityLabel(detail + warning)
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let meta = manager.metadata else { return }

        let headerTitle = "后台录制：\(meta.target.appName)\(meta.target.title.isEmpty ? "" : " · \(String(meta.target.title.prefix(24)))")"
        let header = NSMenuItem(title: headerTitle, action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        let stats = NSMenuItem(
            title: "时长 \(formatDuration(manager.elapsedSeconds)) · 第 \(max(1, manager.currentSegmentIndex)) 段 · \(formatBytes(manager.totalBytes))",
            action: nil, keyEquivalent: ""
        )
        stats.isEnabled = false
        menu.addItem(stats)

        if let alert = manager.latestAlert {
            let alertItem = NSMenuItem(title: "⚠ \(String(alert.prefix(48)))", action: nil, keyEquivalent: "")
            alertItem.isEnabled = false
            menu.addItem(alertItem)
        }

        menu.addItem(.separator())

        let bookmarkItem = makeItem("记书签（当前时刻打点）", #selector(quickBookmark))
        menu.addItem(bookmarkItem)
        let namedBookmark = makeItem("记带备注的书签…", #selector(namedBookmark))
        menu.addItem(namedBookmark)

        // Switch window submenu (for migration / new meeting room)
        let switchRoot = NSMenuItem(title: "切换目标窗口", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        switchTargets.removeAll()
        let candidates = manager.migrationCandidates
        let allVisible = manager.visibleSwitchTargets
        var added = Set<CGWindowID>()

        if !candidates.isEmpty {
            let titleItem = NSMenuItem(title: "检测到可能迁移的新窗口", action: nil, keyEquivalent: "")
            titleItem.isEnabled = false
            sub.addItem(titleItem)
            for c in candidates where c.windowID != meta.target.windowID {
                added.insert(c.windowID)
                switchTargets[c.windowID] = c
                let item = makeItem("★ \(c.appName)\(c.title.isEmpty ? "" : " · \(String(c.title.prefix(28)))")", #selector(switchWindow(_:)))
                item.tag = Int(c.windowID)
                sub.addItem(item)
            }
            sub.addItem(.separator())
        }

        for c in allVisible where c.windowID != meta.target.windowID && !added.contains(c.windowID) {
            added.insert(c.windowID)
            switchTargets[c.windowID] = c
            let item = makeItem("\(c.appName)\(c.title.isEmpty ? "" : " · \(String(c.title.prefix(28)))")", #selector(switchWindow(_:)))
            item.tag = Int(c.windowID)
            sub.addItem(item)
        }
        if sub.items.isEmpty {
            let empty = NSMenuItem(title: "无其他可见窗口", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            sub.addItem(empty)
        }
        switchRoot.submenu = sub
        menu.addItem(switchRoot)

        menu.addItem(.separator())

        if manager.state == .paused {
            menu.addItem(makeItem("继续录制", #selector(resumeRecording)))
        } else if manager.state == .recording {
            menu.addItem(makeItem("暂停录制", #selector(pauseRecording)))
        }
        menu.addItem(makeItem("停止录制", #selector(stopRecording)))
        menu.addItem(makeItem("停止并打开目录", #selector(stopAndOpen)))
        menu.addItem(.separator())
        menu.addItem(makeItem("打开会话目录", #selector(openSessionDirectory)))
    }

    private func makeItem(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        return item
    }

    @objc private func quickBookmark() {
        _ = manager.addBookmark()
    }

    @objc private func namedBookmark() {
        let alert = NSAlert()
        alert.messageText = "添加会议书签"
        alert.informativeText = "在 \(formatDuration(manager.elapsedSeconds)) 处插入一条标记，写入 session.json。"
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        field.placeholderString = "例如：讨论我的模块排期"
        alert.accessoryView = field
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            _ = manager.addBookmark(label: field.stringValue)
        }
    }

    @objc private func switchWindow(_ sender: NSMenuItem) {
        let wid = CGWindowID(sender.tag)
        Task {
            do {
                try await manager.switchTarget(windowID: wid)
            } catch {
                let alert = NSAlert()
                alert.messageText = "无法切换目标窗口"
                alert.informativeText = error.localizedDescription
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @objc private func pauseRecording() {
        Task { await manager.pause() }
    }

    @objc private func resumeRecording() {
        Task {
            do { try await manager.resume() }
            catch {
                let alert = NSAlert()
                alert.messageText = "无法继续录制"
                alert.informativeText = error.localizedDescription
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @objc private func stopRecording() {
        Task { await manager.stop(reason: "manual") }
    }

    @objc private func stopAndOpen() {
        let dir = manager.sessionDirectory
        Task {
            await manager.stop(reason: "manual")
            if let dir { NSWorkspace.shared.open(dir) }
        }
    }

    @objc func openSessionDirectory() {
        if let dir = manager.sessionDirectory {
            NSWorkspace.shared.open(dir)
        }
    }

    private func formatDuration(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 { return String(format: "%d:%02d:%02d", h, m, s) }
        return String(format: "%02d:%02d", m, s)
    }

    private func formatBytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / (1024 * 1024)
        if mb >= 1024 { return String(format: "%.2f GB", mb / 1024) }
        return String(format: "%.1f MB", mb)
    }
}
