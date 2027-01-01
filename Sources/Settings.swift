import AppKit
import SwiftUI
import ServiceManagement
import Carbon
import ApplicationServices

enum OutputAction: String, CaseIterable, Identifiable { case copy = "复制", save = "保存", both = "复制并保存"; var id: String { rawValue } }

@MainActor final class Preferences: ObservableObject {
    static let shared = Preferences()
    @Published var saveDirectory: String { didSet { store() } }
    @Published var format: ImageFormat { didSet { store() } }
    @Published var action: OutputAction { didSet { store() } }
    @Published private(set) var shortcuts: [CaptureMode: [CaptureShortcut]] { didSet { store() } }
    @Published var disabledShortcuts: Set<CaptureMode> { didSet { store() } }
    @Published var onboardingCompleted: Bool { didSet { store() } }
    @Published var hideOwnWindows: Bool { didSet { store() } }
    @Published var includePins: Bool { didSet { store() } }
    @Published var organizeAsCardOnComplete: Bool { didSet { store() } }
    @Published var autoHideCards: Bool { didSet {
        store()
        NotificationCenter.default.post(name: .cardAutoHideChanged, object: self)
    } }
    @Published var pinPlacement: PinPlacement { didSet { store() } }
    @Published var pinCorner: PinCorner { didSet {
        store()
        NotificationCenter.default.post(name: .pinCornerChanged, object: self)
    } }
    @Published var ocrEngine: OCREngine { didSet { store() } }
    @Published var ocrOverlayBehavior: OCROverlayBehavior { didSet { store() } }
    @Published var ocrPreset: VLMProviderPreset { didSet { store() } }
    @Published var ocrBaseURL: String { didSet { store() } }
    @Published var ocrModel: String { didSet { store() } }
    @Published var ocrAPIKey: String { didSet { OCRKeychain.save(ocrAPIKey) } }
    @Published var ocrThinkingEffort: VLMThinkingEffort { didSet { store() } }
    @Published var ocrPrompt: String { didSet { store() } }
    var ocrConfig: OCRProviderConfig {
        OCRProviderConfig(engine: ocrEngine, baseURL: ocrBaseURL, model: ocrModel, apiKey: ocrAPIKey,
                          thinkingEffort: ocrThinkingEffort, prompt: ocrPrompt)
    }
    // Keep the existing inverse storage key so upgrades respect prior choices.
    var includeOwnWindows: Bool {
        get { !hideOwnWindows }
        set { hideOwnWindows = !newValue }
    }
    @Published var screenAccess = MacCapabilities.screenCapture.canRun
    @Published var accessibilityAccess = MacCapabilities.accessibility.canRun
    @Published var lineWidth: Double { didSet { defaults.set(lineWidth, forKey: "lineWidth") } }
    @Published var fontSize: Double { didSet { defaults.set(fontSize, forKey: "fontSize") } }
    @Published var mosaicSize: Double { didSet { defaults.set(mosaicSize, forKey: "mosaicSize") } }
    @Published var mosaicStrength: Double { didSet { defaults.set(mosaicStrength, forKey: "mosaicStrength") } }
    @Published var colorData: Data { didSet { defaults.set(colorData, forKey: "colorData") } }
    @Published var shortcutMessage = ""
    @Published var loginMessage = ""
    @Published var saveMessage = ""
    @Published var captureMessage = ""
    private let defaults: UserDefaults
    private var cachedColor: (data: Data, color: NSColor)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let previousDirectory = defaults.string(forKey: "saveDirectory")
        saveDirectory = previousDirectory == nil || previousDirectory == NSHomeDirectory() + "/Pictures"
            ? CaptureStorage.defaultDirectory : previousDirectory!
        format = ImageFormat(rawValue: defaults.string(forKey: "format") ?? "PNG") ?? .png
        action = OutputAction(rawValue: defaults.string(forKey: "action") ?? "复制并保存") ?? .both
        var bindings = Dictionary(uniqueKeysWithValues: CaptureMode.allCases.map { ($0, $0.defaultShortcut) })
        let data = defaults.data(forKey: "captureShortcuts")
        let groups = data.flatMap { try? JSONDecoder().decode([CaptureMode: [CaptureShortcut]].self, from: $0) }
        if let groups {
            bindings.merge(groups.compactMapValues { $0.first }) { _, saved in saved }
        } else if let data, let stored = try? JSONDecoder().decode([CaptureMode: CaptureShortcut].self, from: data) {
            bindings.merge(stored) { _, saved in saved }
            // Adding a mode must not steal an existing customized shortcut.
            if stored[.text] == nil, stored.values.contains(CaptureMode.text.defaultShortcut) {
                bindings[.text] = .disabled
            }
            if stored[.interpretation] == nil, stored.values.contains(CaptureMode.interpretation.defaultShortcut) {
                bindings[.interpretation] = .disabled
            }
        } else if let key = defaults.object(forKey: "shortcutKey") as? NSNumber {
            let old = CaptureShortcut(key: key.uint32Value,
                modifiers: (defaults.object(forKey: "shortcutModifiers") as? NSNumber)?.uint32Value ?? UInt32(cmdKey | shiftKey))
            if old != CaptureShortcut(key: 0, modifiers: UInt32(cmdKey | shiftKey)) {
                // Preserve a deliberately customized/cleared legacy area shortcut.
                for mode in CaptureMode.allCases where mode != .area && bindings[mode] == old {
                    bindings[mode] = .disabled
                }
                bindings[.area] = old
            }
        }
        var disabled = Set((defaults.array(forKey: "disabledShortcuts") as? [String] ?? []).compactMap(CaptureMode.init(rawValue:)))
        for mode in CaptureMode.allCases where bindings[mode]?.isEnabled == false {
            bindings[mode] = mode.defaultShortcut; disabled.insert(mode)
        }
        shortcuts = bindings.mapValues { [$0] }.merging(groups ?? [:]) { fallback, saved in
            saved.isEmpty || !saved.allSatisfy(\.isEnabled) ? fallback : saved
        }
        disabledShortcuts = disabled
        onboardingCompleted = defaults.bool(forKey: "onboardingCompleted")
        hideOwnWindows = defaults.object(forKey: "hideOwnWindows") as? Bool ?? true
        includePins = defaults.bool(forKey: "includePins")
        organizeAsCardOnComplete = defaults.object(forKey: "organizeAsCardOnComplete") as? Bool ?? true
        autoHideCards = defaults.object(forKey: "autoHideCards") as? Bool ?? true
        pinPlacement = PinPlacement(rawValue: defaults.string(forKey: "pinPlacement") ?? "") ?? .dock
        pinCorner = PinCorner(rawValue: defaults.string(forKey: "pinCorner") ?? "") ?? .topRight
        ocrEngine = OCREngine(rawValue: defaults.string(forKey: "ocrEngine") ?? "") ?? .vision
        ocrOverlayBehavior = OCROverlayBehavior(rawValue: defaults.string(forKey: "ocrOverlayBehavior") ?? "") ?? .exitOverlay
        let savedBaseURL = defaults.string(forKey: "ocrBaseURL") ?? OCRProviderConfig.defaultBaseURL
        ocrBaseURL = savedBaseURL
        ocrPreset = VLMProviderPreset(rawValue: defaults.string(forKey: "ocrPreset") ?? "") ?? VLMProviderPreset.infer(from: savedBaseURL)
        ocrModel = defaults.string(forKey: "ocrModel") ?? ""
        ocrAPIKey = OCRKeychain.load()
        ocrThinkingEffort = VLMThinkingEffort(rawValue: defaults.string(forKey: "ocrThinkingEffort") ?? "") ?? .none
        ocrPrompt = defaults.string(forKey: "ocrPrompt") ?? OCRProviderConfig.defaultPrompt
        lineWidth = defaults.object(forKey: "lineWidth") as? Double ?? 3
        fontSize = defaults.object(forKey: "fontSize") as? Double ?? 24
        mosaicSize = defaults.object(forKey: "mosaicSize") as? Double ?? 24
        mosaicStrength = defaults.object(forKey: "mosaicStrength") as? Double ?? 12
        colorData = defaults.data(forKey: "colorData") ?? (try! NSKeyedArchiver.archivedData(withRootObject: NSColor.systemRed, requiringSecureCoding: true))
    }
    var color: NSColor {
        if let cachedColor, cachedColor.data == colorData { return cachedColor.color }
        let color = (try? NSKeyedUnarchiver.unarchivedObject(ofClass: NSColor.self, from: colorData)) ?? .systemRed
        cachedColor = (colorData, color)
        return color
    }
    func setColor(_ color: NSColor) {
        if let data = try? NSKeyedArchiver.archivedData(withRootObject: color, requiringSecureCoding: true) { colorData = data }
    }
    func reset() {
        saveDirectory = CaptureStorage.defaultDirectory
        format = .png; action = .both
        hideOwnWindows = true
        includePins = false
        organizeAsCardOnComplete = true
        autoHideCards = true
        pinPlacement = .dock
        pinCorner = .topRight
        ocrEngine = .vision
        ocrOverlayBehavior = .exitOverlay
        ocrPreset = .ollama
        ocrBaseURL = OCRProviderConfig.defaultBaseURL
        ocrModel = ""
        ocrAPIKey = ""
        ocrThinkingEffort = .none
        ocrPrompt = OCRProviderConfig.defaultPrompt
        shortcuts = Dictionary(uniqueKeysWithValues: CaptureMode.allCases.map { ($0, [$0.defaultShortcut]) })
        disabledShortcuts = []
        shortcutMessage = ""; saveMessage = ""
        lineWidth = 3; fontSize = 24; mosaicSize = 24; mosaicStrength = 12
        setColor(.systemRed)
        RecordingOptions.reset(defaults)
    }
    func persistMigrations() {
        if defaults.object(forKey: "disabledShortcuts") == nil {
            if let data = try? JSONEncoder().encode(shortcuts) { defaults.set(data, forKey: "captureShortcuts") }
            defaults.set(disabledShortcuts.map(\.rawValue).sorted(), forKey: "disabledShortcuts")
        }
    }
    func store() {
        defaults.set(saveDirectory, forKey: "saveDirectory")
        defaults.set(format.rawValue, forKey: "format")
        defaults.set(action.rawValue, forKey: "action")
        if let data = try? JSONEncoder().encode(shortcuts) { defaults.set(data, forKey: "captureShortcuts") }
        defaults.set(disabledShortcuts.map(\.rawValue).sorted(), forKey: "disabledShortcuts")
        defaults.set(onboardingCompleted, forKey: "onboardingCompleted")
        defaults.set(hideOwnWindows, forKey: "hideOwnWindows")
        defaults.set(includePins, forKey: "includePins")
        defaults.set(organizeAsCardOnComplete, forKey: "organizeAsCardOnComplete")
        defaults.set(autoHideCards, forKey: "autoHideCards")
        defaults.set(pinPlacement.rawValue, forKey: "pinPlacement")
        defaults.set(pinCorner.rawValue, forKey: "pinCorner")
        defaults.set(ocrEngine.rawValue, forKey: "ocrEngine")
        defaults.set(ocrOverlayBehavior.rawValue, forKey: "ocrOverlayBehavior")
        defaults.set(ocrPreset.rawValue, forKey: "ocrPreset")
        defaults.set(ocrBaseURL, forKey: "ocrBaseURL")
        defaults.set(ocrModel, forKey: "ocrModel")
        defaults.set(ocrThinkingEffort.rawValue, forKey: "ocrThinkingEffort")
        defaults.set(ocrPrompt, forKey: "ocrPrompt")
        defaults.set(lineWidth, forKey: "lineWidth")
        defaults.set(fontSize, forKey: "fontSize")
        defaults.set(mosaicSize, forKey: "mosaicSize")
        defaults.set(mosaicStrength, forKey: "mosaicStrength")
        defaults.set(colorData, forKey: "colorData")
    }
    var effectiveShortcuts: [CaptureMode: [CaptureShortcut]] {
        Dictionary(uniqueKeysWithValues: CaptureMode.primaryModes.map {
            ($0, disabledShortcuts.contains($0) ? [] : savedShortcuts(for: $0))
        })
    }
    func savedShortcuts(for mode: CaptureMode) -> [CaptureShortcut] { shortcuts[mode] ?? [mode.defaultShortcut] }
    func savedShortcut(for mode: CaptureMode) -> CaptureShortcut { savedShortcuts(for: mode).first ?? mode.defaultShortcut }
    func shortcut(for mode: CaptureMode) -> CaptureShortcut {
        effectiveShortcuts[mode]?.first ?? .disabled
    }
    private func available(_ group: [CaptureShortcut], for mode: CaptureMode) -> Bool {
        for (other, active) in effectiveShortcuts where other != mode {
            if let conflict = group.first(where: { candidate in active.contains(where: candidate.overlaps) }) {
                shortcutMessage = "\(conflict.label) 已用于\(other.title)，请换一个组合。"
                return false
            }
        }
        return true
    }
    @discardableResult func setShortcutEnabled(_ enabled: Bool, for mode: CaptureMode) -> Bool {
        guard mode.isPrimaryMode, !enabled || available(savedShortcuts(for: mode), for: mode) else { return false }
        if enabled { disabledShortcuts.remove(mode) } else { disabledShortcuts.insert(mode) }
        shortcutMessage = ""; return true
    }
    @discardableResult func setShortcut(_ shortcut: CaptureShortcut, for mode: CaptureMode, at index: Int = 0) -> Bool {
        guard mode.isPrimaryMode else { return false }
        guard shortcut.isEnabled else { return setShortcutEnabled(false, for: mode) }
        var group = savedShortcuts(for: mode)
        guard (0...group.count).contains(index) else { return false }
        if group.indices.contains(where: { $0 != index && group[$0].overlaps(shortcut) }) {
            shortcutMessage = "\(shortcut.label) 已添加到\(mode.title)。"
            return false
        }
        if index == group.count { group.append(shortcut) } else { group[index] = shortcut }
        return updateShortcuts(group, for: mode)
    }
    func updateShortcuts(_ group: [CaptureShortcut], for mode: CaptureMode) -> Bool {
        guard mode.isPrimaryMode, !group.isEmpty,
              disabledShortcuts.contains(mode) || available(group, for: mode) else { return false }
        shortcuts[mode] = group
        shortcutMessage = ""
        return true
    }
    func refreshPermissions() {
        let screen = MacCapabilities.screenCapture.canRun
        let accessibility = MacCapabilities.accessibility.canRun
        if screenAccess != screen { screenAccess = screen }
        if accessibilityAccess != accessibility { accessibilityAccess = accessibility }
        if screen && !captureMessage.isEmpty { captureMessage = "" }
    }
    func requestScreenAccess() {
        if !CGRequestScreenCaptureAccess() {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
        }
        refreshPermissions()
    }
    func requestAccessibilityAccess() {
        _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        refreshPermissions()
    }
    var loginEnabled: Bool { SMAppService.mainApp.status == .enabled }
    func setLogin(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginMessage = ""
            objectWillChange.send()
        } catch { loginMessage = "登录项设置失败" }
    }
    private(set) var directoryPanel: NSOpenPanel?
    func chooseDirectory(in parent: NSWindow? = nil) {
        guard directoryPanel == nil else { return }
        let panel = NSOpenPanel()
        panel.title = "位置"; panel.prompt = "选择"
        panel.canChooseFiles = false; panel.canChooseDirectories = true
        panel.canCreateDirectories = true; panel.allowsMultipleSelection = false
        panel.directoryURL = URL(fileURLWithPath: saveDirectory, isDirectory: true)
        directoryPanel = panel
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self, weak panel] response in
            MainActor.assumeIsolated {
                if response == .OK, let url = panel?.url { self?.saveDirectory = url.path; self?.saveMessage = "" }
                if response == .abort { self?.saveMessage = "无法打开系统文件夹选择器，请重试。" }
                self?.directoryPanel = nil
            }
        }
        if let window = parent ?? NSApp.keyWindow { panel.beginSheetModal(for: window, completionHandler: finish) }
        else { finish(panel.runModal()) }
    }

}

