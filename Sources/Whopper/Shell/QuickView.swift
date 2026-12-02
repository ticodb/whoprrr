import SwiftUI
import AppKit
import WhopperKit
import WindowCore
import AudioCore

/// The menu-bar panel: what is happening right now and the things you reach for during the day. Nothing here needs
/// setup; the gear opens the main window for that.
struct QuickView: View {
    @EnvironmentObject var features: FeatureStore
    @EnvironmentObject var input: InputController
    @EnvironmentObject var audio: AudioModel
    @EnvironmentObject var windows: WindowModel
    @EnvironmentObject var clipboard: ClipboardController
    @EnvironmentObject var display: AppModel
    @EnvironmentObject var recipes: RecipeStore
    @ObservedObject private var typingLanguage = Shared.typingLanguage
    @ObservedObject private var setup = SetupController.shared
    @ObservedObject private var updates = UpdateController.shared
    @State private var missing: [Permission] = []
    private let checker: PermissionChecking = LivePermissionChecker()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            recipeRow
            if setup.progress.step != .complete || !setup.parkedFeatures.isEmpty { setupReminder }
            else if !missing.isEmpty { permissionBanner }
            if setup.updateOK { Text("Updated to \(AppInfo.version). Everything was checked and still works.").font(Brand.caption).foregroundStyle(.secondary) }
            else if setup.updateCheckIncomplete {
                Text("Updated to \(AppInfo.version). The check could not finish; features started as before.").font(Brand.caption).foregroundStyle(.secondary)
            }
            let runtime = SetupController.allowed(features.enabled, progress: setup.progress)
            if runtime.contains(.remap) { keysRow }
            if runtime.contains(.clipboard) { clipboardRow }
            else if setup.progress.step == .complete {
                QuickRow(symbol: "doc.on.clipboard", title: "Clipboard",
                         value: features.isEnabled(.clipboard) ? "Finish setup to use your history" : "Off in this setup · History kept",
                         opens: .feature(.clipboard)) { EmptyView() }
            }
            if runtime.contains(.windows) { windowsRow }
            if runtime.contains(.audio) { outputRow }
            if runtime.contains(.audio) || runtime.contains(.microphone) { inputRow }
            if runtime.contains(.microphone) { micRow }
            if runtime.contains(.display) { displayRow }
            footer
        }
        .padding(16)
        .frame(width: 400)
        .tint(Brand.violetBright)
        // The .window menu-bar style is translucent; without a mostly opaque base, whatever is behind the drawer shows
        // through the faint card and button tints and the small text loses contrast.
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.94))
        .sheet(item: Binding(get: { recipes.pendingSwitch },
                             set: { if $0 == nil { recipes.resolveSwitch(.stay) } })) { AutoSwitchSheet(pending: $0) }
        .onAppear { refreshPermissions(); windows.refreshTrust(); updates.lookQuietly() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in refreshPermissions() }
    }

    /// The update line says what it knows: it looks when the panel opens, then reads "Up to date" or names the new version.
    @ViewBuilder private var updateLine: some View {
        switch updates.status {
        case .available(let version):
            Button { Shared.openSection(.about) } label: { Label("Update to \(version)", systemImage: "arrow.down.circle.fill") }
                .buttonStyle(.plain).font(Brand.subheadline.weight(.semibold)).foregroundStyle(Brand.accentText)
                .help("A newer Whoprrr is ready. Click to see what is new and install it.")
        case .checking:
            HStack(spacing: 6) { ProgressView().controlSize(.small); Text("Checking for updates…") }
                .font(Brand.subheadline).foregroundStyle(.secondary)
        case .upToDate:
            Button { updates.look(force: true) } label: { Label("Up to date", systemImage: "checkmark.circle") }
                .buttonStyle(.plain).font(Brand.subheadline).foregroundStyle(.secondary).help("Click to check again")
        case .failed:
            Button { updates.look(force: true) } label: { Label("Could not check. Try again", systemImage: "exclamationmark.circle") }
                .buttonStyle(.plain).font(Brand.subheadline).foregroundStyle(.secondary)
        case .unknown:
            Button("Check for updates") { updates.look(force: true) }.buttonStyle(.plain).font(Brand.subheadline).foregroundStyle(.secondary)
                .disabled(!updates.canCheck)
        }
    }

    // MARK: Pieces

    private var header: some View {
        HStack(spacing: 10) {
            LogoMark(size: 38).shadow(color: Brand.violetDeep.opacity(0.35), radius: 4, y: 2)
            Wordmark(size: 24)
            Spacer()
            RecipeSaveMark()
        }
    }

    private var setupReminder: some View {
        BrandCard {
            HStack {
                let names = TasteTest.names(setup.parkedGrants)
                Text(names.isEmpty ? "Finish setup" : "Finish setup · \(names)").font(Brand.subheadline)
                Spacer()
                Button("Continue") {
                    if setup.progress.step == .complete { setup.continueParked() }
                    else { setup.openWindow() }
                }.buttonStyle(.brandQuiet)
            }
        }
    }

    private var permissionBanner: some View {
        BrandCard {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange).font(.system(size: 16))
                VStack(alignment: .leading, spacing: 6) {
                    Text("Needs permission: \(missing.map(\.title).joined(separator: ", "))").font(Brand.subheadline)
                    Button("Review permissions") { Shared.openSection(.permissions) }.buttonStyle(.brand)
                }
            }
        }
    }

    private var recipeRow: some View {
        let connected = Gear.current()
        let active = recipes.active
        var value = "Pick one to set everything up at once"
        if let a = active {
            let g = a.gear(connected: connected)
            if a.devices.isEmpty { value = "Not tied to gear" }
            else if g.missing.isEmpty { value = "All gear connected" }
            else { value = "\(g.present.count) of \(a.devices.count) pieces of gear connected" }
        } else if recipes.recipes.isEmpty { value = "Save your setup for this gear" }
        return VStack(alignment: .leading, spacing: 6) {
            QuickRow(symbol: active?.symbol ?? "fork.knife", title: active?.name ?? "Recipe", value: value, opens: .recipes) {
                if recipes.recipes.count > 1 {
                    Menu {
                        ForEach(recipes.ranked(connected: connected)) { r in
                            Button { recipes.apply(r.id) } label: { Label(r.name, systemImage: r.id == active?.id ? "checkmark" : r.symbol) }
                        }
                        Divider()
                        Button("New recipe from this setup") { Shared.newRecipe() }
                        Button("Manage recipes") { Shared.openSection(.recipes) }
                    } label: { Text("Switch") }.menuStyle(.button).buttonStyle(.brandQuiet).fixedSize()
                }
            }
            let typingForThisRecipe = typingLanguage.lastAppliedRecipeID == active?.id
            if let note = (typingForThisRecipe ? typingLanguage.note : nil) ?? recipes.notice {
                Text(note).font(Brand.caption).foregroundStyle(Brand.accentText).padding(.horizontal, 4)
            }
            if typingForThisRecipe, let note = typingLanguage.skippedNote {
                Text(note).font(Brand.caption).foregroundStyle(.secondary).padding(.horizontal, 4)
            }
        }
    }

    private var keysRow: some View {
        let paused = input.status == .paused
        let running = input.status == .running
        return QuickRow(symbol: "keyboard", title: "Keys and mouse", value: keysValue, opens: .feature(.remap)) {
            if running || paused {
                Button(paused ? "Resume" : "Pause") { input.setPaused(!paused) }.buttonStyle(.brandQuiet)
            }
        }
    }
    private var keysValue: String {
        let n = input.settings.rules.filter(\.enabled).count
        switch input.status {
        case .running: return "\(n) rule\(n == 1 ? "" : "s") active"
        case .paused: return "Paused"
        case .off: return "Off"
        case .needsAccessibility, .needsInputMonitoring: return "Needs permission"
        case .failed: return "Could not start"
        }
    }

    private var clipboardRow: some View {
        QuickRow(symbol: "doc.on.clipboard", title: "Clipboard", value: "\(clipboard.itemCount) saved · \(clipboard.settings.hotkey.display)", opens: .feature(.clipboard)) {
            Button("Open") { clipboard.togglePicker() }.buttonStyle(.brandQuiet)
        }
    }

    /// The layouts the user picked in Settings > Windows (a sensible default set until then), eight to a line.
    private var windowsRow: some View {
        let tiles = windows.settings.drawer
        let rows = stride(from: 0, to: tiles.count, by: 8).map { Array(tiles[$0..<min($0 + 8, tiles.count)]) }
        return BrandCard {
            HStack { Text("Window").font(Brand.display(15, .semibold)); Spacer()
                Button { Shared.openSection(.feature(.windows)) } label: { Image(systemName: "chevron.right").font(.system(size: 12, weight: .semibold)) }
                    .buttonStyle(.plain).foregroundStyle(Brand.accentText).accessibilityLabel("Open Windows settings").help("Open Windows settings") }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 6) {
                    ForEach(Array(row.enumerated()), id: \.element) { i, a in
                        Button { windows.runOnPreviousApp(a) } label: {
                            WindowGlyph(action: a).frame(maxWidth: .infinity).frame(height: 34)
                                .background(Brand.tile, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .foregroundStyle(Color.white)
                        }.buttonStyle(.plain)
                            .accessibilityLabel("Run \(a.title) on the previous app")
                            .hoverTip(windows.shortcut(a).map { "\(a.title)  \($0.display)" } ?? a.title,
                                      anchor: i < 2 ? .topLeading : (i >= row.count - 2 && row.count > 4 ? .topTrailing : .top))
                    }
                    // Keep a short last line the same tile width as a full one.
                    ForEach(0..<(row.count < 8 && rows.count > 1 ? 8 - row.count : 0), id: \.self) { _ in Color.clear.frame(maxWidth: .infinity).frame(height: 34) }
                }
            }
            if tiles.isEmpty { Text("No layouts picked. Star some in Settings > Windows.").font(Brand.caption).foregroundStyle(.secondary) }
            if !windows.trusted { Text("Needs Accessibility to move windows.").font(Brand.caption).foregroundStyle(.orange) }
        }
    }

    private var outputRow: some View {
        let reason: String
        if case .failed(let failure) = audio.soundState { reason = " · " + failure }
        else { reason = "" }
        return VStack(alignment: .leading, spacing: 4) {
            QuickRow(symbol: "speaker.wave.2", title: audio.playbackOutputName,
                     value: audio.playbackRoute + reason, opens: .feature(.audio)) {
                Toggle("Equalizer", isOn: Binding(get: { audio.settings.eq.enabled }, set: { audio.settings.eq.enabled = $0 })).toggleStyle(.switch).labelsHidden()
            }
            HStack {
                if AppInfo.soundEnabled {
                    Button("Open Sound") { Shared.nav.audioSection = .sound; Shared.openSection(.feature(.audio)) }.buttonStyle(.brandPlain)
                }
                if AppInfo.mixerEnabled {
                    Button("Open Mixer") { Shared.nav.audioSection = .mixer; Shared.openSection(.feature(.audio)) }.buttonStyle(.brandPlain)
                }
                if case .failed = audio.soundState, audio.canStartSound {
                    Button("Retry Sound") { audio.startSound() }.buttonStyle(.brandQuiet)
                }
            }.padding(.leading, 8)
        }
    }

    private var inputRow: some View {
        let name = audio.defaultInputUID.map(audio.name(for:)) ?? "No input"
        return QuickRow(symbol: "mic", title: name, value: audio.settings.inputPin.enabled ? "Pinned as your input" : "Follows macOS", opens: .feature(features.isEnabled(.microphone) ? .microphone : .audio)) {
            Toggle("Always use this input", isOn: Binding(get: { audio.settings.inputPin.enabled }, set: { audio.settings.inputPin.enabled = $0 })).toggleStyle(.switch).labelsHidden()
        }
    }

    private var micRow: some View {
        QuickRow(symbol: "waveform", title: "Whoprrr Mic", value: audio.microphoneCaptureTitle, opens: .feature(.microphone)) {
            Toggle("Process microphone through Whoprrr Mic", isOn: Binding(get: { audio.settings.mic.enabled }, set: { audio.enableMic($0) })).toggleStyle(.switch).labelsHidden()
        }
    }
    private var displayRow: some View {
        QuickRow(symbol: "display", title: display.selected?.identity.productName ?? "External display",
                 value: display.selected == nil ? "Open to pick a display" : "Open display settings",
                 opens: .feature(.display)) { EmptyView() }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Button("Open main window") { Shared.showWindow(page: .quick) }.buttonStyle(.brand).keyboardShortcut("o")
                    .background {
                        ZStack {
                            Button("Open main window") { Shared.showWindow(page: .quick) }.keyboardShortcut(",")
                            if LicenseController.shared.isLicensed && !setup.showsSetup {
                                Button("Search settings") {
                                    Shared.showWindow()
                                    Shared.nav.showsSettingsFinder = true
                                }.keyboardShortcut("k")
                            }
                        }.opacity(0).accessibilityHidden(true).allowsHitTesting(false)
                    }
                Spacer()
                Button(AppInfo.shortVersionLine) { Shared.openSection(.about) }
                    .buttonStyle(.plain).font(Brand.caption).foregroundStyle(Brand.accentText)
                Button("Quit") { NSApp.terminate(nil) }
                    .buttonStyle(.plain).font(Brand.subheadline).foregroundStyle(.secondary).keyboardShortcut("q")
            }
            if updates.isAvailable { updateLine }
        }
        .padding(.top, 2)
    }

    private func refreshPermissions() {
        // Camera and Microphone ask by themselves the first time they are used, and Paste can ask each time,
        // so "not asked yet" is a problem only for grants that never ask on their own.
        let grants = Set(setup.requirements(for: features.enabled).values.flatMap { $0 })
        missing = grants.sorted { $0.title < $1.title }.filter { TasteTest.definitelyBlocked($0, checker.status($0)) }
    }
}

