import SwiftUI
import AppKit
import WhopperKit

extension EnvironmentValues {
    @Entry var isMainWindow = false
}

/// The app proper: a sidebar of features and a roomy page for each. Setup, rule editing and every setting live here;
/// the menu-bar panel (QuickView) is only for glancing and quick actions.
struct MainWindowView: View {
    var inDrawer = false

    private var presentsSheets: Bool { !inDrawer && nav.windowOpen }
    private var presentsAutoSwitch: Bool {
        inDrawer ? nav.drawerOpen : nav.windowOpen && !nav.drawerOpen
    }
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject var features: FeatureStore
    @EnvironmentObject var input: InputController
    @EnvironmentObject var nav: WindowNav
    @EnvironmentObject var recipes: RecipeStore
    @EnvironmentObject private var saveBar: SaveBarController
    @ObservedObject private var setup = SetupController.shared
    @ObservedObject private var license = LicenseController.shared
    @ObservedObject private var backups = Shared.backups
    @ObservedObject private var picklsss = PicklsssController.shared
    @AppStorage("whoprrr.pinnedSettings") private var pinnedSettings = ""
    @AppStorage(AppearanceChoice.storageKey) private var appearanceRaw = AppearanceChoice.system.rawValue
    @State private var recent: [String] = []
    @State private var showsContextHelp = false
    @State private var showsRestoreHistory = false
    @FocusState private var finderButtonFocused: Bool

    private var appearance: AppearanceChoice { AppearanceChoice(rawValue: appearanceRaw) ?? .system }

    /// Pages that Quick controls always shows, so there is nothing to pin.
    private func isAlwaysInQuickControls(_ destination: SettingsDestination) -> Bool {
        guard destination.anchor == nil else { return false }
        switch destination.page {
        case .recipes, .feature(.clipboard), .feature(.microphone), .feature(.windows): return true
        case .feature(.audio): return destination.audio == .sound
        default: return false
        }
    }

    private var pins: [SettingsDestination] {
        pinnedSettings.split(separator: ",").compactMap { token in SettingsDestination.available.first { $0.id == token } }
            .filter { !isAlwaysInQuickControls($0) }
    }

    private var destination: SettingsDestination? {
        SettingsDestination.current(page: nav.page, audio: nav.audioSection)
    }

    var body: some View {
        Group {
            if license.canRun && !setup.showsSetup { app }
            else if inDrawer { SetupDrawerSummary() }
            else if license.state.isTrialEntry { LicenseView().frame(maxHeight: .infinity) }
            else { SetupView() }
        }
        .sheet(isPresented: Binding(get: { !inDrawer && license.isTrial && license.prefersManualKey },
                                    set: { if !$0 { license.closeKeyEntry() } })) {
            LicenseView().frame(width: 540)
        }
    }

