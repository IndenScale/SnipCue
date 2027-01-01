import AppKit
import Carbon

extension CaptureMode {
    var title: String {
        switch self { case .screen: "全屏截图"; case .window: "窗口截图"; case .area: "截图"; case .text: "文字提取"; case .interpretation: "图片解读" }
    }
    var symbol: String {
        switch self { case .screen: "display"; case .window: "macwindow"; case .area: "viewfinder"; case .text: "text.viewfinder"; case .interpretation: "sparkle.magnifyingglass" }
    }
    var explanation: String {
        switch self {
        case .screen: "截取鼠标所在的整个显示器，再编辑或完成。"
        case .window: "移动鼠标高亮窗口，点击选择，再编辑或完成。"
        case .area: "拖动框选区域，点按高亮窗口，或按 ⌘A 选取当前屏幕。"
        case .text: "拖动框选文字，松开后自动识别并复制到剪贴板；Esc 取消。"
        case .interpretation: "" // Only retained to decode legacy preferences.
        }
    }
    var defaultShortcut: CaptureShortcut {
        CaptureShortcut(key: self == .screen ? 20 : self == .window ? 21 : self == .area ? 23 : self == .text ? 22 : 26,
                        modifiers: UInt32(cmdKey | shiftKey))
    }
}

struct CaptureShortcut: Codable, Equatable {
    enum ShiftSide: String, Codable {
        case left, right

        init?(flags: CGEventFlags) {
            // IOLLEvent.h: NX_DEVICELSHIFTKEYMASK and NX_DEVICERSHIFTKEYMASK.
            switch flags.rawValue & 0x06 {
            case 0x02: self = .left
            case 0x04: self = .right
            default: return nil
            }
        }
    }

    var key: UInt32
    var modifiers: UInt32
    var shiftSide: ShiftSide? = nil

    // Existing bindings without a side continue to accept either Shift key.
    func overlaps(_ other: CaptureShortcut) -> Bool {
        key == other.key && modifiers == other.modifiers &&
            (shiftSide == nil || other.shiftSide == nil || shiftSide == other.shiftSide)
    }

    func matches(_ input: CaptureShortcut) -> Bool {
        key == input.key && modifiers == input.modifiers &&
            (shiftSide == nil || shiftSide == input.shiftSide)
    }

    static let disabled = CaptureShortcut(key: UInt32.max, modifiers: 0)
    var isEnabled: Bool { key != UInt32.max }
    private var keyName: String? {
        Self.keyNames[key]
    }
    private static let keyNames: [UInt32: String] = [20: "3", 21: "4", 23: "5", 19: "2", 18: "1", 22: "6", 26: "7",
        28: "8", 25: "9", 29: "0", 0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z",
        7: "X", 8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        31: "O", 32: "U", 34: "I", 35: "P", 37: "L", 38: "J", 40: "K", 45: "N", 46: "M", 49: "空格",
        24: "=", 27: "-", 30: "]", 33: "[", 39: "'", 41: ";", 42: "\\", 43: ",", 44: "/", 47: ".", 50: "`"]
    var menuKeyEquivalent: String {
        // AppKit menu equivalents cannot distinguish left and right Shift.
        guard isEnabled, shiftSide == nil else { return "" }
        if key == 49 { return " " }
        return keyName?.lowercased() ?? ""
    }
    var menuModifiers: NSEvent.ModifierFlags {
        guard isEnabled else { return [] }
        var flags: NSEvent.ModifierFlags = []
        if modifiers & UInt32(cmdKey) != 0 { flags.insert(.command) }
        if modifiers & UInt32(shiftKey) != 0 { flags.insert(.shift) }
        if modifiers & UInt32(optionKey) != 0 { flags.insert(.option) }
        if modifiers & UInt32(controlKey) != 0 { flags.insert(.control) }
        return flags
    }
    var label: String {
        guard isEnabled else { return "未设置" }
        if let shiftSide { return "\(shiftSide == .left ? "左" : "右") ⇧\(keyName ?? "键码 \(key)")" }
        return "\((modifiers & UInt32(controlKey)) != 0 ? "⌃" : "")\((modifiers & UInt32(optionKey)) != 0 ? "⌥" : "")\((modifiers & UInt32(shiftKey)) != 0 ? "⇧" : "")\((modifiers & UInt32(cmdKey)) != 0 ? "⌘" : "")\(keyName ?? "键码 \(key)")"
    }
}

enum CaptureStorage {
    static var defaultDirectory: String { NSHomeDirectory() + "/Pictures/ScreenShots/SnipCue" }
    static func datedDirectory(root: String, date: Date = Date(), timeZone: TimeZone = .current) -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return URL(fileURLWithPath: (root as NSString).expandingTildeInPath, isDirectory: true)
            .appendingPathComponent(formatter.string(from: date), isDirectory: true)
    }
    static func prepareDirectory(root: String, date: Date = Date()) throws -> URL {
        let url = datedDirectory(root: root, date: date)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        guard FileManager.default.isWritableFile(atPath: url.path) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        return url
    }
}
