import Foundation
import CoreAudio
import AudioToolbox
import CMixerDSP

public struct OutputEQSettings: Codable, Equatable, Sendable {
    public var enabled = false
    /// Output device UID the engine follows; nil = whatever the system default output is.
    public var targetUID: String?
    public var defaultProfile = EQProfile.flat
    /// Per-device profiles, keyed by output device UID. A device without one uses `defaultProfile`.
    public var profiles: [String: EQProfile] = [:]
    /// Set once the system-audio permission has been seen to deliver real signal. Until then the tap does not mute.
    public var permissionVerified = false
    /// Compressor and limiter applied after the EQ and plugins.
    public var dynamics = OutputDynamicsSettings()
    /// Effect plugins (Audio Units) run between the EQ and the dynamics.
    public var plugins: [PluginSlot] = []
    public init() {}

    public func profile(for uid: String) -> EQProfile { profiles[uid] ?? defaultProfile }

    private enum CodingKeys: String, CodingKey { case enabled, targetUID, defaultProfile, profiles, permissionVerified, dynamics, plugins }
    /// Tolerant: settings saved before dynamics and plugins existed keep loading.
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? false
        targetUID = try c.decodeIfPresent(String.self, forKey: .targetUID)
        defaultProfile = try c.decodeIfPresent(EQProfile.self, forKey: .defaultProfile) ?? .flat
        profiles = try c.decodeIfPresent([String: EQProfile].self, forKey: .profiles) ?? [:]
        permissionVerified = try c.decodeIfPresent(Bool.self, forKey: .permissionVerified) ?? false
        dynamics = try c.decodeIfPresent(OutputDynamicsSettings.self, forKey: .dynamics) ?? OutputDynamicsSettings()
        plugins = try c.decodeIfPresent([PluginSlot].self, forKey: .plugins) ?? []
    }
}

/// Everything about one running tap -> EQ -> device chain. Created and destroyed as a unit.
final class TapChain {
    private let routing: any EQRouting
    private let mixer: OpaquePointer
    var failedApps: Set<String> { routing.failedApps }
    var appIDs: [String] { routing.appIDs }
    var kind: String { routing.kind }
    var renderedAt: UInt64 { whoprrr_mixer_first_render(mixer) }
    var suspended: Bool { whoprrr_mixer_is_suspended(mixer) }
    private var didRender = false // IO thread only
    private let trace: MixerTrace
    private let sharedGain: Float
    private let limitsSharedAudio: Bool
    private let usesSound: Bool
    var layoutFailed: Bool { whoprrr_mixer_layout_failed(mixer) }

    @available(macOS 14.2, *)
    func excludeFromSharedTap(_ processes: Set<AudioObjectID>) {
        (routing as? TapRouting)?.excludeFromSharedTap(processes)
    }
    private var aggregateID: AudioObjectID { routing.aggregateID }
    private var procID: AudioDeviceIOProcID?
    let processor: EQProcessor
    let dynamics: StereoDynamics
    let rack: PluginRack
    let sampleRate: Double
    let deviceUID: String
    let muted: Bool
    let renders: Bool
    private var scratchL: UnsafeMutablePointer<Float>, scratchR: UnsafeMutablePointer<Float>
    private let capacity = 32768

    enum BuildError: Error, CustomStringConvertible {
        case unsupportedOS, tap(OSStatus), aggregate(OSStatus), start(OSStatus), outputFormat, mixLayout, mixerMemory, noRender
        var description: String {
            switch self {
            case .unsupportedOS: "Needs macOS 14.2 or newer"
            case .tap(kAudioHardwareBadObjectError): "The output became unavailable while Whoprrr was opening it."
            case .tap(let s): "Could not tap system audio (OSStatus \(s)). Allow System Audio Recording for Whoprrr in System Settings."
            case .aggregate(let s): "Could not create the routing device (OSStatus \(s))"
            case .start(let s): "Could not start audio (OSStatus \(s))"
            case .outputFormat: "Could not capture this output without rerouting other devices"
            case .mixLayout: "Could not read the separate app audio streams"
            case .mixerMemory: "Could not prepare audio buffers"
            case .noRender: "The audio device did not start rendering"
            }
        }
    }

