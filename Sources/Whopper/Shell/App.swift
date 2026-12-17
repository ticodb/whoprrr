import SwiftUI
import AppKit
import AudioCore
import Combine
import UserNotifications
import WhopperKit
import WindowCore

@MainActor
enum Shared {
    static let permissions = PermissionRefresh(checker: SetupPermissionChecker())
    static let model = AppModel()
    static let features = FeatureStore()
    static let audio = AudioModel()
    static let windows = WindowModel()
    static let clipboard = ClipboardController()
    static let input = InputController()
    private static var bag = Set<AnyCancellable>()
    static let nav = WindowNav()
    static let recipes = RecipeStore()
    static let typingLanguage = TypingLanguageController()
    static let backups = BackupController()
    static let saveBar = SaveBarController(store: recipes)
    static let presets = PresetLibrary(recipes: recipes)
    private static let featuresSurface = FeaturesSurface(features)
    private static let displaySurface = DisplaySurface(model)
    private static var lastGear: [String] = []
    private static var window: NSWindow?
    private static let windowDelegate = MainWindowDelegate()

    /// Every object the views read from the environment.
    static func wrap<V: View>(_ v: V) -> some View {
        v.tint(Brand.violetBright).accentColor(Brand.violetBright)
            .environmentObject(model).environmentObject(features).environmentObject(audio).environmentObject(windows)
            .environmentObject(clipboard).environmentObject(input).environmentObject(nav).environmentObject(recipes).environmentObject(saveBar).environmentObject(presets)
    }

    static let drawer = DrawerPanel()

    static var setupWindowIsVisible: Bool { nav.windowOpen && window?.isVisible == true && window?.isMiniaturized == false && !NSApp.isHidden }

    static var windowIsKey: Bool { window?.isKeyWindow == true && NSApp.isActive }

    static func openSection(_ page: AppPage) {
        guard let placement = drawer.visiblePlacement else { showWindow(page: page); return }
        AudioModel.logger.notice("audio drawer action=open-section")
        if nav.drawerPage == nil { drawer.resizeForSection(placement.sectionSize) }
        nav.openDrawerSection(page)
    }

    static func closeDrawerSection() {
        AudioModel.logger.notice("audio drawer action=return-to-overview")
        drawer.resizeForOverview()
        nav.returnToOverview()
    }

    private static var handoffInProgress = false
    private static var handoffActivates = false

    /// Use the drawer's opening corner when it is on screen. Otherwise use the window's saved placement.
    /// `activate: false` shows the window without taking keyboard focus.
    static func showWindow(page: AppPage? = nil, activate: Bool = true, animateHandoff: Bool = true) {
        if LicenseController.shared.canRun, SetupController.shared.hasPermissionAssistant { SetupController.shared.showPermissionAssistant(); return }
        if handoffInProgress {
            if let page { nav.page = page }
            handoffActivates = handoffActivates || activate
            return
        }

        let placement = drawer.visiblePlacement
        let wasVisible = window?.isVisible == true
        let movesSpace = wasVisible && window?.isOnActiveSpace == false
        if movesSpace { window?.orderOut(nil) }
        if let page { nav.page = page }
        if !wasVisible && placement == nil { saveBar.noteLeaving() }
        nav.windowOpen = true

        if !wasVisible { LicenseController.shared.offerTrialReminder() }
        let w = mainWindow()
        if activate, w.isMiniaturized { w.deminiaturize(nil) }
        if let placement {
            let frame = PanelPlacement.frame(anchoredAt: placement.topRight, size: w.frame.size, visible: placement.visible)
            if w.frame != frame { w.setFrame(frame, display: true) }
        }

        if placement != nil, animateHandoff {
            handoffInProgress = true
            handoffActivates = activate
            drawer.beginHandoff()
            if !wasVisible || movesSpace { w.alphaValue = 0 }
            w.orderFrontRegardless()
            w.displayIfNeeded()
            // Order and draw the transparent window before starting its alpha animation.
            DispatchQueue.main.async {
                NSAnimationContext.runAnimationGroup { context in
                    Motion.windowHandoff.configure(context)
                    w.animator().alphaValue = 1
                    drawer.animator().alphaValue = 0
                } completionHandler: {
                    MainActor.assumeIsolated {
                        drawer.endHandoff()
                        nav.returnToOverview()
                        handoffInProgress = false
                        if nav.windowOpen {
                            finishShowingMainWindow(w, activate: handoffActivates)
                            refreshVisibleMainWindow()
                        }
                    }
                }
            }
        } else {
            if placement != nil { drawer.dismiss(animated: false, endsVisit: false) }
            if activate {
                nav.drawerOpen = false
                nav.returnToOverview()
            }
            finishShowingMainWindow(w, activate: activate)
            refreshVisibleMainWindow()
        }
    }

