import SwiftUI

/// Both surfaces use the same walkthrough and the user's current shortcut.
struct CaptureGuide: View {
    @ObservedObject var preferences: Preferences
    @MainActor private final class Navigation: ObservableObject {
        @Published var topic = Topic.capture
        @Published var hovered: Topic?
    }
    @StateObject private var navigation = Navigation()
    @Namespace private var selection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    enum Topic: Int, CaseIterable, Identifiable {
        case capture, scroll, recording, text
        var id: Int { rawValue }
        var title: String { ["截图", "长图", "录制", "提取文字"][rawValue] }
        var symbol: String { ["viewfinder", "rectangle.stack", "record.circle", "text.viewfinder"][rawValue] }
        var steps: [(String, String)] {
            switch self {
            case .capture:
                [("拖动框选，或点按窗口", "⌘A 全屏"), ("冻结选区或恢复实时", "F"), ("贴到屏幕上", "P")]
            case .scroll:
                [("自动滚动（默认横向优先）", "L"), ("手动滚动或暂停", "⇧L"), ("编辑拼接好的长图", "⌘E")]
            case .recording:
                [("框选后静音快录（⇧R 调参数）", "R"), ("再按 R 结束并复制（Esc 收起）", "R"), ("裁剪后按 Return 覆盖剪贴板", "↩")]
            case .text:
                [("框选后提取原图文字", "O"), ("在预览里校对文字", ""), ("粘贴最新的识别结果", "⌘V")]
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                let shortcut = preferences.shortcut(for: .area)
                if shortcut.isEnabled { Keycap(label: shortcut.label) }
                Text(shortcut.isEnabled ? "开始截图，选好范围再操作" : "点菜单栏取景框图标，选择「截图」")
                    .font(.callout).foregroundStyle(.secondary)
            }.frame(height: 24)
            HStack(spacing: 2) {
                ForEach(Topic.allCases) { topic in
                    let active = navigation.topic == topic
                    let innerRadius = SnipRadius.concentric(outer: SnipRadius.button, padding: 3)
                    Button {
                        withAnimation(reduceMotion ? nil : SnipMotion.snappy) {
                            navigation.topic = topic
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: topic.symbol).font(.system(size: 12, weight: .medium))
                            Text(topic.title).font(.callout.weight(.medium)).lineLimit(1)
                        }
                        .foregroundStyle(active ? Color.white : Color.primary)
                        .frame(maxWidth: .infinity).frame(height: 28)
                        .background {
                            if active {
                                RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                    .fill(Color.accentColor)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                                    )
                                    .shadow(color: Color.accentColor.opacity(0.22), radius: 2.5, y: 1)
                                    .matchedGeometryEffect(id: "active", in: selection)
                            } else if navigation.hovered == topic {
                                RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                    .fill(Color.primary.opacity(0.065))
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
                    }.buttonStyle(TactileButtonStyle(pressedScale: 0.97)).accessibilityAddTraits(active ? .isSelected : [])
                     .accessibilityLabel(Text(topic.title))
                     .accessibilityValue(Text(active ? "已选中" : "未选中"))
                     .accessibilityIdentifier("guide-topic-\(topic.rawValue)")
                     .onHover { inside in
                         withAnimation(reduceMotion ? nil : SnipMotion.micro) {
                             if inside { navigation.hovered = topic }
                             else if navigation.hovered == topic { navigation.hovered = nil }
                         }
                     }
                }
            }
            .padding(3)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: SnipRadius.button, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: SnipRadius.button, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
            )
            .animation(reduceMotion ? nil : SnipMotion.snappy, value: navigation.topic)
            HStack(spacing: 14) {
                GuidePreview(topic: navigation.topic).frame(width: 114, height: 102)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(navigation.topic.steps.enumerated()), id: \.offset) { index, step in
                        HStack(spacing: 6) {
                            Text(String(index + 1)).font(.caption.weight(.semibold)).monospacedDigit()
                                .foregroundStyle(.secondary).frame(width: 16, height: 16)
                                .background(.quaternary, in: Circle())
                            Text(step.0).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 0)
                            if !step.1.isEmpty { Keycap(label: step.1) }
                        }.frame(height: 32)
                    }
                }
            }.frame(height: 102)
        }.padding(.vertical, 4)
    }
}

private struct GuidePreview: View {
    let topic: CaptureGuide.Topic
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: SnipRadius.control, style: .continuous).fill(Color.accentColor.opacity(0.09))
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 3) {
                    ForEach(0..<3) { _ in Circle().fill(.secondary.opacity(0.5)).frame(width: 4, height: 4) }
                }
                Divider()
                ForEach(0..<3) { i in
                    Capsule().fill(i == 1 && topic == .text ? Color.accentColor.opacity(0.65) : Color.secondary.opacity(0.22))
                        .frame(width: [61, 49, 65][i], height: 4)
                }
                if topic == .scroll {
                    ForEach(0..<3) { _ in Capsule().fill(.secondary.opacity(0.22)).frame(width: 58, height: 4) }
                }
            }
            .padding(9).frame(width: 88)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: SnipRadius.field, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: SnipRadius.field, style: .continuous).strokeBorder(.primary.opacity(0.09), lineWidth: 0.75))
            .shadow(color: SnipShadow.badge.color, radius: SnipShadow.badge.radius, y: SnipShadow.badge.y)
            .offset(y: topic == .scroll ? 13 : 0)
            if topic == .capture || topic == .text {
                RoundedRectangle(cornerRadius: SnipRadius.micro, style: .continuous).fill(Color.accentColor.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: SnipRadius.micro, style: .continuous).strokeBorder(Color.accentColor,
                        style: StrokeStyle(lineWidth: 1.3, dash: [4, 2])))
                    .frame(width: 74, height: topic == .text ? 18 : 40).offset(y: 10)
            }
            Image(systemName: ["cursorarrow", "arrow.up.and.down", "record.circle.fill", "text.cursor"][topic.rawValue])
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(topic == .recording ? Color.red : Color.accentColor)
                .contentTransition(.symbolEffect(.replace))
                .padding(5).background(Color(nsColor: .controlBackgroundColor), in: Circle())
                .overlay(Circle().strokeBorder(.primary.opacity(0.07), lineWidth: 0.5))
                .shadow(color: .black.opacity(0.14), radius: 3.5, y: 1.5)
                .offset(x: 35, y: 28)
        }
        .clipShape(RoundedRectangle(cornerRadius: SnipRadius.control, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: SnipRadius.control, style: .continuous).strokeBorder(Color.accentColor.opacity(0.12), lineWidth: 0.5))
        .animation(reduceMotion ? nil : SnipMotion.snappy, value: topic)
    }
}

private struct Keycap: View {
    let label: String
    var body: some View {
        Text(label).font(.system(size: 11.5, weight: .medium)).lineLimit(1)
            .padding(.horizontal, 6.5).frame(minWidth: 26, minHeight: 22)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: SnipRadius.chip, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: SnipRadius.chip, style: .continuous).strokeBorder(.primary.opacity(0.09), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.08), radius: 0.5, y: 0.75)
            .fixedSize()
    }
}

struct GuideShortcuts: View {
    var body: some View {
        HStack(spacing: 6) {
            Keycap(label: "↩"); Text("完成")
            Spacer(minLength: 3)
            Keycap(label: "⌘S"); Text("另存为")
            Spacer(minLength: 3)
            Keycap(label: "Esc"); Text("退出当前状态")
        }.font(.callout).lineLimit(1).frame(height: 32)
    }
}
