import SwiftUI
import Combine
import AudioCore
import WhopperKit
import os

@MainActor
final class AudioModel: ObservableObject {
    static let logger = Logger(subsystem: "gg.tico.whoprrr", category: "audio")
    private let system: AudioSystem
    private let store: JSONStore<AudioSettings>
    private let powerStore: JSONStore<AudioPowerSettings>
    private var sleepPolicy: AudioSleepPolicy?
    @Published private(set) var keepMacAwake: Bool
    private let pinner: InputPinner
    private let keepAlive: KeepAliveEngine
    let eqEngine: OutputEQEngine
    let micEngine: MicEngine
    private var cancelObserve: (@Sendable () -> Void)?
    private var audioActive = false
    private var micActive = false
    private var postingBluetoothMicWarning = false
    private var testingEQ = false
    private var trialPaused = false
    private var restoreSoundOnResume = false
    @Published private(set) var testingMic = false
    private(set) var processedPeak: Float = 0
    private(set) var latestMicSignal: Float = 0

    private var reloadingBackup = false
    @Published var settings: AudioSettings { didSet { if settings != oldValue { settingsChanged(from: oldValue) } } }
    @Published private(set) var devices: [AudioDeviceInfo] = []
    @Published private(set) var defaultInputUID: String?
    @Published private(set) var pinStatus: InputPinner.Status?
    @Published private(set) var keepAliveStatus: [String: KeepAliveEngine.DeviceStatus] = [:]
    @Published private(set) var eqState: OutputEQEngine.State = .off
    @Published private(set) var lastSoundTransition: String?
    @Published private(set) var soundState: OutputEQEngine.SoundState = .off
    enum SoundDriverState { case missing, needsUpdate, ready }
    @Published private(set) var soundDriver = AudioModel.readSoundDriver()
    @Published private(set) var soundDriverMessage: String?
    private var soundRequested = false
    @Published private(set) var callBypassApps: [String] = []
    @Published private(set) var mixApps: [MixApp] = []
    @Published private(set) var mixFailures: Set<String> = []
    @Published private(set) var defaultOutputUID: String?
    @Published private(set) var micState: MicEngine.State = .off
    let micLevelMeter = MicLevelMeter()
    @Published private(set) var driverInstalled = WhopperMic.isInstalled
    @Published private(set) var micDriverNeedsUpdate = AudioModel.readMicDriverUpdate()
    @Published private(set) var micPermission: PermissionStatus = .unknown
    @Published var installMessage: String?
    /// Load state of every effect plugin on the mic and the system output, by slot id.
    @Published var lastAppliedPresets: [String: String] = [:]
    @Published private(set) var pluginStatus: [UUID: PluginStatus] = [:]

