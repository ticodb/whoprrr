import SwiftUI
import WhopperKit

/// Install only what you use. Uninstalled features are not loaded and never ask for permissions.
struct FeaturesHubView: View {
    @EnvironmentObject var features: FeatureStore
    @State private var login = LoginItem.isEnabled
    @ObservedObject private var updates = UpdateController.shared

    private enum Row: Hashable {
        case feature(Feature)
        case login
        case updates
    }

    var body: some View {
        let rows = Feature.allCases.map(Row.feature)
            + (LoginItem.isAvailable ? [.login] : [])
            + (updates.isAvailable ? [.updates] : [])

        VStack(alignment: .leading, spacing: 10) {
            PanelHeader("Features", symbol: "square.grid.2x2", subtitle: "Install only what you use")
            GroupedCard(items: rows, id: \.self) { row in
                switch row {
                case .feature(let f):
                    GroupedRow(title: f.title, detail: f.summary, symbol: f.symbol,
                               symbolColor: f.isBuilt ? Brand.accentText : .secondary) {
                        if f.isBuilt {
                            Toggle(f.title, isOn: Binding(get: { features.isEnabled(f) }, set: { features.setEnabled(f, $0) }))
                                .toggleStyle(.switch).labelsHidden().controlSize(.regular)
                        } else {
                            StatusChip(text: "Planned")
                        }
                    }
                case .login:
                    GroupedRow(title: "Open Whoprrr at login", detail: "Needed for mic pinning and keep-alive to work after a restart.") {
                        Toggle("Open Whoprrr at login", isOn: Binding(get: { login }, set: { login = LoginItem.set($0) ? $0 : login }))
                            .toggleStyle(.switch).labelsHidden()
                    }
                case .updates:
                    GroupedRow(title: "Check for updates automatically",
                               detail: "Once a day Whoprrr asks whoprrr.app whether a newer version exists. Nothing else is sent. Updates are verified before they install.") {
                        Toggle("Check for updates automatically", isOn: Binding(get: { updates.automaticallyChecks }, set: { updates.automaticallyChecks = $0 }))
                            .toggleStyle(.switch).labelsHidden()
                    }
                }
            }
        }
    }
}