/// One line of the menu-bar panel: tile, title, value, and an optional control on the right.
struct QuickRow<Trailing: View>: View {
    var symbol: String, title: String, value: String
    /// Where a click on the row (anywhere except its own controls) opens in the main window.
    var opens: AppPage?
    @ViewBuilder var trailing: () -> Trailing
    var body: some View {
        BrandCard {
            HStack(spacing: 12) {
                if let opens {
                    Button { Shared.openSection(opens) } label: { description }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Open \(title)")
                } else {
                    description
                }
                Spacer(minLength: 6)
                trailing()
            }
        }
    }

    private var description: some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 16, weight: .medium)).frame(width: 36, height: 36)
                .foregroundStyle(Color.white).background(Brand.tile, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(Brand.display(15, .semibold)).lineLimit(1)
                Text(value).font(Brand.caption).foregroundStyle(.secondary).lineLimit(2)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }
}

/// Tracks the content bounds and refits when AppKit reuses the window.
struct DrawerWindowReader: NSViewRepresentable {
    func makeNSView(context: Context) -> Reader { Reader() }
    func updateNSView(_ nsView: Reader, context: Context) { nsView.requestFit() }

    final class Reader: NSView {
        struct OpeningPlacement {
            let topRight: NSPoint
            let screen: NSScreen?
        }

