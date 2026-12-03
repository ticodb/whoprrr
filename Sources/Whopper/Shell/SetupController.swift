import AppKit
import Combine
import WhopperKit

@MainActor
final class SetupController: ObservableObject {
    static let shared = SetupController()

    @Published private(set) var progress: SetupProgress { didSet { store.save(progress) } }
    @Published private(set) var states: [Permission: PermissionStatus] = [:]
    @Published private(set) var working = false
    @Published private(set) var trying: Feature?
    @Published private(set) var auditing = true
    @Published private(set) var renewalVisible = false
    @Published private(set) var attemptedGrant: Permission?
    @Published private(set) var note: String?
    @Published private(set) var checking = false
    @Published private(set) var tasteStarted = false
    @Published private(set) var diagnosticTargets: Set<Feature> = []
    @Published private(set) var audioCheckRunning = false

    private let store = JSONStore<SetupProgress>(name: "onboarding")
    private let checks = SetupChecks()
    private lazy var taste = TasteTest(checker: SetupPermissionChecker(), probe: checks, resetter: OwnPermissionResetter())
    private lazy var guide = GrantGuide(setup: self)
    private var inputRestartRequested = false
    private var waitingForSwitchOff: Permission?
    private var audioCheckTimeout: Task<Void, Never>?
    private var beganLicensedLaunch = false
    private var run: Task<Void, Never>?
    private var tasteWork: Task<Void, Never>?
    private var checkRun = SetupCheckRun()
    private static let legacyKey = "gg.tico.whoprrr.welcomed"

    init() {
        let env = ProcessInfo.processInfo.environment
        let debugApp = env["SDC_DEBUG_WINDOW"] == "1" && env["WHOPPER_PAGE"] != "setup"
        let legacy = env["WHOPPER_DATA_DIR"] == nil && UserDefaults.standard.bool(forKey: Self.legacyKey)
        progress = store.load(default: SetupProgress(step: debugApp || legacy ? .complete : .gear))
    }

    var step: SetupStep { LicenseController.shared.canRun ? progress.step : .key }
    var showsSetup: Bool { step != .complete || renewalVisible }
    var canAutoSwitch: Bool { progress.step == .complete && !auditing && progress.renewal.isEmpty && !hasPermissionAssistant && !checking }

    var plan: StarterPlan? { progress.scan.map { StarterRecipes.plan(for: $0, firstSetup: true) } }
    var proposed: [Feature: Set<Permission>] {
        let lines = plan?.lines.filter { progress.accepted.contains($0.id) } ?? []
        return requirements(for: Set(lines.map(\.feature)), eq: lines.contains { $0.action == .outputEQ }, mic: lines.contains { $0.feature == .microphone })
    }

    private func requirements(for features: Set<Feature>, eq: Bool, mic: Bool) -> [Feature: Set<Permission>] {
        var paste = false
        if #available(macOS 15.4, *) { paste = true }
        return Dictionary(uniqueKeysWithValues: features.map { ($0, TasteTest.requirements(for: $0, audioCapture: eq, mic: mic, clipboardPrivacy: paste)) })
    }

    func requirements(for features: Set<Feature>) -> [Feature: Set<Permission>] {
        let first = progress.step == .complete ? nil : progress.firstFeature
        return requirements(for: features, eq: Shared.audio.settings.eq.enabled || first == .audio,
                            mic: Shared.audio.settings.mic.enabled || first == .microphone)
    }

    var activeTargets: Set<Feature> { progress.step == .complete ? progress.renewal : progress.selected }
    var grants: [Permission] {
        if progress.step == .complete {
            let needed = activeTargets.flatMap { progress.parked[$0]?.grants ?? [] }
            return ordered(Set(needed))
        }
        return ordered(Set(requirements(for: activeTargets).values.flatMap { $0 }))
    }

    func ordered(_ grants: Set<Permission>) -> [Permission] { Permission.setupOrder.filter(grants.contains) }

    func users(of grant: Permission) -> [Feature] {
        let affected = TasteTest.affected(by: grant, in: requirements(for: activeTargets))
        return Feature.allCases.filter(affected.contains)
    }

    var currentGrant: Permission? {
        progress.currentGrant(order: grants, requirements: requirements(for: activeTargets), targets: activeTargets, isGranted: isGranted)
    }

