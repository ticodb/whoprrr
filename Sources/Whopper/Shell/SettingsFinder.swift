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
    static let rulesAnchor = "rules"
    static let mouseButtonsAnchor = "mouseButtons"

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
        else if let anchor { nav.finderAnchor = anchor }
    }

    static func current(page: AppPage, audio: AudioSection) -> Self? {
        sidebar.first { $0.page == page && ($0.audio == nil || $0.audio == audio) }
            ?? sidebar.first { $0.page == page }
    }

    static var sidebar: [Self] { available.filter { $0.anchor == nil } }

    static var available: [Self] {
        all.filter { $0.audio != .mixer || AppInfo.mixerEnabled }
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
        .init("Playback", "speaker.wave.2", .feature(.audio), .audio, "audio sound stopped no sound silence bluetooth volume jumped whoprrr sound speakers keep mac awake idle sleep",
              "Check the active listening device first. If Whoprrr returned to standard playback, choose Retry Whoprrr Sound when you’re ready. Keep this Mac awake is here too.", audio: .sound),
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
        .init("Rules", "keyboard", .feature(.remap), .mac, "remap rule mouse keyboard overlap",
              "Choose where each rule applies and what starts it. If two rules overlap, review the app and trigger on each.",
              anchor: rulesAnchor),
        .init("Mouse and Logitech buttons", "computermouse", .feature(.remap), .mac, "mouse buttons remap assign",
              "Whoprrr only takes over buttons that have a rule.",
              anchor: mouseButtonsAnchor),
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
    let close: () -> Void
    @EnvironmentObject private var nav: WindowNav
    @FocusState private var focused: Bool
    @State private var query = ""
    @State private var selection: String?

    private var matches: [SettingsDestination] {
        let items = SettingsDestination.available
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if !term.isEmpty {
            let matches = SettingsDestination.search(term, among: items)
            return matches.filter { $0.anchor == nil } + matches.filter { $0.anchor != nil }
        }
        var seen = Set<String>()
        let suggestions = [current].compactMap { $0 } + pinned + recent.compactMap { id in items.first { $0.id == id } } + items
        let unique = suggestions.filter { seen.insert($0.id).inserted }
        return Array(unique.filter { $0.anchor == nil }.prefix(4)) + Array(unique.filter { $0.anchor != nil }.prefix(3))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 9) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                TextField("Search settings", text: $query)
                    .textFieldStyle(.plain)
                    .font(Brand.body)
                    .focused($focused)
                    .onSubmit(openSelection)
                    .onKeyPress(.return) {
                        openSelection()
                        return .handled
                    }
                    .onMoveCommand(perform: move)
                    .onKeyPress(.escape) {
                        close()
                        return .handled
                    }
                if !query.isEmpty {
                    Button("Clear") { query = ""; focused = true }.buttonStyle(.brandText)
                }
            }
            .padding(.horizontal, 14).frame(minHeight: 45)
            Divider()
            if matches.isEmpty { noMatches }
            else { resultList }
        }
        .frame(width: 510)
        .background(Color(nsColor: .windowBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.16)))
        .shadow(color: .black.opacity(0.26), radius: 20, y: 8)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Search settings")
        .task {
            selection = matches.first?.id
            focused = true
        }
        .onExitCommand(perform: close)
        .onChange(of: query) { _, _ in selection = matches.first?.id }
    }

    private var noMatches: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No settings match \"\(query)\".")
            HStack(spacing: 4) {
                Button("Check Features") { nav.page = .features; close() }
                    .buttonStyle(.plain).foregroundStyle(Brand.accentText)
                Text("if the thing you want is switched off.")
            }
        }
        .font(Brand.subheadline).foregroundStyle(.secondary)
        .padding(14)
    }

    private var resultList: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 6) {
                    results("Pages", items: matches.filter { $0.anchor == nil })
                    results("Settings", items: matches.filter { $0.anchor != nil })
                }.padding(8)
            }
            .frame(height: 321)
            .onChange(of: selection) { _, id in
                if let id { reader.scrollTo(id) }
            }
        }
    }

    @ViewBuilder private func results(_ title: String, items: [SettingsDestination]) -> some View {
        if !items.isEmpty {
            SectionLabel(title).padding(.leading, 8)
            ForEach(items) { item in
                let selected = item.id == selection
                let pageName = item.anchor == nil ? item.title
                    : SettingsDestination.sidebar.first { $0.page == item.page && $0.audio == item.audio }?.title ?? item.title
                Button { open(item) } label: {
                    HStack(spacing: 8) {
                        Image(systemName: item.symbol).foregroundStyle(Brand.accentText)
                            .frame(width: 18).accessibilityHidden(true)
                        Text(item.title).font(Brand.subheadline)
                        Spacer()
                        Text(pageName).font(Brand.caption).foregroundStyle(.secondary)
                            .accessibilityHidden(pageName == item.title)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 6)
                    .background(selected ? Brand.violet.opacity(0.16) : Color.clear, in: RoundedRectangle(cornerRadius: 6))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(selected ? .defaultAction : nil)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .onKeyPress(.return) {
                    open(item)
                    return .handled
                }
                .id(item.id)
            }
        }
    }

    private func move(_ direction: MoveCommandDirection) {
        guard !matches.isEmpty, direction == .up || direction == .down else { return }
        let index = matches.firstIndex { $0.id == selection } ?? 0
        let next = min(max(index + (direction == .up ? -1 : 1), 0), matches.count - 1)
        selection = matches[next].id
    }

    private func openSelection() {
        if let match = matches.first(where: { $0.id == selection }) ?? matches.first { open(match) }
    }

    private func open(_ item: SettingsDestination) {
        item.open(in: nav)
        close()
    }
}

struct SettingsGuideSheet: View {
    let destination: SettingsDestination
    @ObservedObject private var license = LicenseController.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader("Help with \(destination.title)", symbol: "questionmark.circle")
            Text(destination.guide).font(Brand.body).fixedSize(horizontal: false, vertical: true)
            if let id = license.trialID { TrialIDView(id: id) }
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