    init(deviceUID: String, sampleRate: Double, muted: Bool, renders: Bool, profile: EQProfile,
         dynamics: OutputDynamicsSettings = OutputDynamicsSettings(), rack: PluginRack = PluginRack(),
         mix: MixSettings = MixSettings(), plan: MixTapPlan = MixTapPlan(mix: MixSettings(), live: []),
         fadeIn: Bool = false, sharedGain: Float = 1, trace: MixerTrace, reason: String, gapStart: UInt64?,
         sound: SoundLoopback? = nil, measuresOutputPeak: Bool = false, bypassedProcesses: [AudioObjectID] = []) throws {
        guard #available(macOS 14.2, *) else { throw BuildError.unsupportedOS }
        self.deviceUID = deviceUID; self.muted = muted; self.renders = renders; self.sampleRate = sampleRate; self.rack = rack
        self.trace = trace; self.sharedGain = sharedGain
        processor = EQProcessor(sampleRate: sampleRate, measuresPeak: false)
        processor.update(profile)
        self.dynamics = StereoDynamics(sampleRate: sampleRate); self.dynamics.update(dynamics)

        if let sound { routing = sound }
        else {
            routing = try TapRouting(deviceUID: deviceUID, muted: muted, plan: plan, mix: mix,
                                     trace: trace, reason: reason, gapStart: gapStart, bypassedProcesses: bypassedProcesses)
        }
        usesSound = sound != nil
        limitsSharedAudio = !usesSound && muted && routing.appIDs.isEmpty
        let rampFrames = UInt32(max(1, sampleRate * 0.020))
        let streams = routing.streams
        guard let mixer = whoprrr_mixer_create(streams, UInt32(streams.count), routing.inputBufferCount, rampFrames, fadeIn) else {
            routing.close(reason: "mixer allocation failed", trace: trace, gapStart: gapStart)
            throw BuildError.mixerMemory
        }
        self.mixer = mixer
        whoprrr_mixer_set_output_meter(mixer, measuresOutputPeak)
        if limitsSharedAudio { whoprrr_mixer_set_shared_ceiling(mixer, mix.unidentifiedGainCeiling) }
        scratchL = .allocate(capacity: capacity); scratchR = .allocate(capacity: capacity)
    }

    func start() throws {
        let aggID = routing.aggregateID
        var st: OSStatus
        var pidProc: AudioDeviceIOProcID?
        st = AudioDeviceCreateIOProcIDWithBlock(&pidProc, aggID, nil) { [unowned self] _, inData, _, outData, _ in self.io(inData, outData) }
        guard st == noErr, let pidProc else { throw BuildError.start(st) }
        procID = pidProc
        try HAL.disableHardwareInputs(on: aggID, procID: pidProc, count: routing.hardwareInputStreams)
        st = AudioDeviceStart(aggID, pidProc)
        guard st == noErr else { throw BuildError.start(st) }
    }

    /// Real-time callback: tap stream in, EQ, device stream out.
    private func io(_ inData: UnsafePointer<AudioBufferList>, _ outData: UnsafeMutablePointer<AudioBufferList>) {
        let outs = UnsafeMutableAudioBufferListPointer(outData)
        let frames = Int(whoprrr_mixer_sum(mixer, inData, scratchL, scratchR, UInt32(capacity)))
        let measuresOutputPeak = whoprrr_mixer_output_meter(mixer)
        // The unmuted tap still needs to prove System Audio Recording permission.
        let hasInput = (!muted || measuresOutputPeak) && whoprrr_mixer_measure(mixer, scratchL, scratchR, UInt32(frames))

        if renders, frames > 0 {
            processor.process(left: scratchL, right: scratchR, frames: frames)
            rack.process(left: scratchL, right: scratchR, frames: frames)
            dynamics.process(left: scratchL, right: scratchR, frames: frames)
            whoprrr_mixer_finish(mixer, scratchL, scratchR, UInt32(frames))
            // A shared-only route can add a ceiling after effects and the master fade.
            if limitsSharedAudio {
                whoprrr_mixer_apply_shared_ceiling(mixer, sharedGain, scratchL, scratchR, UInt32(frames))
            } else if sharedGain < 1 {
                for i in 0..<frames { scratchL[i] *= sharedGain; scratchR[i] *= sharedGain }
            }
            if measuresOutputPeak && hasInput { whoprrr_mixer_measure_output(mixer, scratchL, scratchR, UInt32(frames)) }
        }

        // Before permission is verified, observe the tap while macOS plays the original.
        let audible = renders && muted && !suspended && !layoutFailed
        var outputChannels = 0
        for (bi, b) in outs.enumerated() {
            guard let d = b.mData else { continue }
            let p = d.assumingMemoryBound(to: Float.self), ch = Int(b.mNumberChannels)
            let n = Int(b.mDataByteSize) / (MemoryLayout<Float>.size * max(ch, 1))
            memset(d, 0, Int(b.mDataByteSize))
            guard n > 0 else { continue }
            let m = audible ? min(n, frames) : 0
            if ch >= 2, bi == 0 {
                outputChannels = 3
                for i in 0..<m { p[i * ch] = scratchL[i]; p[i * ch + 1] = scratchR[i] }
            } else if ch == 1, bi < 2 {
                outputChannels |= 1 << bi
                if m > 0 { p.update(from: bi == 0 ? scratchL : scratchR, count: m) }
            }
        }
        if (!didRender || usesSound), outputChannels == 3, !layoutFailed, !suspended,
           !usesSound || didRender || frames > 0 {
            didRender = true
            whoprrr_mixer_note_render(mixer, DispatchTime.now().uptimeNanoseconds)
        }
    }

    func setMeasuresOutputPeak(_ enabled: Bool) { whoprrr_mixer_set_output_meter(mixer, enabled) }

    func takeInputPeak() -> Float { whoprrr_mixer_take_peak(mixer) }
    func takeOutputPeak() -> Float { whoprrr_mixer_take_output_peak(mixer) }

    func updateGains(_ mix: MixSettings) {
        if limitsSharedAudio { whoprrr_mixer_set_shared_ceiling(mixer, mix.unidentifiedGainCeiling) }
        for (i, id) in routing.appIDs.enumerated() {
            whoprrr_mixer_set_gain(mixer, UInt32(i + 1), mix.apps[id]?.gain ?? 1)
        }
    }