    private static func refreshVisibleMainWindow() {
        DispatchQueue.main.async {
            guard nav.windowOpen else { return }
            if !windowIsKey { Task { await LicenseController.shared.checkPausedTrial() } }
            permissions.refresh(.windowOpened)
            backups.beginEditingVisit()
        }
    }

    private static func finishShowingMainWindow(_ window: NSWindow, activate: Bool) {
        NSApp.setActivationPolicy(.regular)
        window.orderFrontRegardless()
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
        }
    }

    private static func mainWindow() -> NSWindow {
        if let window { return window }
        let w = MainWindow(contentRect: NSRect(x: 0, y: 0, width: 940, height: 700),
                           styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                           backing: .buffered, defer: false)
        w.title = "Whoprrr"
        w.animationBehavior = .none
        w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        w.titlebarAppearsTransparent = true
        w.contentView = NSHostingView(rootView: wrap(MainWindowView()))
        let accessory = NSTitlebarAccessoryViewController()
        accessory.layoutAttribute = .right
        let mark = NSHostingView(rootView: wrap(RecipeSaveMark(arrowEdge: .trailing).frame(width: 270, height: 26, alignment: .trailing).padding(.trailing, 12)))
        mark.frame.size = NSSize(width: 282, height: 26)
        accessory.view = mark
        w.addTitlebarAccessoryViewController(accessory)
        w.isReleasedWhenClosed = false
        w.delegate = windowDelegate
        w.setFrameAutosaveName("WhoprrrMainWindow")
        if !w.setFrameUsingName("WhoprrrMainWindow") { w.center() }
        window = w
        return w
    }

    /// Release the hosting views when the window closes so hidden settings stop observing shared models.
    fileprivate static func mainWindowWillClose() {
        window = nil
        LicenseController.shared.dismissTrialReminder()
        permissions.setVisible(.setup, grants: nil)
        SetupController.shared.windowClosed()
        nav.windowOpen = false
        saveBar.noteLeaving()
        backups.endEditingVisit()
        NSApp.setActivationPolicy(.accessory)
    }

    static func presentSheet<Content: View>(page: AppPage? = nil, @ViewBuilder content: () -> Content) {
        showWindow(page: page)
        nav.userSheet = WindowNav.UserSheet(content: AnyView(content()))
    }

    static func newRecipe() {
        nav.selectedRecipe = nil
        presentSheet(page: .recipes) { NewRecipeSheet(connected: Gear.current()) }
    }

    static func confirm(_ title: String, message: String = "", action: String? = nil, perform: @escaping () -> Void = {}) {
        showWindow(animateHandoff: false)
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = message
        if let action {
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: action).keyEquivalent = ""
        } else {
            alert.addButton(withTitle: "OK")
        }
        alert.beginSheetModal(for: window) { response in
            if response == .alertSecondButtonReturn { perform() }
        }
    }

    private static var permissionGuideActive = false
    private static var permissionReturnToDrawer = false

    /// Hide the originating surface without closing it or changing its selected page.
    static func beginPermissionGuide() -> NSRect? {
        let drawerFrame = drawer.visiblePlacement == nil ? nil : drawer.frame
        let previous = drawerFrame ?? (window?.isVisible == true ? window?.frame : nil)
        if !permissionGuideActive { permissionReturnToDrawer = drawerFrame != nil }
        permissionGuideActive = true
        drawer.dismiss(animated: false, endsVisit: false)
        permissions.setVisible(.setup, grants: nil)
        window?.orderOut(nil)
        nav.windowOpen = false
        NSApp.setActivationPolicy(.regular)
        return previous
    }

    static func endPermissionGuide(returnToApp: Bool) {
        let returnToDrawer = permissionReturnToDrawer
        permissionGuideActive = false
        permissionReturnToDrawer = false
        guard returnToApp else { NSApp.setActivationPolicy(.accessory); return }
        if returnToDrawer {
            NSApp.setActivationPolicy(.accessory)
            drawer.present()
            NSApp.activate(ignoringOtherApps: true)
        } else { showWindow(page: nav.page) }
    }

    /// Makes every settings surface available to recipes, and switches recipes automatically when the connected gear changes.
    static func startRecipes() {
        for s in [audio as RecipeSurface, windows, clipboard, input, featuresSurface, displaySurface] { recipes.register(s) }
        watchSettingsForSaveBar()
        if ProcessInfo.processInfo.environment["WHOPPER_NO_START"] != "1" {
            recipes.onApplyRecipe = { recipe, automatic, hadActiveRecipe in
                guard LicenseController.shared.canRun else { return }
                typingLanguage.apply(recipe, automatic: automatic, hadActiveRecipe: hadActiveRecipe)
            }
        }
        saveBar.start(sections: SaveBarSurfaces.sections)
        PicklsssController.shared.start()
        let setup = SetupController.shared
        let hardware = Publishers.Merge3(audio.$devices.map { _ in () },
                                         model.registry.$displays.map { _ in () },
                                         input.$logiDevices.map { _ in () })
        let readiness = setup.objectWillChange
            .merge(with: LicenseController.shared.$state.map { _ in () })
        hardware.merge(with: readiness)
            .debounce(for: .milliseconds(1100), scheduler: DispatchQueue.main)
            .sink {
                MainActor.assumeIsolated {
                    guard LicenseController.shared.canRun, setup.canAutoSwitch else { return }
                    let connected = Gear.current()
                    let ids = connected.map(\.id).sorted()
                    guard ids != lastGear else { return }
                    lastGear = ids
                    recipes.considerAutoSwitch(connected: connected)
                }
            }
            .store(in: &bag)
    }

    /// Coalesces synchronous changes and reads the resulting settings after their publishers finish.
    private static var checkPending = false
    private static func watchSettingsForSaveBar() {
        let ping: () -> Void = {
            guard !recipes.isCapturing, !recipes.isReplacingSettings, !checkPending else { return }
            checkPending = true
            DispatchQueue.main.async { checkPending = false; saveBar.settingsDidChange() }
        }
        audio.$settings.dropFirst().sink { _ in ping() }.store(in: &bag)
        windows.$settings.dropFirst().sink { _ in ping() }.store(in: &bag)
        clipboard.$settings.dropFirst().sink { _ in ping() }.store(in: &bag)
        input.$settings.dropFirst().sink { _ in ping() }.store(in: &bag)
        features.$enabled.dropFirst().sink { _ in ping() }.store(in: &bag)
        model.$states.dropFirst().sink { _ in ping() }.store(in: &bag)
        model.$lastPresetName.dropFirst().sink { _ in ping() }.store(in: &bag)
    }

    /// Starts every installed feature's background work, and follows installs/uninstalls.
    static func startFeatures() {
        input.commands = [("clipboard.open", "Open clipboard history", { clipboard.togglePicker() })]
            + SystemActions.all.map { a in (a.id, a.title, { a.run(input) }) }
            + CommonActions.all.map { a in (a.id, a.title, { a.run(input) }) }
            + WindowAction.allCases.map { a in ("window.\(a.rawValue)", "Window: \(a.title)", { windows.run(a) }) }
        // Without a valid pass nothing runs in the background; features come back the moment one arrives, with no restart.
        let license = LicenseController.shared
        let setup = SetupController.shared
        var previousState = license.state
        features.$enabled.combineLatest(setup.$progress, license.$state).sink { enabled, progress, state in
            let previous = previousState
            previousState = state
            if case .trial(let pass) = previous, state == .trialEnded { pauseForTrialEnd(endsAt: pass.expires) }
            if state.canRun {
                micPause?.cancel()
                micPause = nil
                micDeadline?.cancel()
                micDeadline = nil
                license.setTrialMicDeferred(false)
                audio.resumeAfterTrial()
            }
            let runtime = state.runtimeFeatures(enabled, progress: progress, skipped: license.skipped)
            audio.setActive(audio: runtime.contains(.audio), mic: runtime.contains(.microphone) || micPause != nil)
            windows.setActive(runtime.contains(.windows))
            clipboard.setActive(runtime.contains(.clipboard))
            input.setActive(runtime.contains(.remap))
        }.store(in: &bag)
    }

    private static var micPause: Task<Void, Never>?
    private static var micDeadline: Task<Void, Never>?

    private static func pauseForTrialEnd(endsAt: Date) {
        // The next instructions in the entitlement sink always turn off output, taps and input rules.
        // Keep an active microphone only until its current reader stops.
        audio.prepareTrialPause()
        let license = LicenseController.shared
        let remaining = TrialMicPause.remaining(secondsSinceEnd: license.secondsSinceTrialEnd(endsAt))
        let mightHaveReader = audio.mayDeferTrialMic && remaining > 0
        audio.setActive(audio: false, mic: mightHaveReader)
        if mightHaveReader {
            micDeadline = Task {
                try? await Task.sleep(for: .seconds(remaining))
                if !Task.isCancelled { finishTrialMicPause() }
            }
            micPause = Task {
                while !Task.isCancelled {
                    let inUse = await Task.detached { MicEngine.virtualMicInUse() }.value
                    guard !Task.isCancelled else { return }
                    if !TrialMicPause.shouldDefer(inUse: inUse, secondsSinceEnd: license.secondsSinceTrialEnd(endsAt)) { break }
                    license.setTrialMicDeferred(true)
                    try? await Task.sleep(for: .seconds(1))
                }
                if !Task.isCancelled { finishTrialMicPause() }
            }
        } else { audio.finishTrialMicPause() }
        model.pause()
        typingLanguage.stop()
        nav.returnToOverview()
        nav.showsSettingsFinder = false
        PicklsssController.shared.sharing = nil
        PicklsssController.shared.close()
        Task { @MainActor in
            if !LicenseController.shared.canRun {
                setupStopForTrialEnd()
            }
        }
    }

    private static func finishTrialMicPause() {
        micPause?.cancel()
        micPause = nil
        micDeadline?.cancel()
        micDeadline = nil
        LicenseController.shared.setTrialMicDeferred(false)
        audio.setActive(audio: false, mic: false)
        audio.finishTrialMicPause()
    }

    private static func setupStopForTrialEnd() {
        let setup = SetupController.shared
        setup.stopForTrialEnd()
        if permissionGuideActive {
            endPermissionGuide(returnToApp: false)
            showWindow(activate: false)
        }
    }

    static func startPermissionRefresh() {
        permissions.onRefresh = { event, statuses in
            let setup = SetupController.shared
            setup.acceptGrantStatuses(statuses)
            windows.updateTrust(statuses[.accessibility])
            audio.updatePermissions(statuses)
            input.updatePermissions(statuses)
            clipboard.updatePastePermission(statuses[.paste])
            model.updateCameraPermission(statuses[.camera])
            if let grant = setup.visibleAssistantGrant, statuses[grant] != nil {
                setup.updatePermissionAssistant(manualRecheck: event == .assistantRecheck(grant))
            }
            if case .windowOpened = event { setup.reconcileSetupGrants() }
        }
        permissions.start()
    }

    static func startSetup() {
        let license = LicenseController.shared
        let setup = SetupController.shared
        license.$state.map { license.skipped || $0.canRun }.removeDuplicates().sink { licensed in
            guard licensed else { return }
            // The publisher emits before the stored state changes.
            Task { @MainActor in
                guard license.canRun else { return }
                model.startDevices()
                audio.startDevices()
                if ProcessInfo.processInfo.environment["WHOPPER_NO_START"] != "1" { typingLanguage.start() }
                setup.beginLicensedLaunch()
                backups.openAfterActivation()
            }
        }.store(in: &bag)
    }
}

