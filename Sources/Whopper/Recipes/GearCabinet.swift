import SwiftUI
import WhopperKit

struct CabinetDevice: Identifiable {
    let role: String
    let model: String
    var id: String { "\(role):\(model.lowercased())" }

    init(_ gear: SharedGear) {
        role = ShelfRanking.normalizedRole(gear.role)
        model = gear.model.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func symbol(for role: String) -> String {
        switch ShelfRanking.normalizedRole(role) {
        case "display": "display"
        case "microphone": "mic.fill"
        case "mouse": "computermouse.fill"
        case "keyboard": "keyboard.fill"
        case "speaker": "speaker.wave.2.fill"
        case "laptop", "computer": "laptopcomputer"
        default: "rectangle.connected.to.line.below"
        }
    }
}

struct CabinetTile: View {
    let title: String
    let detail: String
    let symbols: [String]
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 9) {
                    ForEach(Array(symbols.prefix(3).enumerated()), id: \.offset) { _, symbol in
                        Image(systemName: symbol)
                            .font(.system(size: 19, weight: .semibold))
                            .frame(width: 29, height: 28)
                            .accessibilityHidden(true)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(Brand.accentText)
                Text(title).font(Brand.subheadline.weight(.semibold)).lineLimit(2)
                Text(detail).font(Brand.caption).foregroundStyle(.secondary).lineLimit(2)
                Spacer(minLength: 0)
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 107, alignment: .topLeading)
            .background(Brand.violet.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Brand.violet.opacity(0.18)))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(detail)
    }
}