    func isStale(_ grant: Permission) -> Bool { progress.isStale(grant, targets: activeTargets) }

    func isGranted(_ grant: Permission) -> Bool {
        if grant == .inputMonitoring && inputRestartRequested { return false }
        guard let status = states[grant] else { return false }
        return progress.hasGrant(grant, reported: status)
    }

    var parkedFeatures: [Feature] {
        let enabled = Shared.features.enabled
        return Feature.allCases.filter { enabled.contains($0) && progress.parked[$0] != nil }
    }
    var parkedGrants: Set<Permission> { Set(parkedFeatures.flatMap { progress.parked[$0]?.grants ?? [] }) }
    var updateOK: Bool { progress.updateOKUntil.map { $0 > Date() } ?? false }
    var updateCheckIncomplete: Bool { progress.updateCheckIncomplete && progress.build == AppInfo.build }

    static func allowed(_ enabled: Set<Feature>, progress: SetupProgress) -> Set<Feature> { progress.allowed(enabled) }

    func beginLicensedLaunch() {
        guard !beganLicensedLaunch else { return }
        beganLicensedLaunch = true
        if var flow = progress.permissionFlow {
            flow.reopened()
            if (!flow.suspended || !Shared.nav.windowOpen),
               let name = flow.returnPage, let page = AppPage(name: name) {
                Shared.nav.page = page
            }
            progress.permissionFlow = flow
            if !flow.suspended {
                auditing = false
                showPermissionAssistant()
                return
            }
        }
        if progress.step != .complete {
            // A recording from a prior process can't prove a fresh tap still has access.
            progress.grantedByTest = []
            reconcileSetupGrants()
            auditing = false
            return
        }
        let env = ProcessInfo.processInfo.environment
        guard env["WHOPPER_NO_START"] != "1", env["SDC_DEBUG_WINDOW"] != "1" else {
            auditing = false
            return
        }
        if progress.build != AppInfo.build && AppInfo.build != "0" {
            run = Task { await auditUpdate() }
        } else {
            auditing = false
            if !progress.renewal.isEmpty {
                if progress.grantedByTest.contains(.systemAudio) {
                    progress.grantedByTest.remove(.systemAudio)
                    progress.renewedGrants.remove(.systemAudio)
                    progress.findings[.audio] = nil
                }
                renewalVisible = progress.renewalStarted
            }
        }
    }

    func refreshGrants() {
        guard LicenseController.shared.canRun else { return }
        Shared.permissions.refresh(.manual)
    }

    func acceptGrantStatuses(_ statuses: [Permission: PermissionStatus]) {
        let next = states.merging(statuses) { _, current in current }
        if states != next { states = next }
        if LicenseController.shared.canRun { afterGrantRead() }
    }

    private func afterGrantRead() {
        if !inputRestartRequested, progress.askingAgain == .inputMonitoring, states[.inputMonitoring] == .granted, attemptedGrant == nil {
            progress.askingAgain = nil
            progress.renewedGrants.insert(.inputMonitoring)
        }
        reconcileRenewedFeatures()
    }

    func reconcileSetupGrants() {
        guard LicenseController.shared.canRun else { return }
        guard progress.step == .taste || progress.step == .orderUp else { return }
        let needs = requirements(for: progress.selected)
        let affected = progress.selected.filter { feature in
            progress.parked[feature] == nil && (needs[feature] ?? []).contains { !isGranted($0) }
        }
        guard !affected.isEmpty else { return }
        for feature in affected { progress.findings[feature] = nil }
        progress.step = .permissions
    }

    func scanGear() async {
        guard LicenseController.shared.canRun, progress.step == .gear, !working else { return }
        working = true
        defer { working = false }
        await Shared.audio.readDevices()
        await Shared.model.registry.refreshNow()
        guard LicenseController.shared.canRun else { return }
        let scan = GearScanner.current()
        progress.scan = scan
        progress.accepted = Set((plan?.lines ?? []).filter(\.on).map(\.id))
    }

    func showRecipe() { progress.step = .recipe }

    func choose(_ id: String, on: Bool) {
        if on { progress.accepted.insert(id) } else { progress.accepted.remove(id) }
    }

