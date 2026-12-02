import SwiftUI

/// A disclosure whose chevron, label and empty space share one keyboard-focusable button.
struct DisclosureRow<Label: View, Content: View>: View {
    @State private var expanded = false
    private let isExpanded: Binding<Bool>?
    private let label: Label
    private let content: Content

    init(isExpanded: Binding<Bool>? = nil, @ViewBuilder content: () -> Content, @ViewBuilder label: () -> Label) {
        self.isExpanded = isExpanded
        self.label = label()
        self.content = content()
    }

    var body: some View {
        DisclosureGroup(isExpanded: isExpanded ?? $expanded) {
            content
        } label: {
            label
        }
        .disclosureGroupStyle(RowDisclosureStyle())
    }
}

extension DisclosureRow where Label == Text {
    init(_ title: String, isExpanded: Binding<Bool>? = nil, @ViewBuilder content: () -> Content) {
        self.init(isExpanded: isExpanded, content: content) { Text(title) }
    }
}

private struct RowDisclosureStyle: DisclosureGroupStyle {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func makeBody(configuration: Configuration) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button { configuration.isExpanded.toggle() } label: {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(configuration.isExpanded ? 90 : 0))
                        .animation(reduceMotion ? nil : Motion.quick.animation, value: configuration.isExpanded)
                        .frame(width: 14)
                        .accessibilityHidden(true)
                    configuration.label
                }
                .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityValue(configuration.isExpanded ? "Expanded" : "Collapsed")
            if configuration.isExpanded {
                configuration.content.transition(.opacity.animation(Motion.quick.animation))
            }
        }
    }
}