        private var opening: OpeningPlacement?
        private var fitQueued = false
        private var applyingFrame = false

        func captureOpeningPlacement() -> OpeningPlacement? {
            guard let window, window.isVisible else {
                opening = nil
                return nil
            }
            if let opening { return opening }
            let frame = window.frame
            let placement = OpeningPlacement(topRight: NSPoint(x: frame.maxX, y: frame.maxY), screen: window.screen)
            opening = placement
            return placement
        }

        override func viewWillMove(toWindow newWindow: NSWindow?) {
            super.viewWillMove(toWindow: newWindow)
            NotificationCenter.default.removeObserver(self)
            if Shared.drawerReader === self { Shared.drawerReader = nil }
            opening = nil
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            Shared.drawerReader = self
            for name in [NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                         NSWindow.didChangeOcclusionStateNotification, NSWindow.willCloseNotification,
                         NSWindow.didMoveNotification, NSWindow.didResizeNotification] {
                NotificationCenter.default.addObserver(self, selector: #selector(windowChanged(_:)), name: name, object: window)
            }
            requestFit()
        }

        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            requestFit()
        }

        @objc private func windowChanged(_ notification: Notification) {
            guard !applyingFrame else { return }
            if notification.name == NSWindow.willCloseNotification || window?.isVisible == false { opening = nil }
            requestFit()
        }