    init(system: AudioSystem = CoreAudioSystem.shared, store: JSONStore<AudioSettings> = JSONStore(name: "audio"),
         outputEQEngine: OutputEQEngine? = nil) {
        self.system = system
        self.store = store
        powerStore = JSONStore(url: store.url.deletingLastPathComponent().appendingPathComponent(AudioPowerSettings.fileName))
        keepMacAwake = powerStore.load(default: AudioPowerSettings()).keepMacAwake
        pinner = InputPinner(system: system)
        keepAlive = KeepAliveEngine(system: system)
        eqEngine = outputEQEngine ?? OutputEQEngine(system: system)
        micEngine = MicEngine(system: system)
        settings = store.load(default: AudioSettings())
        micEngine.onState = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                self.micState = state
                if case .failed = state {
                    self.updatePermissions(Shared.permissions.check([.microphone]))
                }
                self.updatePin()
            }
        }
        micEngine.onLevels = { [weak self] i, o in
            Task { @MainActor in self?.receiveMicLevels(input: i, output: o) }
        }
        eqEngine.onState = { [weak self] state in
            Task { @MainActor in
                guard let self, !self.eqPausedForPermission || self.testingEQ || self.soundRequested else { return }
                self.eqState = state
                if case .failed = state {
                    self.updatePermissions(Shared.permissions.check([.systemAudio]))
                }
            }
        }
        eqEngine.onSoundState = { [weak self] state in
            Task { @MainActor in
                guard let self else { return }
                if case .running = state {
                    switch self.soundState {
                    case .reconnecting, .failed:
                        self.lastSoundTransition = "Whoprrr Sound reconnected to the physical output."
                    default: break
                    }
                }
                if case .off = state, case .waitingToReturn = self.soundState {
                    self.lastSoundTransition = "You returned to standard playback."
                }
                if case .paused = state { self.soundRequested = false }
                let warning = PlaybackPause.request(from: self.soundState, to: state)
                self.soundState = state
                if let warning, let center = BluetoothMicNotification.center {
                    await BluetoothMicNotification.post(warning, center: center, isEnabled: { self.soundState == .paused })
                }
                if case .waitingToReturn(_, _, let failure?) = state { self.lastSoundTransition = failure }
                if case .failed(let reason) = state {
                    self.lastSoundTransition = reason
                    self.soundRequested = false
                    self.standardCaptureRequested = self.audioActive && self.settings.eq.enabled
                    self.updatePermissions(Shared.permissions.check([.systemAudio]))
                }
            }
        }
        eqEngine.onMixApps = { [weak self] apps in Task { @MainActor in self?.updateMixApps(apps) } }
        eqEngine.onCallBypass = { [weak self] apps in
            Task { @MainActor in
                if let self, self.callBypassApps != apps { self.callBypassApps = apps }
            }
        }
        eqEngine.onBluetoothMicUse = { [weak self] use in
            Task { @MainActor in await self?.notifyBluetoothMicUse(use) }
        }
        eqEngine.onMixFailures = { [weak self] ids in
            Task { @MainActor in if let self, self.audioActive { self.mixFailures = ids } }
        }
        eqEngine.onProcessedLevel = { [weak self] level in
            Task { @MainActor in
                if let self, self.testingEQ { self.processedPeak = max(self.processedPeak, level) }
            }
        }
        eqEngine.onPermissionVerified = { [weak self] in
            Task { @MainActor in
                if let self, !self.testingEQ && self.audioActive { self.settings.eq.permissionVerified = true }
            }
        }
        micEngine.rack.onStatus = { [weak self] st in Task { @MainActor in self?.mergePluginStatus(st) } }
        eqEngine.rack.onStatus = { [weak self] st in Task { @MainActor in self?.mergePluginStatus(st) } }
        pinner.onStatus = { [weak self] s in Task { @MainActor in self?.pinStatus = s; self?.defaultInputUID = s.activeUID } }
        keepAlive.onStatus = { [weak self] list in
            Task { @MainActor in self?.keepAliveStatus = Dictionary(uniqueKeysWithValues: list.map { ($0.uid, $0) }) }
        }
    }

    var inputDevices: [AudioDeviceInfo] { devices.filter(WhopperMic.canUseSource).sorted { $0.name < $1.name } }
    var micDevice: AudioDeviceInfo? { devices.first { $0.uid == WhopperMic.uid && $0.hasInput } }
    var micLoaded: Bool { micDevice != nil }
    /// Real speakers and headsets first; our own and virtual loopbacks are not keep-alive targets.
    var outputDevices: [AudioDeviceInfo] {
        devices.filter { $0.hasOutput && $0.transport != .virtual && $0.transport != .aggregate }
            .sorted { ($0.transport == .bluetooth ? 0 : 1, $0.name) < ($1.transport == .bluetooth ? 0 : 1, $1.name) }
    }

    #if DEBUG
    func setPreviewDevices(_ list: [AudioDeviceInfo], defaultInput: String) {
        devices = list
        defaultInputUID = defaultInput
        settings.knownNames.merge(Dictionary(uniqueKeysWithValues: list.map { ($0.uid, $0.name) })) { _, name in name }
    }
    #endif

    func startSleepPolicy() {
        guard sleepPolicy == nil else { return }
        sleepPolicy = AudioSleepPolicy(keepMacAwake: keepMacAwake)
    }

    func setKeepMacAwake(_ enabled: Bool) {
        guard enabled != keepMacAwake else { return }
        guard powerStore.save(AudioPowerSettings(keepMacAwake: enabled)) else {
            Self.logger.error("Could not save the idle sleep preference")
            return
        }
        keepMacAwake = enabled
        sleepPolicy?.update(keepMacAwake: enabled)
    }

    func startDevices() {
        guard cancelObserve == nil else { return }
        let expectingMainSound = audioActive && !eqPausedForPermission && settings.eq.permissionVerified
            && soundReadback(for: settings.eq) != nil
        eqEngine.recoverSoundAtStartup(expectingMainSound: expectingMainSound, savedMix: settings.mix)
        refreshDevices()
        cancelObserve = system.observe { [weak self] in Task { @MainActor in self?.refreshDevices() } }
    }

    func setActive(audio: Bool, mic: Bool) {
        guard audio != audioActive || mic != micActive else { return }
        audioActive = audio
        if !audio { mixApps = []; mixFailures = []; callBypassApps = [] }
        let startsMic = mic && !micActive && settings.mic.enabled
        micActive = mic
        if startsMic { readMicPermission() }
        applySettings()
        if audio, restoreSoundOnResume {
            restoreSoundOnResume = false
            startSound()
        }
    }

    /// Prepare the common shutdown path without changing settings or an unrelated default device.
    func prepareTrialPause() {
        trialPaused = true
        restoreSoundOnResume = soundRequested
        testingEQ = false
        testingMic = false
        pinner.stop()
        eqEngine.watchBluetoothMic(false)
        cancelObserve?()
        cancelObserve = nil
    }

    var mayDeferTrialMic: Bool {
        guard micActive, settings.mic.enabled else { return false }
        switch micState {
        case .running, .waiting: return true
        default: return false
        }
    }

    func finishTrialMicPause() {
        pinner.stop(restoreDefault: true)
    }

    func resumeAfterTrial() { trialPaused = false }

    func refreshDevices() { Task { await readDevices() } }

    func readDevices() async {
        let sys = system
        let (list, din, dout) = await Task.detached { (sys.devices(), sys.defaultInputUID(), sys.defaultOutputUID()) }.value
        devices = list
        defaultInputUID = din
        defaultOutputUID = dout
        guard !trialPaused else { return }
        var named = settings
        for device in list { named.knownNames[device.uid] = device.name }
        if named != settings { settings = named }
    }

    /// Release an existing tap before clearing its macOS permission so the next test opens a fresh capture.
    func stopForPermissionReset(_ permission: Permission) async {
        guard permission == .systemAudio || permission == .microphone else { return }
        let engine = permission == .systemAudio ? eqEngine : nil
        let mic = permission == .microphone ? micEngine : nil
        await withCheckedContinuation { continuation in
            engineControl.async {
                if let engine {
                    engine.stop { continuation.resume() }
                } else {
                    mic?.stop()
                    continuation.resume()
                }
            }
        }
    }

    func beginEQTest() {
        processedPeak = 0
        testingEQ = true
        soundRequested = false
        applySettings()
    }

    func endEQTest() {
        guard testingEQ else { return }
        testingEQ = false
        applySettings()
    }

    func receiveMicLevels(input: Float, output: Float) {
        micLevelMeter.update(input: input, output: output)
        if testingMic { latestMicSignal = max(latestMicSignal, input) }
    }

    func beginMicTest() {
        latestMicSignal = 0
        readMicPermission()
        guard micPermission == .granted else { return }
        testingMic = true
        applyMicSettings()
    }

    func endMicTest() {
        guard testingMic else { return }
        testingMic = false
        applyMicSettings()
    }

    private var pendingMixSave: Task<Void, Never>?
    @Published private(set) var mixSaveFailed = false

    private func settingsChanged(from oldValue: AudioSettings) {
        var previous = oldValue
        previous.mix = settings.mix
        let mixOnly = previous == settings
        let levelsChanged = !settings.mix.matchesLevels(of: oldValue.mix)
        if levelsChanged { Self.logger.notice("audio app levels change") }
        let oldEQ = oldValue.eq
        let eqChanged = oldEQ.enabled != settings.eq.enabled || oldEQ.defaultProfile != settings.eq.defaultProfile
            || oldEQ.profiles != settings.eq.profiles
        let dynamicsChanged = oldEQ.dynamics != settings.eq.dynamics
        let pluginsChanged = oldEQ.plugins != settings.eq.plugins
        if eqChanged || dynamicsChanged || pluginsChanged {
            Self.logger.notice("audio effects change eq=\(eqChanged) dynamics=\(dynamicsChanged) plugins=\(pluginsChanged)")
        }
        if !reloadingBackup {
            pendingMixSave?.cancel()
            pendingMixSave = nil
            if mixOnly {
                pendingMixSave = Task { [weak self] in
                    do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
                    self?.flushMixerSettings()
                }
            } else {
                mixSaveFailed = !store.save(settings)
            }
        }
        var previousRuntime = oldValue
        previousRuntime.knownNames = settings.knownNames
        guard previousRuntime != settings else { return }
        if mixOnly {
            if audioActive, !testingEQ, levelsChanged {
                applyEQ(settings.eq, mix: settings.mix)
            }
        } else {
            if micActive, settings.mic.enabled,
               !oldValue.mic.enabled || settings.mic.sourceUID != oldValue.mic.sourceUID {
                readMicPermission()
            }
            if audioActive, settings.eq.enabled, oldValue.eq.enabled, settings.eq.targetUID != oldValue.eq.targetUID {
                updatePermissions(Shared.permissions.check([.systemAudio]))
            }
            applySettings()
        }
    }

    @discardableResult
    func flushMixerSettings() -> Bool {
        guard pendingMixSave != nil || mixSaveFailed else { return true }
        pendingMixSave?.cancel()
        pendingMixSave = nil
        mixSaveFailed = !store.save(settings)
        return !mixSaveFailed
    }

    private func applySettings() {
        updatePin()
        eqEngine.watchBluetoothMic(!trialPaused && (audioActive || micActive))
        if audioActive { keepAlive.apply(settings.keepAlive) } else { keepAlive.stop() }
        if testingEQ {
            var test = settings.eq
            test.enabled = true
            test.permissionVerified = false
            test.plugins = []
            applyEQ(test)
        } else if audioActive { applyEQ(settings.eq, mix: settings.mix) } else { stopEQ() }
        applyMicSettings()
    }

    private func applyMicSettings() {
        if testingMic {
            var test = settings.mic
            test.enabled = true
            test.plugins = []
            applyMic(test, preview: true)
        } else if micActive, settings.mic.enabled, micPermission == .granted {
            applyMic(settings.mic)
        } else { stopMic() }
    }

    // Keep the engines' apply and stop requests in order away from the main thread.
    private var eqRunning = true
    private var micRunning = true
    private let engineControl = DispatchQueue(label: "gg.tico.whopper.audio.control", qos: .userInitiated)

    private var grantWatch = LateGrantWatch()
    private var systemAudioPermission: PermissionStatus = .unknown
    private var standardCaptureRequested = false
    private var eqPausedForPermission = false

    func updatePermissions(_ statuses: [Permission: PermissionStatus]) {
        if let status = statuses[.microphone], status != micPermission {
            micPermission = status
            if testingMic, status != .granted { testingMic = false }
            applyMicSettings()
        }
        guard let status = statuses[.systemAudio] else { return }
        let previous = systemAudioPermission
        systemAudioPermission = status
        guard standardCaptureRequested else { return }

        let grantArrived = grantWatch.grantArrived(status)
        if previous == .granted, status == .denied, !testingEQ {
            eqPausedForPermission = true
            pauseEQForPermission()
        } else if status == .granted, eqPausedForPermission {
            eqPausedForPermission = false
            applyEQ(settings.eq, mix: settings.mix)
        } else if grantArrived {
            let engine = eqEngine
            engineControl.async { engine.restartCapture() }
        }
    }

    private func applyEQ(_ s: OutputEQSettings, mix: MixSettings = MixSettings()) {
        if !s.enabled {
            soundRequested = false
            if case .starting = soundState { soundState = .off }
        }
        let needsCapture = s.enabled && !soundRequested
        if needsCapture && !standardCaptureRequested {
            if let status = Shared.permissions.check([.systemAudio])[.systemAudio] {
                systemAudioPermission = status
                if status == .granted { eqPausedForPermission = false }
                _ = grantWatch.grantArrived(status)
            }
        } else if !needsCapture {
            grantWatch = LateGrantWatch()
        }
        standardCaptureRequested = needsCapture
        if !s.enabled { eqPausedForPermission = false }
        guard !eqPausedForPermission || testingEQ || soundRequested else {
            pauseEQForPermission()
            return
        }
        eqRunning = true
        let engine = eqEngine
        let enabledMix = AppInfo.mixerEnabled ? mix : MixSettings()
        let watchdog = soundRequested ? Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/WhoprrrSoundGuard") : nil
        let measuresProcessedPeak = testingEQ
        let mainReadback = soundReadback(for: s)
        engineControl.async {
            engine.apply(s, mix: enabledMix, soundWatchdog: watchdog, measuresProcessedPeak: measuresProcessedPeak,
                         soundMainReadback: mainReadback)
        }
    }

    func stopEQ() {
        standardCaptureRequested = false
        eqPausedForPermission = false
        grantWatch = LateGrantWatch()
        soundRequested = false
        if case .starting = soundState { soundState = .off }
        stopEQEngine()
    }

    private func pauseEQForPermission() {
        eqState = .failed("Audio access is still off.")
        stopEQEngine()
    }

    private func stopEQEngine() {
        guard eqRunning else { return }
        eqRunning = false
        let engine = eqEngine
        engineControl.async { engine.stop() }
    }

    var playbackOutputName: String {
        switch soundState {
        case .running(let name, _), .reconnecting(let name, _), .waitingToReturn(let name, _, _): return name
        default: return defaultOutputUID.map(name(for:)) ?? "No output selected"
        }
    }

    var playbackRoute: String {
        switch soundState {
        case .paused: return "Playback paused"
        case .starting: return "Starting Whoprrr Sound"
        case .reconnecting: return "Reconnecting Whoprrr Sound"
        case .running, .waitingToReturn: return "Whoprrr Sound"
        case .failed, .off: return "Standard playback"
        }
    }

    var appLevelsAreActive: Bool {
        guard settings.eq.enabled else { return false }
        if case .reconnecting = soundState { return false }
        if case .paused = soundState { return false }
        if case .starting = soundState { return false }
        if case .running(_, true) = eqState { return true }
        return false
    }

    var microphoneCaptureTitle: String {
        if testingMic { return "Testing microphone" }
        if !micLoaded { return driverInstalled ? "Whoprrr Mic is loading" : "Driver not installed" }
        if !settings.mic.enabled { return "Whoprrr Mic is off" }
        if micPermission != .granted { return "Microphone access needed" }
        switch micState {
        case .waiting: return "Microphone idle"
        case .running(let source): return "Processing \(source)"
        case .sourceMissing: return "Microphone source unavailable"
        case .failed: return "Microphone processing failed"
        case .driverMissing: return "Driver not loaded"
        case .off: return "Microphone idle"
        }
    }

    var soundUsesBackup: Bool {
        if case .running = soundState { return eqEngine.soundRendererReadback == .driverInput }
        return false
    }

    private var otherWhoprrrIsRunning: Bool { SoundOutput.otherCopyIsRunning }

    private func soundReadback(for eq: OutputEQSettings) -> SoundReadback? {
        guard AppInfo.soundEnabled, settings.useSoundByDefault, eq.enabled, !testingEQ, soundDriver == .ready,
              !otherWhoprrrIsRunning else { return nil }
        return SoundReadback.preferred(isQA: AppInfo.isQA,
                                       override: UserDefaults.standard.string(forKey: "WhoprrrSoundReadback"))
    }

    func setSoundByDefault(_ enabled: Bool) {
        soundRequested = false
        lastSoundTransition = nil
        settings.useSoundByDefault = enabled
        if !enabled && !eqRunning { eqEngine.recoverSoundAtStartup(savedMix: settings.mix) }
        if enabled, otherWhoprrrIsRunning {
            lastSoundTransition = "Close the other copy of Whoprrr, then try again."
        }
    }

    var canStartSound: Bool { audioActive && settings.eq.enabled && !testingEQ && soundDriver == .ready }

    var soundDriverUpdateAvailable: Bool {
        guard soundDriver == .ready,
              let embedded = Bundle.main.resourceURL?.appendingPathComponent(SoundOutput.driverBundle),
              let bundledVersion = DriverInstaller.version(at: embedded),
              let installedVersion = DriverInstaller.version(at: URL(fileURLWithPath: SoundOutput.driverPath))
        else { return false }
        return bundledVersion > installedVersion
    }

    private static func readSoundDriver() -> SoundDriverState {
        let installed = URL(fileURLWithPath: SoundOutput.driverPath, isDirectory: true)
        guard FileManager.default.fileExists(atPath: installed.path) else { return .missing }
        return (DriverInstaller.version(at: installed) ?? 0) >= SoundOutput.minimumDriverVersion ? .ready : .needsUpdate
    }

    private static func readMicDriverUpdate() -> Bool {
        guard WhopperMic.isInstalled else { return false }
        let installed = URL(fileURLWithPath: WhopperMic.driverPath, isDirectory: true)
        return (DriverInstaller.version(at: installed) ?? 0) < 3
    }

    func startSound() {
        guard AppInfo.soundEnabled, canStartSound, !soundRequested else { return }
        guard !otherWhoprrrIsRunning else {
            soundState = .failed("Close the other copy of Whoprrr, then try again.")
            return
        }
        if settings.useSoundByDefault {
            applyEQ(settings.eq, mix: settings.mix)
            eqEngine.retryMainSound()
            return
        }
        lastSoundTransition = nil
        soundRequested = true
        soundState = .starting
        applyEQ(settings.eq, mix: settings.mix)
    }

    func stopSound() {
        lastSoundTransition = "You returned to standard playback."
        if case .starting = soundState { soundState = .off }
        soundRequested = false
        if settings.useSoundByDefault { settings.useSoundByDefault = false }
        else { applySettings() }
    }

    func changeSoundDriver(install: Bool) {
        guard AppInfo.soundEnabled, !soundRequested else { return }
        switch soundState {
        case .starting, .running, .reconnecting, .waitingToReturn, .paused: return
        case .off, .failed: break
        }
        let message = install
            ? DriverInstaller.install(from: Bundle.main.resourceURL?.appendingPathComponent(SoundOutput.driverBundle),
                                      to: SoundOutput.driverPath)
            : DriverInstaller.uninstall(at: SoundOutput.driverPath)
        soundDriverMessage = message
        soundDriver = Self.readSoundDriver()
        if audioActive && settings.useSoundByDefault { applySettings() }
    }

    private func applyMic(_ s: MicSettings, preview: Bool = false) {
        micRunning = true
        let engine = micEngine
        engineControl.async { engine.apply(s, preview: preview) }
    }

    private func stopMic() {
        guard micRunning else { return }
        micRunning = false
        let engine = micEngine
        engineControl.async { engine.stop() }
    }

    /// Make the virtual input available to apps before they request capture.
    private func updatePin() {
        guard !trialPaused else { return }
        guard audioActive || micActive else { pinner.stop(); pinStatus = nil; return }
        var policy = settings.inputPin
        if micActive, settings.mic.enabled {
            switch micState {
            case .waiting, .running:
                policy.enabled = true
                policy.preferredUIDs = [WhopperMic.uid] + policy.preferredUIDs
            default: break
            }
        }
        pinner.start(policy: policy)
    }

    private func notifyBluetoothMicUse(_ use: BluetoothMicUse) async {
        guard !trialPaused, audioActive || micActive, !postingBluetoothMicWarning,
              let center = BluetoothMicNotification.center else { return }
        postingBluetoothMicWarning = true
        defer { postingBluetoothMicWarning = false }

        let alternatives = devices.filter { $0.uid != use.speakerUID && $0.hasInput }
        let choice: String
        if case .set(let uid) = InputPinLogic.decide(policy: settings.inputPin, devices: alternatives, currentUID: nil),
           let preferred = alternatives.first(where: { $0.uid == uid }) {
            choice = "Choose \(preferred.name) as the microphone"
        } else {
            choice = "Choose a different microphone"
        }
        let request = BluetoothMicNotification.request(for: use, microphoneChoice: choice)
        await BluetoothMicNotification.post(request, center: center, isEnabled: {
            !trialPaused && (audioActive || micActive)
        })
    }

    private func mergePluginStatus(_ st: [UUID: PluginStatus]) {
        let live = Set(settings.mic.plugins.map(\.id) + settings.eq.plugins.map(\.id))
        var next = pluginStatus.filter { live.contains($0.key) }
        for (k, v) in st { next[k] = v }
        if next != pluginStatus { pluginStatus = next }
    }

    func installDriver() {
        installMessage = DriverInstaller.install()
        refreshMicDriver()
    }
    func uninstallDriver() {
        installMessage = DriverInstaller.uninstall()
        refreshMicDriver()
    }

    private func refreshMicDriver() {
        driverInstalled = WhopperMic.isInstalled
        micDriverNeedsUpdate = Self.readMicDriverUpdate()
        refreshDevices()
    }

    // MARK: Equalizer

    /// The output device whose EQ is being edited: the chosen target, else the current default output.
    func reloadAfterBackup(preservePermission: Bool) {
        pendingMixSave?.cancel()
        pendingMixSave = nil
        mixSaveFailed = false
        reloadingBackup = true
        defer { reloadingBackup = false }
        var restored = store.load(default: AudioSettings())
        if preservePermission { restored.eq.permissionVerified = settings.eq.permissionVerified }
        settings = restored
    }

    var eqDeviceUID: String? {
        switch soundState {
        case .running(_, let uid), .waitingToReturn(_, let uid, _): return uid
        default: break
        }
        return settings.eq.targetUID ?? defaultOutputUID
    }
    var eqPerDevice: Bool { eqDeviceUID.map { settings.eq.profiles[$0] != nil } ?? false }

    var eqProfile: EQProfile {
        get { eqDeviceUID.map { settings.eq.profile(for: $0) } ?? settings.eq.defaultProfile }
        set {
            if let uid = eqDeviceUID, settings.eq.profiles[uid] != nil { settings.eq.profiles[uid] = newValue }
            else { settings.eq.defaultProfile = newValue }
        }
    }

    func setEQPerDevice(_ on: Bool) {
        guard let uid = eqDeviceUID else { return }
        if on { settings.eq.profiles[uid] = settings.eq.defaultProfile } else { settings.eq.profiles[uid] = nil }
    }

    // MARK: Mixer

    private func updateMixApps(_ apps: [MixApp]) {
        guard audioActive else { return }
        if mixApps != apps { mixApps = apps }
        let mix = withLiveMixNames(settings.mix)
        if mix != settings.mix { settings.mix = mix }
    }

    func withLiveMixNames(_ mix: MixSettings) -> MixSettings {
        var result = mix
        for app in mixApps {
            if let saved = mix.apps[app.id], saved.name != app.name {
                result.set(app.id, volume: saved.volume, muted: saved.muted, name: app.name)
            }
        }
        return result
    }

    #if DEBUG
    func showDebugMixer(apps: [MixApp], equalizerOn: Bool, failures: Set<String>) {
        guard !audioActive else { return }
        mixApps = apps
        mixFailures = failures
        settings.eq.enabled = equalizerOn
        eqState = equalizerOn ? .running(device: "Xiaomi SO", muted: true) : .off
    }
    #endif

    // MARK: Intent helpers for the view

    func name(for uid: String) -> String { settings.knownNames[uid] ?? "Audio device" }

    var pinnedUID: String? { settings.inputPin.preferredUIDs.first }
    func enableMic(_ on: Bool) {
        if !on { endMicTest() }
        var settings = self.settings
        if on, settings.mic.sourceUID == nil || settings.mic.sourceUID == SoundOutput.uid || settings.mic.sourceUID == WhopperMic.uid {
            let inputs = inputDevices
            settings.mic.sourceUID = inputs.first { $0.uid == pinnedUID }?.uid
                ?? inputs.first { $0.transport == .usb }?.uid ?? inputs.first?.uid
        }
        settings.mic.enabled = on
        self.settings = settings
    }

    private func readMicPermission() {
        if let current = Shared.permissions.check([.microphone])[.microphone], current != micPermission {
            micPermission = current
        }
    }

    func setPinned(_ uid: String?) {
        settings.inputPin.preferredUIDs = uid.map { [$0] } ?? []
    }

    func keepAliveSettings(_ uid: String) -> KeepAliveSettings { settings.keepAlive[uid] ?? KeepAliveSettings() }
    func setKeepAlive(_ uid: String, _ s: KeepAliveSettings) { settings.keepAlive[uid] = s }
}

/// Only the meter view observes peaks. Audio controls subscribe to AudioModel for settings and status.
@MainActor
final class MicLevelMeter: ObservableObject {
    @Published private(set) var levels: (input: Float, output: Float) = (0, 0)

    fileprivate func update(input: Float, output: Float) {
        guard levels != (input, output) else { return }
        levels = (input, output)
    }
}
