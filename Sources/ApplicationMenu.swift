import AppKit
import Carbon

/// Login launches keep the capture service available without presenting UI.
enum AppLaunchContext {
    static func isBackgroundLaunch(_ event: NSAppleEventDescriptor?) -> Bool {
        guard let event, event.eventID == kAEOpenApplication else { return false }
        let source = event.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue
        return source == keyAELaunchedAsLogInItem || source == keyAELaunchedAsServiceItem ||
            event.paramDescriptor(forKeyword: keyAELaunchedAsLogInItem) != nil ||
            event.paramDescriptor(forKeyword: keyAELaunchedAsServiceItem) != nil
    }
}

@MainActor enum ApplicationMenu {
    static func install(settingsTarget: AnyObject, settingsAction: Selector) {
        let main = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            let menu = NSMenu(title: title)
            entry.submenu = menu
            main.addItem(entry)
            return menu
        }
        func command(_ title: String, _ action: Selector, _ key: String = "",
                     target: AnyObject? = nil, modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: key)
            entry.target = target
            entry.keyEquivalentModifierMask = modifiers
            return entry
        }

        let application = submenu("SnipCue")
        application.addItem(command("关于 SnipCue", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), target: NSApp))
        application.addItem(.separator())
        application.addItem(command("设置…", settingsAction, ",", target: settingsTarget))
        application.addItem(.separator())
        let services = NSMenu(title: "服务")
        let servicesItem = NSMenuItem(title: "服务", action: nil, keyEquivalent: "")
        servicesItem.submenu = services
        application.addItem(servicesItem)
        NSApp.servicesMenu = services
        application.addItem(.separator())
        application.addItem(command("隐藏 SnipCue", #selector(NSApplication.hide(_:)), "h", target: NSApp))
        application.addItem(command("隐藏其他", #selector(NSApplication.hideOtherApplications(_:)), "h",
                                    target: NSApp, modifiers: [.command, .option]))
        application.addItem(command("全部显示", #selector(NSApplication.unhideAllApplications(_:)), target: NSApp))
        application.addItem(.separator())
        application.addItem(command("退出 SnipCue", #selector(NSApplication.terminate(_:)), "q", target: NSApp))

        let file = submenu("文件")
        file.addItem(command("关闭窗口", #selector(NSWindow.performClose(_:)), "w"))

        let edit = submenu("编辑")
        edit.addItem(command("撤销", Selector(("undo:")), "z"))
        edit.addItem(command("重做", Selector(("redo:")), "z", modifiers: [.command, .shift]))
        edit.addItem(.separator())
        edit.addItem(command("剪切", #selector(NSText.cut(_:)), "x"))
        edit.addItem(command("复制", #selector(NSText.copy(_:)), "c"))
        edit.addItem(command("粘贴", #selector(NSText.paste(_:)), "v"))
        edit.addItem(command("全选", #selector(NSText.selectAll(_:)), "a"))

        let windows = submenu("窗口")
        windows.addItem(command("缩放", #selector(NSWindow.performZoom(_:))))
        windows.addItem(.separator())
        windows.addItem(command("前置全部窗口", #selector(NSApplication.arrangeInFront(_:)), target: NSApp))
        NSApp.windowsMenu = windows
        NSApp.mainMenu = main
    }
}
