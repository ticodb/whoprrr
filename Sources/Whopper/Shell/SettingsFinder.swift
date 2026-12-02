import SwiftUI
import WhopperKit

struct SettingsDestination: Identifiable, Equatable {
    enum Group: String, CaseIterable, Identifiable {
        case setup = "Your setup", audio = "Audio", mac = "Your Mac", app = "Whoprrr"
        var id: String { rawValue }
    }

    let title: String
    let symbol: String
    let page: AppPage
    let group: Group
    let audio: AudioSection?
    let terms: String
    let guide: String
    /// A setting inside a page. It is found by search only and has no sidebar row of its own.
    let anchor: String?

    static let typingLanguageAnchor = "typingLanguage"

    var id: String { audio.map { "audio." + $0.rawValue } ?? anchor.map { page.storageName + "." + $0 } ?? page.storageName }

    private init(_ title: String, _ symbol: String, _ page: AppPage, _ group: Group,
                 _ terms: String, _ guide: String, audio: AudioSection? = nil, anchor: String? = nil) {
        self.title = title
        self.symbol = symbol
        self.page = page
        self.group = group
        self.terms = terms
        self.guide = guide
        self.audio = audio
        self.anchor = anchor
    }

    /// The typing language is set per recipe, so its search result opens the recipe in use.
    @MainActor func open(in nav: WindowNav, activeRecipe: UUID? = nil) {
        if let audio { nav.audioSection = audio }
        nav.page = page
        if anchor == Self.typingLanguageAnchor { nav.selectedRecipe = activeRecipe ?? Shared.recipes.activeID }
    }

    static func current(page: AppPage, audio: AudioSection) -> Self? {
        sidebar.first { $0.page == page && ($0.audio == nil || $0.audio == audio) }
            ?? sidebar.first { $0.page == page }
    }

    static var sidebar: [Self] { available.filter { $0.anchor == nil } }

    static var available: [Self] {
        all.filter { ($0.audio != .sound || AppInfo.soundEnabled) && ($0.audio != .mixer || AppInfo.mixerEnabled) }
    }

    static func search(_ query: String, among destinations: [Self]) -> [Self] {
        let tokens = query.split(whereSeparator: \.isWhitespace)
        guard !tokens.isEmpty else { return destinations }
        return destinations.filter { destination in
            let text = destination.title + " " + destination.terms
            return tokens.allSatisfy { text.localizedStandardContains(String($0)) }
        }.sorted { left, right in
            let a = left.title.localizedStandardContains(query), b = right.title.localizedStandardContains(query)
            return a == b ? left.title.localizedStandardCompare(right.title) == .orderedAscending : a
        }
    }

    static let all: [Self] = [
        .init("Quick controls", "slider.horizontal.3", .quick, .setup, "menu bar pinned shortcut status",
              "See the active recipe and the listening device. Pin a setting from its page to keep it here."),
        .init("Recipes", "fork.knife", .recipes, .setup, "presets save switch setup desk undo",
              "A recipe groups settings for a place or job. Use a preset to save settings from one area. Review a recipe before you switch."),
        .init("Typing language", "globe", .recipes, .setup, "keyboard language input source layout switch automatic selector Spanish English",
              "Each recipe can switch the typing language when it is applied. Open a recipe and choose one under Typing language, or pick Don’t change. A switch you make by hand stays until you apply a recipe yourself.",
              anchor: typingLanguageAnchor),
        .init("Shared setups", "books.vertical", .picklsss, .setup, "picklsss share download community gear",
              "Review what a shared setup adds on this Mac. Save it as a recipe to try later, or apply it when you’re ready."),
        .init("Restore and import", "archivebox", .backups, .setup, "backup restore undo rollback import corrupt file",
              "Open a backup and select the changes you want. Check the device notes before restoring. Use Recent restores to undo changes."),
        .init("Playback", "speaker.wave.2", .feature(.audio), .audio, "audio sound stopped no sound silence bluetooth volume jumped whoprrr sound speakers",
              "Check the active listening device first. If Whoprrr returned to standard playback, choose Retry Whoprrr Sound when you’re ready.", audio: .sound),
        .init("App volumes", "slider.vertical.3", .feature(.audio), .audio, "mixer faders quiet loud mute balance mac volume",
              "Set one app’s level or mute it. Use Mac volume for the whole mix. A saved mix changes app levels.", audio: .mixer),
        .init("Equalizer", "waveform.path", .feature(.audio), .audio, "eq bass treble frequency tone bands",
              "Choose which listening device gets the curve. Adjust the frequency bands to change what you hear.", audio: .equalizer),
        .init("System effects", "waveform.badge.plus", .feature(.audio), .audio, "au audio unit plugin compressor limiter threshold preset chain",
              "Use the original editor or enter exact parameter values in Whoprrr. Save an effect preset for one Audio Unit, or a chain to reuse the order and settings.", audio: .effects),
        .init("Microphone", "mic", .feature(.microphone), .audio, "privacy orange dot calls meet voice isolation whoprrr mic recording input presets",
              "Choose the physical mic in Whoprrr and choose Whoprrr Mic in a call app. This page shows when Whoprrr is processing voice."),
        .init("Audio devices", "headphones", .feature(.audio), .audio, "routing bluetooth speaker output headphone keep alive",
              "Choose the speakers or headphones you want to hear. Check Playback after connecting or switching a device.", audio: .routing),
        .init("External displays", "display", .feature(.display), .mac, "brightness contrast camera monitor disconnected",
              "Check that the monitor is awake and connected before adjusting it. Only the comparison tool needs camera access."),
        .init("Window layouts", "rectangle.split.2x2", .feature(.windows), .mac, "windows snap tile shortcut arrange accessibility",
              "Pick a layout or set a keyboard shortcut. Review any shortcut conflict before replacing it."),
        .init("Keys and mouse", "keyboard", .feature(.remap), .mac, "remap rule mouse keyboard overlap",
              "Choose where each rule applies and what starts it. If two rules overlap, review the app and trigger on each."),
        .init("Clipboard", "doc.on.clipboard", .feature(.clipboard), .mac, "missing disappeared history snippet paste recipe",
              "Clipboard stays visible when a recipe turns it off. Turn it on to use your kept history and snippets."),
        .init("Features", "square.grid.2x2", .features, .app, "toggle enable turn off recipe hidden",
              "Turn on the tools you want in this setup. Turning a feature off keeps its settings."),
        .init("Permissions", "lock.shield", .permissions, .app, "accessibility tcc granted manually allow chime recording system settings",
              "Open the guide for the permission you want to check. Allowed by macOS and Verified by Whoprrr describe different checks."),
        .init("Extras and devices", "plus.rectangle.on.rectangle", .extras, .app, "pair android tv addons television",
              "Use Extras to see available add-ons. Connect the Mac and TV to the same network before pairing."),
        .init("About", "info.circle", .about, .app, "updates version report diagnostics support",
              "See your installed build. Review a redacted report before copying it to an issue.")
    ]
}

