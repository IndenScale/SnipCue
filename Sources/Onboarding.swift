import AppKit
import SwiftUI

struct PermissionControls: View {
    @ObservedObject var preferences: Preferences
    static let successColor = Color(nsColor: NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            ? .systemGreen : NSColor(calibratedRed: 0.08, green: 0.45, blue: 0.20, alpha: 1)
    })
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(preferences.screenAccess ? "屏幕录制已授权" : "屏幕录制待授权",
                      systemImage: preferences.screenAccess ? "checkmark.circle.fill" : "display")
                    .foregroundStyle(preferences.screenAccess ? Self.successColor : Color.secondary)
                Spacer()
                if !preferences.screenAccess {
                    Button("授权屏幕录制") { preferences.requestScreenAccess() }
                }
            }
            HStack {
                Label(preferences.accessibilityAccess ? "辅助功能已授权" : "辅助功能待授权",
                      systemImage: preferences.accessibilityAccess ? "checkmark.circle.fill" : "keyboard")
                    .foregroundStyle(preferences.accessibilityAccess ? Self.successColor : Color.secondary)
                Spacer()
                if !preferences.accessibilityAccess {
                    Button("授权辅助功能") { preferences.requestAccessibilityAccess() }
                }
            }
            if !preferences.captureMessage.isEmpty { Text(preferences.captureMessage).foregroundStyle(.red) }
        }
    }
}

struct OnboardingView: View {
    @ObservedObject var preferences = Preferences.shared
    @ObservedObject var progress = OnboardingProgress()
    var finish: () -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack {
                Image(systemName: "viewfinder").font(.largeTitle).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 4) {
                    Text("欢迎使用 SnipCue").font(.title2.bold())
                    Text("\(progress.step + 1) / 3 · \(["开始截图", "准备系统权限", "保存与完成"][progress.step])")
                        .foregroundStyle(.secondary)
                }
            }
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if progress.step == 0 {
                        CaptureGuide(preferences: preferences)
                        Label("在菜单栏点取景框图标，随时打开截图或设置。", systemImage: "menubar.rectangle")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if progress.step == 1 {
                        Text("让截图和快捷键准备就绪").font(.headline)
                        Text("屏幕录制用于读取截图内容；辅助功能用于接管截图快捷键，避免同时启动 macOS 原生截图工具。")
                        PermissionControls(preferences: preferences)
                        if !preferences.shortcutMessage.isEmpty {
                            Text(preferences.shortcutMessage).foregroundStyle(.orange)
                        } else if preferences.accessibilityAccess {
                            Label("快捷键已接管", systemImage: "checkmark.circle.fill").foregroundStyle(PermissionControls.successColor)
                        }
                        Text("在系统设置中启用 SnipCue 后返回这里，权限状态会自动更新。若系统要求重新打开应用，请照提示操作。退出 SnipCue 后，系统原有快捷键恢复响应。")
                            .font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text("截图保存位置").font(.headline)
                        SaveLocationRow(preferences: preferences)
                        if !preferences.saveMessage.isEmpty { Text(preferences.saveMessage).foregroundStyle(.red) }
                        Text("按本地日期自动创建文件夹。完成后：\(preferences.action.rawValue)；图片格式：\(preferences.format.rawValue)。可在设置中调整。")
                        Divider()
                        GuideShortcuts()
                        if !preferences.screenAccess || !preferences.shortcutMessage.isEmpty {
                            Text("权限尚未就绪：可返回上一步授权，也可稍后从设置或新手引导继续。")
                                .font(.callout).foregroundStyle(.orange)
                        }
                    }
                }.frame(maxWidth: .infinity, alignment: .leading).padding(.trailing, 4)
            }
            Divider()
            HStack {
                Spacer()
                Button("上一步") {
                    withAnimation(SnipMotion.reduceMotion ? nil : SnipMotion.gentle) { progress.step -= 1 }
                }.disabled(progress.step == 0).opacity(progress.step == 0 ? 0 : 1)
                Button(progress.step == 2 ? "开始使用" : "继续") {
                    if progress.step == 2 { finish() }
                    else { withAnimation(SnipMotion.reduceMotion ? nil : SnipMotion.gentle) { progress.step += 1 } }
                }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
            }
        }
        .animation(SnipMotion.reduceMotion ? nil : SnipMotion.gentle, value: progress.step)
        .padding(28)
        .frame(minWidth: 560, minHeight: 490)
    }
}

@MainActor final class OnboardingProgress: ObservableObject {
    @Published var step = 0
}
