import SwiftUI
import AppKit
import WhopperKit

/// Which grants are needed, by which feature, and which granted ones nothing needs any more.
struct PermissionsView: View {
    @EnvironmentObject var features: FeatureStore
    @ObservedObject private var setup = SetupController.shared
    @State private var statuses: [Permission: PermissionStatus] = [:]
    @State private var showsUnused = false
    private let optionalGrants: Set<Permission> = [.microphone, .micDriver, .camera]

    var body: some View {
        let core = listedPermissions.filter { !optionalGrants.contains($0) }
        let unused = listedPermissions.filter { optionalGrants.contains($0) && statuses[$0] == .granted && users(of: $0).isEmpty }
        let visible = listedPermissions.filter { !unused.contains($0) }
        let firstRequiredGrant = core.first { statuses[$0] != .granted && !users(of: $0).isEmpty }
        let allowed = core.count { statuses[$0] == .granted }
        VStack(alignment: .leading, spacing: 10) {
            PanelHeader("Permissions", symbol: "lock.shield", subtitle: "What each feature needs, and why") {
                StatusChip(text: "\(allowed) of \(core.count) allowed", tone: allowed == core.count ? .good : .warn)
                    .fixedSize()
            }
            GroupedCard(items: visible, id: \.id) { row($0, primary: $0 == firstRequiredGrant) }
            if !unused.isEmpty {
                DisclosureGroup("\(unused.count) granted but unused", isExpanded: $showsUnused) {
                    GroupedCard(items: unused, id: \.id) { row($0) }.padding(.top, 6)
                }
            }
            HStack {
                Button("Check permissions again", action: refresh).buttonStyle(.brandOutlined)
                Button("Run optional checks") { setup.showTaste() }.buttonStyle(.brandOutlined)
                    .disabled(setup.checking || setup.working)
            }
            Text("Whoprrr asks only for what your installed features need. Each grant or repair starts with an explanation, then one step at a time.")
                .font(Brand.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .onAppear(perform: refresh)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refresh() }
    }

    private var listedPermissions: [Permission] {
        if #available(macOS 15.4, *) { return Permission.setupOrder }
        return Permission.setupOrder.filter { $0 != .paste }
    }

    private func users(of permission: Permission) -> [Feature] {
        if permission == .camera { return features.features(needing: permission) }
        let current = setup.requirements(for: features.enabled)
        return Feature.allCases.filter { current[$0]?.contains(permission) == true }
    }

    private func row(_ permission: Permission, primary: Bool = false) -> some View {
        let users = users(of: permission)
        let status = statuses[permission] ?? .unknown
        let allowed = status == .granted
        let findings = users.compactMap { setup.progress.findings[$0] }
        let failed = findings.contains { $0.result == .notWorking && $0.grants.contains(permission) }
        let parked = setup.parkedFeatures.contains { setup.progress.parked[$0]?.grants.contains(permission) == true }
        let checked = setup.progress.renewedGrants.contains(permission)
            || findings.contains { $0.result == .works && $0.grants.contains(permission) }
        let detail = users.isEmpty
            ? (allowed ? "Granted, but no installed feature uses it. You can revoke it." : "Not needed by any installed feature.")
            : "Used by \(users.map(\.title).joined(separator: ", ")). \(permission.why)"

        return GroupedRow(title: permission.title, detail: detail,
                          symbol: allowed ? "checkmark.circle.fill" : "exclamationmark.circle",
                          symbolColor: allowed ? StatusChip.Tone.good.text : StatusChip.Tone.warn.text) {
            VStack(alignment: .trailing, spacing: 3) {
                if allowed {
                    Text("Allowed by macOS").font(Brand.caption).foregroundStyle(.secondary)
                }
                if failed { StatusChip(text: "Feature check failed", tone: .bad) }
                else if parked { StatusChip(text: TasteResult.parked.title, tone: .warn) }
                else if checked && (allowed || status == .unknown) {
                    StatusChip(text: "Verified by Whoprrr", tone: .good)
                }
                if !allowed {
                    Button("Open System Settings") {
                        if permission == .camera || users.isEmpty {
                            NSWorkspace.shared.open(permission.settingsURL)
                        } else {
                            setup.guideGrant(permission)
                        }
                    }.buttonStyle(primary ? .brand : .brandOutlined).disabled(setup.working)
                        .accessibilityLabel("Open System Settings for \(permission.title)")
                }
            }
        }
    }

    private func refresh() {
        setup.refreshGrants()
        statuses = setup.states
    }
}