struct SettingsFinder: View {
    let current: SettingsDestination?
    let recent: [String]
    let pinned: [SettingsDestination]
    @EnvironmentObject private var nav: WindowNav
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var selection: String?
    @State private var guide: SettingsDestination?

    private var matches: [SettingsDestination] {
        let items = SettingsDestination.available
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty { return grouped(SettingsDestination.search(term, among: items)) }
        var seen = Set<String>()
        let suggestions = [current].compactMap { $0 } + pinned + recent.compactMap { id in items.first { $0.id == id } } + items
        return grouped(Array(suggestions.filter { seen.insert($0.id).inserted }.prefix(7)))
    }

    private func grouped(_ items: [SettingsDestination]) -> [SettingsDestination] {
        items.filter { $0.anchor == nil } + items.filter { $0.anchor != nil }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let guide {
                Text(guide.title).font(Brand.headline).accessibilityAddTraits(.isHeader)
                Text(guide.guide).font(Brand.body).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Back") { self.guide = nil; focused = true }.buttonStyle(.brandPlain)
                    Spacer()
                    Button("Open \(guide.title)") { open(guide) }.buttonStyle(.brand)
                }
            } else {
                HStack {
                    Image(systemName: "magnifyingglass").accessibilityHidden(true)
                    TextField("Search settings", text: $query)
                        .textFieldStyle(.roundedBorder)
                        .focused($focused)
                        .onSubmit { if let match = matches.first(where: { $0.id == selection }) ?? matches.first { open(match) } }
                        .onMoveCommand(perform: move)
                    if !query.isEmpty { Button("Clear") { query = ""; focused = true }.buttonStyle(.brandPlain) }
                }
                if matches.isEmpty {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            Text("No settings match \"\(query)\".")
                            checkFeatures
                            Text("if the thing you want is switched off.")
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("No settings match \"\(query)\".")
                            HStack(spacing: 4) {
                                checkFeatures
                                Text("if the thing you want is switched off.")
                            }
                        }
                    }
                    .font(Brand.subheadline).foregroundStyle(.secondary)
                } else {
                    List(selection: $selection) {
                        results("Pages", items: matches.filter { $0.anchor == nil })
                        results("Settings", items: matches.filter { $0.anchor != nil })
                    }
                    .frame(height: 240)
                }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).buttonStyle(.brandPlain)
                    Button("Open setting") {
                        if let match = matches.first(where: { $0.id == selection }) ?? matches.first { open(match) }
                    }.buttonStyle(.brand).disabled(matches.isEmpty)
                }
            }
        }
        .padding(22).frame(width: 470)
        .onAppear { focused = true; selection = matches.first?.id }
        .onExitCommand { dismiss() }
        .onChange(of: query) { _, _ in selection = matches.first?.id }
    }

    private var checkFeatures: some View {
        Button("Check Features") { nav.page = .features; dismiss() }
            .buttonStyle(.plain).foregroundStyle(Brand.accentText)
    }

    @ViewBuilder private func results(_ title: String, items: [SettingsDestination]) -> some View {
        if !items.isEmpty {
            Section {
                ForEach(items) { item in
                    HStack {
                        Button { open(item) } label: {
                            Label(item.title, systemImage: item.symbol)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        Button("Help") { guide = item }
                            .buttonStyle(.brandText).accessibilityLabel("Help with \(item.title)")
                    }.tag(item.id)
                }
            } header: { SectionLabel(title) }
        }
    }

    private func move(_ direction: MoveCommandDirection) {
        guard !matches.isEmpty, direction == .up || direction == .down else { return }
        let index = matches.firstIndex { $0.id == selection } ?? 0
        let next = min(max(index + (direction == .up ? -1 : 1), 0), matches.count - 1)
        selection = matches[next].id
    }

    private func open(_ item: SettingsDestination) { item.open(in: nav); dismiss() }
}