    func suspend() { whoprrr_mixer_suspend(mixer) }
    func fadeOut() { whoprrr_mixer_fade_out(mixer) }
    var fadedOut: Bool { whoprrr_mixer_is_faded_out(mixer) }

    func stop(reason: String, currentTrace: MixerTrace? = nil, currentGap: UInt64? = nil) {
        if let p = procID {
            AudioDeviceStop(aggregateID, p)
            AudioDeviceDestroyIOProcID(aggregateID, p)
            procID = nil
        }
        routing.close(reason: reason, trace: currentTrace ?? trace, gapStart: currentGap)
    }

    deinit {
        stop(reason: "chain disposed")
        whoprrr_mixer_destroy(mixer)
        scratchL.deallocate()
        scratchR.deallocate()
    }
}

/// System-wide EQ without a virtual driver: taps everything apps play, runs it through the EQ, renders it to the
/// real output device. Follows the default output and switches per-device profiles when it changes.
public final class OutputEQEngine: @unchecked Sendable {
    public enum SoundState: Equatable, Sendable {
        case off, starting, reconnecting(output: String, uid: String), running(output: String, uid: String), failed(String)
    }

    public enum State: Equatable, Sendable {
        case off
        case running(device: String, muted: Bool)
        case handsFree(muted: Bool)
        /// Not an error: nothing to do right now (virtual output, no device...).
        case unavailable(String)
        case failed(String)
    }