    func applyRecipe() {
        guard progress.step == .recipe, let plan else { return }
        progress.selected = Set(proposed.keys)
        if progress.recipeName == nil {
            progress.recipeName = StarterRecipes.uniqueName(plan.name, existing: Shared.recipes.recipes.map(\.name))
        }
        if !Shared.recipes.recipes.contains(where: { $0.name == progress.recipeName }) {
            _ = Starter.apply(plan, accepted: progress.accepted, firstSetup: true, name: progress.recipeName)
        }
        progress.step = .permissions
        refreshGrants()
    }

    func startWithWindows() { startWith(.windows) }

    func startWith(_ feature: Feature) {
        guard progress.step == .gear, !working else { return }
        guard [.windows, .audio, .microphone].contains(feature) else { return }
        progress.firstFeature = feature
        Shared.features.setEnabled([feature])
        progress.selected = [feature]
        progress.step = .permissions
        refreshGrants()
    }

    func chooseAnotherFirstFeature() {
        guard progress.step == .permissions, let first = progress.firstFeature, !working else { return }
        stopGuide()
        progress.parked[first] = nil
        progress.skipped = []
        progress.firstFeature = nil
        progress.selected = []
        progress.step = .gear
    }

    func setUpByHand() {
        Shared.features.setEnabled([])
        finishSetup(page: .features)
    }

    func finishSetup(page: AppPage? = nil) {
        let first = progress.firstFeature
        if let first, page == nil, progress.parked[first] == nil {
            if first == .audio { Shared.audio.settings.eq.enabled = true }
            if first == .microphone { Shared.audio.enableMic(true) }
        }
        progress.firstFeature = nil
        progress.step = .complete
        progress.build = AppInfo.build
        progress.grantedByTest = []
        Shared.nav.page = page ?? first.map(AppPage.feature) ?? .recipes
    }

    func openWindow(activate: Bool = true) {
        refreshGrants()
        Shared.showWindow(activate: activate)
    }

    /// When the after-update renewal window appeared. Renew counts only after it has been readable for a moment.
    private var renewalShownAt: Date?

    func windowClosed() {
        stopGuide()
        cancelTaste()
    }

    var permissionFlow: PermissionFlow? { progress.permissionFlow }
    var hasPermissionAssistant: Bool { permissionFlow.map { !$0.suspended } ?? false }
    var needsPermissionRestart: Bool {
        permissionFlow?.permission == .inputMonitoring && inputRestartRequested && states[.inputMonitoring] == .granted
    }
    var nextAssistantGrant: Permission? {
        guard permissionFlow?.tracksSetup == true, permissionFlow?.stage == .ready else { return nil }
        return currentGrant
    }

    func beginCurrentGrant(_ grant: Permission) {
        presentPermission(grant, repair: false, track: true, replace: permissionFlow?.permission != grant)
    }

    private func presentPermission(_ grant: Permission, repair: Bool, track: Bool, replace: Bool = false) {
        guard !working, LicenseController.shared.canRun,
              ProcessInfo.processInfo.environment["WHOPPER_NO_START"] != "1" else { return }
        stopGuide()
        if !replace, var flow = progress.permissionFlow, flow.stage != .ready {
            flow.suspended = false
            progress.permissionFlow = flow
        } else {
            var flow = PermissionFlow(grant, repair: repair, tracksSetup: track)
            flow.returnPage = Shared.nav.page.storageName
            progress.permissionFlow = flow
            note = nil
        }
        showPermissionAssistant()
    }

    func showPermissionAssistant() { if LicenseController.shared.canRun { guide.show() } }

