import AppKit

@MainActor enum StatusBarIcon {
    private static let configuration = NSImage.SymbolConfiguration(pointSize: 17, weight: .medium)

    static let capture = image("viewfinder", description: "SnipCue")
    static let completed = image("checkmark", description: "已完成")

    private static func image(_ name: String, description: String) -> NSImage? {
        let image = NSImage(systemSymbolName: name, accessibilityDescription: description)?
            .withSymbolConfiguration(configuration)
        image?.isTemplate = true
        return image
    }
}