/// A document shortcut that also works when the save mark is outside the scroll viewport.
final class MainWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard attachedSheet == nil, event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else {
            return super.performKeyEquivalent(with: event)
        }
        switch event.charactersIgnoringModifiers?.lowercased() {
        case "k":
            guard LicenseController.shared.canRun, !SetupController.shared.showsSetup else {
                return super.performKeyEquivalent(with: event)
            }
            Shared.nav.showsSettingsFinder = true
            return true
        case "s":
            guard LicenseController.shared.canRun else { return super.performKeyEquivalent(with: event) }
            Shared.saveBar.save()
            return true
        default: break
        }
        return super.performKeyEquivalent(with: event)
    }
}

@MainActor
final class MainWindowDelegate: NSObject, NSWindowDelegate {
    func windowDidBecomeKey(_ notification: Notification) {
        Task { await LicenseController.shared.checkPausedTrial() }
    }

    /// Flush recipe edits and end the editing visit when the window closes.
    func windowWillClose(_ notification: Notification) {
        Shared.mainWindowWillClose()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    #if DEBUG
    private var debugWindow: NSWindow?
    #endif
    private var backupRecoveryFailed = false

    func applicationWillFinishLaunching(_ notification: Notification) {
        BluetoothMicNotification.center?.delegate = self
        do { try BackupController.recoverInterruptedRestore() }
        catch { backupRecoveryFailed = true }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        BluetoothMicNotification.handleResponse(action: response.actionIdentifier,
                                                userInfo: response.notification.request.content.userInfo)
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter, willPresent notification: UNNotification
    ) async -> UNNotificationPresentationOptions {
        [.banner, .list]
    }

    func applicationWillTerminate(_ notification: Notification) {
        guard !backupRecoveryFailed else { return }
        let didStart = ProcessInfo.processInfo.environment["WHOPPER_NO_START"] != "1"
        LicenseController.shared.refreshTrial(persist: true)
        Shared.audio.flushMixerSettings()
        if didStart { Shared.audio.eqEngine.stopForQuit() }
        Shared.saveBar.noteLeaving()
        Shared.backups.endEditingVisit()
        UpdateController.shared.backUpBeforeQuit()
        BackupController.finishPendingPoints()
        // A no-start screenshot run owns no system input settings to restore.
        if didStart { Shared.input.shutdown() }
    }

    /// Document files opened from Finder or dropped on the app are checked before presenting any actions.
    func application(_ application: NSApplication, open urls: [URL]) {
        guard !backupRecoveryFailed else { return }
        for url in urls {
            if url.scheme?.lowercased() == "whoprrr" {
                // Any web page can open this scheme. A malformed link is ignored without showing anything.
                guard let code = SetupCode.fromActivationURL(url) else { continue }
                let license = LicenseController.shared
                if !license.isTrial { Shared.showWindow() }
                Task { await license.activate(setupCode: code) }
            } else if url.isFileURL, url.pathExtension == SharedSetupFile.fileExtension {
                PicklsssController.shared.openFile(url)
            } else if url.isFileURL, url.pathExtension == WhopperBackup.fileExtension {
                Shared.backups.open(url)
            }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if backupRecoveryFailed {
            let alert = NSAlert()
            alert.messageText = "Whoprrr could not finish recovering its settings"
            alert.informativeText = "Check that the Whopper folder in Application Support is writable and reopen Whoprrr. The pre-restore copy is in Backup Recovery."
            alert.runModal()
            NSApp.terminate(nil)
            return
        }
        NSApp.setActivationPolicy(.accessory)      // menu bar only, no Dock icon
        _ = Shared.drawer
        // WHOPPER_RENDER_ICON=/dir writes the brand artwork (iconset, icns, PNGs) and exits. See docs/brand.
        if let dir = ProcessInfo.processInfo.environment["WHOPPER_RENDER_ICON"] { BrandAssets.render(to: dir); NSApp.terminate(nil); return }
        // WHOPPER_NO_START=1 renders the UI without starting any background feature (used for screenshots).
        if ProcessInfo.processInfo.environment["WHOPPER_NO_START"] != "1" { Shared.audio.startSleepPolicy() }
        Shared.startRecipes()
        Shared.startPermissionRefresh()
        UpdateController.shared.start()
        DemoData.seedAfterGearLoads()
        AppearanceChoice.stored.apply()
        if let ap = ProcessInfo.processInfo.environment["WHOPPER_APPEARANCE"] { NSApp.appearance = NSAppearance(named: ap == "light" ? .aqua : .darkAqua) }
        if ProcessInfo.processInfo.environment["WHOPPER_NO_START"] != "1" { Shared.startFeatures() }
        Shared.startSetup()
        LicenseController.shared.start()
        #if DEBUG
        // Debug only: open a file at launch, as if it had been double-clicked (scripts cannot drive Finder).
        if let f = ProcessInfo.processInfo.environment["WHOPRRR_OPEN_FILE"] { DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { PicklsssController.shared.openFile(URL(fileURLWithPath: f)) } }
        DebugDriver.startIfRequested()
        // Development aid: SDC_DEBUG_WINDOW=1 shows a view in a normal window (WHOPPER_VIEW=quick for the menu-bar panel).
        if ProcessInfo.processInfo.environment["SDC_DEBUG_WINDOW"] == "1" {
            let quick = ProcessInfo.processInfo.environment["WHOPPER_VIEW"] == "quick"
            var size = quick ? NSSize(width: 400, height: 640) : NSSize(width: 940, height: 700)
            // Screenshots of long pages: WHOPRRR_WINDOW_SIZE=940x1500 makes the debug window taller.
            if let v = ProcessInfo.processInfo.environment["WHOPRRR_WINDOW_SIZE"]?.split(separator: "x").compactMap({ Double($0) }), v.count == 2 { size = NSSize(width: v[0], height: v[1]) }
            let w = NSWindow(contentRect: NSRect(origin: NSPoint(x: 200, y: 200), size: size), styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = DemoData.isOn ? "Whoprrr" : "Whoprrr (debug window)"
            w.contentView = NSHostingView(rootView: quick ? AnyView(Shared.wrap(QuickView())) : AnyView(Shared.wrap(MainWindowView())))
            w.makeKeyAndOrderFront(nil)
            w.isReleasedWhenClosed = false
            Shared.nav.windowOpen = !quick
            debugWindow = w
            NSApp.activate(ignoringOtherApps: true)
            // SDC_SNAPSHOT=/path.png renders the view to a PNG (no screen-recording permission needed).
            if let path = ProcessInfo.processInfo.environment["SDC_SNAPSHOT"] {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    if let ext = Shared.model.displays.first(where: { !$0.isBuiltIn }) { Shared.model.select(ext.uuid) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
                    let content: AnyView = quick ? AnyView(Shared.wrap(QuickView())) : AnyView(Shared.wrap(MainWindowView()))
                    let r = ImageRenderer(content: content.background(Color(nsColor: .windowBackgroundColor)))
                    r.scale = 2
                    if let cg = r.cgImage {
                        try? NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
                    }
                    NSApp.terminate(nil)
                }
            }
            return
        }
        #endif
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if SetupController.shared.showsSetup { Shared.showWindow() }
        }
    }
}

/// The menu-bar panel, or the short "not activated" panel while there is no valid pass.
struct QuickRoot: View {
    @ObservedObject private var license = LicenseController.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var nav: WindowNav

    private var overviewTransition: AnyTransition {
        .asymmetric(insertion: .opacity.animation(Motion.quick.animation),
                    removal: .opacity.animation(Motion.feedback.animation))
    }

    private var sectionTransition: AnyTransition {
        if reduceMotion { return .opacity.animation(Motion.quick.animation) }
        // Let most of the frame resize land before the wider content becomes visible.
        return .asymmetric(insertion: .opacity.animation(Motion.feedback.animation.delay(Motion.drawerRevealDelay)),
                           removal: .identity)
    }

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if !license.canRun {
                overview(LicenseQuickView())
            } else if nav.drawerPage != nil {
                VStack(spacing: 0) {
                    HStack {
                        Button { Shared.closeDrawerSection() } label: { Label("Back to drawer", systemImage: "chevron.left") }
                            .buttonStyle(.brandPlain)
                            .keyboardShortcut(.cancelAction)
                        Spacer()
                        Menu("Sections") {
                            Button("Recipes") { Shared.openSection(.recipes) }
                            ForEach(Shared.features.enabledInOrder) { feature in
                                Button(feature.shortTitle) { Shared.openSection(.feature(feature)) }
                            }
                            Divider()
                            Button("Permissions") { Shared.openSection(.permissions) }
                            Button("About") { Shared.openSection(.about) }
                        }.menuStyle(.borderlessButton).fixedSize()
                        Button("Open in main window") { Shared.showWindow(page: nav.drawerPage) }
                            .buttonStyle(.brandQuiet).fixedSize()
                        RecipeSaveMark()
                    }
                    .padding(.horizontal, 20).padding(.vertical, 12)
                    Divider()
                    MainWindowView(inDrawer: true)
                }
                .frame(width: Shared.drawer.sectionSize.width, height: Shared.drawer.sectionSize.height)
                .transition(sectionTransition)
            } else {
                overview(QuickView())
                    .transition(overviewTransition)
            }
        }
        .animation(Motion.standard.animation, value: nav.drawerPage != nil)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private func overview<Content: View>(_ content: Content) -> some View {
        content.fixedSize()
            .onGeometryChange(for: CGSize.self, of: \.size) { size in
                Shared.drawer.measureOverview(size)
            }
    }
}

@main
struct WhopperApp: App {
    init() {
        if AppInfo.isQA {
            let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            let profile: String
            switch Bundle.main.bundleIdentifier {
            case "gg.tico.whopper.qa.sound": profile = "Whoprrr Sound QA"
            case "gg.tico.whopper.qa.call": profile = "Whopper Call QA"
            case "gg.tico.whopper.qa.notify2": profile = "Whopper Notify QA 2"
            case "gg.tico.whopper.qa.rebuild": profile = "Whopper Rebuild QA"
            default: profile = "Whopper Beta QA"
            }
            let directory = support.appendingPathComponent(profile, isDirectory: true)
            setenv("WHOPPER_DATA_DIR", directory.path, 0)
        }
    }

    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        // Keep SwiftUI's app lifecycle and commands. DrawerPanel owns the visible status item.
        MenuBarExtra(isInserted: .constant(false)) {
            EmptyView()
        } label: {
            Text(AppInfo.name)
        }
    }
}
