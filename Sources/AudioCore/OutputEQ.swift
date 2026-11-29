import Foundation
import CoreAudio
import AudioToolbox
import AppKit
import WhopperKit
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
    private let renderer: Renderer
    private var mixer: OpaquePointer { renderer.mixer }
    var failedApps: Set<String> { routing.failedApps }
    var effectivePlan: MixTapPlan { routing.effectivePlan }
    var kind: String { routing.kind }
    var renderedAt: UInt64 { whoprrr_mixer_first_render(mixer) }
    var suspended: Bool { whoprrr_mixer_is_suspended(mixer) }
    private let trace: MixerTrace
    var layoutFailed: Bool { whoprrr_mixer_layout_failed(mixer) }
    private var aggregateID: AudioObjectID { routing.aggregateID }
    private var procID: AudioDeviceIOProcID?
    private var ioStopped = true
    var processor: EQProcessor { renderer.processor }
    var dynamics: StereoDynamics { renderer.dynamics }
    let sampleRate: Double
    let deviceUID: String
    let muted: Bool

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
        self.deviceUID = deviceUID
        self.muted = muted
        self.sampleRate = sampleRate
        self.trace = trace
        routing = try TapRouting(deviceUID: deviceUID, muted: muted, plan: plan, mix: mix,
                                 trace: trace, reason: reason, gapStart: gapStart)
        let rampFrames = UInt32(max(1, sampleRate * 0.020))
        let streams = routing.streams
        guard let mixer = whoprrr_mixer_create(streams, UInt32(streams.count), routing.inputBufferCount, rampFrames, fadeIn) else {
            routing.close(reason: "mixer allocation failed", trace: trace, gapStart: gapStart)
            throw BuildError.mixerMemory
        }
        renderer = Renderer(mixer: mixer, sampleRate: sampleRate, muted: muted, renders: renders,
                            profile: profile, settings: dynamics, rack: rack, sharedGain: sharedGain)
        whoprrr_mixer_set_standby(mixer, standby)
    }

    func start() throws {
        let aggID = routing.aggregateID
        var st: OSStatus
        var pidProc: AudioDeviceIOProcID?
        let renderer = renderer
        st = AudioDeviceCreateIOProcIDWithBlock(&pidProc, aggID, nil) { _, inData, _, outData, _ in
            renderer.io(inData, outData)
        }
        guard st == noErr, let pidProc else { throw BuildError.start(st) }
        procID = pidProc
        // A failed start may still require cleanup.
        ioStopped = false
        st = AudioDeviceStart(aggID, pidProc)
        guard st == noErr else { throw BuildError.start(st) }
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
    func activate() { whoprrr_mixer_set_standby(mixer, false) }
    func park() { whoprrr_mixer_set_standby(mixer, true) }
    var parked: Bool { whoprrr_mixer_is_parked(mixer) }
    func fadeOut() { whoprrr_mixer_fade_out(mixer) }
    var fadedOut: Bool { whoprrr_mixer_is_faded_out(mixer) }
    var lastActiveRender: UInt64 { whoprrr_mixer_last_render(mixer, true, false) }
    var lastSignal: UInt64 { whoprrr_mixer_last_render(mixer, false, true) }
    var lastActiveSignal: UInt64 { whoprrr_mixer_last_render(mixer, true, true) }

    func hasFreshIO(active: Bool = true) -> Bool {
        let time = whoprrr_mixer_last_render(mixer, active, false)
        return MixerIOHealth.fresh(time) && !layoutFailed
    }

    /// A stopped or destroyed IO proc can no longer access the plugin rack.
    func halt() -> Bool {
        guard let p = procID else { return true }
        if !ioStopped { ioStopped = AudioDeviceStop(aggregateID, p) == noErr }
        if AudioDeviceDestroyIOProcID(aggregateID, p) == noErr || HAL.objectIsGone(aggregateID) {
            ioStopped = true
            procID = nil
        }
        return ioStopped
    }

    @discardableResult
    func stop(reason: String, currentTrace: MixerTrace? = nil, currentGap: UInt64? = nil) -> Bool {
        suspend()
        if !halt() {
            (currentTrace ?? trace).log("IO stop unconfirmed", reason: reason, kind: kind, gapStart: currentGap)
        }
        let closed = routing.close(reason: reason, trace: currentTrace ?? trace, gapStart: currentGap)
        if aggregateID == 0 {
            procID = nil
            ioStopped = true
        }
        return closed
    }

    deinit { stop(reason: "chain disposed") }

    /// HAL owns this callback state until it confirms the IO proc is gone.
    private final class Renderer {
        let mixer: OpaquePointer
        let processor: EQProcessor
        let dynamics: StereoDynamics
        let rack: PluginRack
        private let muted: Bool
        private let renders: Bool
        private let sharedGain: Float
        private let scratchL: UnsafeMutablePointer<Float>, scratchR: UnsafeMutablePointer<Float>
        private let capacity = 32768

        init(mixer: OpaquePointer, sampleRate: Double, muted: Bool, renders: Bool, profile: EQProfile,
             settings: OutputDynamicsSettings, rack: PluginRack, sharedGain: Float) {
            self.mixer = mixer
            self.muted = muted
            self.renders = renders
            self.rack = rack
            self.sharedGain = sharedGain
            processor = EQProcessor(sampleRate: sampleRate)
            processor.update(profile)
            dynamics = StereoDynamics(sampleRate: sampleRate)
            dynamics.update(settings)
            scratchL = .allocate(capacity: capacity)
            scratchR = .allocate(capacity: capacity)
        }

        /// Real-time callback: tap stream in, EQ, device stream out.
        func io(_ inData: UnsafePointer<AudioBufferList>, _ outData: UnsafeMutablePointer<AudioBufferList>) {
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
            let audible = renders && muted && !waiting && !whoprrr_mixer_is_suspended(mixer) && !whoprrr_mixer_layout_failed(mixer)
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
            if outputChannels == 3, frames > 0, !whoprrr_mixer_layout_failed(mixer) {
                whoprrr_mixer_note_render(mixer, DispatchTime.now().uptimeNanoseconds, !waiting && !whoprrr_mixer_is_suspended(mixer), hasInput)
            }
        }

        deinit {
            whoprrr_mixer_destroy(mixer)
            scratchL.deallocate()
            scratchR.deallocate()
        }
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
    private var enableGeneration: UInt64 = 0
    private var chain: TapChain?
    /// The effect plugins on the system output.
    public let rack = PluginRack()
    private var cancel: (@Sendable () -> Void)?
    private var meter: DispatchSourceTimer?
    private let work = DispatchQueue(label: "gg.tico.whopper.eq")
    private let workKey = DispatchSpecificKey<Bool>()
    /// Prepares HAL objects off the control queue. Only `work` can start a route.
    private let builder = DispatchQueue(label: "gg.tico.whopper.eq.handover", qos: .userInitiated)
    private final class Swap {
        enum Phase { case building, warming, fading, parking, active(since: UInt64), cancelling }
        let token = MixerBuildCancellation()
        let route: MixerRoute
        let trace: MixerTrace
        let generation: UInt64
        var phase = Phase.building
        var deadline = DispatchTime.now() + .milliseconds(1500)
        var candidate: TapChain?
        var hadSignal = false

        init(route: MixerRoute, trace: MixerTrace, generation: UInt64) {
            self.route = route
            self.trace = trace
            self.generation = generation
        }
    }
    private var pendingSwap: Swap?
    private var swapCheck: DispatchWorkItem?
    private var refusedSwap: MixerRoute?
    private var retiring: [TapChain] = []
    private var retainedPlan = MixTapPlan(apps: [])
    private var sleeping = false
    private var sleepObservers: [NSObjectProtocol] = []
    private var emptyTapsRejected = false
    private var builtWithEmptyTaps = false
    private var permissionLost = false
    private var playbackBegan: DispatchTime?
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
    private lazy var deviceListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        guard let self else { return }
        self.restartRequested = true
        self.outputChanged()
    }
    private lazy var rateListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.outputChanged() }
    private struct Held {
        let uid: String
        let deviceID: AudioObjectID
        let rate: Double
        let processes: Set<AudioObjectID>
        let hold: MuteHold
        let started: DispatchTime
    }
    private var holds: [Held] = []
    private var holdDeadline: DispatchTime?
    private var nextHoldAttempt: DispatchTime?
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
    /// Called after an active hand-over has rendered successfully.
    var onHandOver: (@Sendable () -> Void)?

    public init(system: AudioSystem) {
        self.system = system
        work.setSpecific(key: workKey, value: true)
    }

    private func onWork(_ body: () -> Void) {
        if DispatchQueue.getSpecific(key: workKey) == true { body() }
        else { work.sync(execute: body) }
    }

    public func apply(_ s: OutputEQSettings, mix: MixSettings = MixSettings()) {
        lock.withLock {
            if settings.enabled != s.enabled { enableGeneration &+= 1 }
            settings = s
            self.mix = mix
        }
        guard s.enabled else {
            onWork { if !configuration().0.enabled { turnOff(reason: "equalizer disabled") } }
            return
        }
        observeIfNeeded()
        work.async { [weak self] in
            guard let self else { return }
            let (settings, mix) = self.configuration()
            guard settings.enabled else { return }
            // Suspend any route that would play a newly adjusted process through the wrong stream.
            self.protectNewProcesses(settings: settings, mix: mix)
            self.chain?.updateGains(mix)
            self.pendingSwap?.candidate?.updateGains(mix)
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
        lock.withLock {
            cancel?()
            cancel = nil
            settings.enabled = false
            enableGeneration &+= 1
        }
        onWork { self.turnOff(reason: "engine stopped") }
    }

    private func configuration() -> (OutputEQSettings, MixSettings) {
        lock.withLock { (settings, mix) }
    }

    private func observeIfNeeded() {
        lock.lock(); defer { lock.unlock() }
        guard cancel == nil else { return }
        cancel = system.observe { [weak self] in self?.work.async { self?.outputChanged() } }
    }

    private func observeSleepIfNeeded() {
        guard sleepObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        sleepObservers = [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification].map { name in
            center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                self?.work.async { [weak self] in
                    guard let self, self.configuration().0.enabled else { return }
                    self.sleeping = name == NSWorkspace.willSleepNotification
                    self.restartRequested = true
                    if self.sleeping {
                        _ = self.cancelSwap(reason: "system sleeping")
                    } else {
                        self.reconcile()
                    }
                }
            }
        }
    }

    private static func sampleRate(_ id: AudioObjectID) -> Double? {
        guard let nominal = HAL.get(id, kAudioDevicePropertyNominalSampleRate, Double(0)),
              nominal.isFinite, nominal > 0 else { return nil }
        return nominal
    }

    private var capturePermission: PermissionStatus { LivePermissionChecker().status(.systemAudio) }

    private func outputChanged() {
        let (s, mix) = configuration()
        if s.enabled, !mix.apps.isEmpty, let route = attemptedRoute, let c = chain, c.muted,
           let uid = s.targetUID ?? system.defaultOutputUID(),
           let dev = system.devices().first(where: { $0.uid == uid && $0.hasOutput }),
           dev.transport != .virtual, dev.transport != .aggregate,
           let rate = Self.sampleRate(dev.objectID),
           uid != route.uid || dev.objectID != route.deviceID || rate != route.rate {
            let plan = MixTapPlan(mix: mix, live: liveApps)
            let trace = MixerTrace(device: dev.name, rate: rate, mix: mix)
            _ = hold(plan.protectionWhenReplacing(retainedPlan, mix: mix),
                     on: route.withOutput(uid: uid, deviceID: dev.objectID, rate: rate), trace: trace)
            if uid != c.deviceUID, c.kind == "all outputs" { suspendRendering(c) }
        }
        scheduleReconcile()
    }

    private func observeRate(on id: AudioObjectID?) {
        guard id != rateDevice else { return }
        let listeners = [
            (kAudioDevicePropertyNominalSampleRate, rateListener),
            (kAudioDevicePropertyDeviceHasChanged, deviceListener),
            (kAudioDevicePropertyDeviceIsAlive, deviceListener),
        ]
        for (property, listener) in listeners {
            var address = HAL.address(property)
            if let rateDevice { AudioObjectRemovePropertyListenerBlock(rateDevice, &address, work, listener) }
            if let id { AudioObjectAddPropertyListenerBlock(id, &address, work, listener) }
        }
        rateDevice = id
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

    private func scheduleReconcile(after delay: DispatchTimeInterval = .milliseconds(50)) {
        guard pendingReconcile == nil, configuration().0.enabled else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingReconcile = nil
            self.reconcile()
        }
        pendingReconcile = item
        work.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func reportFailures(_ ids: Set<String>) {
        let live = Set(liveApps.filter { !$0.processIDs.isEmpty }.map(\.id))
        let failures = ids.intersection(live)
        if failures != failedApps { failedApps = failures; onMixFailures?(failures) }
        failedWhilePlaying = Set(liveApps.filter { failures.contains($0.id) && $0.isPlaying }.map(\.id))
    }

    /// Read acknowledgements without waiting on the control queue. A hold in flight provides no coverage.
    private func hold(_ requested: Set<AudioObjectID>, on route: MixerRoute, trace: MixerTrace) -> Bool {
        guard !requested.isEmpty || !holds.isEmpty else { return true }
        guard #available(macOS 14.2, *), let alive = MixProcessMonitor.readProcessIDs() else { return requested.isEmpty }
        let now = DispatchTime.now()
        holds.removeAll { held in
            (held.processes.isDisjoint(with: alive) || (held.started + .milliseconds(500) <= now && !held.hold.confirmed))
                && held.hold.stop()
        }
        let required = requested.intersection(alive)
        guard !required.isEmpty else { return true }
        if holdDeadline == nil { holdDeadline = now + .milliseconds(1500) }
        let relevant = holds.filter { $0.uid == route.uid && $0.deviceID == route.deviceID && $0.rate == route.rate }
        let confirmed = Set(relevant.filter { $0.hold.confirmed }.flatMap(\.processes))
        guard !confirmed.isSuperset(of: required) else { return true }

        let uncovered = required.subtracting(relevant.flatMap(\.processes))
        if !uncovered.isEmpty, nextHoldAttempt.map({ now >= $0 }) ?? true {
            do {
                let held = try startWhileEnabled { try MuteHold(processes: uncovered.sorted(), deviceUID: route.uid) }
                holds.append(Held(uid: route.uid, deviceID: route.deviceID, rate: route.rate,
                                  processes: uncovered, hold: held, started: now))
                trace.log("hold started", reason: "mixer transition", kind: "this output only", gapStart: gapStart)
            } catch {
                nextHoldAttempt = now + .milliseconds(250)
                trace.log("hold failed", reason: "\(error)", kind: "this output only", gapStart: gapStart)
            }
        }
        return false
    }

    private func waitForHolds() {
        if let deadline = holdDeadline, DispatchTime.now() >= deadline {
            onState?(.failed("Could not protect the mixer volume"))
            scheduleReconcile(after: .seconds(1))
        } else {
            scheduleReconcile(after: .milliseconds(10))
        }
    }

    @discardableResult
    private func releaseHolds() -> Bool {
        holds.removeAll { $0.hold.stop() }
        if holds.isEmpty { holdDeadline = nil; nextHoldAttempt = nil }
        return holds.isEmpty
    }

    private func protectNewProcesses(settings: OutputEQSettings, mix: MixSettings) {
        guard settings.enabled, let c = chain, c.muted, let route = attemptedRoute else { return }
        let adjusted = MixTapPlan(mix: mix, live: liveApps).adjusted(by: mix)
        let unsafe = c.kind == "all outputs" ? adjusted : c.effectivePlan.unprotected(adjusted, fallback: fallback, mix: mix)
        guard !unsafe.withoutEmptyTaps.apps.isEmpty || (c.kind == "all outputs" && !mix.apps.isEmpty) else { return }
        // The current shared tap can still carry the new process even after a native mute starts.
        suspendRendering(c)
        if let candidate = pendingSwap?.candidate { candidate.suspend() }
        _ = cancelSwap(reason: "new adjusted process")
        let trace = MixerTrace(device: currentTrace?.device ?? "unknown", rate: c.sampleRate, mix: mix)
        _ = hold(Set(unsafe.apps.flatMap(\.processes)), on: route, trace: trace)
    }

    private func suspendRendering(_ c: TapChain) {
        if gapStart == nil { gapStart = DispatchTime.now().uptimeNanoseconds }
        c.suspend()
    }

    private func startWhileEnabled<T>(generation: UInt64? = nil, expected: (OutputEQSettings, MixSettings)? = nil,
                                      _ body: () throws -> T) throws -> T {
        try lock.withLock {
            guard settings.enabled, generation.map({ $0 == enableGeneration }) ?? true,
                  expected.map({ $0.0 == settings && $0.1 == mix }) ?? true else { throw CancellationError() }
            return try body()
        }
    }

    @discardableResult
    private func teardown(reason: String, keepRack: Bool = false, trace: MixerTrace? = nil) -> Bool {
        fadeCheck?.cancel(); fadeCheck = nil; fadeDeadline = nil
        meter?.cancel(); meter = nil; readyDeadline = nil; playbackBegan = nil
        if let c = chain, !c.stop(reason: reason, currentTrace: trace, currentGap: gapStart) {
            onState?(.failed("Could not stop the previous audio route"))
            scheduleReconcile()
            return false
        }
        chain = nil
        appliedSettings = nil
        if !keepRack { rack.clear() }
        return true
    }

    /// Make before break is limited to joins that preserve every existing tap and all adjusted memberships.
    private func canSwap(to route: MixerRoute, adjusted: MixTapPlan, settings: OutputEQSettings, mix: MixSettings) -> Bool {
        guard let c = chain, let previous = attemptedRoute, route != refusedSwap else { return false }
        return settings.permissionVerified && c.muted && !c.suspended && c.hasFreshIO()
            && readyDeadline == nil && fadeDeadline == nil && fallback == nil
            && c.kind == "this output only" && previous.differsOnlyInApps(from: route)
            && route.plan.onlyAddsTaps(to: c.effectivePlan)
            && appliedSettings?.plugins == settings.plugins
            && c.effectivePlan.unprotected(adjusted, fallback: nil, mix: mix).apps.isEmpty
            && retiring.isEmpty && liveApps.contains { $0.isPlaying }
            && capturePermission == .granted
    }

    private func startSwap(to route: MixerRoute, settings s: OutputEQSettings, mix: MixSettings,
                           trace: MixerTrace, generation: UInt64) {
        let swap = Swap(route: route, trace: trace, generation: generation), rack = rack
        pendingSwap = swap
        let token = swap.token
        builder.async { [weak self] in
            guard !token.isCancelled else { return }
            let result = Result {
                try TapChain(deviceUID: route.uid, sampleRate: route.rate, muted: true, renders: true,
                             profile: s.profile(for: route.uid), dynamics: s.dynamics, rack: rack, mix: mix,
                             plan: route.plan, fadeIn: true, standby: true, trace: trace,
                             reason: "hand-over", gapStart: nil)
            }
            // The builder never starts IO or waits on the control queue. A cancelled result is unstarted.
            guard !token.isCancelled else { return }
            self?.work.async { [weak self] in self?.warmSwap(token, result: result) }
        }
        scheduleSwapCheck()
    }

    private func swapIsCurrent(_ swap: Swap, settings s: OutputEQSettings, mix: MixSettings) -> Bool {
        guard s.enabled, !sleeping, !restartRequested, s.permissionVerified, capturePermission == .granted,
              (s.targetUID ?? system.defaultOutputUID()) == swap.route.uid,
              let dev = system.devices().first(where: { $0.uid == swap.route.uid && $0.hasOutput }),
              dev.objectID == swap.route.deviceID, Self.sampleRate(dev.objectID) == swap.route.rate,
              HAL.get(dev.objectID, kAudioDevicePropertyDeviceIsAlive, UInt32(0)) == 1,
              appliedSettings?.plugins == s.plugins, !mix.apps.isEmpty == swap.route.scopedOnly else { return false }
        guard let plan = replacementPlan(mix: mix) else { return false }
        return (emptyTapsRejected ? plan.withoutEmptyTaps : plan) == swap.route.plan
    }

    private func warmSwap(_ token: MixerBuildCancellation, result: Result<TapChain, Error>) {
        guard let swap = pendingSwap, token === swap.token, !token.isCancelled else { return }
        let (s, mix) = configuration()
        guard swapIsCurrent(swap, settings: s, mix: mix) else { rejectSwap(swap, reason: "hand-over out of date"); return }
        do {
            let next = try result.get()
            guard next.effectivePlan.withoutEmptyTaps == swap.route.plan.withoutEmptyTaps else { throw TapChain.BuildError.mixLayout }
            swap.candidate = next
            try startWhileEnabled(generation: swap.generation, expected: (s, mix)) { try token.start { try next.start() } }
            swap.phase = .warming
            swap.deadline = .now() + .milliseconds(800)
        } catch {
            rejectSwap(swap, reason: "\(error)")
        }
    }

    private func scheduleSwapCheck() {
        guard swapCheck == nil else { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.swapCheck = nil
            self.advanceSwap()
        }
        swapCheck = item
        work.asyncAfter(deadline: .now() + .milliseconds(8), execute: item)
    }

    private func advanceSwap() {
        guard let swap = pendingSwap else { return }
        if case .cancelling = swap.phase {
            if cancelSwap(reason: "hand-over cancelled") { scheduleReconcile() }
            return
        }
        let (s, mix) = configuration()
        guard let old = chain, !old.suspended, !old.layoutFailed, !swap.token.isCancelled else {
            rejectSwap(swap, reason: "old route lost"); return
        }
        guard DispatchTime.now() < swap.deadline else { rejectSwap(swap, reason: "hand-over IO timed out"); return }
        if let next = swap.candidate {
            guard !next.layoutFailed else { rejectSwap(swap, reason: "hand-over layout changed"); return }
            switch swap.phase {
            case .warming where next.hasFreshIO(active: false):
                guard old.hasFreshIO(), swapIsCurrent(swap, settings: s, mix: mix) else {
                    rejectSwap(swap, reason: "hand-over out of date"); return
                }
                swap.hadSignal = MixerIOHealth.fresh(old.lastSignal)
                old.fadeOut()
                swap.phase = .fading
                swap.deadline = .now() + .milliseconds(150)
            case .fading where old.fadedOut:
                old.park()
                swap.phase = .parking
            case .parking where old.parked:
                guard next.hasFreshIO(active: false), swapIsCurrent(swap, settings: s, mix: mix) else {
                    rejectSwap(swap, reason: "hand-over out of date"); return
                }
                // An IO cycle acknowledged that the old proc finished using the rack.
                // Keep reading its taps until the new proc has rendered actively.
                next.processor.update(s.profile(for: swap.route.uid))
                next.dynamics.update(s.dynamics)
                next.updateGains(mix)
                let since = DispatchTime.now().uptimeNanoseconds
                do {
                    try startWhileEnabled(generation: swap.generation, expected: (s, mix)) { next.activate() }
                } catch {
                    rejectSwap(swap, reason: "hand-over cancelled")
                    return
                }
                swap.phase = .active(since: since)
                swap.deadline = .now() + .milliseconds(350)
            case .active(let since) where next.lastActiveRender > since
                && (!swap.hadSignal || next.lastActiveSignal > since):
                guard next.hasFreshIO(), swapIsCurrent(swap, settings: s, mix: mix) else {
                    rejectSwap(swap, reason: "hand-over out of date"); return
                }
                if !old.stop(reason: "replaced") { retiring.append(old) }
                chain = next
                attemptedRoute = swap.route
                retainedPlan = next.effectivePlan
                attemptedFallback = MixerFallback(plan: swap.route.plan, mix: mix)
                appliedSettings = s
                currentTrace = swap.trace
                builtWithEmptyTaps = next.effectivePlan != next.effectivePlan.withoutEmptyTaps
                pendingSwap = nil
                swap.trace.log("swapped", reason: "audio processes changed", kind: next.kind, gapStart: since)
                releaseHolds()
                reportFailures(next.failedApps)
                onHandOver?()
                scheduleReconcile()
                return
            default: break
            }
        }
        scheduleSwapCheck()
    }

    private func rejectSwap(_ swap: Swap, reason: String) {
        refusedSwap = swap.route
        swap.trace.log("hand-over failed", reason: reason, kind: "this output only", gapStart: gapStart)
        if cancelSwap(reason: reason) { scheduleReconcile() }
    }

    @discardableResult
    private func cancelSwap(reason: String, resumeOld: Bool = true) -> Bool {
        guard let swap = pendingSwap else { return true }
        swapCheck?.cancel(); swapCheck = nil
        swap.token.cancel()
        let interrupted: Bool
        switch swap.phase {
        case .fading, .parking, .active, .cancelling: interrupted = true
        default: interrupted = false
        }
        if let next = swap.candidate, !next.stop(reason: reason) {
            swap.phase = .cancelling
            if resumeOld { scheduleSwapCheck() }
            return false
        }
        pendingSwap = nil
        if interrupted, resumeOld, let old = chain {
            if !old.suspended { old.resume() }
            old.activate()
        }
        return true
    }

    private func turnOff(reason: String) {
        pendingReconcile?.cancel(); pendingReconcile = nil
        observeRate(on: nil)
        processMonitor?.stop(); processMonitor = nil
        sleepObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        sleepObservers.removeAll()
        sleeping = false
        // No other queue starts IO. Retry HAL cleanup here so stop cannot return with a muted route.
        while !cancelSwap(reason: reason, resumeOld: false) { Thread.sleep(forTimeInterval: 0.010) }
        while !teardown(reason: reason, trace: currentTrace) { Thread.sleep(forTimeInterval: 0.010) }
        while !retiring.isEmpty {
            retiring.removeAll { $0.stop(reason: reason) }
            if !retiring.isEmpty { Thread.sleep(forTimeInterval: 0.010) }
        }
        while !releaseHolds() { Thread.sleep(forTimeInterval: 0.010) }
        refusedSwap = nil
        liveApps = []; onMixApps?([])
        attemptedRoute = nil; fallback = nil; attemptedFallback = nil; restartRequested = false
        retainedPlan = MixTapPlan(apps: [])
        emptyTapsRejected = false; builtWithEmptyTaps = false; permissionLost = false
        gapStart = nil; currentTrace = nil
        reportFailures([]); onState?(.off)
    }

    private func replacementPlan(mix: MixSettings) -> MixTapPlan? {
        let requested = MixTapPlan(mix: mix, live: liveApps)
        guard #available(macOS 14.2, *) else { return nil }
        return requested.replacing(retainedPlan, alive: MixProcessMonitor.readProcessIDs())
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
        let (s, mix, generation) = lock.withLock { (settings, mix, enableGeneration) }
        guard s.enabled else { turnOff(reason: "equalizer disabled"); return }
        observeSleepIfNeeded()
        guard !sleeping else { return }
        observeProcessesIfNeeded()
        retiring.removeAll { $0.stop(reason: "replaced") }
        let permission = capturePermission
        if s.permissionVerified && (permission == .denied || permission == .notDetermined) {
            guard cancelSwap(reason: "capture permission lost", resumeOld: false),
                  teardown(reason: "capture permission lost") else { scheduleReconcile(); return }
            releaseHolds()
            permissionLost = true
            attemptedRoute = nil
            reportFailures(Set(liveApps.filter { mix.apps[$0.id] != nil }.map(\.id)))
            onState?(.failed("Allow System Audio Recording to use the mixer"))
            scheduleReconcile(after: .seconds(1))
            return
        }
        if permissionLost && permission == .granted {
            permissionLost = false
            restartRequested = true
        }

        let livePlan: MixTapPlan
        if s.permissionVerified || chain?.muted == true {
            guard let replacement = replacementPlan(mix: mix) else {
                _ = cancelSwap(reason: "audio process list unavailable")
                if chain == nil || chain?.suspended == true {
                    onState?(.failed("Could not read the audio process list"))
                }
                scheduleReconcile()
                return
            }
            livePlan = replacement
        } else {
            livePlan = MixTapPlan(mix: mix, live: liveApps)
        }
        let adjusted = livePlan.adjusted(by: mix).withoutEmptyTaps
        let protection = livePlan.protectionWhenReplacing(retainedPlan, mix: mix)

        let devices = system.devices()
        let uid = s.targetUID ?? system.defaultOutputUID()
        let dev = devices.first { $0.uid == uid && $0.hasOutput }
        guard let dev, dev.transport != .virtual, dev.transport != .aggregate,
              let rate = Self.sampleRate(dev.objectID) else {
            guard cancelSwap(reason: "output unavailable") else { return }
            observeRate(on: nil)
            if let c = chain, c.muted, let previous = attemptedRoute, let trace = currentTrace,
               devices.contains(where: { $0.objectID == previous.deviceID && $0.uid == previous.uid }),
               !hold(protection, on: previous, trace: trace) {
                waitForHolds()
                return
            }
            let message: String
            if let dev {
                message = dev.transport == .virtual || dev.transport == .aggregate
                    ? "\(dev.name) is a virtual device. Pick a real output."
                    : "Could not read the output sample rate"
            } else { message = "No output device" }
            if gapStart == nil, chain != nil { gapStart = DispatchTime.now().uptimeNanoseconds }
            guard teardown(reason: message, trace: currentTrace) else { return }
            attemptedRoute = nil; fallback = nil; attemptedFallback = nil
            reportFailures(Set(adjusted.apps.map(\.id)))
            onState?(.unavailable(message))
            return
        }

        observeRate(on: dev.objectID)
        if (startTimedOut || chain?.layoutFailed == true) && builtWithEmptyTaps { emptyTapsRejected = true }
        let preferred = emptyTapsRejected ? livePlan.withoutEmptyTaps : livePlan
        let plan = s.permissionVerified ? preferred : MixTapPlan(apps: [])
        let route = MixerRoute(uid: dev.uid, deviceID: dev.objectID, rate: rate, verified: s.permissionVerified,
                               scopedOnly: !mix.apps.isEmpty, plan: plan)
        let trace = MixerTrace(device: dev.name, rate: rate, mix: mix)
        let desiredFallback = MixerFallback(plan: plan, mix: mix)
        let newPlayback = liveApps.contains { $0.isPlaying && failedApps.contains($0.id) && !failedWhilePlaying.contains($0.id) }
        let fallbackChanged = (chain == nil || fallback != nil) && attemptedFallback != desiredFallback
        let badLayout = chain?.layoutFailed == true
        let reason = startTimedOut ? "IO confirmation timed out" :
            route.rebuildReason(after: attemptedRoute, restart: restartRequested,
                                retry: newPlayback || fallbackChanged, layoutFailed: badLayout)
        if reason == nil, fadeDeadline == nil, chain?.suspended != true {
            if let c = chain, let previous = appliedSettings {
                c.updateGains(mix)
                if previous.profile(for: dev.uid) != s.profile(for: dev.uid) { c.processor.update(s.profile(for: dev.uid)) }
                if previous.dynamics != s.dynamics { c.dynamics.update(s.dynamics) }
                if previous.plugins != s.plugins { rack.apply(slots: s.plugins, sampleRate: rate) }
                appliedSettings = s
                currentTrace = trace
            }
            reportFailures(failedApps)
            return
        }

        if reason == "audio processes changed", canSwap(to: route, adjusted: adjusted, settings: s, mix: mix) {
            if let swap = pendingSwap, swap.route != route, !cancelSwap(reason: "process list changed again") { return }
            if pendingSwap == nil { startSwap(to: route, settings: s, mix: mix, trace: trace, generation: generation) }
            return
        }
        // A hand-over already parking the old route still gets to finish if its inputs are current.
        if let swap = pendingSwap, swap.route == route, !startTimedOut, swapIsCurrent(swap, settings: s, mix: mix) {
            return
        }
        guard cancelSwap(reason: "rebuilding audio route") else { return }

        if s.permissionVerified || chain?.muted == true {
            let held = hold(protection, on: route, trace: trace)
            let previousHeld: Bool
            if let c = chain, c.muted, let previous = attemptedRoute, previous.uid != route.uid,
               devices.contains(where: { $0.uid == previous.uid && $0.objectID == previous.deviceID }),
               let oldTrace = currentTrace {
                previousHeld = hold(protection, on: previous, trace: oldTrace)
            } else { previousHeld = true }
            // Keep the last route until the holds acknowledge reading. Initial start can install
            // protection directly because there is no existing mute to release.
            if (!held || !previousHeld), let c = chain, c.muted {
                if fadeDeadline != nil, !c.suspended {
                    fadeCheck?.cancel(); fadeCheck = nil; fadeDeadline = nil
                    c.resume()
                }
                waitForHolds()
                return
            }
        }
        if !startTimedOut, let c = chain, fadeBeforeRebuild(c) { return }
        let buildReason = reason ?? "resume mixer routing"
        let canReduce = plan.withoutEmptyTaps != desiredFallback.separate
        let path = MixerBuildPath(sameRoute: attemptedRoute == route, ioFailed: badLayout || startTimedOut,
                                  restart: restartRequested, usingFallback: fallback != nil, canReduce: canReduce)
        let ioError: TapChain.BuildError = startTimedOut ? .noRender : .mixLayout
        let fadeIn = chain != nil || !adjusted.apps.isEmpty
        let keepRack = chain?.sampleRate == rate && appliedSettings?.plugins == s.plugins
        if gapStart == nil { gapStart = DispatchTime.now().uptimeNanoseconds }
        guard teardown(reason: buildReason, keepRack: keepRack, trace: currentTrace) else { return }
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
                do {
                    guard (s.targetUID ?? system.defaultOutputUID()) == dev.uid,
                          let current = HAL.device(uid: dev.uid), current.objectID == dev.objectID,
                          Self.sampleRate(current.objectID) == rate else { throw CancellationError() }
                    try startWhileEnabled(generation: generation, expected: (s, mix)) { try candidate.start() }
                } catch {
                    if !candidate.stop(reason: "IO start failed", currentGap: gapStart) { retiring.append(candidate) }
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
            guard retiring.isEmpty else { throw ioError }
            switch path {
            case .full:
                do {
                    let (built, droppedEmptyTaps) = try plan.buildWithoutEmptyTapsOnFailure {
                        guard retiring.isEmpty else { throw ioError }
                        return try start(plan: $0, reason: $0 == plan ? buildReason : "retry without empty taps")
                    }
                    c = built
                    if droppedEmptyTaps {
                        emptyTapsRejected = true
                        attemptedRoute = route.withPlan(plan.withoutEmptyTaps)
                    }
                } catch {
                    guard canReduce, retiring.isEmpty, !(error is CancellationError) else { throw error }
                    c = try startFallback()
                }
            case .fallback: c = try startFallback()
            case .exhausted: throw ioError
            }
            var failures = c.failedApps
            if !s.permissionVerified { failures.formUnion(adjusted.apps.map(\.id)) }
            if fallback != nil { failures.formUnion(plan.withoutEmptyTaps.apps.map(\.id)) }
            if c.muted {
                // Include adjusted members covered by the fallback's shared ceiling in the next plan.
                retainedPlan = fallback == nil ? c.effectivePlan : plan
            }
            builtWithEmptyTaps = c.effectivePlan != c.effectivePlan.withoutEmptyTaps
            chain = c
            appliedSettings = s
            reportFailures(failures)
            readyDeadline = .now() + .milliseconds(1500)
            startMeter()
        } catch {
            if retiring.isEmpty { rack.clear() }
            if error is CancellationError || !retiring.isEmpty || !protection.isEmpty {
                restartRequested = true
                scheduleReconcile(after: error is CancellationError || !retiring.isEmpty ? .milliseconds(50) : .seconds(2))
            }
            reportFailures(Set(plan.withoutEmptyTaps.apps.map(\.id)).union(adjusted.apps.map(\.id)))
            if !(error is CancellationError) { onState?(.failed("\(error)")) }
        }
    }

    private func startMeter() {
        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(50))
        var ticks = 0
        var saidIdle = false
        t.setEventHandler { [weak self] in
            guard let self, let c = self.chain else { return }
            guard self.configuration().0.enabled, !self.sleeping else { return }
            if !self.retiring.isEmpty { self.retiring.removeAll { $0.stop(reason: "replaced") } }
            if c.layoutFailed { self.reconcile(); return }
            if c.muted, ticks % 8 == 0 {
                let permission = self.capturePermission
                if permission == .denied || permission == .notDetermined { self.reconcile(); return }
            }
            let playing = self.attemptedRoute.map { self.processMonitor?.isPlaying(on: $0.deviceID) == true } ?? false
            let now = DispatchTime.now()
            if playing {
                if self.playbackBegan == nil { self.playbackBegan = now }
            } else {
                self.playbackBegan = nil
            }
            if self.pendingSwap == nil, !c.suspended, self.fadeDeadline == nil {
                if let deadline = self.readyDeadline {
                    switch MixerReadiness(rendered: c.hasFreshIO(), deadlinePassed: now >= deadline, anyAppPlaying: playing) {
                    case .ready:
                        self.currentTrace?.log("rendering", reason: "first IO", kind: c.kind, gapStart: self.gapStart, at: c.renderedAt)
                        self.gapStart = nil
                        self.readyDeadline = nil
                        let (s, mix) = self.configuration()
                        let live = self.replacementPlan(mix: mix)?.adjusted(by: mix)
                        if c.muted, s.permissionVerified, let live,
                           c.effectivePlan.unprotected(live, fallback: self.fallback, mix: mix).apps.isEmpty {
                            self.releaseHolds()
                        }
                        self.onState?(.running(device: self.currentTrace?.device ?? "unknown", muted: c.muted))
                    case .wait: break
                    case .idle:
                        // HAL can sit idle until a client plays. Give later playback a full start window.
                        self.readyDeadline = now + .milliseconds(1500)
                        if !saidIdle {
                            saidIdle = true
                            self.currentTrace?.log("idle", reason: "nothing to play yet", kind: c.kind, gapStart: self.gapStart)
                            self.onState?(.running(device: self.currentTrace?.device ?? "unknown", muted: c.muted))
                        }
                    case .failed:
                        self.onState?(.failed("Audio stopped rendering"))
                        self.reconcile(startTimedOut: true)
                        return
                    }
                } else if let began = self.playbackBegan, now >= began + .milliseconds(500), !c.hasFreshIO() {
                    self.onState?(.failed("Audio stopped rendering"))
                    self.reconcile(startTimedOut: true)
                    return
                } else if !self.holds.isEmpty, c.muted, c.hasFreshIO(), let live = self.replacementPlan(mix: self.configuration().1),
                          c.effectivePlan.unprotected(live.adjusted(by: self.configuration().1),
                                                      fallback: self.fallback, mix: self.configuration().1).apps.isEmpty {
                    self.releaseHolds()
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
