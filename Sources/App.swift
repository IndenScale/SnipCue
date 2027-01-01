import AppKit
import SwiftUI
import Carbon

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var settingsWindow: NSWindow?
    private let settingsNavigation = SettingsNavigation()
    private var onboardingWindow: NSWindow?
    private let shortcutController = CaptureShortcutController()
    private var modeItems: [CaptureMode: NSMenuItem] = [:]
    private var permissionTimer: Timer?
    private var registeredAccessibilityAccess: Bool?
    private let captureWindowVisibility = CaptureWindowVisibility()
    private var overlay: OverlayController?
    private let pinnedImages = PinnedImages()
    private let pinnedSnippets = PinnedSnippets()
    private var scrollCapture: ScrollCapture?
    private var isCapturing = false
    private var captureHidesOwnWindows = true
    private var captureObserver: ((CapturedScreen, OverlayController) -> Void)?
    private var lifecycleVerification: AppLifecycleVerification?
    private var recording: RegionRecordingController?
    private var backgroundStatus: BackgroundRecordingStatusController?
    private var backgroundSetup: BackgroundRecordingSetupController?
    private var previews: [UUID: RecordingPreviewController] = [:]
    private var legacyWindows: [NSWindow] = []
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        ApplicationMenu.install(settingsTarget: self, settingsAction: #selector(openSettings))
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = StatusBarIcon.capture
        let menu = NSMenu()
        for mode in CaptureMode.primaryModes {
            let action = #selector(startArea)
            let entry = item(mode.title, action)
            modeItems[mode] = entry; menu.addItem(entry)
        }
        menu.addItem(.separator())
        menu.addItem(item("显示已隐藏素材", #selector(restoreCards)))
        NotificationCenter.default.addObserver(self, selector: #selector(updateCardTimers),
            name: .cardAutoHideChanged, object: Preferences.shared)
        menu.addItem(item("打开截图目录", #selector(openToday)))
        menu.addItem(item("打开录制目录", #selector(openMeetings)))
        let settingsItem = item("设置", #selector(openSettings))
        settingsItem.keyEquivalent = ","
        if #available(macOS 27.0, *) { settingsItem.preferredImageVisibility = .hidden }
        menu.addItem(settingsItem)
        let quitItem = item("退出", #selector(quit)); quitItem.keyEquivalent = "q"; menu.addItem(quitItem)
        statusItem.menu = menu
        if CommandLine.arguments.contains("--verify-mcp-editor") {
            observeCaptureRequests()
            captureObserver = { _, editor in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
                    editor.cancel()
                    exit(0)
                }
            }
            FileHandle.standardOutput.write(Data("READY\n".utf8))
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { exit(1) }
            return
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--verify-recording"), CommandLine.arguments.count > flag + 1 {
            let folder = URL(fileURLWithPath: CommandLine.arguments[flag+1], isDirectory: true)
            Task { exit(await RecordingVerification.run(in: folder) ? 0 : 1) }
            return
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--verify-own-menu-capture"), CommandLine.arguments.count > flag + 1 {
            let mode = CommandLine.arguments.count > flag + 2 ? CaptureMode(rawValue: CommandLine.arguments[flag + 2]) ?? .area : .area
            let hide = CommandLine.arguments.count > flag + 3 ? CommandLine.arguments[flag + 3] == "true" : Preferences.shared.hideOwnWindows
            shortcutController.onCapture = { [weak self] mode in self?.start(mode, hideOwnWindows: hide) }
            registerShortcut()
            let verification = OwnMenuCaptureVerification(statusItem: statusItem, shortcuts: shortcutController,
                output: URL(fileURLWithPath: CommandLine.arguments[flag + 1]), mode: mode, hideOwnWindows: hide)
            captureObserver = { captured, editor in verification.captured(captured, editor: editor) }
            Task { exit(await verification.run() ? 0 : 1) }
            return
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--verify-menu-capture"), CommandLine.arguments.count > flag + 2 {
            let fixture = CommandLine.arguments[flag + 1]
            let output = URL(fileURLWithPath: CommandLine.arguments[flag + 2])
            Task { exit(await MenuCaptureVerification.run(fixture: fixture, output: output) ? 0 : 1) }
            return
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--verify-window-visibility"), CommandLine.arguments.count > flag + 1 {
            let output = URL(fileURLWithPath: CommandLine.arguments[flag + 1])
            Task { exit(await CaptureVisibilityVerification.run(output: output) ? 0 : 1) }
            return
        }
        if let flag = CommandLine.arguments.firstIndex(of: "--verify-scroll"), CommandLine.arguments.count > flag + 2 {
            let fixture = CommandLine.arguments[flag + 1]
            let output = CommandLine.arguments[flag + 2]
            Task {
                let passed = await ScrollAppVerification.run(fixture: fixture, output: URL(fileURLWithPath: output))
                exit(passed ? 0 : 1)
            }
            return
        }
        Preferences.shared.persistMigrations()
        pinnedSnippets.occupiedFramesProvider = { [weak self] screen in
            self?.pinnedImages.occupiedDockedFrames(on: screen) ?? []
        }
        pinnedImages.onLayoutChanged = { [weak self] in
            self?.pinnedSnippets.arrange()
        }
        backgroundStatus = BackgroundRecordingStatusController()
        Task(priority: .utility) { await OCRService.shared.warmUp() }
        shortcutController.onCapture = { [weak self] mode in self?.start(mode) }
        registerShortcut()
        observeCaptureRequests()
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshPermissions() }
        }
        permissionTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        finishLaunching()
    }
    private func observeCaptureRequests() {
        DistributedNotificationCenter.default().addObserver(
            forName: SnipCueCLI.captureNotificationName,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let raw = notification.object as? String,
                  let mode = CaptureMode(command: raw) else { return }
            let token = notification.userInfo?["request"] as? String
            MainActor.assumeIsolated {
                guard let self else { return }
                guard let token, UUID(uuidString: token) != nil else { self.start(mode); return }
                let reply: (Bool) -> Void = { opened in
                    DistributedNotificationCenter.default().postNotificationName(SnipCueCLI.captureReplyName,
                        object: token, userInfo: ["opened": opened], deliverImmediately: true)
                }
                guard self.recording == nil, self.overlay == nil, !self.isCapturing, self.scrollCapture == nil,
                      MacCapabilities.screenCapture.canRun else { reply(false); return }
                self.start(mode, opened: reply)
            }
        }
    }
    private func finishLaunching() {
        if let flag = CommandLine.arguments.firstIndex(of: "--verify-app-lifecycle"), CommandLine.arguments.count > flag + 1 {
            let verification = AppLifecycleVerification(output: URL(fileURLWithPath: CommandLine.arguments[flag + 1]))
            lifecycleVerification = verification
            Task {
                await verification.run(statusItem: self.statusItem, reopen: {
                    _ = self.applicationShouldHandleReopen(NSApp, hasVisibleWindows: NSApp.windows.contains { $0.isVisible })
                }, shortcuts: self.shortcutController)
            }
            return
        }
        if !CommandLine.arguments.contains("--background"),
           !AppLaunchContext.isBackgroundLaunch(NSAppleEventManager.shared().currentAppleEvent) {
            openApplicationWindow()
        }
    }
    @objc private func restoreCards() {
        pinnedImages.updateTimers(restore: true)
        pinnedSnippets.updateTimers(restore: true)
    }

    @objc private func updateCardTimers() {
        let restore = !Preferences.shared.autoHideCards
        pinnedImages.updateTimers(restore: restore)
        pinnedSnippets.updateTimers(restore: restore)
    }

    private func item(_ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self; return item
    }
    @objc private func openToday() {
        do { NSWorkspace.shared.open(try CaptureStorage.prepareDirectory(root: Preferences.shared.saveDirectory)) }
        catch { alert("无法打开截图目录，请检查保存位置。") }
    }
    @objc private func openMeetings() {
        let dir = BackgroundRecordingStorage.meetingsRoot()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            NSWorkspace.shared.open(dir)
        } catch { alert("无法打开录制目录，请检查保存位置。") }
    }
    func application(_ sender: NSApplication, open urls: [URL]) {
        for url in urls where url.pathExtension.lowercased() == "snipcue" {
            do {
                let window = try LegacyDocument.window(for: url)
                legacyWindows.removeAll { !$0.isVisible }
                legacyWindows.append(window); present(window)
            } catch { alert("无法读取这份 SnipCue 文档。原文件已保留。") }
        }
    }
    @objc private func startArea() { start(.area) }
    @objc private func quit() { NSApp.terminate(nil) }

    func registerShortcut() {
        let settings = Preferences.shared
        settings.refreshPermissions()
        settings.shortcutMessage = shortcutController.register(settings.effectiveShortcuts)
        registeredAccessibilityAccess = settings.accessibilityAccess
        for mode in CaptureMode.primaryModes {
            // Let AppKit draw the lighter, aligned shortcut column and the
            // current system's Liquid Glass menu material.
            modeItems[mode]?.title = mode.title
            modeItems[mode]?.keyEquivalent = settings.shortcut(for: mode).menuKeyEquivalent
            modeItems[mode]?.keyEquivalentModifierMask = settings.shortcut(for: mode).menuModifiers
        }
        if !shortcutController.isActive, scrollCapture == nil, recording == nil {
            overlay?.panel.makeKeyAndOrderFront(nil)
        }
    }
    private func refreshPermissions() {
        let settings = Preferences.shared
        settings.refreshPermissions()
        if registeredAccessibilityAccess != settings.accessibilityAccess ||
            (settings.accessibilityAccess && !shortcutController.isActive) {
            registerShortcut()
        }
    }
    func applicationDidBecomeActive(_ notification: Notification) { refreshPermissions() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openApplicationWindow()
        // We restore the retained window ourselves, including minimization.
        return false
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
    private func openApplicationWindow() {
        if onboardingWindow?.isVisible == true || onboardingWindow?.isMiniaturized == true {
            openOnboarding()
        } else if settingsWindow != nil || Preferences.shared.onboardingCompleted {
            showSettings()
        } else {
            openOnboarding()
        }
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if BackgroundRecordingManager.shared.isActive {
            let alert = NSAlert()
            alert.messageText = "结束后台会议录制并退出？"
            alert.informativeText = "退出前会自动保存当前会议分片与 session.json 元数据。"
            alert.addButton(withTitle: "取消退出")
            alert.addButton(withTitle: "保存并退出")
            alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            guard alert.runModal() == .alertSecondButtonReturn else { return .terminateCancel }
            Task {
                await BackgroundRecordingManager.shared.stop(reason: "app_quit")
                NSApp.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        let inProgress = recording.map { $0.phase != .ready && $0.phase != .closed } ?? false
        guard inProgress || previews.values.contains(where: { $0.requiresConfirmation }) else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = "结束录制或导出并退出？"
        alert.informativeText = "未保存的录制会被丢弃。已保存的视频不会受影响。"
        alert.addButton(withTitle: "取消退出")
        alert.addButton(withTitle: "丢弃并退出")
        alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        return alert.runModal() == .alertSecondButtonReturn ? .terminateNow : .terminateCancel
    }
    func applicationWillTerminate(_ notification: Notification) {
        recording?.cancel()
        Array(previews.values).forEach { $0.dismiss() }
        permissionTimer?.invalidate(); shortcutController.stop()
        lifecycleVerification?.didTerminate(shortcutsReleased: !shortcutController.isActive,
                                             permissionTimerStopped: permissionTimer?.isValid != true)
    }
    private func present(_ window: NSWindow) {
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    @objc private func openOnboarding() {
        if let window = onboardingWindow {
            window.level = overlay == nil ? .normal : NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            present(window); return
        }
        let window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 600, height: 540),
            styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "SnipCue 新手引导"
        window.level = overlay == nil ? .normal : NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        window.minSize = CGSize(width: 560, height: 520)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: OnboardingView(
            finish: { [weak self] in
                Preferences.shared.onboardingCompleted = true
                self?.onboardingWindow?.close(); self?.onboardingWindow = nil
            }))
        onboardingWindow = window
        window.center(); present(window)
    }
    @objc private func openSettings() {
        showSettings()
    }
    private func showSettings(_ category: SettingsCategory? = nil) {
        if let category { settingsNavigation.selection = category }
        if let settingsWindow {
            settingsWindow.level = overlay == nil ? .normal : NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
            present(settingsWindow); return
        }
        let window = NSWindow(contentRect: CGRect(x: 0,y: 0,width: 780,height: 620),
                              styleMask: [.titled,.closable,.resizable],backing: .buffered,defer: false)
        window.minSize = CGSize(width: 640, height: 590)
        window.title = "SnipCue 设置"
        window.titleVisibility = .hidden
        window.toolbarStyle = .unified
        window.level = overlay == nil ? .normal : NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
        window.contentView = NSHostingView(rootView: SettingsView(
            navigation: settingsNavigation,
            shortcutChanged: { [weak self] in self?.registerShortcut() },
            showOnboarding: { [weak self] in self?.openOnboarding() }))
        window.center(); window.isReleasedWhenClosed = false
        settingsWindow = window
        present(window)
    }
    func start(_ mode: CaptureMode, hideOwnWindows: Bool? = nil, opened: ((Bool) -> Void)? = nil) {
        if let recording { recording.revealControls(); return }
        if let overlay {
            if overlay.recognitionPanel != nil {
                // A new capture replaces the previous editable text preview.
                overlay.cancel()
            } else {
                if scrollCapture == nil { overlay.panel.makeKeyAndOrderFront(nil) }
                return
            }
        }
        guard !isCapturing else { return }
        guard let screen = CaptureService.screenUnderMouse() else { opened?(false); alert("未找到显示器"); return }
        Array(previews.values).forEach { $0.dismissThumbnail() }
        isCapturing = true
        let hideOwnWindows = hideOwnWindows ?? Preferences.shared.hideOwnWindows
        captureHidesOwnWindows = hideOwnWindows
        let includePins = Preferences.shared.includePins
        pinnedImages.beginCapture(includePins: includePins)
        if Preferences.shared.ocrEngine == .vision {
            OCRService.shared.warmUpForSession()
        }
        let surface = CaptureService.liveScreen(screen, hideOwnWindows: hideOwnWindows, includePins: includePins)
        let controller = OverlayController(captured: surface, mode: mode)
        configure(controller)
        isCapturing = false
        opened?(controller.panel.isVisible)
        captureObserver?(surface, controller)
    }
    private func configure(_ controller: OverlayController) {
        overlay = controller
        controller.onPin = { [weak self] image, frame, placement in
            self?.pinnedImages.show(image, at: frame, placement: placement)
        }
        controller.onPinText = { [weak self] model, screen, sourceFrame, automatic in
            self?.pinnedSnippets.pin(model: model, screen: screen, from: sourceFrame, automatic: automatic)
        }
        shortcutController.capturePanel = controller.panel
        // Menu capture remains available without Accessibility permission.
        // In that case the panel must take focus for Escape/keyboard editing.
        if !shortcutController.isActive { controller.panel.makeKeyAndOrderFront(nil) }
        controller.onCancel = { [weak self] in
            self?.shortcutController.capturePanel = nil
            self?.shortcutController.onScrollAction = nil
            self?.overlay = nil
            self?.scrollCapture?.close(); self?.scrollCapture = nil
            self?.settingsWindow?.level = .normal
            self?.onboardingWindow?.level = .normal
            self?.captureWindowVisibility.restore()
            self?.pinnedImages.endCapture()
        }
        controller.onComplete = { [weak self, weak controller] pixels, width, height, mode in
            guard let self else { return }
            let sourceFrame = controller?.screenSelectionFrame
            if self.output(pixels, width: width, height: height, mode: mode, original: (controller?.canvas.originalCount ?? 0) > 0) {
                self.shortcutController.capturePanel = nil
                self.shortcutController.onScrollAction = nil
                self.scrollCapture?.close()
                controller?.close(); self.overlay = nil; self.scrollCapture = nil
                self.settingsWindow?.level = .normal
                self.onboardingWindow?.level = .normal
                self.captureWindowVisibility.restore()
                self.pinnedImages.endCapture()
                if mode != .saveAs && Preferences.shared.organizeAsCardOnComplete,
                   let cg = CaptureService.cgImage(pixels, width: width, height: height) {
                    let origin = sourceFrame ?? CGRect(origin: .zero, size: SnipCardMetrics.size)
                    self.pinnedImages.show(cg, at: origin, placement: .dock, automatic: true)
                }
            } else if self.scrollCapture == nil && self.settingsWindow?.isVisible != true {
                controller?.panel.makeKeyAndOrderFront(nil)
            }
        }
        controller.onRecord = { [weak self, weak controller] rect, quick in
            guard let self, let controller, self.recording == nil, self.scrollCapture == nil else { return }
            do {
                let recorder = try RegionRecordingController(overlay: controller, selection: rect) { [weak self, weak controller] result in
                    guard let self, let controller else { return }
                    let compression = self.recording?.options.compression ?? .standard
                    self.recording = nil
                    self.shortcutController.pendingRecording = nil
                    self.captureWindowVisibility.restore()
                    guard let result else {
                        self.shortcutController.capturePanel = controller.panel
                        controller.panel.makeKeyAndOrderFront(nil)
                        return
                    }
                    controller.cancel()
                    let id = UUID()
                    let preview = RecordingPreviewController(movie: result, compression: compression) { [weak self] in
                        if let removed = self?.previews.removeValue(forKey: id),
                           self?.shortcutController.activeThumbnail === removed {
                            self?.shortcutController.activeThumbnail = nil
                        }
                    }
                    self.previews[id] = preview
                    self.shortcutController.activeThumbnail = preview
                    preview.showThumbnail(on: controller.captured.screen)
                }
                self.shortcutController.capturePanel = nil
                self.captureWindowVisibility.begin(hiding: self.captureHidesOwnWindows)
                self.recording = recorder
                self.shortcutController.pendingRecording = recorder
                recorder.prepare(quick: quick)
            } catch { self.alert(error.localizedDescription) }
        }
        controller.onBackgroundRecord = { [weak self, weak controller] window in
            guard let self, let controller else { return }
            let screen = controller.captured.screen
            controller.cancel()
            if BackgroundRecordingManager.shared.isActive {
                self.alert("已有后台会议录制正在进行中。你可以从菜单栏的红色录制指示器中切换目标窗口或停止当前录制。")
                return
            }
            self.backgroundSetup?.close()
            let setup = BackgroundRecordingSetupController(
                target: window,
                on: screen,
                onStart: { [weak self] options in
                    self?.backgroundSetup = nil
                    Task { @MainActor in
                        do {
                            _ = try await BackgroundRecordingManager.shared.start(windowID: window.windowID, options: options)
                        } catch {
                            self?.alert(error.localizedDescription)
                        }
                    }
                },
                onCancel: { [weak self] in
                    self?.backgroundSetup = nil
                }
            )
            self.backgroundSetup = setup
            setup.show()
        }
        controller.onScroll = { [weak self, weak controller] rect, scrollMode in
            guard let self, let controller, self.scrollCapture == nil else { return }
            // Filtering already removes these windows from the initial still.
            // Only scrolling needs them physically out of the way for input.
            self.captureWindowVisibility.begin(hiding: self.captureHidesOwnWindows)
            guard let capture = ScrollCapture(overlay: controller, selection: rect) else {
                self.captureWindowVisibility.restore()
                self.alert("无法开始滚动截图，请扩大选区后重试（至少 16 × 32 像素）。")
                return
            }
            self.scrollCapture = capture
            self.shortcutController.capturePanel = nil
            self.shortcutController.onScrollAction = { [weak self] action in
                self?.scrollCapture?.handleKeyboardAction(action)
            }
            capture.onCancel = { [weak self, weak controller] in
                self?.shortcutController.onScrollAction = nil
                controller?.cancel()
            }
            capture.onComplete = { [weak controller] pixels, width, height, mode in
                controller?.onComplete?(pixels, width, height, mode)
            }
            capture.onEdit = { [weak self, weak controller] image in
                guard let self, let controller else { return }
                self.scrollCapture = nil
                self.shortcutController.onScrollAction = nil
                controller.canvas.showStitchedImage(image)
                self.shortcutController.capturePanel = controller.panel
                controller.panel.makeKeyAndOrderFront(nil)
            }
            if scrollMode == .automatic { capture.toggleAutoScroll() }
        }
    }
    private func output(_ pixels: [UInt8],width: Int,height: Int,mode: CaptureFinish, original: Bool) -> Bool {
        let saveAs = mode == .saveAs
        let preferences = Preferences.shared
        let format: ImageFormat = original ? .png : preferences.format
        let shouldCopy = !saveAs && (preferences.action == .copy || preferences.action == .both)
        let shouldSave = mode != .standard || preferences.action == .save || preferences.action == .both
        if shouldSave {
            let url: URL
            if saveAs {
                let panel = NSSavePanel()
                panel.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1)
                panel.nameFieldStringValue = "SnipCue-\(Int(Date().timeIntervalSince1970 * 1000)).\(format == .jpeg ? "jpg" : "png")"
                panel.allowedContentTypes = format == .jpeg ? [.jpeg] : [.png]
                panel.directoryURL = try? CaptureStorage.prepareDirectory(root: preferences.saveDirectory)
                guard panel.runModal() == .OK,let selected = panel.url else { return false }
                url = selected
            } else {
                do {
                    let directory = try CaptureStorage.prepareDirectory(root: preferences.saveDirectory)
                    guard let candidate = CaptureService.uniqueURL(directory: directory.path, format: format) else {
                        throw CaptureError.saveFailed
                    }
                    url = candidate
                } catch {
                    preferences.saveMessage = "无法创建或写入日期文件夹：\(error.localizedDescription) 请重新选择保存位置，截图已保留。"
                    showSettings(.capture); return false
                }
            }
            preferences.saveMessage = ""
            guard CaptureService.save(pixels,width:width,height:height,url:url,format:format,overwrite:saveAs) else {
                preferences.saveMessage = "保存失败"
                showSettings(.capture); return false
            }
        }
        if case let .pages(horizontal) = mode {
            guard let pages = ScrollPages.items(pixels, width: width, height: height, horizontal: horizontal) else {
                scrollCapture?.reportPageCopyFailure()
                return false
            }
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.writeObjects(pages) else {
                scrollCapture?.reportPageCopyFailure()
                return false
            }
        } else if shouldCopy,let cg = CaptureService.cgImage(pixels,width:width,height:height) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([NSImage(cgImage:cg,size:CGSize(width:width,height:height))])
        }
        showCompletion()
        return true
    }
    private func showCompletion() {
        statusItem.button?.image = StatusBarIcon.completed
        DispatchQueue.main.asyncAfter(deadline:.now()+1.2) { [weak self] in
            self?.statusItem.button?.image = StatusBarIcon.capture
        }
    }
    private func alert(_ message: String) {
        let alert = NSAlert(); alert.messageText = message
        if overlay != nil { alert.window.level = NSWindow.Level(rawValue: NSWindow.Level.screenSaver.rawValue + 1) }
        alert.runModal()
    }
}

@main struct SnipCueMain {
    static func main() {
        guard PixelCore.compatible else {
            FileHandle.standardError.write(Data("SnipCue 图像核心与应用版本不兼容。\n".utf8))
            exit(1)
        }
        SnipCueCLI.runIfRequested()
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