    private let system: AudioSystem
    private let lock = NSLock()
    private var settings = OutputEQSettings()
    private var chain: TapChain?
    private var sound: SoundSession?
    private var soundWatchdog: URL?
    private var measuresProcessedPeak = false
    private var soundMeter: DispatchSourceTimer?
    private var soundVolumeDevice: AudioObjectID?
    /// The effect plugins on the system output.
    public let rack = PluginRack()
    private var cancel: (@Sendable () -> Void)?
    private var meter: DispatchSourceTimer?
    private let work = DispatchQueue(label: "gg.tico.whopper.eq")
    private var mix = MixSettings()
    private var processMonitor: MixProcessMonitor?
    private var liveApps: [MixApp] = []
    private var callBypass = CallBypass(processIDs: [], names: [])
    private var handsFreeDevice: String?
    private var handsFreeHold: MuteHold?
    private func tapPlan(for mix: MixSettings) -> MixTapPlan {
        MixTapPlan(mix: mix, live: liveApps, bypassing: Set(callBypass.processIDs))
    }
    private var attemptedRoute: MixerRoute?
    private var appliedSettings: OutputEQSettings?
    private var fallback: MixerFallback?
    private var attemptedFallback: MixerFallback?
    private var failedApps = Set<String>()
    private var failedWhilePlaying = Set<String>()
    private var restartRequested = false
    private var pendingReconcile: DispatchWorkItem?
    private var fadeDeadline: DispatchTime?
    private var fadeCheck: DispatchWorkItem?
    private var rateDevice: AudioObjectID?
    private lazy var rateListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.outputChanged() }
    private lazy var soundVolumeListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        guard let sound = self?.sound else { return }
        sound.volumeBridge.synchronize(output: sound.output)
    }
    private var holds: [MuteHold] = []
    private var rejectedHolds: [String: Set<UInt32>] = [:]
    private var holdWindow: MixerHoldWindow?
    private var holdTimeout: DispatchWorkItem?
    private var gapStart: UInt64?
    private var readyDeadline: DispatchTime?
    private var currentTrace: MixerTrace?
    public var onState: (@Sendable (State) -> Void)?
    public var onSoundState: (@Sendable (SoundState) -> Void)?
    /// Called once real signal has been seen through the tap, proving the permission works.
    public var onPermissionVerified: (@Sendable () -> Void)?
    public var onProcessedLevel: (@Sendable (Float) -> Void)?
    public var onMixApps: (@Sendable ([MixApp]) -> Void)?
    public var onCallBypass: (@Sendable ([String]) -> Void)?
    public var onMixFailures: (@Sendable (Set<String>) -> Void)?

    public init(system: AudioSystem) { self.system = system }

    public func apply(_ s: OutputEQSettings, mix: MixSettings = MixSettings(), soundWatchdog: URL? = nil,
                      measuresProcessedPeak: Bool = false) {
        lock.lock()
        settings = s
        self.mix = mix
        self.soundWatchdog = soundWatchdog
        self.measuresProcessedPeak = measuresProcessedPeak
        lock.unlock()
        if s.enabled { observeIfNeeded() }
        work.async { [weak self] in
            guard let self else { return }
            let (settings, mix, measuresProcessedPeak) = self.configuration()
            if !settings.enabled {
                self.reconcile()
                return
            }
            if self.sound != nil { self.scheduleReconcile(); return }
            if self.requestedSound() != nil { self.reconcile(); return }
            // A fader gesture updates atomic targets immediately. Coalesce topology changes.
            self.chain?.setMeasuresOutputPeak(measuresProcessedPeak)
            self.chain?.updateGains(mix)
            self.protectNewProcesses(settings: settings, mix: mix)
            if self.chain == nil && self.attemptedRoute == nil { self.reconcile() }
            else if settings.targetUID != self.appliedSettings?.targetUID { self.outputChanged() }
            else { self.scheduleReconcile() }
        }
    }

    /// Rebuild capture after System Audio Recording is granted.
    public func restartCapture() {
        work.async { [weak self] in
            guard let self else { return }
            self.restartRequested = true
            self.reconcile()
        }
    }

    public func stop() {
        lock.lock(); cancel?(); cancel = nil; settings.enabled = false; soundWatchdog = nil; lock.unlock()
        work.sync { self.turnOff(reason: "engine stopped") }
    }

    private func configuration() -> (settings: OutputEQSettings, mix: MixSettings, measuresProcessedPeak: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (settings, mix, measuresProcessedPeak)
    }

    private func requestedSound() -> URL? {
        lock.lock(); defer { lock.unlock() }
        return soundWatchdog
    }

    private func observeIfNeeded() {
        lock.lock(); defer { lock.unlock() }
        guard cancel == nil else { return }
        cancel = system.observe { [weak self] in self?.work.async { self?.outputChanged() } }
    }

    private static func sampleRate(_ id: AudioObjectID) -> Double {
        let nominal = HAL.get(id, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0
        return nominal.isFinite && nominal > 0 ? nominal : 48000
    }

    private func outputChanged() {
        let (s, mix, _) = configuration()
        if s.enabled, s.permissionVerified, !mix.apps.isEmpty, let route = attemptedRoute, let c = chain,
           let uid = s.targetUID ?? system.defaultOutputUID(),
           let dev = system.devices().first(where: { $0.uid == uid && $0.hasOutput }),
           dev.transport != .virtual, dev.transport != .aggregate {
            let rate = Self.sampleRate(dev.objectID)
            if dev.isHandsFree(at: rate) { reconcile(); return }
            if uid != route.uid || dev.objectID != route.deviceID || rate != route.rate {
                let adjusted = tapPlan(for: mix).adjusted(by: mix)
                hold(adjusted, on: uid, trace: MixerTrace(device: dev.name, rate: rate, mix: mix))
                // Catch a default-output change before the existing unscoped chain can
                // send the new output's audio back to the old device.
                if uid != c.deviceUID, c.kind == "all outputs" { suspendRendering(c) }
            }
        }
        scheduleReconcile()
    }

    private func observeRate(on id: AudioObjectID?) {
        guard id != rateDevice else { return }
        var address = HAL.address(kAudioDevicePropertyNominalSampleRate)
        if let rateDevice { AudioObjectRemovePropertyListenerBlock(rateDevice, &address, work, rateListener) }
        rateDevice = nil
        if let id, AudioObjectAddPropertyListenerBlock(id, &address, work, rateListener) == noErr { rateDevice = id }
    }

    private func observeProcessesIfNeeded() {
        guard processMonitor == nil, #available(macOS 14.2, *) else { return }
        let monitor = MixProcessMonitor(queue: work) { [weak self] apps, bypass in
            guard let self else { return }
            self.liveApps = apps
            self.onMixApps?(apps)
            let started = Set(bypass.processIDs).subtracting(self.callBypass.processIDs)
            if self.callBypass != bypass {
                let previous = self.callBypass
                self.callBypass = bypass
                self.logCallChange(from: previous, to: bypass)
            }
            if !started.isEmpty {
                // Drop the shared mute as soon as input starts, even while the route rebuilds.
                self.chain?.excludeFromSharedTap(started)
                self.holds.removeAll { !$0.exclude(started) }
                if self.attemptedRoute != nil || self.handsFreeDevice != nil {
                    self.reconcile()
                    return
                }
            }
            let (settings, mix, _) = self.configuration()
            self.protectNewProcesses(settings: settings, mix: mix)
            self.scheduleReconcile()
        }
        processMonitor = monitor
        monitor.refresh()
    }

    private func logCallChange(from previous: CallBypass, to current: CallBypass) {
        let started = Set(current.processIDs).subtracting(previous.processIDs).sorted()
        let ended = Set(previous.processIDs).subtracting(current.processIDs).sorted()
        if !started.isEmpty {
            MixerTrace.logger.notice("call bypass started processes=\(String(describing: started), privacy: .public) route=direct")
        }
        if !ended.isEmpty {
            MixerTrace.logger.notice("call bypass ended processes=\(String(describing: ended), privacy: .public)")
        }
    }

    private func scheduleReconcile() {
        guard pendingReconcile == nil, configuration().settings.enabled else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingReconcile = nil
            self.reconcile()
        }
        pendingReconcile = item
        work.asyncAfter(deadline: .now() + .milliseconds(50), execute: item)
    }

    private func reportFailures(_ ids: Set<String>) {
        if ids != failedApps { failedApps = ids; onMixFailures?(ids) }
        failedWhilePlaying = Set(liveApps.filter { ids.contains($0.id) && $0.isPlaying }.map(\.id))
    }

    @discardableResult
    private func hold(_ adjusted: MixTapPlan, on uid: String, trace: MixerTrace) -> Bool {
        var covered = handsFreeHold.flatMap { $0.deviceUID == uid ? $0.processes : nil } ?? []
        for hold in holds where hold.deviceUID == uid { covered.formUnion(hold.processes) }
        let uncovered = Set(adjusted.apps.flatMap(\.processes)).subtracting(covered)
        guard !uncovered.isEmpty else { return true }
        guard #available(macOS 14.2, *) else { return false }
        let processes = uncovered.subtracting(rejectedHolds[uid] ?? [])
        guard !processes.isEmpty else { return false }
        if holdWindow == nil {
            let window = MixerHoldWindow(started: .now())
            holdWindow = window
            let item = DispatchWorkItem { [weak self] in self?.checkHolds(rendering: false) }
            holdTimeout = item
            work.asyncAfter(deadline: window.deadline, execute: item)
        }
        do {
            let held = try MuteHold(processes: processes.sorted(), deviceUID: uid)
            holds.append(held)
            trace.log(held.confirmed ? "hold" : "hold unconfirmed", reason: "mixer transition", kind: "this output only", gapStart: gapStart)
            return processes == uncovered
        } catch {
            rejectedHolds[uid, default: []].formUnion(processes)
            trace.log("hold failed", reason: "\(error)", kind: "this output only", gapStart: gapStart)
        }
        return false
    }

    private func checkHolds(rendering: Bool) {
        if rendering { handsFreeHold = nil }
        guard let window = holdWindow else { return }
        switch window.action(now: .now(), enabled: configuration().settings.enabled, rendering: rendering) {
        case .wait: return
        case .release: releaseHolds()
        case .expire:
            // A failed HAL route cannot provide gain control. Restore native playback after
            // the bounded hold and leave the mixer failure visible.
            currentTrace?.log("hold expired", reason: "no confirmed replacement", kind: "this output only", gapStart: gapStart)
            releaseHolds()
        }
    }

    private func releaseHolds() {
        holdTimeout?.cancel(); holdTimeout = nil
        holds.removeAll(); rejectedHolds.removeAll(); holdWindow = nil
    }

    @available(macOS 14.2, *)
    private func muteForHandsFree(_ adjusted: MixTapPlan, on uid: String, trace: MixerTrace) -> Bool {
        let desired = Set(adjusted.apps.flatMap(\.processes))
        if handsFreeHold?.deviceUID != uid { handsFreeHold = nil }
        if desired.isEmpty { handsFreeHold = nil; return true }
        if handsFreeHold?.processes == desired { return true }
        do {
            let hold = try MuteHold(processes: desired.sorted(), deviceUID: uid, tapOnly: true)
            guard hold.confirmed else { throw TapChain.BuildError.noRender }
            handsFreeHold = hold
            trace.log("hold", reason: "Bluetooth hands-free rate", kind: "mute only", gapStart: gapStart)
            return true
        } catch {
            if let hold = handsFreeHold, !hold.exclude(hold.processes.subtracting(desired)) { handsFreeHold = nil }
            trace.log("hold failed", reason: "\(error)", kind: "mute only", gapStart: gapStart)
            return false
        }
    }

    private func protectNewProcesses(settings: OutputEQSettings, mix: MixSettings) {
        guard settings.enabled, settings.permissionVerified, let c = chain, let route = attemptedRoute else { return }
        let live = tapPlan(for: mix).adjusted(by: mix)
        let unsafe = c.kind == "all outputs" ? live : route.unprotected(live, routedApps: c.appIDs, fallback: fallback, mix: mix)
        guard !unsafe.apps.isEmpty || (c.kind == "all outputs" && !mix.apps.isEmpty) else { return }
        // An old shared tap may still capture audio even with a HAL hold. Silence its
        // renderer before allowing a newly registered adjusted process into that tap.
        suspendRendering(c)
        let trace = MixerTrace(device: currentTrace?.device ?? "unknown", rate: c.sampleRate, mix: mix)
        hold(unsafe, on: c.deviceUID, trace: trace)
    }

    private func suspendRendering(_ c: TapChain) {
        if gapStart == nil { gapStart = DispatchTime.now().uptimeNanoseconds }
        c.suspend()
    }

    private func teardown(reason: String, keepRack: Bool = false, trace: MixerTrace? = nil) {
        fadeCheck?.cancel(); fadeCheck = nil; fadeDeadline = nil
        meter?.cancel(); meter = nil; readyDeadline = nil
        chain?.stop(reason: reason, currentTrace: trace, currentGap: gapStart)
        chain = nil
        appliedSettings = nil
        if !keepRack { rack.clear() }
    }

    private func turnOff(reason: String) {
        pendingReconcile?.cancel(); pendingReconcile = nil
        observeRate(on: nil)
        processMonitor?.stop(); processMonitor = nil
        liveApps = []; onMixApps?([])
        callBypass = CallBypass(processIDs: [], names: [])
        onCallBypass?([])
        handsFreeDevice = nil
        handsFreeHold = nil
        stopSound()
        teardown(reason: reason, trace: currentTrace)
        releaseHolds()
        attemptedRoute = nil; fallback = nil; attemptedFallback = nil; restartRequested = false
        gapStart = nil; currentTrace = nil
        reportFailures([]); onState?(.off)
    }

    private func fadeBeforeRebuild(_ c: TapChain) -> Bool {
        guard !c.suspended, !c.layoutFailed else { return false }
        if let deadline = fadeDeadline, c.fadedOut || DispatchTime.now() >= deadline { return false }
        if fadeDeadline == nil {
            c.fadeOut()
            fadeDeadline = .now() + .milliseconds(150)
        }
        if fadeCheck == nil {
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.fadeCheck = nil
                self.reconcile()
            }
            fadeCheck = item
            work.asyncAfter(deadline: .now() + .milliseconds(8), execute: item)
        }
        return true
    }

    private func reconcile(startTimedOut: Bool = false) {
        let (s, mix, measuresProcessedPeak) = configuration()
        guard s.enabled else { turnOff(reason: "equalizer disabled"); return }
        observeProcessesIfNeeded()
        if let watchdog = requestedSound() {
            onCallBypass?([])
            do {
                try runSound(s, mix: mix, watchdog: watchdog)
                return
            } catch { failSound(error) }
        } else { stopSound() }
        onCallBypass?(callBypass.names)
        let livePlan = tapPlan(for: mix)
        let adjusted = livePlan.adjusted(by: mix)

        let devices = system.devices()
        let uid = s.targetUID ?? system.defaultOutputUID()
        let dev = devices.first { $0.uid == uid && $0.hasOutput }
        guard let dev, dev.transport != .virtual, dev.transport != .aggregate else {
            observeRate(on: nil)
            handsFreeDevice = nil
            handsFreeHold = nil
            if let c = chain, c.muted, let trace = currentTrace {
                hold(adjusted, on: c.deviceUID, trace: trace)
            }
            let message = dev.map { "\($0.name) is a virtual device (eqMac?). Pick a real output, or quit eqMac." } ?? "No output device"
            if gapStart == nil, chain != nil { gapStart = DispatchTime.now().uptimeNanoseconds }
            teardown(reason: message, trace: currentTrace)
            attemptedRoute = nil; fallback = nil; attemptedFallback = nil
            reportFailures(Set(adjusted.apps.map(\.id)))
            onState?(.unavailable(message))
            return
        }

        observeRate(on: dev.objectID)
        let rate = Self.sampleRate(dev.objectID)
        if dev.isHandsFree(at: rate) {
            let trace = MixerTrace(device: dev.name, rate: rate, mix: mix)
            if handsFreeDevice != dev.uid {
                trace.log("bypass", reason: "Bluetooth hands-free rate", kind: "direct", gapStart: gapStart)
                handsFreeDevice = dev.uid
            }
            if let c = chain { suspendRendering(c) }
            let muted: Bool
            if s.permissionVerified, #available(macOS 14.2, *) {
                muted = muteForHandsFree(adjusted, on: dev.uid, trace: trace)
            } else { muted = adjusted.apps.isEmpty }
            // Keep any existing native mute in force if HAL rejects the replacement.
            if muted || chain?.muted != true || chain?.deviceUID != dev.uid {
                teardown(reason: "Bluetooth hands-free rate", trace: currentTrace)
                releaseHolds()
            }
            attemptedRoute = nil; fallback = nil; attemptedFallback = nil
            currentTrace = nil; gapStart = nil
            reportFailures(muted ? [] : Set(adjusted.apps.map(\.id)))
            onState?(.handsFree(muted: muted))
            return
        }
        handsFreeDevice = nil
        if handsFreeHold?.deviceUID != dev.uid { handsFreeHold = nil }
        if #available(macOS 14.2, *), let hold = handsFreeHold,
           !hold.exclude(hold.processes.subtracting(adjusted.apps.flatMap(\.processes))) {
            handsFreeHold = nil
        }
        // While a call is active, use the shared stream for apps that need no separate level.
        // Transient process objects during the IO restart then leave the call route alone.
        let callActive = !callBypass.processIDs.isEmpty
        var plan = s.permissionVerified ? (callActive ? adjusted : livePlan) : MixTapPlan(apps: [])
        if !callActive, let c = chain, let previous = attemptedRoute, s.permissionVerified, previous.verified,
           c.muted, c.renderedAt != 0, !c.suspended, !c.layoutFailed, !c.appIDs.isEmpty, fallback == nil,
           previous.uid == dev.uid, previous.deviceID == dev.objectID, previous.rate == rate {
            plan = plan.preservingTaps(from: previous.plan, mix: mix)
        }
        let route = MixerRoute(uid: dev.uid, deviceID: dev.objectID, rate: rate, verified: s.permissionVerified, scopedOnly: !mix.apps.isEmpty, plan: plan,
                               bypassedProcesses: callBypass.processIDs)
        let trace = MixerTrace(device: dev.name, rate: rate, mix: mix)
        let desiredFallback = MixerFallback(plan: plan, mix: mix)
        let newPlayback = liveApps.contains { $0.isPlaying && failedApps.contains($0.id) && !failedWhilePlaying.contains($0.id) }
        let fallbackChanged = (chain == nil || fallback != nil) && attemptedFallback != desiredFallback
        let retry = newPlayback || fallbackChanged
        let badLayout = chain?.layoutFailed == true
        let reason = startTimedOut ? "IO confirmation timed out" :
            route.rebuildReason(after: attemptedRoute, restart: restartRequested, retry: retry, layoutFailed: badLayout)
        if reason == nil, fadeDeadline == nil, chain?.suspended != true {
            if let c = chain, let old = appliedSettings {
                c.updateGains(mix)
                if old.profile(for: dev.uid) != s.profile(for: dev.uid) { c.processor.update(s.profile(for: dev.uid)) }
                if old.dynamics != s.dynamics { c.dynamics.update(s.dynamics) }
                if old.plugins != s.plugins { rack.apply(slots: s.plugins, sampleRate: rate) }
                appliedSettings = s
                currentTrace = trace
            }
            if let c = chain, c.muted, c.renderedAt != 0 { checkHolds(rendering: true) }
            failedWhilePlaying.formIntersection(liveApps.filter(\.isPlaying).map(\.id))
            return
        }

        let bypassChanged = attemptedRoute?.bypassedProcesses != route.bypassedProcesses
        if s.permissionVerified || chain?.muted == true {
            let held = hold(adjusted, on: dev.uid, trace: trace)
            if !bypassChanged, !held, let c = chain, let previous = attemptedRoute, c.renderedAt != 0, c.muted,
               c.deviceUID == dev.uid, previous.deviceID == dev.objectID, c.sampleRate == rate,
               fadeDeadline == nil, !c.suspended, !badLayout, !startTimedOut,
               previous.unprotected(adjusted, routedApps: c.appIDs, fallback: fallback, mix: mix).apps.isEmpty {
                // A failed hold must not force a healthy route to release its existing protection.
                restartRequested = false
                releaseHolds()
                reportFailures(failedApps)
                return
            }
            if let c = chain, c.muted, c.deviceUID != dev.uid, let oldTrace = currentTrace {
                hold(adjusted, on: c.deviceUID, trace: oldTrace)
            }
        }
        if !startTimedOut, !bypassChanged, let c = chain, fadeBeforeRebuild(c) { return }
        let buildReason = reason ?? "resume mixer routing"
        let canReduce = plan != desiredFallback.separate
        let path = MixerBuildPath(sameRoute: attemptedRoute == route, ioFailed: badLayout || startTimedOut,
                                  restart: restartRequested, usingFallback: fallback != nil, canReduce: canReduce)
        let ioError: TapChain.BuildError = startTimedOut ? .noRender : .mixLayout
        let fadeIn = chain != nil || !adjusted.apps.isEmpty
        let keepRack = chain?.sampleRate == rate && appliedSettings?.plugins == s.plugins
        if gapStart == nil { gapStart = DispatchTime.now().uptimeNanoseconds }
        teardown(reason: buildReason, keepRack: keepRack, trace: currentTrace)
        restartRequested = false
        attemptedRoute = route
        fallback = nil
        attemptedFallback = desiredFallback
        currentTrace = trace

        do {
            if !keepRack { rack.apply(slots: s.plugins, sampleRate: rate) }
            func start(plan: MixTapPlan, gain: Float = 1, reason: String) throws -> TapChain {
                let candidate = try TapChain(deviceUID: dev.uid, sampleRate: rate, muted: s.permissionVerified,
                                             renders: true, profile: s.profile(for: dev.uid), dynamics: s.dynamics,
                                             rack: rack, mix: mix, plan: plan, fadeIn: fadeIn, sharedGain: gain,
                                             trace: trace, reason: reason, gapStart: gapStart,
                                             measuresOutputPeak: measuresProcessedPeak, bypassedProcesses: route.bypassedProcesses)
                do { try candidate.start() }
                catch {
                    candidate.stop(reason: "IO start failed", currentGap: gapStart)
                    throw error
                }
                return candidate
            }

            func startFallback() throws -> TapChain {
                let c = try start(plan: desiredFallback.separate, gain: desiredFallback.sharedGain,
                                  reason: "safe fallback after \(buildReason)")
                fallback = desiredFallback
                return c
            }

            let c: TapChain
            switch path {
            case .full:
                do { c = try start(plan: plan, reason: buildReason) }
                catch {
                    guard canReduce else { throw error }
                    c = try startFallback()
                }
            case .fallback: c = try startFallback()
            case .exhausted: throw ioError
            }
            var failures = c.failedApps
            if !s.permissionVerified { failures.formUnion(adjusted.apps.map(\.id)) }
            if fallback != nil { failures.formUnion(plan.apps.map(\.id)) }
            chain = c
            appliedSettings = s
            reportFailures(failures)
            readyDeadline = .now() + .milliseconds(1500)
            startMeter()
        } catch {
            rack.clear()
            releaseHolds()
            reportFailures(Set(plan.apps.map(\.id)).union(adjusted.apps.map(\.id)))
            onState?(.failed("\(error)"))
        }
    }

    private func runSound(_ settings: OutputEQSettings, mix: MixSettings, watchdog: URL) throws {
        if let sound {
            guard sound.settings.targetUID == settings.targetUID else { throw SoundSession.Problem.changedOutput }
            try refreshSoundRenderer(sound, checkDevices: true)
            observeRate(on: sound.output.objectID)
            try sound.update(settings, gains: mix.soundGains(for: liveApps))
            return
        }
        onSoundState?(.starting)
        teardown(reason: "switch to Whoprrr Sound", trace: currentTrace)
        releaseHolds()
        handsFreeHold = nil
        attemptedRoute = nil; fallback = nil; attemptedFallback = nil; restartRequested = false
        gapStart = nil; currentTrace = nil
        let session = try SoundSession(settings: settings, mix: mix, apps: liveApps, rack: rack, watchdog: watchdog)
        sound = session
        let volumeDevice = session.volumeBridge.deviceID
        var volumeProperty = HAL.address(SoundVolumeBridge.selector)
        if AudioObjectAddPropertyListenerBlock(volumeDevice, &volumeProperty, work, soundVolumeListener) == noErr {
            soundVolumeDevice = volumeDevice
        }
        observeRate(on: session.output.objectID)
        reportFailures([])
        onState?(.running(device: session.output.name, muted: true))
        onSoundState?(.running(output: session.output.name, uid: session.output.uid))
        let timer = DispatchSource.makeTimerSource(queue: work)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(30))
        timer.setEventHandler { [weak self] in
            guard let self, let sound = self.sound else { return }
            do {
                try self.refreshSoundRenderer(sound)
                self.observeRate(on: sound.output.objectID)
                sound.volumeBridge.synchronize(output: sound.output)
            } catch {
                self.failSound(error)
                self.reconcile()
            }
        }
        timer.resume()
        soundMeter = timer
    }

    private func refreshSoundRenderer(_ sound: SoundSession, checkDevices: Bool = false) throws {
        let recovered = try sound.ensureHealthy(checkDevices: checkDevices) {
            onSoundState?(.reconnecting(output: sound.output.name, uid: sound.output.uid))
        }
        if recovered { onSoundState?(.running(output: sound.output.name, uid: sound.output.uid)) }
    }

    private func stopSound() {
        guard let sound else { return }
        soundMeter?.cancel(); soundMeter = nil
        if let soundVolumeDevice {
            var property = HAL.address(SoundVolumeBridge.selector)
            AudioObjectRemovePropertyListenerBlock(soundVolumeDevice, &property, work, soundVolumeListener)
            self.soundVolumeDevice = nil
        }
        sound.stop()
        self.sound = nil
        rack.clear()
        onSoundState?(.off)
    }

    private func failSound(_ error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        MixerTrace.logger.error("Sound stopped: \(message, privacy: .public)")
        lock.lock(); soundWatchdog = nil; lock.unlock()
        stopSound()
        rack.clear()
        onSoundState?(.failed(message))
    }

    private func startMeter() {
        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(50))
        var ticks = 0
        var saidIdle = false
        t.setEventHandler { [weak self] in
            guard let self, let c = self.chain else { return }
            if c.layoutFailed { self.reconcile(); return }
            if let deadline = self.readyDeadline {
                let mix = self.configuration().mix
                let adjusted = Set(self.tapPlan(for: mix).adjusted(by: mix).apps.map(\.id))
                switch MixerReadiness(rendered: c.renderedAt != 0 && !c.suspended && self.fadeDeadline == nil,
                                      deadlinePassed: .now() >= deadline,
                                      adjustedAppPlaying: self.liveApps.contains { $0.isPlaying && adjusted.contains($0.id) }) {
                case .ready:
                    self.currentTrace?.log("rendering", reason: "first IO", kind: c.kind, gapStart: self.gapStart, at: c.renderedAt)
                    self.gapStart = nil
                    self.readyDeadline = nil
                    if c.muted { self.checkHolds(rendering: true) }
                    self.onState?(.running(device: self.currentTrace?.device ?? "unknown", muted: c.muted))
                case .wait: break
                case .idle:
                    // Keep the route and keep looking; a turned-down app that starts now gets a fresh deadline.
                    self.readyDeadline = .now() + .milliseconds(1500)
                    if !saidIdle {
                        saidIdle = true
                        self.currentTrace?.log("idle", reason: "nothing to play yet", kind: c.kind, gapStart: self.gapStart)
                        self.onState?(.running(device: self.currentTrace?.device ?? "unknown", muted: c.muted))
                    }
                case .failed:
                    self.reconcile(startTimedOut: true)
                    return
                }
            }
            ticks += 1
            guard ticks % 8 == 0 else { return }
            let configuration = self.configuration()
            if configuration.measuresProcessedPeak { self.onProcessedLevel?(c.takeOutputPeak()) }
            guard !configuration.settings.permissionVerified, c.takeInputPeak() > 0.0003 else { return }
            self.lock.lock()
            let verifiedNow = self.settings.enabled && !self.settings.permissionVerified
            if verifiedNow { self.settings.permissionVerified = true }
            self.lock.unlock()
            if verifiedNow {
                self.onPermissionVerified?()
                self.reconcile()
            }
        }
        t.resume(); meter = t
    }

}

/// Read-only: taps system audio without muting or playing anything and reports the peak level.
/// Used to prove the System Audio Recording permission works.
public enum TapProbe {
    public static func peak(onDeviceUID uid: String, seconds: Double) -> (peak: Float, error: String?) {
        guard let dev = HAL.device(uid: uid) else { return (0, "device not found") }
        let rate: Double = HAL.get(dev.objectID, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 48000
        do {
            let trace = MixerTrace(device: dev.name, rate: rate, mix: MixSettings())
            let c = try TapChain(deviceUID: uid, sampleRate: rate, muted: false, renders: false,
                                 profile: .flat, trace: trace, reason: "permission probe", gapStart: nil)
            try c.start()
            var best: Float = 0
            let end = Date().addingTimeInterval(seconds)
            while Date() < end { Thread.sleep(forTimeInterval: 0.1); best = max(best, c.takeInputPeak()) }
            c.stop(reason: "permission probe finished")
            return (best, nil)
        } catch { return (0, "\(error)") }
    }
}