enum SettingsCategory: String, CaseIterable, Identifiable {
    case general, shortcuts, capture, pin, intelligence, annotation, help
    var id: String { rawValue }
    var title: String {
        switch self {
        case .general: "通用"
        case .shortcuts: "快捷键"
        case .capture: "截图与输出"
        case .pin: "贴图"
        case .intelligence: "文字与模型"
        case .annotation: "标注"
        case .help: "关于与帮助"
        }
    }
    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .shortcuts: "command"
        case .capture: "viewfinder"
        case .pin: "pin"
        case .intelligence: "sparkles"
        case .annotation: "pencil.tip"
        case .help: "questionmark.circle"
        }
    }
    var iconColor: Color {
        switch self {
        case .general: .gray
        case .shortcuts: .purple
        case .capture: .blue
        case .pin: .cyan
        case .intelligence: .indigo
        case .annotation: .orange
        case .help: .teal
        }
    }
}

@MainActor final class SettingsNavigation: ObservableObject {
    @Published var selection: SettingsCategory
    init(selection: SettingsCategory = .general) { self.selection = selection }
}

struct SettingsView: View {
    @ObservedObject var preferences = Preferences.shared
    @ObservedObject var navigation = SettingsNavigation()
    var shortcutChanged: () -> Void
    var showOnboarding: () -> Void