struct SettingsGuideSheet: View {
    let destination: SettingsDestination
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader("Help with \(destination.title)", symbol: "questionmark.circle")
            Text(destination.guide).font(Brand.body).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Done") { dismiss() }.buttonStyle(.brand).keyboardShortcut(.cancelAction)
            }
        }.padding(22).frame(width: 440)
    }
}

struct FeatureOffView: View {
    let feature: Feature
    @EnvironmentObject private var features: FeatureStore
    @EnvironmentObject private var recipes: RecipeStore

    var body: some View {
        PanelHeader(feature == .windows ? "Window layouts" : feature.shortTitle, symbol: feature.symbol)
        BrandCard {
            Text(recipes.active.map { "\(feature.shortTitle) is off in \($0.name)." } ?? "\(feature.shortTitle) is off.")
                .font(Brand.headline).fixedSize(horizontal: false, vertical: true)
            Text(feature == .clipboard ? "Your saved history and snippets are kept." : "Your settings are kept.")
                .font(Brand.body).foregroundStyle(.secondary)
            Button("Turn on \(feature.shortTitle)") { features.setEnabled(feature, true) }.buttonStyle(.brand)
        }
    }
}

struct QuickSettingsView: View {
    var pins: [SettingsDestination] = []
    @EnvironmentObject private var nav: WindowNav
    @EnvironmentObject private var features: FeatureStore
    @EnvironmentObject private var recipes: RecipeStore
    @EnvironmentObject private var audio: AudioModel
    @EnvironmentObject private var windows: WindowModel

    private enum Shortcut: CaseIterable {
        case recipe, playback, microphone, clipboard, windows
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader("Quick controls", symbol: "slider.horizontal.3")
            GroupedCard(items: Shortcut.allCases, id: \.self) { row($0) }
            if !pins.isEmpty {
                SectionLabel("Pinned settings")
                ViewThatFits(in: .horizontal) {
                    HStack { pinnedButtons }
                    VStack(alignment: .leading, spacing: 6) { pinnedButtons }
                }
            }
        }
    }

    @ViewBuilder private func row(_ item: Shortcut) -> some View {
        switch item {
        case .recipe:
            shortcut("Active recipe", detail: recipes.active?.name ?? "No recipe active", action: "Open recipes") { nav.page = .recipes }
        case .playback:
            shortcut("Playback", detail: features.isEnabled(.audio) ? "\(audio.playbackRoute) · \(audio.playbackOutputName)" : "Audio is off",
                     action: "Open playback") {
                nav.audioSection = AppInfo.soundEnabled ? .sound : .equalizer
                nav.page = .feature(.audio)
            }
        case .microphone:
            shortcut("Microphone", detail: features.isEnabled(.microphone) ? audio.microphoneCaptureTitle : "Microphone is off",
                     action: "Open mic settings") { nav.page = .feature(.microphone) }
        case .clipboard:
            shortcut("Clipboard", detail: features.isEnabled(.clipboard) ? "Open history and snippets" : "Off in this setup · Your history is kept",
                     action: "View Clipboard settings") { nav.page = .feature(.clipboard) }
        case .windows:
            let canSnap = features.isEnabled(.windows) && windows.trusted
            shortcut("Window layouts", detail: canSnap ? "Move the previous app’s window to the left half." : "Open settings to check access.",
                     action: canSnap ? "Snap left" : "Open window layouts") {
                if canSnap { windows.runOnPreviousApp(.leftHalf) }
                else { nav.page = .feature(.windows) }
            }
        }
    }

    private var pinnedButtons: some View {
        ForEach(pins) { item in Button(item.title) { item.open(in: nav) }.buttonStyle(.brandQuiet) }
    }

    private func shortcut(_ title: String, detail: String, action: String, open: @escaping () -> Void) -> some View {
        GroupedRow(title: title, detail: detail) {
            Button(action, action: open).buttonStyle(.brandOutlined)
        }
    }
}
