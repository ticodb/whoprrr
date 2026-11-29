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
    private let routing: TapRouting
    private let mixer: OpaquePointer
    var failedApps: Set<String> { routing.failedApps }
    var appIDs: [String] { routing.appIDs }
    var kind: String { routing.kind }
    var renderedAt: UInt64 { whoprrr_mixer_first_render(mixer) }
    var suspended: Bool { whoprrr_mixer_is_suspended(mixer) }
    private var didRender = false // IO thread only
    private let trace: MixerTrace
    private let sharedGain: Float
    var layoutFailed: Bool { whoprrr_mixer_layout_failed(mixer) }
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
         fadeIn: Bool = false, sharedGain: Float = 1, standby: Bool = false,
         trace: MixerTrace, reason: String, gapStart: UInt64?) throws {
        guard #available(macOS 14.2, *) else { throw BuildError.unsupportedOS }
        self.deviceUID = deviceUID; self.muted = muted; self.renders = renders; self.sampleRate = sampleRate; self.rack = rack
        self.trace = trace; self.sharedGain = sharedGain
        processor = EQProcessor(sampleRate: sampleRate)
        processor.update(profile)
        self.dynamics = StereoDynamics(sampleRate: sampleRate); self.dynamics.update(dynamics)

        routing = try TapRouting(deviceUID: deviceUID, muted: muted, plan: plan, mix: mix,
                                 trace: trace, reason: reason, gapStart: gapStart)
        let rampFrames = UInt32(max(1, sampleRate * 0.020))
        let streams = routing.streams
        guard let mixer = whoprrr_mixer_create(streams, UInt32(streams.count), routing.inputBufferCount, rampFrames, fadeIn) else {
            routing.close(reason: "mixer allocation failed", trace: trace, gapStart: gapStart)
            throw BuildError.mixerMemory
        }
        self.mixer = mixer
        whoprrr_mixer_set_standby(mixer, standby)
        scratchL = .allocate(capacity: capacity); scratchR = .allocate(capacity: capacity)
    }

    func start() throws {
        let aggID = routing.aggregateID
        var st: OSStatus
        var pidProc: AudioDeviceIOProcID?
        st = AudioDeviceCreateIOProcIDWithBlock(&pidProc, aggID, nil) { [unowned self] _, inData, _, outData, _ in self.io(inData, outData) }
        guard st == noErr, let pidProc else { throw BuildError.start(st) }
        procID = pidProc
        st = AudioDeviceStart(aggID, pidProc)
        guard st == noErr else { throw BuildError.start(st) }
    }

    /// Real-time callback: tap stream in, EQ, device stream out.
    private func io(_ inData: UnsafePointer<AudioBufferList>, _ outData: UnsafeMutablePointer<AudioBufferList>) {
        let outs = UnsafeMutableAudioBufferListPointer(outData)
        let frames = Int(whoprrr_mixer_sum(mixer, inData, scratchL, scratchR, UInt32(capacity)))
        let hasInput = whoprrr_mixer_measure(mixer, scratchL, scratchR, UInt32(frames))

        // A route standing by leaves the processors and the shared plugin rack to the one still playing.
        let waiting = whoprrr_mixer_is_standby(mixer)
        // IO cycles never overlap, so reaching here in standby means the last rendering cycle is over.
        if waiting { whoprrr_mixer_note_parked(mixer) }
        if renders, !waiting, frames > 0 {
            processor.process(left: scratchL, right: scratchR, frames: frames)
            rack.process(left: scratchL, right: scratchR, frames: frames)
            dynamics.process(left: scratchL, right: scratchR, frames: frames)
            whoprrr_mixer_finish(mixer, scratchL, scratchR, UInt32(frames))
            // Apply the fallback ceiling after effects, including compressor makeup gain.
            if sharedGain < 1 {
                for i in 0..<frames { scratchL[i] *= sharedGain; scratchR[i] *= sharedGain }
            }
            if hasInput { whoprrr_mixer_measure_output(mixer, scratchL, scratchR, UInt32(frames)) }
        }

        // Before permission is verified, observe the tap while macOS plays the original.
        let audible = renders && muted && !waiting && !suspended && !layoutFailed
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
        if !didRender, outputChannels == 3, !layoutFailed, !suspended {
            didRender = true
            whoprrr_mixer_note_render(mixer, DispatchTime.now().uptimeNanoseconds)
        }
    }

    func takeInputPeak() -> Float { whoprrr_mixer_take_peak(mixer) }
    func takeOutputPeak() -> Float { whoprrr_mixer_take_output_peak(mixer) }

    func updateGains(_ mix: MixSettings) {
        for (i, id) in routing.appIDs.enumerated() {
            whoprrr_mixer_set_gain(mixer, UInt32(i + 1), mix.apps[id]?.gain ?? 1)
        }
    }

    func suspend() { whoprrr_mixer_suspend(mixer) }
    /// Plays again after a suspension, fading in.
    func resume() { whoprrr_mixer_resume(mixer) }
    func canRetarget(_ plan: MixTapPlan) -> Bool { routing.canRetarget(plan) }

    /// Changes the processes the running route captures. A process gaining a tap of its own is for a moment also
    /// in the shared stream, so the route is silent while that happens. If the change fails it stays silent,
    /// and the caller rebuilds.
    func retarget(_ plan: MixTapPlan) -> Bool {
        let silence = routing.gains(plan) || suspended
        if silence { suspend() }
        guard routing.retarget(plan) else { suspend(); return false }
        if silence {
            usleep(30_000) // let cycles captured before the change drain
            resume()
        }
        return true
    }
    func activate() { whoprrr_mixer_set_standby(mixer, false) }
    func park() { whoprrr_mixer_set_standby(mixer, true) }
    var parked: Bool { whoprrr_mixer_is_parked(mixer) }
    func fadeOut() { whoprrr_mixer_fade_out(mixer) }
    var fadedOut: Bool { whoprrr_mixer_is_faded_out(mixer) }

    /// No more IO callbacks once this returns. The taps stay until `stop`.
    func halt() {
        if let p = procID {
            AudioDeviceStop(aggregateID, p)
            AudioDeviceDestroyIOProcID(aggregateID, p)
            procID = nil
        }
    }

    func stop(reason: String, currentTrace: MixerTrace? = nil, currentGap: UInt64? = nil) {
        halt()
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
    public enum State: Equatable, Sendable {
        case off
        case running(device: String, muted: Bool)
        /// Not an error: nothing to do right now (virtual output, no device...).
        case unavailable(String)
        case failed(String)
    }

    private let system: AudioSystem
    private let lock = NSLock()
    private var settings = OutputEQSettings()
    private var chain: TapChain?
    /// The effect plugins on the system output.
    public let rack = PluginRack()
    private var cancel: (@Sendable () -> Void)?
    private var meter: DispatchSourceTimer?
    private let work = DispatchQueue(label: "gg.tico.whopper.eq")
    /// Builds a replacement route and disposes of the old one, so `work` stays free to protect new processes.
    private let builder = DispatchQueue(label: "gg.tico.whopper.eq.handover", qos: .userInitiated)
    private var pendingSwap: (id: UUID, route: MixerRoute, trace: MixerTrace)?
    private var refusedSwap: MixerRoute?
    private var mix = MixSettings()
    private var processMonitor: MixProcessMonitor?
    private var liveApps: [MixApp] = []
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
    private var holds: [MuteHold] = []
    private var heldProcesses: [String: Set<UInt32>] = [:]
    private var rejectedHolds: [String: Set<UInt32>] = [:]
    private var holdWindow: MixerHoldWindow?
    private var holdTimeout: DispatchWorkItem?
    private var gapStart: UInt64?
    private var readyDeadline: DispatchTime?
    private var currentTrace: MixerTrace?
    public var onState: (@Sendable (State) -> Void)?
    /// Called once real signal has been seen through the tap, proving the permission works.
    public var onPermissionVerified: (@Sendable () -> Void)?
    public var onLevel: (@Sendable (Float) -> Void)?
    public var onProcessedLevel: (@Sendable (Float) -> Void)?
    public var onMixApps: (@Sendable ([MixApp]) -> Void)?
    public var onMixFailures: (@Sendable (Set<String>) -> Void)?

    public init(system: AudioSystem) { self.system = system }

    public func apply(_ s: OutputEQSettings, mix: MixSettings = MixSettings()) {
        lock.lock(); settings = s; self.mix = mix; lock.unlock()
        if s.enabled { observeIfNeeded() }
        work.async { [weak self] in
            guard let self else { return }
            let (settings, mix) = self.configuration()
            if !settings.enabled {
                self.reconcile()
                return
            }
            // A fader gesture updates atomic targets immediately. Coalesce topology changes.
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
        lock.lock(); cancel?(); cancel = nil; settings.enabled = false; lock.unlock()
        work.sync { self.turnOff(reason: "engine stopped") }
    }

    private func configuration() -> (OutputEQSettings, MixSettings) {
        lock.lock(); defer { lock.unlock() }
        return (settings, mix)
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
        let (s, mix) = configuration()
        if s.enabled, s.permissionVerified, !mix.apps.isEmpty, let route = attemptedRoute, let c = chain,
           let uid = s.targetUID ?? system.defaultOutputUID(),
           let dev = system.devices().first(where: { $0.uid == uid && $0.hasOutput }),
           dev.transport != .virtual, dev.transport != .aggregate {
            let rate = Self.sampleRate(dev.objectID)
            if uid != route.uid || dev.objectID != route.deviceID || rate != route.rate {
                let adjusted = MixTapPlan(mix: mix, live: liveApps).adjusted(by: mix)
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
        let monitor = MixProcessMonitor(queue: work) { [weak self] apps in
            guard let self else { return }
            self.liveApps = apps
            self.onMixApps?(apps)
            let (settings, mix) = self.configuration()
            self.protectNewProcesses(settings: settings, mix: mix)
            self.scheduleReconcile()
        }
        processMonitor = monitor
        monitor.refresh()
    }

    private func scheduleReconcile() {
        guard pendingReconcile == nil, configuration().0.enabled else { return }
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
        let uncovered = Set(adjusted.apps.flatMap(\.processes)).subtracting(heldProcesses[uid] ?? [])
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
            heldProcesses[uid, default: []].formUnion(processes)
            trace.log(held.confirmed ? "hold" : "hold unconfirmed", reason: "mixer transition", kind: "this output only", gapStart: gapStart)
        } catch {
            rejectedHolds[uid, default: []].formUnion(processes)
            trace.log("hold failed", reason: "\(error)", kind: "this output only", gapStart: gapStart)
        }
        return heldProcesses[uid]?.isSuperset(of: uncovered) == true
    }

    private func checkHolds(rendering: Bool) {
        guard let window = holdWindow else { return }
        switch window.action(now: .now(), enabled: configuration().0.enabled, rendering: rendering) {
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
        holds.removeAll(); heldProcesses.removeAll(); rejectedHolds.removeAll(); holdWindow = nil
    }

    private func protectNewProcesses(settings: OutputEQSettings, mix: MixSettings) {
        guard settings.enabled, settings.permissionVerified, let c = chain, let route = attemptedRoute else { return }
        // A turned-down app that already has a tap takes its new processes straight into it.
        let everything = MixTapPlan(mix: mix, live: liveApps)
        if canRetarget(c, to: everything, settings: settings), everything != route.plan,
           !route.unprotected(everything.adjusted(by: mix), routedApps: c.appIDs, fallback: nil, mix: mix).apps.isEmpty,
           retarget(c, to: everything) {
            return
        }
        guard let route = attemptedRoute else { return }
        let live = everything.adjusted(by: mix)
        let unsafe = c.kind == "all outputs" ? live : route.unprotected(live, routedApps: c.appIDs, fallback: fallback, mix: mix)
        guard !unsafe.apps.isEmpty || (c.kind == "all outputs" && !mix.apps.isEmpty) else { return }
        // An old shared tap may still capture audio even with a HAL hold. Silence its
        // renderer before allowing a newly registered adjusted process into that tap.
        suspendRendering(c)
        let trace = MixerTrace(device: currentTrace?.device ?? "unknown", rate: c.sampleRate, mix: mix)
        hold(unsafe, on: c.deviceUID, trace: trace)
    }

    private func canRetarget(_ c: TapChain, to plan: MixTapPlan, settings: OutputEQSettings) -> Bool {
        settings.permissionVerified && c.muted && !c.suspended && !c.layoutFailed && fallback == nil
            && fadeDeadline == nil && c.canRetarget(plan)
    }

    private func retarget(_ c: TapChain, to plan: MixTapPlan) -> Bool {
        guard let previous = attemptedRoute, c.retarget(plan) else { return false }
        attemptedRoute = previous.with(plan: plan)
        pendingSwap = nil
        return true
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

    /// Make before break. Only the app list changed on a healthy route that already covers every turned-down
    /// process, so the old route can keep playing until the new one is reading its taps.
    private func canSwap(to route: MixerRoute, adjusted: MixTapPlan, settings: OutputEQSettings, mix: MixSettings) -> Bool {
        guard let c = chain, let previous = attemptedRoute, route != refusedSwap else { return false }
        return settings.permissionVerified && c.muted && !c.suspended && !c.layoutFailed
            && c.renderedAt != 0 && readyDeadline == nil && fadeDeadline == nil && fallback == nil
            && c.kind == "this output only" && previous.differsOnlyInApps(from: route)
            && appliedSettings?.plugins == settings.plugins
            && previous.unprotected(adjusted, routedApps: c.appIDs, fallback: nil, mix: mix).apps.isEmpty
            // With nothing playing there is no gap to hide, and the replacement might never get an IO cycle.
            && liveApps.contains { $0.isPlaying }
    }

    private func startSwap(to route: MixerRoute, settings s: OutputEQSettings, mix: MixSettings, trace: MixerTrace) {
        let id = UUID(), rack = rack
        pendingSwap = (id, route, trace)
        builder.async { [weak self] in
            var candidate: TapChain?
            do {
                let next = try TapChain(deviceUID: route.uid, sampleRate: route.rate, muted: true, renders: true,
                                        profile: s.profile(for: route.uid), dynamics: s.dynamics, rack: rack, mix: mix,
                                        plan: route.plan, fadeIn: true, standby: true, trace: trace,
                                        reason: "hand-over", gapStart: nil)
                try next.start()
                let end = DispatchTime.now() + .milliseconds(800)
                while next.renderedAt == 0, !next.layoutFailed, DispatchTime.now() < end { usleep(2000) }
                candidate = next
            } catch {
                trace.log("hand-over failed", reason: "\(error)", kind: "this output only", gapStart: nil)
            }
            self?.work.async { [weak self] in self?.finishSwap(id, candidate) }
        }
    }

    private func finishSwap(_ id: UUID, _ candidate: TapChain?) {
        guard let pending = pendingSwap, pending.id == id else { retire(candidate, reason: "hand-over cancelled"); return }
        pendingSwap = nil
        let (s, mix) = configuration()
        // The world may have moved while the replacement was being built: then it is stale.
        guard s.enabled, let old = chain, !old.suspended, !old.layoutFailed,
              MixTapPlan(mix: mix, live: liveApps) == pending.route.plan,
              (s.targetUID ?? system.defaultOutputUID()) == pending.route.uid,
              appliedSettings?.plugins == s.plugins, !mix.apps.isEmpty == pending.route.scopedOnly else {
            retire(candidate, reason: "hand-over out of date")
            reconcile()
            return
        }
        guard let next = candidate, next.renderedAt != 0, !next.layoutFailed else {
            refusedSwap = pending.route
            retire(candidate, reason: "hand-over never rendered")
            reconcile()
            return
        }
        next.processor.update(s.profile(for: pending.route.uid))
        next.dynamics.update(s.dynamics)
        next.updateGains(mix)
        let started = DispatchTime.now().uptimeNanoseconds
        old.fadeOut()
        let end = DispatchTime.now() + .milliseconds(100)
        while !old.fadedOut, DispatchTime.now() < end { usleep(1000) }
        // Waiting for one quiet cycle is far quicker than stopping the old device.
        old.park()
        while !old.parked, DispatchTime.now() < end { usleep(1000) }
        if !old.parked { old.halt() }
        next.activate()
        chain = next
        attemptedRoute = pending.route
        attemptedFallback = MixerFallback(plan: pending.route.plan, mix: mix)
        appliedSettings = s
        currentTrace = pending.trace
        pending.trace.log("swapped", reason: "audio processes changed", kind: next.kind, gapStart: started)
        retire(old, reason: "replaced")
        releaseHolds()
        reportFailures(next.failedApps)
    }

    private func retire(_ old: TapChain?, reason: String) {
        guard let old else { return }
        builder.async { old.stop(reason: reason) }
    }

    private func turnOff(reason: String) {
        pendingSwap = nil; refusedSwap = nil
        pendingReconcile?.cancel(); pendingReconcile = nil
        observeRate(on: nil)
        processMonitor?.stop(); processMonitor = nil
        liveApps = []; onMixApps?([])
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
        let (s, mix) = configuration()
        guard s.enabled else { turnOff(reason: "equalizer disabled"); return }
        observeProcessesIfNeeded()
        let livePlan = MixTapPlan(mix: mix, live: liveApps)
        let adjusted = livePlan.adjusted(by: mix)

        let devices = system.devices()
        let uid = s.targetUID ?? system.defaultOutputUID()
        let dev = devices.first { $0.uid == uid && $0.hasOutput }
        guard let dev, dev.transport != .virtual, dev.transport != .aggregate else {
            observeRate(on: nil)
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
        let plan = s.permissionVerified ? livePlan : MixTapPlan(apps: [])
        let route = MixerRoute(uid: dev.uid, deviceID: dev.objectID, rate: rate, verified: s.permissionVerified, scopedOnly: !mix.apps.isEmpty, plan: plan)
        // Processes moving within apps that already have taps need no new route.
        if let c = chain, let previous = attemptedRoute, previous.differsOnlyInApps(from: route), !startTimedOut,
           !restartRequested, appliedSettings?.plugins == s.plugins, canRetarget(c, to: plan, settings: s) {
            if !retarget(c, to: plan) { restartRequested = true }
        }
        let trace = MixerTrace(device: dev.name, rate: rate, mix: mix)
        let desiredFallback = MixerFallback(plan: plan, mix: mix)
        let newPlayback = liveApps.contains { $0.isPlaying && failedApps.contains($0.id) && !failedWhilePlaying.contains($0.id) }
        let fallbackChanged = (chain == nil || fallback != nil) && attemptedFallback != desiredFallback
        let retry = newPlayback || fallbackChanged
        let badLayout = chain?.layoutFailed == true
        // `attemptedRoute` now matches when the running route was retargeted.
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

        if reason == "audio processes changed", canSwap(to: route, adjusted: adjusted, settings: s, mix: mix) {
            if pendingSwap == nil { startSwap(to: route, settings: s, mix: mix, trace: trace) }
            return
        }
        // Anything else is done the ordinary way, and a replacement still being built is dropped.
        pendingSwap = nil

        if s.permissionVerified || chain?.muted == true {
            let held = hold(adjusted, on: dev.uid, trace: trace)
            if !held, let c = chain, let previous = attemptedRoute, c.renderedAt != 0, c.muted,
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
        if !startTimedOut, let c = chain, fadeBeforeRebuild(c) { return }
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
                                             trace: trace, reason: reason, gapStart: gapStart)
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
            reportFailures(Set(plan.apps.map(\.id)).union(adjusted.apps.map(\.id)))
            onState?(.failed("\(error)"))
        }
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
                let mix = self.configuration().1
                switch MixerReadiness(rendered: c.renderedAt != 0 && !c.suspended && self.fadeDeadline == nil,
                                      deadlinePassed: .now() >= deadline,
                                      adjustedAppPlaying: self.liveApps.contains { $0.isPlaying && mix.apps[$0.id] != nil }) {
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
            let peak = c.takeInputPeak()
            self.onLevel?(peak)
            self.onProcessedLevel?(c.takeOutputPeak())
            self.lock.lock()
            let verifiedNow = self.settings.enabled && !self.settings.permissionVerified && peak > 0.0003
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