    private var app: some View {
        HStack(spacing: 0) {
            if !inDrawer {
                ScrollView { sidebar }
                    .frame(width: 203)
                    .background(Color.primary.opacity(0.035))
                Divider()
            }
            VStack(spacing: 0) {
                if !inDrawer {
                    headerBar
                    Divider()
                }
                ScrollViewReader { reader in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 16) {
                            HandoverNotice()
                            if !inDrawer, license.showsTrialReminder, let status = license.trialStatus {
                                TrialReminderCard(license: license, status: status)
                            }
                            NoticesBar()
                            if case .feature(let feature) = nav.page, !features.isEnabled(feature) {
                                FeatureOffView(feature: feature)
                            } else if case .feature(let feature) = nav.page, let finding = setup.progress.parked[feature] {
                                BrandCard {
                                    Text(finding.detail).font(Brand.body)
                                    Button(setup.ordered(finding.grants).first.map { "Grant \($0.title)" } ?? "Continue setup") {
                                        setup.continueParked([feature])
                                    }.buttonStyle(.brand)
                                }
                                PageContent(page: nav.page).disabled(true)
                            } else if nav.page == .quick {
                                QuickSettingsView(pins: pins)
                            } else { PageContent(page: nav.page) }
                            if !inDrawer, let destination { contextualActions(destination) }
                        }
                        .padding(24)
                        .id("page-top")
                        .frame(maxWidth: inDrawer ? .infinity : 680, alignment: .topLeading)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                    .onChange(of: destination?.id) { _, _ in
                        if nav.finderAnchor == nil { reader.scrollTo("page-top", anchor: .top) }
                    }
                    .onChange(of: nav.finderAnchor) { _, anchor in
                        guard !inDrawer, let anchor else { return }
                        reader.scrollTo(anchor, anchor: .top)
                        nav.finderAnchor = nil
                    }
                }
                .overlay(alignment: .top) {
                    if let milestone = picklsss.milestone {
                        PicklsssMilestoneView(milestone: milestone)
                            .id(milestone.id)
                            .padding(.top, 76)
                    }
                }
            }
        }
        .frame(minWidth: inDrawer ? nil : 860, minHeight: inDrawer ? nil : 620)
        .tint(Brand.violetBright)
        .environment(\.isMainWindow, !inDrawer)
        .disabled(!inDrawer && nav.showsSettingsFinder)
        .accessibilityHidden(!inDrawer && nav.showsSettingsFinder)
        .sheet(item: Binding(get: { presentsAutoSwitch ? recipes.pendingSwitch : nil },
                             set: { if presentsAutoSwitch, $0 == nil, recipes.pendingSwitch != nil { recipes.resolveSwitch(.stay) } })) { AutoSwitchSheet(pending: $0) }
        .sheet(item: Binding(get: { presentsSheets ? nav.userSheet : nil },
                             set: { if presentsSheets { nav.userSheet = $0 } })) { $0.content }
        .sheet(item: Binding(get: { presentsSheets ? picklsss.sharing : nil },
                             set: { if presentsSheets { picklsss.sharing = $0 } })) { ShareFlowView(s: $0) }
        .sheet(item: Binding(get: { presentsSheets ? backups.review : nil },
                             set: { if presentsSheets { backups.review = $0 } })) { BackupReviewSheet(controller: backups, item: $0) }
        .alert(backups.problemTitle,
               isPresented: Binding(get: { presentsSheets && backups.problem != nil }, set: { if presentsSheets, !$0 { backups.problem = nil } })) {
            if backups.problem == .newer {
                Button("Check for Updates") { UpdateController.shared.checkForUpdates() }
                    .disabled(!UpdateController.shared.canCheck)
                Button("Cancel", role: .cancel) {}
            } else if backups.problem == .picklsssNeeded {
                Button("Get Picklsss") { backups.getPicklsss() }
                Button("Cancel", role: .cancel) {}
            } else {
                Button("OK", role: .cancel) {}
            }
        } message: {
            if case .message(let text) = backups.problem { Text(text) }
            if backups.problem == .picklsssNeeded { Text("Taking a setup from a backup made with another key needs Picklsss.") }
        }
        .alert("Could not finish", isPresented: Binding(get: { presentsSheets && saveBar.problem != nil },
                                                      set: { if presentsSheets, !$0 { saveBar.problem = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveBar.problem ?? "")
        }
        .sheet(isPresented: $showsContextHelp) {
            if let destination { SettingsGuideSheet(destination: destination) }
        }
        .overlay(alignment: .bottomTrailing) {
            ZStack {
                if !inDrawer, nav.page == .backups, let toast = backups.pointRestoreToast, let status = backups.status {
                    RestoreToast(status: status, controller: backups)
                        .frame(maxWidth: 430).padding(20)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                        .task(id: toast) {
                            try? await Task.sleep(for: .seconds(10))
                            if !Task.isCancelled { backups.dismissPointRestoreToast() }
                        }
                }
            }
            .animation((backups.pointRestoreToast == nil ? Motion.shortExit : .standard).animation,
                       value: backups.pointRestoreToast)
        }
        .overlay(alignment: .trailing) {
            ZStack {
                if showsRestoreHistory {
                    RecentRestorePanel(controller: backups) { showsRestoreHistory = false }
                        .overlay(alignment: .leading) { Rectangle().fill(Color(nsColor: .separatorColor)).frame(width: 1) }
                        .shadow(color: .black.opacity(0.18), radius: 10, x: -3)
                        .transition(reduceMotion ? .opacity : .move(edge: .trailing).combined(with: .opacity))
                }
            }
            .animation(Motion.standard.animation, value: showsRestoreHistory)
        }
        .overlay(alignment: .top) {
            ZStack(alignment: .top) {
                if !inDrawer && nav.showsSettingsFinder {
                    Color.black.opacity(0.25)
                        .contentShape(Rectangle())
                        .onTapGesture(perform: closeFinder)
                        .accessibilityHidden(true)
                        .transition(.opacity)
                    SettingsFinder(current: destination, recent: recent, pinned: pins, close: closeFinder)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
                        .padding(.top, 78)
                }
            }
            .animation((nav.showsSettingsFinder ? Motion.quick : .feedback).animation, value: nav.showsSettingsFinder)
        }
        .onChange(of: nav.windowOpen) { _, open in
            if !inDrawer && !open { nav.showsSettingsFinder = false }
        }
        .onChange(of: destination?.id) { _, id in
            guard !inDrawer, let id else { return }
            recent.removeAll { $0 == id }
            recent.insert(id, at: 0)
            if recent.count > 5 { recent.removeLast() }
        }
    }

    private func closeFinder() {
        nav.showsSettingsFinder = false
        finderButtonFocused = true
    }

    private var headerBar: some View {
        HStack(spacing: 10) {
            Button {
                nav.showsSettingsFinder = true
            } label: {
                HStack(spacing: 8) {
                    Label("Search settings", systemImage: "magnifyingglass").font(Brand.subheadline)
                    Spacer()
                    Text("⌘K").font(Brand.caption.monospaced()).accessibilityHidden(true)
                }
                .foregroundStyle(.secondary)
                .frame(width: 205)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 7))
                .overlay(RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(finderButtonFocused ? Brand.accentText : Color.primary.opacity(0.16),
                                  lineWidth: finderButtonFocused ? 2 : 1))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .focusable()
            .focused($finderButtonFocused)
            .accessibilityInputLabels(["Search settings"])
            .help("Search settings (⌘K)")
            Spacer(minLength: 0)
            Button {
                let next = appearance.next
                appearanceRaw = next.rawValue
                next.apply()
            } label: {
                Image(systemName: appearance.symbol)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Look: \(appearance.title). Click to change.")
            .accessibilityLabel("Look: \(appearance.title)")
            .accessibilityHint("Switches between light, dark and the same as your Mac")
            Button("Recent restores") { showsRestoreHistory.toggle() }.buttonStyle(.brandText)
        }
        .padding(.horizontal, 24).padding(.vertical, 8)
    }

    private func contextualActions(_ destination: SettingsDestination) -> some View {
        let pinned = pins.contains(destination)
        return VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack {
                Button("Help with \(destination.title)") { showsContextHelp = true }.buttonStyle(.brandText)
                Spacer(minLength: 0)
                if destination.page != .quick, !isAlwaysInQuickControls(destination) {
                    Button(pinned ? "Unpin from Quick controls" : "Pin to Quick controls") {
                        var ids = pins.map(\.id)
                        if pinned { ids.removeAll { $0 == destination.id } }
                        else { ids.append(destination.id) }
                        pinnedSettings = ids.joined(separator: ",")
                    }.buttonStyle(.brandText)
                }
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                LogoMark(size: 35)
                Wordmark(size: 22)
            }
            .padding(.bottom, 12)
            ForEach(SettingsDestination.Group.allCases) { group in
                SectionLabel(group.rawValue).padding(.leading, 10).padding(.top, 5)
                ForEach(SettingsDestination.sidebar.filter { $0.group == group }) { item in
                    row(item)
                }
            }
            HStack { overallStatus; Spacer() }.padding(.top, 10).padding(.horizontal, 6)
        }.padding(13)
        .frame(maxHeight: .infinity, alignment: .top)
    }

    @ViewBuilder private var overallStatus: some View {
        switch input.status {
        case .needsAccessibility, .needsInputMonitoring: StatusChip(text: "Needs permission", tone: .warn)
        case .paused: StatusChip(text: "Remap paused", tone: .warn)
        case .failed: StatusChip(text: "Remap failed", tone: .bad)
        default: StatusChip(text: "\(features.enabledInOrder.count) features on", tone: .good)
        }
    }

    private func row(_ item: SettingsDestination) -> some View {
        let selected = destination == item
        let off: Bool = if case .feature(let feature) = item.page { !features.isEnabled(feature) } else { false }
        return Button { item.open(in: nav) } label: {
            HStack(spacing: 8) {
                Image(systemName: item.symbol).font(.system(size: 13, weight: .medium)).frame(width: 18)
                    .accessibilityHidden(true)
                Text(item.title).font(Brand.subheadline.weight(selected ? .semibold : .regular))
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                if off { Text("Off").font(Brand.caption2).foregroundStyle(.secondary) }
            }
            .padding(.horizontal, 8).padding(.vertical, 5)
            .foregroundStyle(selected ? Brand.accentText : Color.primary)
            .background(selected ? Brand.violet.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
