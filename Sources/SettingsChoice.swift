import SwiftUI

/// Form's LabeledContent aligns to the first text baseline. Give the label
/// and the accessory the same vertical centre even when only one is text.
struct SettingsRow<Accessory: View>: View {
    let title: String
    let accessory: Accessory

    init(_ title: String, @ViewBuilder accessory: () -> Accessory) {
        self.title = title
        self.accessory = accessory()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            Text(title).lineLimit(1).fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 0)
            accessory
        }
        .frame(maxWidth: .infinity, minHeight: 32, maxHeight: 32, alignment: .center)
        .accessibilityElement(children: .contain)
    }
}

/// Keep each choice in sight and reserve the same width before and after selection.
struct SettingsChoice<Value: Hashable>: View {
    let title: String
    @Binding var selection: Value
    let options: [(String, Value)]
    var optionWidth: CGFloat? = 84
    @Namespace private var activePill
    @StateObject private var hoverState = UIStateBox<Value?>(nil)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if optionWidth == nil {
            choices.accessibilityElement(children: .contain).accessibilityLabel(title)
        } else {
            SettingsRow(title) { choices }
        }
    }

    private var choices: some View {
        let outerRadius = SnipRadius.button
        let padding: CGFloat = 3
        let innerRadius = SnipRadius.concentric(outer: outerRadius, padding: padding)

        return HStack(spacing: 2) {
            ForEach(options, id: \.1) { label, value in
                let selected = selection == value
                let hovered = hoverState.value == value
                Button {
                    withAnimation(reduceMotion ? nil : SnipMotion.snappy) {
                        selection = value
                    }
                } label: {
                    Text(label).lineLimit(1)
                        .font(.callout.weight(selected ? .medium : .regular))
                        .frame(width: optionWidth, height: 26)
                        .frame(maxWidth: optionWidth == nil ? .infinity : nil)
                        .contentShape(RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
                        .foregroundStyle(selected ? Color.white : Color.primary)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                    .fill(Color.accentColor)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                            .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                                    )
                                    .shadow(color: Color.accentColor.opacity(0.22), radius: 2.5, y: 1)
                                    .matchedGeometryEffect(id: "selected", in: activePill)
                            } else if hovered {
                                RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                                    .fill(Color.primary.opacity(0.065))
                            }
                        }
                }
                .buttonStyle(TactileButtonStyle(pressedScale: 0.97))
                .onHover { inside in
                    withAnimation(reduceMotion ? nil : SnipMotion.micro) {
                        if inside { hoverState.value = value }
                        else if hoverState.value == value { hoverState.value = nil }
                    }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .padding(padding)
        .background(.quaternary, in: RoundedRectangle(cornerRadius: outerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 0.5)
        )
        .animation(reduceMotion ? nil : SnipMotion.snappy, value: selection)
    }
}
