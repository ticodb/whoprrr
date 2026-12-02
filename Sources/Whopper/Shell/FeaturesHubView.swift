import SwiftUI
import WhopperKit

/// Install only what you use. Uninstalled features are not loaded and never ask for permissions.
struct FeaturesHubView: View {
    @EnvironmentObject var features: FeatureStore
    @State private var login = LoginItem.isEnabled
    @ObservedObject private var updates = UpdateController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader("Features", symbol: "square.grid.2x2", subtitle: "Install only what you use")
            GroupedCard(items: Feature.allCases, id: \.id) { f in
                GroupedRow(title: f.title, detail: f.summary, symbol: f.symbol,
                           symbolColor: f.isBuilt ? Brand.accentText : .secondary) {
                    if f.isBuilt {
                        Toggle(f.title, isOn: Binding(get: { features.isEnabled(f) }, set: { features.setEnabled(f, $0) }))
                            .toggleStyle(.switch).labelsHidden().controlSize(.regular)
                    } else {
                        StatusChip(text: "Planned")
                    }
                }
            }
            if LoginItem.isAvailable {
                BrandCard {
                    Toggle("Open Whoprrr at login", isOn: Binding(get: { login }, set: { login = LoginItem.set($0) ? $0 : login })).font(Brand.display(15, .semibold))
                    Text("Needed for mic pinning and keep-alive to work after a restart.").font(Brand.caption2).foregroundStyle(.secondary)
                }
            }
            if updates.isAvailable {
                BrandCard {
                    Toggle("Check for updates automatically", isOn: Binding(get: { updates.automaticallyChecks }, set: { updates.automaticallyChecks = $0 })).font(Brand.display(15, .semibold))
                    Text("Once a day Whoprrr asks whoprrr.app whether a newer version exists. Nothing else is sent. Updates are verified before they install.").font(Brand.caption2).foregroundStyle(.secondary)
                }
            }
        }
    }
}