    init(preferences: Preferences? = nil, navigation: SettingsNavigation? = nil,
         shortcutChanged: @escaping () -> Void,
         showOnboarding: @escaping () -> Void) {
        _preferences = ObservedObject(wrappedValue: preferences ?? .shared)
        _navigation = ObservedObject(wrappedValue: navigation ?? SettingsNavigation())
        self.shortcutChanged = shortcutChanged; self.showOnboarding = showOnboarding
    }

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: Binding<SettingsCategory?>(get: { navigation.selection }, set: {
                if let category = $0 { navigation.selection = category }
            })) {
                ForEach(SettingsCategory.allCases) { category in
                    HStack(spacing: 8) {
                        ZStack {
                            RoundedRectangle(cornerRadius: SnipRadius.chip, style: .continuous)
                                .fill(category.iconColor)
                                .overlay(
                                    RoundedRectangle(cornerRadius: SnipRadius.chip, style: .continuous)
                                        .strokeBorder(Color.white.opacity(0.20), lineWidth: 0.5)
                                )
                            Image(systemName: category.symbol)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(.white)
                        }.frame(width: 22, height: 22).accessibilityHidden(true)
                        Text(category.title)
                    }
                    .padding(.vertical, 3)
                    .tag(category)
                    .accessibilityIdentifier("settings-category-\(category.rawValue)")
                }
            }
            .listStyle(.sidebar)
            .toolbar(removing: .sidebarToggle)
            .navigationSplitViewColumnWidth(min: 156, ideal: 180, max: 220)
            .accessibilityLabel("设置分类")
        } detail: {
            Form {
                switch navigation.selection {
                case .general: generalSettings
                case .shortcuts: shortcutSettings
                case .capture: captureSettings
                case .pin: pinSettings
                case .intelligence: intelligenceSettings
                case .annotation:
                    Section("默认标注样式") { AnnotationSettingsControls(preferences: preferences) }
                case .help: helpSettings
                }
            }
            .formStyle(.grouped)
            .id(navigation.selection)
            .toolbar { categoryTitle }
        }
        .navigationSplitViewStyle(.balanced)
        .toolbar(removing: .sidebarToggle)
        .frame(minWidth: 640, minHeight: 560)

    }

    @ToolbarContentBuilder private var categoryTitle: some ToolbarContent {
        if #available(macOS 26.0, *) {
            ToolbarItem(placement: .navigation) {
                Text(navigation.selection.title).font(.headline).accessibilityAddTraits(.isHeader)
            }.sharedBackgroundVisibility(.hidden)
        } else {
            ToolbarItem(placement: .navigation) {
                Text(navigation.selection.title).font(.headline).accessibilityAddTraits(.isHeader)
            }
        }
    }

    private var generalSettings: some View {
        Group {
            Section("启动") {
                SettingsRow("登录时启动") {
                    Toggle("登录时启动", isOn: Binding(get: { preferences.loginEnabled }, set: { preferences.setLogin($0) }))
                        .labelsHidden().toggleStyle(.switch)
                }
                if !preferences.loginMessage.isEmpty { Text(preferences.loginMessage).foregroundStyle(.red) }
            }
            Section("系统权限") {
                PermissionControls(preferences: preferences)
                Text("屏幕录制用于截图；辅助功能用于全局快捷键和自动滚动。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var shortcutSettings: some View {
        Section("截图快捷键") {
            ForEach(CaptureMode.primaryModes) { mode in
                let group = preferences.savedShortcuts(for: mode)
                HStack(spacing: 8) {
                    Label(mode.title, systemImage: mode.symbol)
                    Spacer()
                    if group != [mode.defaultShortcut] {
                        Button("恢复默认") {
                            if preferences.updateShortcuts([mode.defaultShortcut], for: mode) { shortcutChanged() }
                        }.buttonStyle(.borderless).help("仅保留默认组合 \(mode.defaultShortcut.label)")
                    }
                    Toggle("启用\(mode.title)快捷键", isOn: Binding(get: { !preferences.disabledShortcuts.contains(mode) }, set: { enabled in
                        if preferences.setShortcutEnabled(enabled, for: mode) { shortcutChanged() }
                    })).labelsHidden().toggleStyle(.switch)
                        .accessibilityLabel("启用\(mode.title)快捷键")
                        .accessibilityIdentifier("shortcut-enabled-\(mode.id)")
                }
                ForEach(Array(group.enumerated()), id: \.offset) { index, shortcut in
                    HStack {
                        ShortcutRecorder(label: shortcut.label, modeTitle: mode.title) { shortcut in
                            if preferences.setShortcut(shortcut, for: mode, at: index) {
                                shortcutChanged()
                            }
                        }.frame(width: 144, height: 28)
                        if index == 0 { Text("首选组合").font(.caption).foregroundStyle(.secondary) }
                        Spacer()
                        if group.count > 1 {
                            Button {
                                var remaining = group
                                remaining.remove(at: index)
                                if preferences.updateShortcuts(remaining, for: mode) { shortcutChanged() }
                            } label: { Image(systemName: "minus.circle") }
                            .buttonStyle(.borderless).accessibilityLabel("移除 \(shortcut.label)")
                        }
                    }
                }
                ShortcutRecorder(label: "＋ 添加快捷键", modeTitle: mode.title) { shortcut in
                    if preferences.setShortcut(shortcut, for: mode, at: group.count) {
                        shortcutChanged()
                    }
                }.frame(width: 144, height: 28)
            }
            ForEach([CaptureMode.screen, .window].filter { preferences.savedShortcut(for: $0) != $0.defaultShortcut && !preferences.disabledShortcuts.contains($0) }) { legacy in
                Text("原\(legacy.title)快捷键 \(preferences.savedShortcut(for: legacy).label) 已保留在本机设置中，现统一使用上方截图快捷键。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if !preferences.shortcutMessage.isEmpty { Text(preferences.shortcutMessage).foregroundStyle(.red) }
            Text("点击组合可修改，按 Esc 取消。关闭开关会保留并停用全部组合。仅用 Shift 作修饰键时区分左右。录入左 ⇧5 后，可用右 ⇧5 输入 %。")
                .font(.caption).foregroundStyle(.secondary)
            if !preferences.accessibilityAccess {
                HStack {
                    Text("全局快捷键需要辅助功能权限。").font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    Button("查看权限") { navigation.selection = .general }
                }
            }
        }
    }

    private var captureSettings: some View {
        Group {
            Section("截图与录制") {
                SettingsRow("允许截取和录制 SnipCue 窗口") {
                    Toggle("允许截取和录制 SnipCue 窗口", isOn: $preferences.includeOwnWindows)
                        .toggleStyle(.switch).labelsHidden().accessibilityIdentifier("include-own-windows")
                }
                Text("开启后，截图前已打开的设置、引导等窗口会保留在画面中。选框和录制控制栏始终隐藏。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Section("图片保存") {
                SaveLocationRow(preferences: preferences)
                if !preferences.saveMessage.isEmpty { Text(preferences.saveMessage).foregroundStyle(.red) }
                SettingsChoice(title: "图片格式", selection: $preferences.format, options: ImageFormat.allCases.map { ($0.rawValue, $0) })
            }
            Section("图片输出") {
                SettingsChoice(title: "截图完成后", selection: $preferences.action, options: OutputAction.allCases.map { ($0.rawValue, $0) })
                SettingsRow("完成后整理为卡片") {
                    Toggle("完成后整理为卡片", isOn: $preferences.organizeAsCardOnComplete)
                        .toggleStyle(.switch).labelsHidden().accessibilityIdentifier("organize-as-card-on-complete")
                }
                Text("应用于普通截图和滚动截图。开启整理为卡片后，按 Return 完成输出的同时会收纳为一张贴图卡片。文字提取只复制文字，不保存图片。")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var pinSettings: some View {
        Section("贴图") {
            SettingsChoice(title: "默认贴图方式", selection: $preferences.pinPlacement,
                           options: [("智能停靠", .dock), ("原位贴图", .original)])
            SettingsChoice(title: "停靠位置", selection: $preferences.pinCorner,
                           options: [("左上", .topLeft), ("右上", .topRight), ("左下", .bottomLeft), ("右下", .bottomRight)], optionWidth: 55)
            SettingsRow("自动隐藏未主动固定的素材") {
                Toggle("自动隐藏未主动固定的素材", isOn: $preferences.autoHideCards)
                    .toggleStyle(.switch).labelsHidden().accessibilityIdentifier("auto-hide-cards")
            }
            Text("自动生成的截图和文字卡片在 8 秒无操作后隐藏。可从菜单栏重新显示。")
                .font(.caption).foregroundStyle(.secondary)
            SettingsRow("允许截取和录制贴图") {
                Toggle("允许截取和录制贴图", isOn: $preferences.includePins)
                    .toggleStyle(.switch).labelsHidden().accessibilityIdentifier("include-pins")
            }
            Text("P 使用默认方式，⇧P 使用另一种。左拖投放后关闭，右拖保留。单击选中后可滚轮缩放。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var intelligenceSettings: some View {
        Group {
            Section("识别引擎") {
                OCREngineCardSelector(selection: $preferences.ocrEngine)
                    .padding(.vertical, 2)
                SettingsChoice(title: "提取文字后", selection: $preferences.ocrOverlayBehavior,
                               options: OCROverlayBehavior.allCases.map { ($0.title, $0) }, optionWidth: 134)
                Text("提取完成后自动复制一次；预览卡会在几秒后自动收纳到贴图角，也可手动提前收纳。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if preferences.ocrEngine == .openAI {
                VLMProviderSettingsView(preferences: preferences)
            }
        }
    }

    private var helpSettings: some View {
        Group {
            Section {
                HStack(spacing: 12) {
                    Image(nsImage: NSApplication.shared.applicationIconImage)
                        .resizable().frame(width: 44, height: 44).accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 3) {
                        Text("SnipCue").font(.title3.bold())
                        Text("版本 " + (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "开发版"))
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("新手引导", action: showOnboarding)
                }.frame(height: 48)
            }
            Section("快速上手") {
                CaptureGuide(preferences: preferences)
            }
            Section("常用快捷键") {
                GuideShortcuts()
            }
            Section("恢复偏好") {
                Button("恢复默认设置…") {
                    let alert = NSAlert()
                    alert.messageText = "恢复默认设置？"
                    alert.informativeText = "将恢复截图、快捷键、录制和批注偏好。文件、系统授权和登录启动项会保留。"
                    alert.addButton(withTitle: "恢复默认设置")
                    alert.addButton(withTitle: "取消")
                    guard alert.runModal() == .alertFirstButtonReturn else { return }
                    preferences.reset(); shortcutChanged()
                }
            }
        }
    }
}

struct ShortcutRecorder: NSViewRepresentable {
    var label: String
    var modeTitle: String
    var onChange: (CaptureShortcut) -> Void
    func makeNSView(context: Context) -> RecorderView { let v = RecorderView(); v.onChange = onChange; return v }
    func updateNSView(_ nsView: RecorderView, context: Context) {
        nsView.onChange = onChange; nsView.savedTitle = label
        if !nsView.recording { nsView.title = label }
        nsView.setAccessibilityLabel("\(modeTitle)快捷键：\(label)，按空格开始录入")
    }
}
final class RecorderView: NSButton {
    var onChange: ((CaptureShortcut) -> Void)?
    var savedTitle = ""
    private(set) var recording = false
    private var windowObserver: NSObjectProtocol?
    override var acceptsFirstResponder: Bool { true }
    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        bezelStyle = .rounded; target = self; action = #selector(beginRecording)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) }
        windowObserver = nil
        cancelRecording()
        if let window {
            windowObserver = NotificationCenter.default.addObserver(forName: NSWindow.didResignKeyNotification,
                object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.cancelRecording() }
                }
        }
    }
    deinit { if let windowObserver { NotificationCenter.default.removeObserver(windowObserver) } }
    @objc private func beginRecording() {
        window?.makeFirstResponder(self)
        recording = true; title = "按组合键 · Esc 取消"
        CaptureShortcutController.recorder = self
    }
    override func resignFirstResponder() -> Bool {
        cancelRecording()
        return super.resignFirstResponder()
    }
    private func cancelRecording() {
        recording = false; title = savedTitle
        if CaptureShortcutController.recorder === self { CaptureShortcutController.recorder = nil }
    }
    override func keyDown(with event: NSEvent) {
        guard recording else {
            if event.keyCode == 49 || event.keyCode == 36 { beginRecording() } else { super.keyDown(with: event) }
            return
        }
        let flags = event.cgEvent?.flags ?? CGEventFlags(rawValue: UInt64(event.modifierFlags.rawValue))
        let mods = CaptureShortcutController.modifiers(flags)
        record(CaptureShortcut(key: UInt32(event.keyCode), modifiers: mods,
            shiftSide: mods == UInt32(shiftKey) ? .init(flags: flags) : nil))
    }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard recording else { return super.performKeyEquivalent(with: event) }
        keyDown(with: event); return true
    }
    func record(_ shortcut: CaptureShortcut) {
        let (key, modifiers) = (shortcut.key, shortcut.modifiers)
        guard recording else { return }
        if key == 53 { cancelRecording(); return }
        if key == 48 { cancelRecording(); window?.selectNextKeyView(self); return }
        guard modifiers != UInt32(shiftKey) || shortcut.shiftSide != nil else { NSSound.beep(); return }
        guard modifiers & UInt32(cmdKey | shiftKey | optionKey | controlKey) != 0 else { NSSound.beep(); return }
        cancelRecording()
        onChange?(shortcut)
    }
}

struct SaveLocationRow: View {
    @ObservedObject var preferences: Preferences
    var body: some View {
        HStack(spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("位置")
                Text(preferences.saveDirectory).font(.callout).foregroundStyle(.secondary)
                    .textSelection(.enabled).lineLimit(1).truncationMode(.middle)
                    .help(preferences.saveDirectory)
            }.frame(maxWidth: .infinity, alignment: .leading)
            Button("更改") { preferences.chooseDirectory() }
                .accessibilityIdentifier("save-location-change")
        }.padding(.vertical, 4)
    }
}

struct OCREngineCardSelector: View {
    @Binding var selection: OCREngine
    @StateObject private var hoverState = UIStateBox<OCREngine?>(nil)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 12) {
            card(for: .vision,
                 symbol: "sparkles",
                 tint: .indigo,
                 title: "Apple Intelligence",
                 subtitle: "本机离线识别")
            card(for: .openAI,
                 symbol: "cpu",
                 tint: .blue,
                 title: "VLM",
                 subtitle: "本地或云端视觉模型，支持推理与提示词")
        }
    }

    private func card(for engine: OCREngine, symbol: String, tint: Color,
                      title: String, subtitle: String) -> some View {
        let selected = selection == engine
        let isHovered = hoverState.value == engine
        let cardRadius = SnipRadius.control
        return Button {
            withAnimation(reduceMotion ? nil : SnipMotion.snappy) {
                selection = engine
            }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center) {
                    ZStack {
                        RoundedRectangle(cornerRadius: SnipRadius.field, style: .continuous)
                            .fill(selected ? tint : tint.opacity(isHovered ? 0.22 : 0.14))
                            .overlay(
                                RoundedRectangle(cornerRadius: SnipRadius.field, style: .continuous)
                                    .strokeBorder(Color.white.opacity(selected ? 0.22 : 0.08), lineWidth: 0.5)
                            )
                        Image(systemName: symbol)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(selected ? .white : tint)
                    }
                    .frame(width: 28, height: 28)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 15))
                        .foregroundStyle(selected ? Color.accentColor : Color.secondary.opacity(isHovered ? 0.55 : 0.32))
                        .contentTransition(.symbolEffect(.replace))
                }
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 92, alignment: .topLeading)
            .background(
                RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
                    .fill(selected ? Color.accentColor.opacity(0.09) : Color.primary.opacity(isHovered ? 0.055 : 0.025))
            )
            .overlay(
                RoundedRectangle(cornerRadius: cardRadius, style: .continuous)
                    .strokeBorder(
                        selected ? Color.accentColor.opacity(0.90) : Color.primary.opacity(isHovered ? 0.18 : 0.09),
                        lineWidth: selected ? 1.5 : 1
                    )
            )
            .shadow(
                color: selected ? Color.accentColor.opacity(0.12) : (isHovered ? SnipShadow.cardRest.color : .clear),
                radius: selected || isHovered ? SnipShadow.cardRest.radius : 0,
                y: selected || isHovered ? SnipShadow.cardRest.y : 0
            )
            .contentShape(RoundedRectangle(cornerRadius: cardRadius, style: .continuous))
        }
        .buttonStyle(TactileButtonStyle(pressedScale: 0.985))
        .onHover { inside in
            withAnimation(reduceMotion ? nil : SnipMotion.micro) {
                if inside { hoverState.value = engine }
                else if hoverState.value == engine { hoverState.value = nil }
            }
        }
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityIdentifier("ocr-engine-\(engine.rawValue)")
    }
}

@MainActor final class VLMProviderFormState: ObservableObject {
    @Published var discoveredModels: [String] = []
    @Published var loadingModels = false
    @Published var testing = false
    @Published var revealKey = false
    @Published var statusText = ""
    @Published var statusTone: StatusTone = .neutral
    var testTask: Task<Void, Never>?

    enum StatusTone { case neutral, ok, warning }
}

struct VLMProviderSettingsView: View {
    @ObservedObject var preferences: Preferences
    @ObservedObject var form = VLMProviderFormState()
    private let fieldWidth: CGFloat = 280

    private var preset: VLMProviderPreset { preferences.ocrPreset }

    private var presetBinding: Binding<VLMProviderPreset> {
        Binding(
            get: { preferences.ocrPreset },
            set: { next in
                form.testTask?.cancel()
                form.testTask = nil
                form.testing = false
                preferences.ocrPreset = next
                if next != .custom { preferences.ocrBaseURL = next.defaultBaseURL }
                form.discoveredModels = []
                form.statusText = ""
                form.statusTone = .neutral
                if next.isLocal { fetchModels(silent: true) }
            }
        )
    }

    private var hasModelMenu: Bool {
        !form.discoveredModels.isEmpty || !preset.suggestedModels.isEmpty
    }

    private var isDefaultPrompt: Bool {
        preferences.ocrPrompt.trimmingCharacters(in: .whitespacesAndNewlines) == OCRProviderConfig.defaultPrompt
    }

    var body: some View {
        Section("模型服务商") {
            SettingsRow("服务商") {
                HStack(spacing: 8) {
                    Text(preset.isLocal ? "本地" : "云端")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(preset.isLocal ? PermissionControls.successColor : Color.accentColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background((preset.isLocal ? PermissionControls.successColor : Color.accentColor).opacity(0.14),
                                    in: Capsule())
                    Picker("", selection: presetBinding) {
                        Section("本地服务") {
                            ForEach(VLMProviderPreset.localPresets) { item in
                                Text(item.title).tag(item)
                            }
                        }
                        Section("云端 API") {
                            ForEach(VLMProviderPreset.cloudPresets) { item in
                                Text(item.title).tag(item)
                            }
                        }
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("vlm-provider-preset")
                }
                .frame(width: fieldWidth)
            }

            SettingsRow("模型") {
                HStack(spacing: 0) {
                    TextField("", text: $preferences.ocrModel,
                              prompt: Text(preset.suggestedModels.first ?? "输入或选择视觉模型"))
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("ocr-model-name")
                    if hasModelMenu {
                        Divider().frame(height: 14).opacity(0.5)
                        Menu {
                            if !form.discoveredModels.isEmpty {
                                Section("已发现视觉模型") {
                                    ForEach(form.discoveredModels, id: \.self) { id in
                                        Button(id) { preferences.ocrModel = id }
                                    }
                                }
                            }
                            if !preset.suggestedModels.isEmpty {
                                Section("推荐视觉模型") {
                                    ForEach(preset.suggestedModels, id: \.self) { id in
                                        Button(id) { preferences.ocrModel = id }
                                    }
                                }
                            }
                        } label: {
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.secondary)
                                .frame(width: 26, height: 24)
                                .contentShape(Rectangle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .help("选择模型")
                    }
                    Divider().frame(height: 14).opacity(0.5)
                    Button { fetchModels(silent: false) } label: {
                        if form.loadingModels {
                            ProgressView().controlSize(.mini).frame(width: 28, height: 24)
                        } else {
                            Image(systemName: "arrow.clockwise")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 24)
                                .contentShape(Rectangle())
                        }
                    }
                    .buttonStyle(.plain)
                    .disabled(form.loadingModels || form.testing)
                    .help("从接口拉取可用视觉模型")
                    .accessibilityLabel("刷新模型列表")
                }
                .frame(width: fieldWidth, height: 26)
                .background(RoundedRectangle(cornerRadius: SnipRadius.field, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: SnipRadius.field, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
            }

            SettingsRow("接口地址") {
                TextField("", text: $preferences.ocrBaseURL,
                          prompt: Text(preset.defaultBaseURL.isEmpty ? "https://api.example.com/v1" : preset.defaultBaseURL))
                    .labelsHidden()
                    .textFieldStyle(.plain)
                    .padding(.horizontal, 8)
                    .frame(width: fieldWidth, height: 26)
                    .background(RoundedRectangle(cornerRadius: SnipRadius.field, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: SnipRadius.field, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
                    .accessibilityIdentifier("ocr-base-url")
            }

            if !preset.isLocal {
                SettingsRow("API Key") {
                    HStack(spacing: 0) {
                        Group {
                            if form.revealKey {
                                TextField("", text: $preferences.ocrAPIKey, prompt: Text("sk-…"))
                            } else {
                                SecureField("", text: $preferences.ocrAPIKey, prompt: Text("sk-…"))
                            }
                        }
                        .labelsHidden()
                        .textFieldStyle(.plain)
                        .padding(.horizontal, 8)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .accessibilityIdentifier("ocr-api-key")
                        Divider().frame(height: 14).opacity(0.5)
                        Button { form.revealKey.toggle() } label: {
                            Image(systemName: form.revealKey ? "eye.slash" : "eye")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                                .frame(width: 28, height: 24)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(form.revealKey ? "隐藏 API Key" : "显示 API Key")
                    }
                    .frame(width: fieldWidth, height: 26)
                    .background(RoundedRectangle(cornerRadius: SnipRadius.field, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: SnipRadius.field, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
                }
            }

            HStack(spacing: 8) {
                statusIndicator
                Spacer(minLength: 8)
                if form.testing {
                    Button("取消") { cancelTest() }
                } else {
                    Button("测试连接") { testRecognition() }
                        .disabled(form.loadingModels)
                }
            }
            .padding(.vertical, 2)

            Text("兼容 OpenAI 协议的本地与云端视觉模型；API Key 仅保存在本机钥匙串。")
                .font(.caption).foregroundStyle(.secondary)
        }

        Section("推理与提示词") {
            SettingsChoice(title: "Thinking Effort", selection: $preferences.ocrThinkingEffort,
                           options: VLMThinkingEffort.allCases.map { ($0.title, $0) }, optionWidth: 67)
            Text("常规文字提取建议关闭；处理复杂表格、公式或自定义整理指令时可调高。")
                .font(.caption).foregroundStyle(.secondary)

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("提取提示词")
                    Spacer()
                    Button("恢复默认") {
                        preferences.ocrPrompt = OCRProviderConfig.defaultPrompt
                    }
                    .buttonStyle(.borderless)
                    .font(.caption)
                    .foregroundStyle(isDefaultPrompt ? Color.secondary.opacity(0.5) : Color.accentColor)
                    .disabled(isDefaultPrompt)
                }
                TextEditor(text: $preferences.ocrPrompt)
                    .font(.callout)
                    .scrollContentBackground(.hidden)
                    .padding(6)
                    .frame(minHeight: 88, maxHeight: 140)
                    .background(RoundedRectangle(cornerRadius: SnipRadius.button, style: .continuous).fill(Color(nsColor: .textBackgroundColor)))
                    .overlay(RoundedRectangle(cornerRadius: SnipRadius.button, style: .continuous).strokeBorder(Color.primary.opacity(0.14), lineWidth: 1))
                    .accessibilityIdentifier("ocr-prompt-editor")
            }
            .padding(.vertical, 2)
        }
    }

    @ViewBuilder private var statusIndicator: some View {
        let dotColor: Color = {
            switch form.statusTone {
            case .ok: PermissionControls.successColor
            case .warning: .orange
            case .neutral: preferences.ocrModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? .secondary.opacity(0.5) : PermissionControls.successColor.opacity(0.7)
            }
        }()
        let label: String = {
            if !form.statusText.isEmpty { return form.statusText }
            if preferences.ocrModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "请填写或选择模型" }
            return "已配置 · \(preferences.ocrModel)"
        }()
        HStack(spacing: 6) {
            Circle().fill(dotColor).frame(width: 7, height: 7)
            Text(label)
                .font(.caption)
                .foregroundStyle(form.statusTone == .warning ? Color.orange : Color.secondary)
                .lineLimit(1)
                .truncationMode(.tail)
        }
    }

    private func fetchModels(silent: Bool) {
        form.loadingModels = true
        if !silent {
            form.statusText = "正在读取模型列表…"
            form.statusTone = .neutral
        }
        let baseURL = preferences.ocrBaseURL
        let apiKey = preferences.ocrAPIKey
        Task {
            do {
                let fetched = try await OpenAIVisionOCR.fetchModels(baseURL: baseURL, apiKey: apiKey)
                form.discoveredModels = fetched
                if fetched.isEmpty {
                    if !silent {
                        form.statusText = "接口未返回模型列表，可手动填写"
                        form.statusTone = .warning
                    }
                } else {
                    if preferences.ocrModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                       let preferred = OpenAIVisionOCR.preferredDefaultModel(from: fetched) {
                        preferences.ocrModel = preferred
                    }
                    form.statusText = "已发现 \(fetched.count) 个视觉模型"
                    form.statusTone = .ok
                }
            } catch {
                if !silent {
                    form.statusText = error.localizedDescription
                    form.statusTone = .warning
                }
            }
            form.loadingModels = false
        }
    }

    private func cancelTest() {
        form.testTask?.cancel()
        form.testTask = nil
        form.testing = false
        form.statusText = "已取消测试"
        form.statusTone = .neutral
    }

    private func testRecognition() {
        guard let image = OCRService.warmupImage() else { return }
        form.testTask?.cancel()
        form.testing = true
        form.statusText = "正在测试识别…"
        form.statusTone = .neutral
        let config = preferences.ocrConfig
        let isLocal = preset.isLocal
        let start = Date()
        let hintTask = Task {
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, form.testing else { return }
            form.statusText = isLocal ? "首次加载模型权重中，请稍候…" : "等待模型响应…"
        }
        form.testTask = Task {
            defer {
                hintTask.cancel()
                form.testing = false
                form.testTask = nil
            }
            do {
                let text = try await OpenAIVisionOCR.recognizeStreaming(image, config: config, maxTokens: 128) { _ in }
                guard !Task.isCancelled else { return }
                let elapsed = Date().timeIntervalSince(start)
                if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    form.statusText = "连接成功，但未返回识别文字"
                    form.statusTone = .warning
                } else {
                    form.statusText = String(format: "连接成功 · %.1fs", elapsed)
                    form.statusTone = .ok
                }
            } catch is CancellationError {
                return
            } catch {
                guard !Task.isCancelled else { return }
                form.statusText = error.localizedDescription
                form.statusTone = .warning
            }
        }
    }
}