        func requestFit() {
            guard !fitQueued else { return }
            fitQueued = true
            // SwiftUI and AppKit may still be laying out or ordering the window.
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                fitQueued = false
                fit()
            }
        }

        private func fit() {
            guard let window, Shared.drawerReader === self, bounds.width > 0, bounds.height > 0 else { return }
            let current = window.frame
            let topRight = captureOpeningPlacement()?.topRight ?? NSPoint(x: current.maxX, y: current.maxY)
            let size = window.frameRect(forContentRect: NSRect(origin: .zero, size: bounds.size)).size
            guard let frame = PanelPlacement.drawerFrame(current: current, size: size, anchoredAt: topRight) else { return }
            // A move-only correction avoids another resize that would make MenuBarExtra position itself again.
            applyingFrame = true
            defer { applyingFrame = false }
            if current.size == frame.size {
                window.setFrameOrigin(frame.origin)
            } else {
                window.setFrame(frame, display: window.isVisible)
                // Catch a synchronous native reposition during setFrame with one move-only follow-up.
                if window.frame.size == frame.size && window.frame.origin != frame.origin { requestFit() }
            }
        }
    }
}


/// A little screen with one zone filled in: where a window will go.
struct ZoneGlyph: View {
    var x: CGFloat, width: CGFloat
    var y: CGFloat = 0, height: CGFloat = 1
    var body: some View {
        Canvas { ctx, size in
            let r = CGRect(x: 0.75, y: 0.75, width: size.width - 1.5, height: size.height - 1.5)
            ctx.stroke(Path(roundedRect: r, cornerRadius: 3.5), with: .foreground, lineWidth: 1.4)
            let inset: CGFloat = 2.5
            let inner = r.insetBy(dx: inset, dy: inset)
            let zone = CGRect(x: inner.minX + inner.width * x, y: inner.minY + inner.height * y, width: inner.width * width, height: inner.height * height)
            ctx.fill(Path(roundedRect: zone.insetBy(dx: 0.5, dy: 0.5), cornerRadius: 1.5), with: .foreground)
        }
        .frame(width: 28, height: 19)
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
            PanelHeader("Quick controls", symbol: "slider.horizontal.3", subtitle: "See the active recipe and the listening device.")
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

    @ViewBuilder private func shortcut(_ title: String, detail: String, action: String, open: @escaping () -> Void) -> some View {
        if action == "Snap left" {
            GroupedRow(title: title, detail: detail) {
                Button(action, action: open).buttonStyle(.brand)
            }
        } else {
            Button(action: open) {
                GroupedRow(title: title, detail: detail) {
                    Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }.buttonStyle(.plain)
                .accessibilityLabel(action)
                .accessibilityValue(detail)
        }
    }
}