    /// Continue is the single point that can clear a grant or launch system UI.
    func continuePermissionAssistant() {
        guard LicenseController.shared.canRun, !working, var flow = permissionFlow, flow.begin() else { return }
        progress.permissionFlow = flow
        working = true
        let grant = flow.permission
        for feature in users(of: grant) { progress.findings[feature] = nil }
        run = Task {
            var resetOK = true
            if flow.repair {
                if progress.reserveReset(grant) {
                    await Shared.audio.stopForPermissionReset(grant)
                    guard !Task.isCancelled else { working = false; return }
                    resetOK = await taste.reset(grant)
                } else { resetOK = false }
                guard !Task.isCancelled else { working = false; return }
                progress.grantedByTest.remove(grant)
            }
            guard !Task.isCancelled else { working = false; return }
            progress.skipped.remove(grant)
            if flow.tracksSetup { progress.askingAgain = grant }
            attemptedGrant = grant
            refreshGrants()
            waitingForSwitchOff = flow.repair && !resetOK && states[grant] == .granted ? grant : nil
            note = waitingForSwitchOff == nil ? nil : "Whoprrr couldn’t clear the old grant. Turn its switch off, then on again."
            if grant == .inputMonitoring { inputRestartRequested = flow.repair || states[grant] != .granted }
            flow.wait()
            progress.permissionFlow = flow
            working = false
            if !flow.repair, states[grant] == .granted {
                recheckPermissionAssistant()
                return
            }
            switch grant {
            case .accessibility, .inputMonitoring:
                // Opening the pane alone avoids a TCC alert and a Settings window competing for focus.
                // The guide offers the manual +/Add path if this copy isn't listed.
                openSettings(grant)
            case .systemAudio:
                if states[grant] == .denied { openSettings(grant) }
                else { checks.prepareAudioPermission() }
            case .microphone, .camera:
                if states[grant] == .notDetermined { PermissionRequester.request(grant) }
                else { openSettings(grant) }
            case .micDriver:
                if !Shared.audio.driverInstalled { Shared.audio.installDriver() }
                note = Shared.audio.installMessage
            case .paste:
                if #available(macOS 15.4, *), NSPasteboard.general.accessBehavior == .default {
                    // Only the read that creates the native consent prompt. Settings is a separate user action.
                    _ = NSPasteboard.general.string(forType: .string)
                } else { openSettings(grant) }
            }
        }
    }

    func openSettings(_ grant: Permission) {
        NSWorkspace.shared.open(grant.settingsURL)
        guide.placeBesideSettingsOnce()
    }

    func runAssistantAudioCheck() {
        guard let flow = permissionFlow, flow.permission == .systemAudio,
              flow.stage == .waiting || flow.stage == .checkAudio else { return }
        if audioCheckRunning { checks.playChime(); return }
        audioCheckRunning = true
        note = nil
        checks.startChimeTest()
        audioCheckTimeout?.cancel()
        audioCheckTimeout = Task {
            try? await Task.sleep(for: .seconds(8))
            guard !Task.isCancelled, audioCheckRunning else { return }
            audioCheckRunning = false
            checks.stopChimeTest()
            note = "The chime didn’t get through. Check your current output and the permission switch, then try again."
        }
    }

    func playChime() { runAssistantAudioCheck() }

    var visibleAssistantGrant: Permission? {
        guard guide.isVisible, let flow = permissionFlow, !flow.suspended, flow.stage != .ready,
              flow.stage != .working else { return nil }
        return flow.permission
    }

    func recheckPermissionAssistant() {
        guard let grant = visibleAssistantGrant else { return }
        Shared.permissions.refresh(.assistantRecheck(grant))
    }

    func updatePermissionAssistant(manualRecheck: Bool) {
        guard let grant = visibleAssistantGrant, var flow = permissionFlow,
              flow.stage == .waiting || flow.stage == .checkAudio else { return }
        if grant == .systemAudio {
            if audioCheckRunning, checks.heardChime {
                checks.rememberAudioProof()
                progress.grantedByTest.insert(grant)
            } else {
                if states[grant] == .granted, flow.stage != .checkAudio { flow.needsAudioCheck(); progress.permissionFlow = flow }
                return
            }
        } else {
            let granted = isGranted(grant)
            // A manual switch can be toggled off and on between polls. An explicit
            // check accepts the current macOS result without requiring us to see it off.
            if waitingForSwitchOff == grant {
                if states[grant] != .granted || (manualRecheck && granted) {
                    waitingForSwitchOff = nil
                } else {
                    return
                }
            }
            guard granted else {
                if manualRecheck {
                    note = needsPermissionRestart
                        ? "macOS reports access is on. Restart this app to finish."
                        : "macOS still hasn’t granted access to this copy. If its switch is already on, remove that entry and add the app shown in Finder."
                }
                return
            }
        }
        note = nil
        if progress.askingAgain == grant { progress.askingAgain = nil }
        progress.resetAttempts.removeValue(forKey: grant)
        progress.renewedGrants.insert(grant)
        flow.finish()
        progress.permissionFlow = flow
        audioCheckTimeout?.cancel(); audioCheckTimeout = nil
        audioCheckRunning = false
        checks.stopChimeTest()
        // Success updates this guide in place. Only Done/Continue can bring the app back.
    }

    func finishPermissionAssistant() {
        guard permissionFlow?.stage == .ready else { return }
        reconcileRenewedFeatures()
        let next = nextAssistantGrant
        progress.permissionFlow = nil
        stopGuide()
        if let next { beginCurrentGrant(next) }
        else {
            if progress.step != .complete, currentGrant == nil { progress.step = .orderUp }
            Shared.endPermissionGuide(returnToApp: true)
        }
    }

    func suspendPermissionAssistant(returnToApp: Bool = true) {
        guard !working else { return }
        progress.permissionFlow?.suspended = true
        stopGuide()
        Shared.endPermissionGuide(returnToApp: returnToApp)
    }

    func restartForPermission() {
        guard !working, !audioCheckRunning, let flow = permissionFlow, flow.stage == .waiting,
              flow.permission == .accessibility || flow.permission == .inputMonitoring else { return }
        Shared.saveBar.noteLeaving()
        // Ask Launch Services to reopen this same bundle after the process exits. The app
        // path is a positional argument, never shell source; no permission request is replayed.
        let reopen = Process()
        reopen.executableURL = URL(fileURLWithPath: "/bin/sh")
        reopen.arguments = ["-c", "while /bin/kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open \"$2\"", "whoprrr-reopen", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundleURL.path]
        do { try reopen.run(); NSApp.terminate(nil) }
        catch { note = "Quit and reopen Whoprrr to finish applying this permission." }
    }

    func stopForTrialEnd() {
        run?.cancel()
        if auditing || permissionFlow != nil { beganLicensedLaunch = false }
        stopGuide()
        cancelTaste()
    }

    func stopGuide() {
        guide.stop()
        audioCheckTimeout?.cancel(); audioCheckTimeout = nil
        audioCheckRunning = false
        checks.stopChimeTest()
    }

    func skip(_ grant: Permission) {
        progress.permissionFlow = nil
        stopGuide()
        progress.skipped.insert(grant)
        if progress.askingAgain == grant { progress.askingAgain = nil }
        for feature in users(of: grant) {
            let needed = (progress.parked[feature]?.grants ?? []).union([grant])
            progress.parked[feature] = TasteFinding(.parked, grants: needed, detail: "Waiting for " + TasteTest.names(needed) + ". Your settings are kept.")
        }
    }

    private func reconcileRenewedFeatures() {
        guard progress.step == .complete, progress.renewalStarted else { return }
        let needs = requirements(for: progress.renewal)
        var next = progress
        let resumed = next.resumeRenewedFeatures(requirements: needs, isGranted: isGranted)
        if !resumed.isEmpty || next.renewalStarted != progress.renewalStarted { progress = next }
        if next.renewal.isEmpty, !tasteStarted { renewalVisible = false }
    }

    func finishPermissionStep() {
        refreshGrants()
        guard currentGrant == nil else { return }
        if progress.step == .complete { finishTaste() }
        else { progress.step = .orderUp }
    }

    func showTaste() {
        if progress.step != .complete { progress.step = .taste }
        else { renewalVisible = true }
        diagnosticTargets = progress.step == .complete ? Shared.features.enabled : activeTargets
        tasteStarted = true
        runTaste()
    }

    func cancelTaste() {
        checkRun.cancel()
        tasteWork?.cancel()
        tasteWork = nil
        checking = false
        trying = nil
    }

    func runTaste(force: Bool = false) {
        guard LicenseController.shared.canRun,
              ProcessInfo.processInfo.environment["WHOPPER_NO_START"] != "1",
              let id = checkRun.begin() else { return }
        stopGuide()
        checking = true
        tasteStarted = true
        tasteWork = Task {
            defer {
                if checkRun.finish(id) { checking = false; trying = nil; tasteWork = nil }
            }
            let targets = diagnosticTargets
            let needs = requirements(for: targets)
            for feature in Feature.allCases where targets.contains(feature) {
                guard !Task.isCancelled, checkRun.active == id else { return }
                if !force, progress.findings[feature]?.result == .works, progress.parked[feature] == nil { continue }
                trying = feature
                let result = await taste.tryFeature(feature, grants: needs[feature] ?? [], skipped: progress.skipped, mode: .setup)
                guard !Task.isCancelled, checkRun.active == id else { return }
                refreshGrants()
                progress.recordDiagnostic(result, for: feature, requirements: needs[feature] ?? [], states: states)
            }
        }
    }

    func park(_ feature: Feature) {
        guard let finding = progress.findings[feature] else { return }
        progress.parked[feature] = TasteFinding(.parked, grants: finding.grants, detail: finding.detail + " Your settings are kept.")
    }

    func retry(_ grant: Permission, reset: Bool) {
        prepareParkedTargets(for: grant)
        presentPermission(grant, repair: reset, track: true, replace: true)
    }

    /// Entry from a feature or Permissions page. It opens the same explanation first.
    func guideGrant(_ grant: Permission) {
        let parked = prepareParkedTargets(for: grant)
        presentPermission(grant, repair: false, track: parked, replace: permissionFlow?.permission != grant)
    }

    @discardableResult private func prepareParkedTargets(for grant: Permission) -> Bool {
        guard progress.step == .complete else { return false }
        let targets = Set(parkedFeatures.filter { progress.parked[$0]?.grants.contains(grant) == true })
        guard !targets.isEmpty else { return false }
        progress.renewal.formUnion(targets)
        progress.renewalStarted = true
        renewalVisible = true
        tasteStarted = false
        return true
    }

    func continueParked(_ features: Set<Feature>? = nil) {
        guard !checking else { return }
        let targets = features ?? Set(parkedFeatures)
        if progress.renewal != targets {
            progress.renewal = targets
            progress.renewalStarted = false
            progress.skipped = []
            progress.renewedGrants = []
            progress.askingAgain = nil
        }
        tasteStarted = false
        renewalVisible = true
        openWindow()
    }

    /// The only way from the renewal window to System Settings, the guide card or a macOS prompt: a press on Renew.
    func renew() {
        guard RenewalStart.allowed(shownAt: renewalShownAt, now: Date(), windowIsKey: Shared.windowIsKey) else { return }
        renewalShownAt = nil
        tasteStarted = false
        progress.renewalStarted = true
        progress.skipped = []
        refreshGrants()
        if let grant = currentGrant { beginCurrentGrant(grant) }
        else { finishPermissionStep() }
    }

    func canReset(_ permission: Permission) -> Bool { permission.resetService != nil && progress.resetAttempts[permission, default: 0] < 2 }

    func leaveRenewal() {
        stopGuide()
        renewalVisible = false
        Shared.nav.page = .permissions
    }

    func finishTaste() {
        cancelTaste()
        tasteStarted = false
        if progress.step == .complete {
            progress.renewal = []
            progress.renewalStarted = false
            progress.skipped = []
            progress.renewedGrants = []
            leaveRenewal()
        } else { progress.step = .orderUp }
    }

    private func auditUpdate() async {
        var features = Shared.features.enabled
        if !Shared.input.settings.enabled { features.remove(.remap) }
        if !Shared.clipboard.settings.enabled { features.remove(.clipboard) }
        if !Shared.audio.settings.mic.enabled { features.remove(.microphone) }
        let needs = requirements(for: features)
        let targets = Feature.allCases.filter { features.contains($0) && progress.parked[$0] == nil }
        // Features already run during the check; the deadline only bounds how long the result can take.
        let audit = await taste.auditAfterUpdate(targets, needs: needs, deadline: .seconds(6))
        guard !Task.isCancelled, LicenseController.shared.canRun else { return }
        progress = progress.applyingAudit(audit, build: AppInfo.build, now: Date())
        auditing = false
        if !audit.park.isEmpty {
            // Show the window with its Renew button, without focus. Nothing else starts until Renew is pressed.
            renewalShownAt = Date()
            renewalVisible = true
            openWindow(activate: false)
        }
    }
}
