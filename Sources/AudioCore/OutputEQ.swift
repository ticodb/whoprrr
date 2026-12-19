import Foundation
import AppKit
import CoreAudio
import AudioToolbox
import os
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
    private var didRenderActive = false // IO thread only
    private var activatedAt: UInt64 = 0
    var renderedAfterActivation: Bool { !isPrimed && renderedAt > activatedAt }
    private let trace: MixerTrace
    private let sharedGain: Float
    private let limitsSharedAudio: Bool
    private let usesSound: Bool
    let soundReadback: SoundReadback?
    let soundRing: SoundRing?
    private let ringCall: UnsafeMutablePointer<Float>?
    private var nextRingSummary = DispatchTime.now()
    private let callReturnBuffer: Int?
    private let verificationTap: WhoprrrTapStream?
    private let readbackWindowFrames: UInt32
    private let bypassesEffects: Bool
    var layoutFailed: Bool { whoprrr_mixer_layout_failed(mixer) }

    @available(macOS 14.2, *)
    func excludeFromSharedTap(_ processes: Set<AudioObjectID>) {
        (routing as? TapRouting)?.excludeFromSharedTap(processes)
    }
    private var aggregateID: AudioObjectID { routing.aggregateID }
    var bufferFrameSize: UInt32? { HAL.get(aggregateID, kAudioDevicePropertyBufferFrameSize, UInt32(0)) }
    private var procID: AudioDeviceIOProcID?
    private var listensForOverload = false
    private var nominalCallbackNS: UInt64 = 0
    private var nanosecondsPerFrame: Double { 1_000_000_000 / sampleRate }
    let processor: EQProcessor
    let dynamics: StereoDynamics
    let rack: PluginRack
    let sampleRate: Double
    let deviceUID: String
    let muted: Bool
    let renders: Bool
    let tracksStandardHandBackIO: Bool
    private var scratchL: UnsafeMutablePointer<Float>, scratchR: UnsafeMutablePointer<Float>
    private let capacity = 32768

    enum BuildError: Error, CustomStringConvertible {
        case unsupportedOS, tap(OSStatus), aggregate(OSStatus), start(OSStatus), deviceUnavailable,
             outputFormat, mixLayout, mixerMemory, noRender
        var description: String {
            switch self {
            case .unsupportedOS: "Needs macOS 14.2 or newer"
            case .deviceUnavailable, .tap(kAudioHardwareBadObjectError):
                "The output became unavailable while Whoprrr was opening it."
            case .tap(noErr): "Core Audio did not make the system audio tap available in time."
            case .tap(kAudioDevicePermissionsError):
                "Allow System Audio Recording for Whoprrr in System Settings."
            case .tap(let s): "Could not open the system audio tap (OSStatus \(s))."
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
         sound: (any SoundRendererRouting)? = nil, measuresOutputPeak: Bool = false, bypassedProcesses: [AudioObjectID] = [],
         onlyPlannedApps: Bool = false, bypassesEffects: Bool = false, primed: Bool = false,
         tracksStandardHandBackIO: Bool = false, canOpen: () -> Bool = { true }) throws {
        guard #available(macOS 14.2, *) else { throw BuildError.unsupportedOS }
        self.deviceUID = deviceUID; self.muted = muted; self.renders = renders; self.sampleRate = sampleRate; self.rack = rack
        self.trace = trace; self.sharedGain = sharedGain
        self.bypassesEffects = bypassesEffects
        self.tracksStandardHandBackIO = tracksStandardHandBackIO
        processor = EQProcessor(sampleRate: sampleRate, measuresPeak: false)
        processor.update(profile)
        self.dynamics = StereoDynamics(sampleRate: sampleRate); self.dynamics.update(dynamics)

        if let sound { routing = sound }
        else {
            routing = try TapRouting(deviceUID: deviceUID, muted: muted, plan: plan, mix: mix,
                                     trace: trace, reason: reason, gapStart: gapStart,
                                     bypassedProcesses: bypassedProcesses, onlyPlannedApps: onlyPlannedApps, canOpen: canOpen)
        }
        usesSound = sound != nil
        soundReadback = sound?.readback
        soundRing = sound?.ring
        callReturnBuffer = sound?.callReturnBuffer
        verificationTap = sound?.verificationTap
        readbackWindowFrames = UInt32(max(1, sampleRate * 0.5))
        limitsSharedAudio = !usesSound && muted && routing.appIDs.isEmpty
        let rampFrames = UInt32(max(1, sampleRate * 0.020))
        let streams = routing.streams
        guard let mixer = whoprrr_mixer_create(streams, UInt32(streams.count), routing.inputBufferCount, rampFrames, fadeIn) else {
            routing.close(reason: "mixer allocation failed", trace: trace, gapStart: gapStart)
            throw BuildError.mixerMemory
        }
        self.mixer = mixer
        whoprrr_mixer_set_primed(mixer, primed)
        whoprrr_mixer_set_output_meter(mixer, measuresOutputPeak)
        if limitsSharedAudio { whoprrr_mixer_set_shared_ceiling(mixer, mix.unidentifiedGainCeiling) }
        scratchL = .allocate(capacity: capacity); scratchR = .allocate(capacity: capacity)
        scratchL.initialize(repeating: 0, count: capacity)
        scratchR.initialize(repeating: 0, count: capacity)
        ringCall = soundRing == nil ? nil : .allocate(capacity: capacity * 2)
        ringCall?.initialize(repeating: 0, count: capacity * 2)
    }

    func start(canOpen: () -> Bool = { true }) throws {
        guard canOpen() else { throw BuildError.outputFormat }
        let aggID = routing.aggregateID
        var st: OSStatus
        var pidProc: AudioDeviceIOProcID?
        if soundRing != nil {
            st = AudioDeviceCreateIOProcIDWithBlock(&pidProc, aggID, nil) { [unowned self] _, _, _, outData, outputTime in
                let time = outputTime.pointee
                self.io(nil, outData, rateScalar: time.mFlags.contains(.rateScalarValid) ? time.mRateScalar : 1)
            }
        } else {
            st = AudioDeviceCreateIOProcIDWithBlock(&pidProc, aggID, nil) { [unowned self] _, inData, _, outData, _ in
                self.io(inData, outData)
            }
        }
        guard st == noErr, let pidProc else { throw BuildError.start(st) }
        procID = pidProc
        try HAL.disableHardwareInputs(on: aggID, procID: pidProc, count: routing.hardwareInputStreams,
                                      extra: routing.disabledExtraInputs, all: soundRing != nil)
        guard canOpen() else { throw BuildError.outputFormat }
        nominalCallbackNS = UInt64(Double(bufferFrameSize ?? 0) * nanosecondsPerFrame)
        let overloadStatus = whoprrr_mixer_listen_for_overload(mixer, aggID)
        listensForOverload = overloadStatus == noErr
        if !listensForOverload {
            MixerTrace.logger.error("audio processor overload listener failed aggregate=\(aggID) status=\(overloadStatus)")
        }
        st = AudioDeviceStart(aggID, pidProc)
        guard st == noErr else { throw BuildError.start(st) }
    }

    private func ringOutputFrames(_ outs: UnsafeMutableAudioBufferListPointer) -> Int? {
        guard let first = outs.first, first.mData != nil else { return nil }
        let channels = Int(first.mNumberChannels)
        if channels >= 2 { return Int(first.mDataByteSize) / (channels * MemoryLayout<Float>.size) }
        guard channels == 1, outs.count >= 2, outs[1].mNumberChannels == 1, outs[1].mData != nil else { return nil }
        return Int(min(first.mDataByteSize, outs[1].mDataByteSize)) / MemoryLayout<Float>.size
    }

    /// Real-time callback: shared mix or tap, effects, then physical output.
    private func io(_ inData: UnsafePointer<AudioBufferList>?, _ outData: UnsafeMutablePointer<AudioBufferList>,
                    rateScalar: Double = 1) {
        let started = usesSound ? whoprrr_mixer_uptime_ns() : 0
        let diagnosticsActive = usesSound && didRender
        let outs = UnsafeMutableAudioBufferListPointer(outData)
        let frames: Int
        if let soundRing, let ringCall {
            if let requested = ringOutputFrames(outs), requested <= capacity {
                frames = Int(whoprrr_sound_ring_render(soundRing.reader, rateScalar, scratchL, scratchR, ringCall, UInt32(requested)))
            } else {
                whoprrr_mixer_mark_layout_failed(mixer)
                frames = 0
            }
        } else if let inData {
            frames = Int(whoprrr_mixer_sum(mixer, inData, scratchL, scratchR, UInt32(capacity)))
        } else {
            frames = 0
        }
        let primed = isPrimed
        if let verificationTap, let inData, frames > 0 {
            // Measure the tap against the driver's post-gain audio before applying effects.
            whoprrr_mixer_verify_readback(mixer, inData, verificationTap.firstBuffer,
                                         verificationTap.planar, scratchL, scratchR, UInt32(frames),
                                         readbackWindowFrames)
        }
        let measuresOutputPeak = whoprrr_mixer_output_meter(mixer)
        // The unmuted tap still needs to prove System Audio Recording permission.
        let hasInput = (!muted || measuresOutputPeak) && whoprrr_mixer_measure(mixer, scratchL, scratchR, UInt32(frames))

        var effectRenderFailures: UInt32 = 0
        if renders, !primed, frames > 0 {
            if !bypassesEffects {
                processor.process(left: scratchL, right: scratchR, frames: frames)
                effectRenderFailures = rack.render(left: scratchL, right: scratchR, frames: frames)
                dynamics.process(left: scratchL, right: scratchR, frames: frames)
            }
            whoprrr_mixer_finish(mixer, scratchL, scratchR, UInt32(frames))
            // A shared-only route can add a ceiling after effects and the master fade.
            if limitsSharedAudio {
                whoprrr_mixer_apply_shared_ceiling(mixer, sharedGain, scratchL, scratchR, UInt32(frames))
            } else if sharedGain < 1 {
                for i in 0..<frames { scratchL[i] *= sharedGain; scratchR[i] *= sharedGain }
            }
            if let ringCall {
                whoprrr_mixer_add_call(scratchL, scratchR, ringCall, UInt32(frames))
            } else if let callReturnBuffer, let inData {
                let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
                if callReturnBuffer < inputs.count {
                    let call = inputs[callReturnBuffer]
                    if call.mNumberChannels == 2, let data = call.mData {
                        let samples = data.assumingMemoryBound(to: Float.self)
                        let count = min(frames, Int(call.mDataByteSize) / (2 * MemoryLayout<Float>.size))
                        whoprrr_mixer_add_call(scratchL, scratchR, samples, UInt32(count))
                    }
                }
            }
            if measuresOutputPeak && hasInput { whoprrr_mixer_measure_output(mixer, scratchL, scratchR, UInt32(frames)) }
        }

        // Before permission is verified, observe the tap while macOS plays the original.
        let ringPlayable = soundRing.map { whoprrr_sound_ring_can_play($0.reader) } ?? true
        let audible = renders && !primed && muted && !suspended && !layoutFailed && ringPlayable
        var outputChannels = 0
        var outputFrames = 0
        for (bi, b) in outs.enumerated() {
            guard let d = b.mData else { continue }
            let p = d.assumingMemoryBound(to: Float.self), ch = Int(b.mNumberChannels)
            let n = Int(b.mDataByteSize) / (MemoryLayout<Float>.size * max(ch, 1))
            memset(d, 0, Int(b.mDataByteSize))
            guard n > 0 else { continue }
            let m = audible ? min(n, frames) : 0
            if ch >= 2, bi == 0 {
                outputChannels = 3
                outputFrames = n
                for i in 0..<m { p[i * ch] = scratchL[i]; p[i * ch + 1] = scratchR[i] }
            } else if ch == 1, bi < 2 {
                outputFrames = outputChannels == 0 ? n : min(outputFrames, n)
                outputChannels |= 1 << bi
                if m > 0 { p.update(from: bi == 0 ? scratchL : scratchR, count: m) }
            }
        }
        if diagnosticsActive && !primed && !suspended {
            // The ring tracks its own short reads. Keep the existing callback
            // timing and effect diagnostics without counting those frames twice.
            let available = inData.map { whoprrr_mixer_input_frames(mixer, $0) } ?? UInt32(outputFrames)
            let expectedNS = outputFrames > 0 ? UInt64(Double(outputFrames) * nanosecondsPerFrame) : nominalCallbackNS
            whoprrr_mixer_record_callback(mixer, started, whoprrr_mixer_uptime_ns(), expectedNS,
                                          available, UInt32(outputFrames), effectRenderFailures)
        }
        if tracksStandardHandBackIO, !didRender {
            whoprrr_mixer_note_priming_io(mixer, frames > 0, outputChannels == 3)
        }
        if (!didRender || usesSound || (!primed && !didRenderActive)),
           outputChannels == 3, !layoutFailed, !suspended, frames > 0 || (usesSound ? didRender : !muted) {
            didRender = true
            if !primed { didRenderActive = true }
            whoprrr_mixer_note_render(mixer, whoprrr_mixer_uptime_ns())
        }
        // The physical callback can open while Sound is still idle.
        if soundRing != nil, !didRender, outputChannels == 3, !layoutFailed, !suspended {
            didRender = true
            whoprrr_mixer_note_render(mixer, whoprrr_mixer_uptime_ns())
        }
    }

    func setMeasuresOutputPeak(_ enabled: Bool) { whoprrr_mixer_set_output_meter(mixer, enabled) }

    func takeInputPeak() -> Float { whoprrr_mixer_take_peak(mixer) }
    func takeOutputPeak() -> Float { whoprrr_mixer_take_output_peak(mixer) }

    func updateGains(_ mix: MixSettings) {
        if limitsSharedAudio { whoprrr_mixer_set_shared_ceiling(mixer, mix.unidentifiedGainCeiling) }
        for (i, id) in routing.appIDs.enumerated() {
            whoprrr_mixer_set_gain(mixer, UInt32(i) + routing.appStreamOffset, mix.apps[id]?.gain ?? 1)
        }
    }

    var readbackEvidence: UInt32 { whoprrr_mixer_readback_evidence(mixer) }
    func takeReadbackLevels() -> WhoprrrReadbackLevels? {
        guard verificationTap != nil else { return nil }
        var levels = WhoprrrReadbackLevels()
        return whoprrr_mixer_take_readback_levels(mixer, &levels) ? levels : nil
    }
    var isPrimed: Bool { whoprrr_mixer_is_primed(mixer) }
    func activate() {
        activatedAt = whoprrr_mixer_uptime_ns()
        whoprrr_mixer_set_primed(mixer, false)
    }
    func suspend() { whoprrr_mixer_suspend(mixer) }
    func fadeOut() { whoprrr_mixer_fade_out(mixer) }
    var fadedOut: Bool { whoprrr_mixer_is_faded_out(mixer) }

    func logStandardHandBackIO(event: String, defaultUID: String?, soundRendererHealthy: Bool) {
        let io = whoprrr_mixer_priming_io(mixer)
        let route = "aggregate=\(aggregateID) target_uid=\(deviceUID) default_uid=\(defaultUID ?? "unknown")"
        let evidence = "callback_seen=\(io.callbackSeen) mixer_input_frames_seen=\(io.inputFramesSeen) stereo_output_seen=\(io.stereoOutputSeen)"
        MixerTrace.logger.notice("sound route standard mixer event=\(event, privacy: .public) \(route, privacy: .public) \(evidence, privacy: .public) render_confirmed=\(self.renderedAt != 0) suspended=\(self.suspended) layout_failed=\(self.layoutFailed) sound_renderer_healthy=\(soundRendererHealthy)")
    }

    func logOverloads() {
        let overloads = whoprrr_mixer_take_overloads(mixer)
        guard overloads.count > 0 else { return }
        let route = usesSound ? "sound" : "standard"
        MixerTrace.logger.error("audio processor overload route=\(route, privacy: .public) aggregate=\(self.aggregateID) count=\(overloads.count) last_uptime_ns=\(overloads.lastUptimeNS)")
    }

    func logRenderDiagnostics() {
        guard usesSound else { return }
        let report = whoprrr_mixer_take_render_diagnostics(mixer)
        let callbackGlitch = report.underflowFrames > 0 || report.overflowFrames > 0 || report.zeroFilledFrames > 0
            || report.lateCallbacks > 0 || report.overBudgetCallbacks > 0 || report.effectRenderFailures > 0
        let readback = soundReadback?.rawValue ?? ""
        let callbackFields = "renderer_underflow_frames=\(report.underflowFrames) renderer_overflow_frames=\(report.overflowFrames) zero_filled_frames=\(report.zeroFilledFrames) late_callbacks=\(report.lateCallbacks) over_budget_callbacks=\(report.overBudgetCallbacks) max_callback_ns=\(report.maxCallbackNS) effect_render_failures=\(report.effectRenderFailures)"
        if let soundRing {
            let now = DispatchTime.now()
            let ring = whoprrr_sound_ring_stats(soundRing.reader)
            let status = soundRing.status
            let glitch = callbackGlitch || ring.underflowFrames > 0 || ring.overrunFrames > 0
            if glitch || now >= nextRingSummary || ring.epochChanges > 0 {
                nextRingSummary = now + .seconds(10)
                let average = ring.resamplerNS / max(1, ring.activeCallbacks)
                let event = glitch ? "glitch" : "ring"
                MixerTrace.logger.notice("sound route \(event, privacy: .public) device=\(self.aggregateID) readback=sharedRing \(callbackFields, privacy: .public) ring_fill_frames=\(ring.fillFrames) ring_underflow_frames=\(ring.underflowFrames) ring_overrun_frames=\(ring.overrunFrames) ring_epoch=\(status.epoch) ring_epoch_changes=\(ring.epochChanges) ring_writer_cycles=\(status.writerCycles) ring_writer_gap_frames=\(status.writerGapFrames) ring_writer_resets=\(status.writerResets) ring_active_callbacks=\(ring.activeCallbacks) resampler_avg_ns=\(average) resampler_max_ns=\(ring.maxResamplerNS)")
            }
        } else if callbackGlitch {
            MixerTrace.logger.notice("sound route glitch aggregate=\(self.aggregateID) readback=\(readback, privacy: .public) \(callbackFields, privacy: .public)")
        }
    }

    func stop(reason: String, currentTrace: MixerTrace? = nil, currentGap: UInt64? = nil) {
        if let p = procID {
            AudioDeviceStop(aggregateID, p)
            AudioDeviceDestroyIOProcID(aggregateID, p)
            procID = nil
        }
        if listensForOverload {
            whoprrr_mixer_remove_overload_listener(mixer, aggregateID)
            listensForOverload = false
        }
        logOverloads()
        logRenderDiagnostics()
        routing.close(reason: reason, trace: currentTrace ?? trace, gapStart: currentGap)
    }

    deinit {
        stop(reason: "chain disposed")
        whoprrr_mixer_destroy(mixer)
        scratchL.deallocate()
        scratchR.deallocate()
        ringCall?.deallocate()
    }
}

/// System-wide EQ without a virtual driver: taps everything apps play, runs it through the EQ, renders it to the
/// real output device. Follows the default output and switches per-device profiles when it changes.
public final class OutputEQEngine: @unchecked Sendable {
    public enum SoundState: Equatable, Sendable {
        case off, starting, reconnecting(output: String, uid: String), running(output: String, uid: String), failed(String)
        case paused
        case waitingToReturn(output: String, uid: String, failure: String? = nil)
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
    private var soundMainReadback: SoundReadback?
    private var lastRendererReadback: SoundReadback?
    private lazy var soundPhysical = SoundPhysicalRoutes(queue: work)
    private var soundSelection = SoundMainSelection()
    private var soundBluetoothProfile = BluetoothMixerProfile()
    private var soundWakeCheck: DispatchWorkItem?
    private var soundServiceRestarted = false
    private var soundRendererNeedsRestart = false
    private var listeningForSoundRestart = false
    private var bluetoothDirectChanged = false
    private var soundHandBack: SoundHandBack?
    private var handBackWaiting = false
    private var pausedOutputUID: String?
    private var standardHandBackBlocked = false
    private var standardHandBackRenderDeadline: DispatchTime?
    private var standardHandBackRenderTimedOut = false
    private var protectingHandBack = false
    private var lastExternalOutput: (uid: String, hold: SoundHandBack.Hold)?
    private var listeningForSoundDefault = false
    private var stopCompletions: [@Sendable () -> Void] = []
    private var stoppingEngine = false
    private var soundPowerObservers: [NSObjectProtocol] = []
    private var soundMainFallbackUID: String?
    private struct SoundAttempt {
        let uid: String?
        let readback: SoundReadback
    }
    private var soundAttempt: SoundAttempt?
    private var soundRetry = SoundRouteRetry()
    private var recoveryDefaultUID: String?
    private var soundRetryWork: DispatchWorkItem?
    private var blockedSoundOutputUID: String?
    private var measuresProcessedPeak = false
    private var soundMeter: DispatchSourceTimer?
    private var soundVolumeDevice: AudioObjectID?
    /// The effect plugins on the system output.
    public let rack = PluginRack()
    private var cancel: (@Sendable () -> Void)?
    private var meter: DispatchSourceTimer?
    private let work = DispatchQueue(label: "gg.tico.whopper.eq")
    private var mix = MixSettings()
    typealias ProcessMonitorFactory = (DispatchQueue, @escaping ([MixApp], CallBypass, MixProcessSnapshot?) -> Void) -> any MixProcessMonitoring
    private let makeProcessMonitor: ProcessMonitorFactory
    private var processMonitor: (any MixProcessMonitoring)?
    private var watchesBluetoothMic = false
    private var observedApps: [MixApp]?
    private var liveApps: [MixApp] { observedApps ?? [] }
    private var processChanges = MixerProcessChanges()
    private var appliedProcessIdentities: [AudioObjectID: MixProcessIdentity] = [:]
    private var staleProcessIDs = Set<AudioObjectID>()
    private var reassignedProcesses: Set<AudioObjectID> {
        processChanges.reassignments(from: appliedProcessIdentities, stale: staleProcessIDs)
    }
    private var heldProcessIdentities: [String: [AudioObjectID: MixProcessIdentity]] = [:]
    private var callBypass = CallBypass(processIDs: [], names: [])
    private var handsFreeDevice: String?
    private var bluetoothProfile = BluetoothMixerProfile()
    private var muteCoverage = MixerMuteCoverage<MuteHold>()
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
    private lazy var rateListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.bluetoothProfile.streamsChanged()
        self?.soundBluetoothProfile.streamsChanged()
        self?.scheduleReconcile()
    }
    private lazy var soundRestartListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.soundServiceRestarted = true
        self?.scheduleReconcile(after: .nanoseconds(0), urgent: true)
    }
    private lazy var soundDefaultListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        guard let self, self.sound != nil, !self.soundServiceRestarted else { return }
        _ = self.protectExternalSoundChange(current: SoundOutput.currentUID(), mix: self.configuration().mix)
        self.scheduleReconcile(after: .nanoseconds(0), urgent: true)
    }
    private lazy var soundVolumeListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        guard let sound = self?.sound else { return }
        sound.volumeBridge.synchronize(output: sound.output)
    }
    private var gapStart: UInt64?
    private var readyDeadline: DispatchTime?
    private var currentTrace: MixerTrace?
    public var onState: (@Sendable (State) -> Void)?
    public var onSoundState: (@Sendable (SoundState) -> Void)?
    /// Called once real signal has been seen through the tap, proving the permission works.
    public var onPermissionVerified: (@Sendable () -> Void)?
    public var onProcessedLevel: (@Sendable (Float) -> Void)?
    public var onMixApps: (@Sendable ([MixApp]) -> Void)?
    public var onBluetoothMicUse: (@Sendable (BluetoothMicUse) -> Void)?
    public var onCallBypass: (@Sendable ([String]) -> Void)?
    public var onMixFailures: (@Sendable (Set<String>) -> Void)?

    public convenience init(system: AudioSystem) {
        self.init(system: system, makeProcessMonitor: MixProcessMonitor.init)
    }

    init(system: AudioSystem, makeProcessMonitor: @escaping ProcessMonitorFactory) {
        self.system = system
        self.makeProcessMonitor = makeProcessMonitor
    }

    public func apply(_ s: OutputEQSettings, mix: MixSettings = MixSettings(), soundWatchdog: URL? = nil,
                      measuresProcessedPeak: Bool = false, soundMainReadback: SoundReadback? = nil) {
        lock.lock()
        let modeChanged = self.soundMainReadback != soundMainReadback || self.soundWatchdog != soundWatchdog
            || settings.targetUID != s.targetUID || settings.permissionVerified != s.permissionVerified
        let soundRequested = soundMainReadback != nil || soundWatchdog != nil
        settings = s
        self.mix = mix
        self.soundWatchdog = soundWatchdog
        self.soundMainReadback = soundMainReadback
        self.measuresProcessedPeak = measuresProcessedPeak
        lock.unlock()
        work.async { [weak self] in
            guard let self else { return }
            let (settings, mix, measuresProcessedPeak) = self.configuration()
            if modeChanged {
                self.resetSoundRetry()
                self.blockedSoundOutputUID = nil
            }
            if soundRequested {
                self.standardHandBackRenderDeadline = nil
                self.standardHandBackRenderTimedOut = false
                if self.standardHandBackBlocked || self.soundHandBack?.isStandardPlayback == true {
                    self.standardHandBackBlocked = false
                    self.soundHandBack = nil
                    self.handBackWaiting = false
                    if !self.protectingHandBack { self.soundPhysical.releaseTransitionHold() }
                    if let sound = self.sound {
                        self.onSoundState?(.running(output: sound.output.name, uid: sound.output.uid))
                    }
                }
            }
            if !settings.enabled {
                self.reconcile()
                return
            }
            self.observeIfNeeded()
            if self.sound != nil || self.protectingHandBack {
                _ = self.updateTransitionHold(mix: mix, arm: self.protectingHandBack)
            }
            if let sound = self.sound {
                do {
                    try sound.update(settings, mix: mix, apps: self.liveApps, processes: self.processChanges.observed)
                } catch {
                    if !sound.isMainRoute { self.failSound(error) }
                }
                self.scheduleReconcile()
                return
            }
            if self.requestedMainSound() != nil {
                self.scheduleReconcile()
                return
            }
            if self.requestedSound() != nil {
                self.reconcile()
                return
            }
            // A fader gesture updates atomic targets immediately. Coalesce topology changes.
            self.chain?.setMeasuresOutputPeak(measuresProcessedPeak)
            self.suspendIfUnprotected(settings: settings, mix: mix)
            if let c = self.chain, !c.suspended { c.updateGains(mix) }
            if self.chain == nil && self.attemptedRoute == nil { self.reconcile() }
            else { self.scheduleReconcile() }
        }
    }

    public func watchBluetoothMic(_ enabled: Bool) {
        work.async { [weak self] in
            guard let self, self.watchesBluetoothMic != enabled else { return }
            self.watchesBluetoothMic = enabled
            if enabled { self.observeProcessesIfNeeded() }
            self.updateBluetoothMicWatch()
            if !enabled && !self.configuration().settings.enabled { self.stopObservingProcesses() }
        }
    }

    public func retryMainSound() {
        work.async { [weak self] in
            guard let self else { return }
            self.resetSoundRetry()
            self.blockedSoundOutputUID = nil
            self.scheduleReconcile()
        }
    }

    /// Rebuild capture after System Audio Recording is granted.
    public func restartCapture() {
        work.async { [weak self] in
            guard let self else { return }
            self.standardHandBackRenderTimedOut = false
            self.restartRequested = true
            self.reconcile()
        }
    }

    /// Called only from applicationWillTerminate, after cancellation is impossible.
    /// The work queue can be blocked inside HAL. Publish before dispatching to it.
    public func stopForQuit() {
        let deadline = DispatchTime.now() + .seconds(3)
        let session = SoundRecovery.beginQuit()
        lock.lock(); settings.enabled = false; soundWatchdog = nil; soundMainReadback = nil; lock.unlock()
        if !Self.waitForQuit(on: work, until: deadline, stop: {
            self.pendingReconcile?.cancel()
            self.resetSoundRetry()
            SoundRecovery.finishQuit(session: session, preferred: self.sound?.handBackOutput.uid ?? self.pausedOutputUID)
            self.protectingHandBack = false
            self.stopSound()
            self.soundPhysical.releaseTransitionHold()
            self.soundPhysical.releaseHolds()
            self.teardown(reason: "quit", trace: self.currentTrace)
            self.releaseMuteCoverage()
        }) {
            MixerTrace.logger.notice("Sound quit deadline reached")
        }
    }

    static func waitForQuit(on queue: DispatchQueue, until deadline: DispatchTime,
                            stop: @escaping @Sendable () -> Void) -> Bool {
        let finished = DispatchSemaphore(value: 0)
        queue.async { stop(); finished.signal() }
        return finished.wait(timeout: deadline) == .success
    }

    public func stop(completion: (@Sendable () -> Void)? = nil) {
        lock.lock(); settings.enabled = false; soundWatchdog = nil; soundMainReadback = nil; lock.unlock()
        work.async {
            self.cancel?()
            self.cancel = nil
            if let completion { self.stopCompletions.append(completion) }
            self.stoppingEngine = true
            self.reconcile()
        }
    }

    private func configuration() -> (settings: OutputEQSettings, mix: MixSettings, measuresProcessedPeak: Bool) {
        lock.lock(); defer { lock.unlock() }
        return (settings, mix, measuresProcessedPeak)
    }

    private func requestedSound() -> URL? {
        lock.lock(); defer { lock.unlock() }
        return soundWatchdog
    }

    /// The last renderer reported through the running Sound state.
    public var soundRendererReadback: SoundReadback? {
        lock.lock(); defer { lock.unlock() }
        return lastRendererReadback
    }

    private func recordSoundReadback(_ session: SoundSession) {
        let readback = session.readback
        lock.lock(); defer { lock.unlock() }
        lastRendererReadback = readback
    }

    private func requestedMainSound() -> SoundReadback? {
        lock.lock(); defer { lock.unlock() }
        return soundMainReadback
    }

    /// Leave an inherited Sound default in place when startup will open its renderer.
    public func recoverSoundAtStartup(expectingMainSound: Bool = false, savedMix: MixSettings) {
        guard !expectingMainSound else { return }
        lock.lock()
        if !settings.enabled { mix = savedMix }
        lock.unlock()
        work.async { [weak self] in
            guard let self else { return }
            let settings = self.configuration().settings
            guard !settings.enabled || !settings.permissionVerified || self.requestedMainSound() == nil else { return }
            self.recoverUnownedSound(preferredUID: nil)
            if self.sound == nil, let current = self.system.defaultOutputUID(),
               current != SoundOutput.uid, !SoundOutput.otherCopyIsRunning {
                SoundRecovery.retireBundledAgent()
            }
        }
    }

    private func pauseHandBack(to uid: String) {
        pausedOutputUID = uid
        onSoundState?(.paused)
        if !stoppingEngine { scheduleReconcile(after: .seconds(1)) }
    }

    /// This explicit choice applies only to the pending switch. Never carry
    /// authorization over to a different output or a later Sound session.
    public func continueAtMacVolume() {
        work.async { [weak self] in
            guard let self, let uid = self.pausedOutputUID, !SoundOutput.otherCopyIsRunning else { return }
            guard let output = HAL.device(uid: uid), SoundOutput.physical(output),
                  SoundOutput.currentUID() == SoundOutput.uid,
                  SoundRecovery.handBack(to: output, floor: .unity, reason: "user chose Mac volume") else {
                self.reconcile()
                return
            }
            self.pausedOutputUID = nil
            self.resetSoundRetry()
            self.blockedSoundOutputUID = uid
            self.soundMainFallbackUID = uid
            self.lock.lock(); self.soundWatchdog = nil; self.lock.unlock()
            self.protectingHandBack = false
            self.stopSound()
            self.soundPhysical.releaseTransitionHold()
            SoundRecovery.restoreVolume(on: output)
            self.onSoundState?(.off)
            self.reconcile()
        }
    }

    private func recoverUnownedSound(preferredUID: String?) {
        guard !SoundRecovery.isQuitting, sound == nil, !SoundOutput.otherCopyIsRunning else { return }
        guard system.defaultOutputUID() == SoundOutput.uid else {
            if pausedOutputUID != nil, system.defaultOutputUID() != nil {
                pausedOutputUID = nil
                onSoundState?(.off)
            }
            return
        }
        let mix = configuration().mix
        if !mix.apps.isEmpty { observeProcessesIfNeeded() }
        let reason = "stale Sound default"
        let hold = updateTransitionHold(mix: mix, arm: true)
        protectingHandBack = !mix.apps.isEmpty
        guard let output = SoundOutput.recoveryOutputs(previousUID: preferredUID ?? "").first else {
            pauseHandBack(to: preferredUID ?? "")
            return
        }
        let floor: SoundRecovery.LevelFloor = hold == .transition ? .unity : .init(mix: mix)
        guard configuration().mix == mix, SoundRecovery.handBack(to: output, floor: floor, reason: reason) else {
            pauseHandBack(to: output.uid)
            return
        }
        if pausedOutputUID != nil { pausedOutputUID = nil; onSoundState?(.off) }
        logSoundHandBack(output: output.name, hold: floor == .unity ? hold : .limited, reason: reason, outcome: "default confirmed")
    }

    private func soundWoke() {
        soundWakeCheck?.cancel()
        soundWakeCheck = nil
        resetSoundRetry()
        soundBluetoothProfile.streamsChanged()
        scheduleReconcile(after: .nanoseconds(0), urgent: true)
    }

    private func observeSoundPower(_ enabled: Bool) {
        let center = NSWorkspace.shared.notificationCenter
        if !enabled {
            soundPowerObservers.forEach(center.removeObserver)
            soundPowerObservers.removeAll()
            soundWakeCheck?.cancel()
            soundWakeCheck = nil
        } else if soundPowerObservers.isEmpty {
            soundPowerObservers = [NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification].map { name in
                center.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                    guard let self else { return }
                    self.work.async {
                        guard self.requestedMainSound() != nil else { return }
                        if name == NSWorkspace.didWakeNotification {
                            MixerTrace.logger.notice("sound route wake")
                            self.soundWoke()
                        } else {
                            MixerTrace.logger.notice("sound route sleep")
                            // Keep the renderer and holds in place. A queued recheck also
                            // runs if macOS resumes without delivering didWake.
                            self.soundWakeCheck?.cancel()
                            let check = DispatchWorkItem { [weak self] in self?.soundWoke() }
                            self.soundWakeCheck = check
                            self.work.asyncAfter(deadline: .now() + .seconds(3), execute: check)
                        }
                    }
                }
            }
        }
    }

    private func observeIfNeeded() {
        guard cancel == nil else { return }
        cancel = system.observe { [weak self] in
            self?.work.async {
                guard let self else { return }
                if self.sound?.isMainRoute == true {
                    self.scheduleReconcile(after: .nanoseconds(0), urgent: true)
                } else {
                    self.scheduleReconcile()
                }
            }
        }
    }

    private func observeSoundDefault(_ enabled: Bool) {
        guard enabled != listeningForSoundDefault else { return }
        var address = HAL.address(SoundOutput.defaultOutput)
        if enabled {
            listeningForSoundDefault = AudioObjectAddPropertyListenerBlock(HAL.system, &address, work, soundDefaultListener) == noErr
        } else {
            AudioObjectRemovePropertyListenerBlock(HAL.system, &address, work, soundDefaultListener)
            listeningForSoundDefault = false
        }
    }

    private func observeSoundRestart(_ enabled: Bool) {
        guard enabled != listeningForSoundRestart else { return }
        var restart = HAL.address(kAudioHardwarePropertyServiceRestarted)
        if enabled {
            listeningForSoundRestart = AudioObjectAddPropertyListenerBlock(HAL.system, &restart, work, soundRestartListener) == noErr
        } else {
            AudioObjectRemovePropertyListenerBlock(HAL.system, &restart, work, soundRestartListener)
            listeningForSoundRestart = false
        }
    }

    private static func sampleRate(_ id: AudioObjectID) -> Double? {
        guard let nominal = HAL.get(id, kAudioDevicePropertyNominalSampleRate, Double(0)),
              nominal.isFinite, nominal > 0 else { return nil }
        return nominal
    }

    private func observeRate(on id: AudioObjectID?) {
        guard id != rateDevice else { return }
        bluetoothProfile.streamsChanged()
        var rate = HAL.address(kAudioDevicePropertyNominalSampleRate)
        var streams = HAL.address(kAudioDevicePropertyStreams, kAudioObjectPropertyScopeOutput)
        if let rateDevice {
            AudioObjectRemovePropertyListenerBlock(rateDevice, &rate, work, rateListener)
            AudioObjectRemovePropertyListenerBlock(rateDevice, &streams, work, rateListener)
        }
        rateDevice = nil
        if let id, AudioObjectAddPropertyListenerBlock(id, &rate, work, rateListener) == noErr {
            rateDevice = id
            AudioObjectAddPropertyListenerBlock(id, &streams, work, rateListener)
        }
    }

    private func observeProcessesIfNeeded() {
        guard processMonitor == nil, #available(macOS 14.2, *) else { return }
        let monitor = makeProcessMonitor(work) { [weak self] apps, bypass, snapshot in
            guard let self else { return }
            if self.observedApps != apps {
                self.observedApps = apps
                self.onMixApps?(apps)
            }
            self.processChanges.observe(snapshot)
            if self.callBypass != bypass {
                let previous = self.callBypass
                self.callBypass = bypass
                self.logCallChange(from: previous, to: bypass)
            }
            let (settings, mix, _) = self.configuration()
            if self.sound != nil || self.protectingHandBack {
                _ = self.updateTransitionHold(mix: mix, arm: self.protectingHandBack)
            }
            self.suspendIfUnprotected(settings: settings, mix: mix)
            let callsActive = !bypass.processIDs.isEmpty
            if callsActive && self.sound?.isMainRoute == true {
                self.bluetoothDirectChanged = true
                self.scheduleReconcile(after: .nanoseconds(0), urgent: true)
            } else {
                self.scheduleReconcile()
            }
        }
        processMonitor = monitor
        updateBluetoothMicWatch()
        monitor.refresh()
    }

    private func updateBluetoothMicWatch() {
        processMonitor?.onBluetoothMicUse = watchesBluetoothMic ? { [weak self] use in
            self?.onBluetoothMicUse?(use)
        } : nil
    }

    private func stopObservingProcesses(publishEmpty: Bool = true) {
        processMonitor?.stop(); processMonitor = nil
        if publishEmpty { observedApps = nil; onMixApps?([]) }
        processChanges = MixerProcessChanges()
        callBypass = CallBypass(processIDs: [], names: [])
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

    private func scheduleReconcile(after delay: DispatchTimeInterval = .milliseconds(50), urgent: Bool = false) {
        guard configuration().settings.enabled || sound != nil || soundServiceRestarted || protectingHandBack else { return }
        if urgent { pendingReconcile?.cancel() }
        else if pendingReconcile != nil { return }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingReconcile = nil
            self.reconcile()
        }
        pendingReconcile = item
        work.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func reportFailures(_ ids: Set<String>) {
        if ids != failedApps { failedApps = ids; onMixFailures?(ids) }
        failedWhilePlaying = Set(liveApps.filter { ids.contains($0.id) && $0.isPlaying }.map(\.id))
    }

    private func hold(_ processes: Set<AudioObjectID>, on dev: AudioDeviceInfo, trace: MixerTrace) -> Bool {
        let observed = processChanges.observed?.identities ?? [:]
        var held = heldProcessIdentities[dev.uid] ?? [:]
        let reassigned = reassignedProcesses
        let refreshing = processes.intersection(muteCoverage.processes(on: dev.uid)).filter { id in
            guard let old = held[id], let new = observed[id] else { return reassigned.contains(id) }
            return old != new
        }
        let covered = muteCoverage.covers(processes, on: dev.uid, refreshing: refreshing)
        let phase = covered ? .stereo : profile(for: dev, expectedRate: trace.rate)
        let protected = muteCoverage.protect(processes, on: dev.uid, profile: phase, refreshing: refreshing) { missing in
            guard #available(macOS 14.2, *) else { return nil }
            do {
                trace.log("hold opening", reason: "mixer transition", kind: "this output only", gapStart: gapStart)
                let held = try MuteHold(processes: missing.sorted(), deviceUID: dev.uid) {
                    self.profile(for: dev, expectedRate: trace.rate) == .stereo
                }
                trace.log(held.confirmed ? "hold" : "hold unconfirmed", reason: "mixer transition",
                          kind: "this output only", gapStart: gapStart)
                return held
            } catch {
                trace.log("hold failed", reason: "\(error)", kind: "this output only", gapStart: gapStart)
                return nil
            }
        }
        if protected {
            held.merge(observed.filter { processes.contains($0.key) }) { _, new in new }
            heldProcessIdentities[dev.uid] = held
        }
        return protected
    }

    private func retainMuteCoverage(_ reduced: Set<AudioObjectID>, stale: Set<AudioObjectID> = []) {
        let observed = processChanges.observed
        let bypassed = Set(callBypass.processIDs)
        let uncertain = muteCoverage.processes.subtracting(reduced).subtracting(bypassed).filter { id in
            guard let observed else { return true }
            if observed.identities[id]?.owner != nil { return false }
            let identities = heldProcessIdentities.values.compactMap { $0[id] }
            return identities.isEmpty || !identities.allSatisfy {
                observed.confirmedExit(id, identity: $0, hasExited: MixProcessMonitor.hasExited)
            }
        }
        muteCoverage.retain(reduced.union(stale), uncertain: uncertain)
        for uid in Array(heldProcessIdentities.keys) {
            let heldIDs = muteCoverage.processes(on: uid)
            heldProcessIdentities[uid] = heldIDs.isEmpty ? nil : heldProcessIdentities[uid]?.filter { heldIDs.contains($0.key) }
        }
    }

    private func releaseMuteCoverage() {
        muteCoverage.release()
        heldProcessIdentities.removeAll()
    }

    private func profile(for dev: AudioDeviceInfo, expectedRate: Double) -> BluetoothMixerProfile.Phase {
        guard dev.transport == .bluetooth else { return .stereo }
        let current = Self.sampleRate(dev.objectID)
        let phase = bluetoothProfile.observe(deviceID: dev.objectID, rate: current, now: .now())
        return current == expectedRate ? phase : .settling
    }

    private func unresolvedAdjusted(_ adjusted: MixTapPlan, mix: MixSettings) -> Set<AudioObjectID> {
        processChanges.unresolvedAdjusted(in: adjusted, mix: mix, applied: appliedProcessIdentities,
                                          held: muteCoverage.processes, bypassed: Set(callBypass.processIDs))
    }

    private func suspendIfUnprotected(settings: OutputEQSettings, mix: MixSettings) {
        guard settings.enabled, settings.permissionVerified, let c = chain, let route = attemptedRoute else { return }
        let adjusted = tapPlan(for: mix).adjusted(by: mix)
        let unsafe = route.unprotected(adjusted, routedApps: c.appIDs, fallback: fallback, mix: mix,
                                       reassigned: reassignedProcesses)
        // A stale shared stream can still replay an adjusted app, even when
        // Core Audio is holding down that app's direct output.
        if !unsafe.apps.isEmpty || !unresolvedAdjusted(adjusted, mix: mix).isEmpty
            || (c.kind == "all outputs" && !mix.apps.isEmpty) { suspendRendering(c) }
    }

    private func suspendRendering(_ c: TapChain) {
        if gapStart == nil { gapStart = DispatchTime.now().uptimeNanoseconds }
        c.suspend()
    }

    private func teardown(reason: String, keepRack: Bool = false, trace: MixerTrace? = nil) {
        fadeCheck?.cancel(); fadeCheck = nil; fadeDeadline = nil
        meter?.cancel(); meter = nil; readyDeadline = nil
        if let c = chain, c.tracksStandardHandBackIO, !c.renderedAfterActivation {
            c.logStandardHandBackIO(event: reason, defaultUID: SoundOutput.currentUID(), soundRendererHealthy: soundRendererHealthy)
        }
        chain?.stop(reason: reason, currentTrace: trace, currentGap: gapStart)
        chain = nil
        appliedProcessIdentities.removeAll()
        staleProcessIDs.removeAll()
        appliedSettings = nil
        if !keepRack { rack.clear() }
    }

    private func turnOff(settings: OutputEQSettings, mix: MixSettings, reason: String) {
        if let sound {
            if soundHandBack?.needsPriming != false || soundHandBack?.isStandardPlayback == true {
                giveSoundBack(to: sound.handBackOutput, reason: reason, needsPriming: false)
            }
            if advanceSoundHandBack(settings: settings, mix: mix) {
                guard stoppingEngine, pausedOutputUID != nil else { return }
                // A permission pause or feature stop keeps the protected fallback.
                stopSound()
            }
        }
        pendingReconcile?.cancel(); pendingReconcile = nil
        standardHandBackRenderDeadline = nil
        standardHandBackRenderTimedOut = false
        observeRate(on: nil)
        if protectingHandBack {
            _ = updateTransitionHold(mix: mix, arm: true)
            protectingHandBack = !mix.apps.isEmpty
        }
        if !watchesBluetoothMic && !protectingHandBack { stopObservingProcesses() }
        onCallBypass?([])
        handsFreeDevice = nil
        recoverUnownedSound(preferredUID: settings.targetUID)
        resetMainSound()
        soundPhysical.releaseHolds()
        teardown(reason: reason, trace: currentTrace)
        releaseMuteCoverage()
        attemptedRoute = nil; fallback = nil; attemptedFallback = nil; restartRequested = false
        gapStart = nil; currentTrace = nil
        reportFailures([]); onState?(.off)
        stoppingEngine = false
        let completions = stopCompletions
        stopCompletions.removeAll()
        completions.forEach { $0() }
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
        guard !SoundRecovery.isQuitting else { return }
        let (s, mix, measuresProcessedPeak) = configuration()
        if soundServiceRestarted {
            soundServiceRestarted = false
            soundRendererNeedsRestart = sound != nil
            resetSoundRetry(serviceRestarted: true)
            blockedSoundOutputUID = nil
            restartRequested = true
            soundPhysical.releaseTransitionHold()
            if sound != nil { protectingHandBack = true }
            lastExternalOutput = nil
            // Old process and device IDs are invalid. Refresh membership and
            // arm the new hold before rebuilding any renderer or standing hold.
            if processMonitor != nil { stopObservingProcesses(publishEmpty: false) }
            observeProcessesIfNeeded()
            if protectingHandBack { _ = updateTransitionHold(mix: mix, arm: true) }
            observeSoundDefault(false)
            observeSoundDefault(sound != nil)
            observeRate(on: nil)
            soundPhysical.pauseDirectRoutes()
            soundPhysical.releaseHolds()
            releaseMuteCoverage()
            observeSoundRestart(false)
            observeSoundRestart(s.enabled || protectingHandBack)
        }
        guard s.enabled else {
            let reason = stoppingEngine ? "engine stopped" : "equalizer disabled"
            turnOff(settings: s, mix: mix, reason: reason)
            return
        }
        observeProcessesIfNeeded()
        if bluetoothDirectChanged {
            bluetoothDirectChanged = false
            soundPhysical.pauseBluetoothRoutes()
        }
        let currentSoundDefault = sound != nil ? SoundOutput.currentUID() : nil
        if let sound {
            _ = protectExternalSoundChange(current: currentSoundDefault, mix: mix)
            if currentSoundDefault == SoundOutput.uid, !sound.rendererHealthy, !protectingHandBack {
                protectingHandBack = !mix.apps.isEmpty
                _ = updateTransitionHold(mix: mix, arm: true)
            }
        }
        if let recoveryDefaultUID, let current = SoundOutput.currentUID(), current != recoveryDefaultUID {
            resetSoundRetry()
            if requestedSound() != nil {
                failSound(SoundSession.Problem.changedOutput)
            } else {
                blockedSoundOutputUID = current
                onSoundState?(.failed(SoundSession.Problem.changedOutput.localizedDescription))
            }
        }
        let readback = requestedMainSound()
        if soundHandBack == nil {
            if standardHandBackBlocked, let sound, s.permissionVerified,
               currentSoundDefault == SoundOutput.uid || currentSoundDefault == nil {
                // Keep maintaining the live Sound route after a failed explicit
                // switch. A physical default change can still end the session.
                if !sound.isMainRoute { return }
                if reconcileMainSound(s, mix: mix, readback: sound.readback) {
                    processChanges.didReconcile()
                    return
                }
                if soundHandBack == nil { return }
            } else if let readback, s.permissionVerified {
                observeSoundPower(true)
                if reconcileMainSound(s, mix: mix, readback: readback) {
                    processChanges.didReconcile()
                    return
                }
            } else if let sound, sound.isMainRoute {
                if s.permissionVerified {
                    let target = system.devices().first { $0.uid == s.targetUID && SoundOutput.physical($0) } ?? sound.output
                    giveSoundBack(to: target, reason: SoundHandBack.standardPlaybackReason)
                } else {
                    giveSoundBack(to: sound.handBackOutput, reason: "audio permission unavailable", needsPriming: false)
                    resetMainSound()
                }
            } else if requestedSound() == nil {
                resetMainSound()
            }
        }
        // Recover a stale default only when reconciliation continues to another route.
        recoverUnownedSound(preferredUID: s.targetUID)
        if sound == nil && pausedOutputUID != nil { return }
        if advanceSoundHandBack(settings: s, mix: mix) { return }
        if let watchdog = requestedSound(), sound?.isMainRoute == false, soundHandBack == nil {
            onCallBypass?([])
            do {
                try runSound(s, mix: mix, watchdog: watchdog)
                return
            } catch {
                failSound(error)
                if advanceSoundHandBack(settings: s, mix: mix) { return }
            }
        }
        if soundHandBack == nil, requestedSound() == nil, let sound, !sound.isMainRoute {
            giveSoundBack(to: sound.handBackOutput, reason: SoundHandBack.standardPlaybackReason)
            if advanceSoundHandBack(settings: s, mix: mix) { return }
        }
        onCallBypass?(callBypass.names)
        let livePlan = tapPlan(for: mix)
        let adjusted = livePlan.adjusted(by: mix)
        let reduced = Set(adjusted.apps.flatMap(\.processes))

        let devices = system.devices()
        let followingHandBackDefault = protectingHandBack || standardHandBackRenderDeadline != nil
        let handBackUID = soundHandBack.map { handBackTarget(for: $0).uid }
            ?? (followingHandBackDefault ? SoundOutput.currentUID() : nil)
        let uid = handBackUID ?? soundMainFallbackUID ?? s.targetUID ?? system.defaultOutputUID()
        let dev = devices.first { $0.uid == uid && ($0.hasOutput || $0.transport == .bluetooth) }
        if let c = chain, uid != c.deviceUID, c.kind == "all outputs" { suspendRendering(c) }
        guard let dev, dev.transport != .virtual, dev.transport != .aggregate else {
            soundPhysical.releaseHolds()
            observeRate(on: nil)
            handsFreeDevice = nil
            let message = dev.map { "\($0.name) is a virtual device (eqMac?). Pick a real output, or quit eqMac." } ?? "No output device"
            if gapStart == nil, chain != nil { gapStart = DispatchTime.now().uptimeNanoseconds }
            teardown(reason: message, trace: currentTrace)
            attemptedRoute = nil; fallback = nil; attemptedFallback = nil
            reportFailures(Set(adjusted.apps.map(\.id)))
            onState?(.unavailable(message))
            return
        }

        observeRate(on: dev.objectID)
        let nominal = dev.hasOutput ? Self.sampleRate(dev.objectID) : nil
        let rate = nominal ?? 48_000
        if dev.transport == .bluetooth {
            let phase = bluetoothProfile.observe(deviceID: dev.objectID, rate: nominal, now: .now())
            switch phase {
            case .settling:
                if nominal.map({ dev.isHandsFree(at: $0) }) == true, let c = chain { suspendRendering(c) }
                // Keep the existing IO in place until the new profile's rate is stable.
                if !standardHandBackRenderTimedOut || nominal != nil { scheduleReconcile(after: .milliseconds(100)) }
                return
            case .handsFree:
                if let handBack = soundHandBack {
                    soundHandBack = SoundHandBack(device: dev, reason: handBack.reason,
                                                  failure: SoundSession.Problem.handsFreeOutput.errorDescription,
                                                  needsPriming: false, deadline: handBack.deadline)
                    if advanceSoundHandBack(settings: s, mix: mix) { return }
                }
                let trace = MixerTrace(device: dev.name, rate: rate, mix: mix)
                let entering = handsFreeDevice != dev.uid
                if entering {
                    trace.log("bypass", reason: "Bluetooth hands-free rate", kind: "direct", gapStart: gapStart)
                    handsFreeDevice = dev.uid
                    if let c = chain { suspendRendering(c) }
                    if chain != nil {
                        trace.log("teardown starting", reason: "Bluetooth hands-free rate", kind: "direct", gapStart: gapStart)
                    }
                    teardown(reason: "Bluetooth hands-free rate", trace: currentTrace)
                    attemptedRoute = nil; fallback = nil; attemptedFallback = nil
                    currentTrace = nil; gapStart = nil
                }
                // Reuse confirmed stereo holds. Updating existing membership lets a late
                // input client play directly without starting replacement IO at 16 kHz.
                if s.permissionVerified { retainMuteCoverage(reduced) }
                else { releaseMuteCoverage() }
                let muted = muteCoverage.covers(reduced, on: dev.uid)
                    || (protectingHandBack && reduced.isSubset(of: soundPhysical.transitionProcesses))
                if entering {
                    trace.log("bypass ready", reason: muted ? "app mute active" : "native playback",
                              kind: "direct", gapStart: nil)
                }
                standardHandBackRenderDeadline = nil
                reportFailures(muted ? [] : Set(adjusted.apps.map(\.id)))
                onState?(.handsFree(muted: muted))
                return
            case .stereo: break
            }
        }

        handsFreeDevice = nil
        if let watchdog = requestedSound(), soundHandBack == nil, soundRetry.attempt(at: .now()) != nil {
            onCallBypass?([])
            do {
                try runSound(s, mix: mix, watchdog: watchdog)
                releaseMuteCoverage()
                return
            } catch {
                if case .recoveryTimeout = error as? SoundSession.Problem {
                    _ = recordSoundFailure(error, target: dev)
                } else { failSound(error) }
            }
        }
        if s.permissionVerified {
            let unresolved = unresolvedAdjusted(adjusted, mix: mix)
            if !unresolved.isEmpty {
                // A replacement shared tap could replay this client at unity while its
                // native output is held. Wait for attribution before replacing the route.
                if let c = chain { suspendRendering(c) }
                let protected = reduced.union(unresolved)
                retainMuteCoverage(protected, stale: staleProcessIDs)
                if soundHandBack == nil {
                    _ = hold(protected, on: dev, trace: MixerTrace(device: dev.name, rate: rate, mix: mix))
                }
                if !standardHandBackRenderTimedOut { scheduleReconcile(after: .seconds(1)) }
                return
            }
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
        let reassigned = reassignedProcesses
        var reason = startTimedOut ? "IO confirmation timed out" :
            route.rebuildReason(after: attemptedRoute, restart: restartRequested, retry: retry, layoutFailed: badLayout)
        if reason == nil, !callActive, !reassigned.isEmpty { reason = "audio processes changed" }
        var retained: MixerRetainedRoute?
        if let c = chain, c.muted, c.renderedAt != 0, !c.suspended, c.failedApps.isEmpty, fallback == nil,
           !callActive, fadeDeadline == nil, !startTimedOut, reassigned.isEmpty,
           let previous = attemptedRoute, let observed = processChanges.observed,
           route.rebuildReason(after: previous, restart: restartRequested, retry: retry, layoutFailed: badLayout,
                               ignoringProcessChanges: true) == nil {
            retained = MixerRetainedRoute(applied: previous.plan, identities: appliedProcessIdentities,
                                          desired: livePlan, mix: mix, observed: observed,
                                          handled: processChanges.handled, hasExited: MixProcessMonitor.hasExited)
            if retained != nil { reason = nil }
        }
        if s.permissionVerified {
            retainMuteCoverage(reduced, stale: retained?.stale ?? [])
        } else {
            releaseMuteCoverage()
        }
        if reason == nil, fadeDeadline == nil, chain?.suspended != true {
            if let c = chain, let old = appliedSettings {
                c.updateGains(mix)
                if old.profile(for: dev.uid) != s.profile(for: dev.uid) { c.processor.update(s.profile(for: dev.uid)) }
                if old.dynamics != s.dynamics { c.dynamics.update(s.dynamics) }
                if !c.isPrimed, old.plugins != s.plugins { rack.apply(slots: s.plugins, sampleRate: rate) }
                appliedSettings = s
                currentTrace = trace
                if c.isPrimed { _ = advanceSoundHandBack(settings: s, mix: mix) }
            }
            if soundHandBack == nil, s.permissionVerified, !hold(reduced, on: dev, trace: trace) {
                scheduleReconcile(after: .seconds(1))
            }
            if let retained {
                staleProcessIDs = retained.stale
                for (app, count) in retained.exits.sorted(by: { $0.key < $1.key }) {
                    MixerTrace.logger.notice("skip rebuild reason=process exited app=\(app, privacy: .public) processes=\(count, privacy: .public)")
                }
                for app in retained.joins.sorted() {
                    MixerTrace.logger.notice("skip rebuild reason=full-volume join app=\(app, privacy: .public)")
                }
            }
            processChanges.didReconcile()
            failedWhilePlaying.formIntersection(liveApps.filter(\.isPlaying).map(\.id))
            return
        }

        let bypassChanged = attemptedRoute?.bypassedProcesses != route.bypassedProcesses
        if soundHandBack == nil, s.permissionVerified, !hold(reduced, on: dev, trace: trace) {
            if let c = chain {
                suspendIfUnprotected(settings: s, mix: mix)
                // A dedicated call tap stays in place until the other apps are protected.
                if #available(macOS 14.2, *), let previous = attemptedRoute {
                    let started = Set(route.bypassedProcesses).subtracting(previous.bypassedProcesses)
                    if !started.isEmpty, profile(for: dev, expectedRate: rate) == .stereo { c.excludeFromSharedTap(started) }
                }
                reportFailures(Set(adjusted.apps.map(\.id)))
                scheduleReconcile(after: .seconds(1))
                return
            }
            // With no previous route, start gain control even if the independent
            // hold failed. The next reconciliation can still establish coverage.
            scheduleReconcile(after: .seconds(1))
        }
        if soundPhysical.hasHolds, !s.permissionVerified { soundPhysical.releaseHolds() }
        guard profile(for: dev, expectedRate: rate) == .stereo else { scheduleReconcile(); return }
        if !reassigned.isEmpty { suspendIfUnprotected(settings: s, mix: mix) }
        if !startTimedOut, !bypassChanged, let c = chain, fadeBeforeRebuild(c) { return }
        let buildReason = reason ?? "resume mixer routing"
        let canReduce = plan != desiredFallback.separate
        let path = MixerBuildPath(sameRoute: attemptedRoute == route, ioFailed: badLayout || startTimedOut,
                                  restart: restartRequested, usingFallback: fallback != nil, canReduce: canReduce)
        let ioError: TapChain.BuildError = startTimedOut ? .noRender : .mixLayout
        let fadeIn = chain != nil || !adjusted.apps.isEmpty
        let primingHandBack = soundHandBack != nil
        let keepRack = primingHandBack || (chain?.sampleRate == rate && appliedSettings?.plugins == s.plugins)
        if gapStart == nil { gapStart = DispatchTime.now().uptimeNanoseconds }
        teardown(reason: buildReason, keepRack: keepRack, trace: currentTrace)
        restartRequested = false
        attemptedRoute = route
        processChanges.didReconcile()
        fallback = nil
        attemptedFallback = desiredFallback
        currentTrace = trace

        do {
            if !keepRack { rack.apply(slots: s.plugins, sampleRate: rate) }
            func start(plan: MixTapPlan, gain: Float = 1, reason: String) throws -> TapChain {
                let canOpen = { self.profile(for: dev, expectedRate: rate) == .stereo }
                let candidate = try TapChain(deviceUID: dev.uid, sampleRate: rate, muted: s.permissionVerified,
                                             renders: true, profile: s.profile(for: dev.uid), dynamics: s.dynamics,
                                             rack: rack, mix: mix, plan: plan, fadeIn: fadeIn, sharedGain: gain,
                                             trace: trace, reason: reason, gapStart: gapStart,
                                             measuresOutputPeak: measuresProcessedPeak,
                                             bypassedProcesses: route.bypassedProcesses, primed: primingHandBack,
                                             tracksStandardHandBackIO: standardHandBackRenderDeadline != nil,
                                             canOpen: canOpen)
                do { try candidate.start(canOpen: canOpen) }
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
            let dedicated = (fallback?.separate ?? plan).apps.filter { c.appIDs.contains($0.id) }
            let routedIDs = Set(dedicated.flatMap(\.processes))
            appliedProcessIdentities = processChanges.observed?.identities.filter { routedIDs.contains($0.key) } ?? [:]
            appliedSettings = s
            reportFailures(failures)
            readyDeadline = .now() + .milliseconds(1500)
            if c.tracksStandardHandBackIO {
                c.logStandardHandBackIO(event: "started", defaultUID: SoundOutput.currentUID(), soundRendererHealthy: soundRendererHealthy)
            }
            startMeter()
        } catch {
            if !primingHandBack { rack.clear() }
            if primingHandBack || (protectingHandBack && !standardHandBackRenderTimedOut) {
                restartRequested = true
                scheduleReconcile(after: .seconds(1))
            }
            if profile(for: dev, expectedRate: rate) != .stereo {
                scheduleReconcile()
                return
            }
            reportFailures(Set(plan.apps.map(\.id)).union(adjusted.apps.map(\.id)))
            onState?(.failed("\(error)"))
        }
    }

    private func resetMainSound() {
        observeSoundPower(false)
        if sound == nil && !protectingHandBack { observeSoundRestart(false) }
        soundSelection = SoundMainSelection()
        soundMainFallbackUID = nil
        resetSoundRetry()
        blockedSoundOutputUID = nil
    }

    private func resetSoundRetry(serviceRestarted: Bool = false) {
        recoveryDefaultUID = nil
        soundAttempt = nil
        soundRetryWork?.cancel()
        soundRetryWork = nil
        soundRetry = SoundRouteRetry(serviceRestarted: serviceRestarted)
    }

    @discardableResult
    private func recordSoundFailure(_ error: Error, target: AudioDeviceInfo?, reason: String = "renderer unavailable") -> Bool {
        let retry = soundRetry.recordFailure(error, at: .now())
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        let keepInheritedDefault = sound == nil && soundRetry.isPending && SoundOutput.currentUID() == SoundOutput.uid
        if case .recoveryTimeout = error as? SoundSession.Problem, soundRetry.isPending {
            // Keep a one-session request alive. Publishing .failed clears it in AudioModel.
            observeSoundDefault(false)
        } else if requestedSound() != nil, sound == nil {
            failSound(error)
        } else if keepInheritedDefault {
            MixerTrace.logger.notice("sound route inherited default waiting reason=\(message, privacy: .public)")
        } else {
            if sound == nil {
                observeSoundDefault(false)
                recoverUnownedSound(preferredUID: target?.uid)
            }
            MixerTrace.logger.error("sound route fallback: \(message, privacy: .public)")
            // A failed standard build may have seen the same stale device as Sound.
            if chain == nil, attemptedRoute != nil { restartRequested = true }
            if let output = target ?? sound?.output {
                giveSoundBack(to: output, reason: reason, failure: message)
            }
            if pausedOutputUID == nil { onSoundState?(.failed(message)) }
        }
        soundRetryWork?.cancel()
        soundRetryWork = nil
        switch retry {
        case .scheduled(let attempt, let delayMS):
            MixerTrace.logger.notice("sound route retry scheduled attempt=\(attempt) delay_ms=\(delayMS)")
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.soundRetryWork = nil
                self.reconcile()
            }
            soundRetryWork = item
            work.asyncAfter(deadline: .now() + .milliseconds(delayMS), execute: item)
        case .exhausted:
            MixerTrace.logger.error("sound route retry exhausted")
        case .blocked:
            break
        }
        return keepInheritedDefault
    }

    private func reconcileMainSound(_ settings: OutputEQSettings, mix: MixSettings, readback: SoundReadback) -> Bool {
        if let sound, !sound.isMainRoute {
            giveSoundBack(to: sound.handBackOutput, reason: "change Sound playback mode")
            return false
        }
        observeSoundRestart(true)
        let currentID = HAL.defaultDevice(SoundOutput.defaultOutput)
        let current = currentID.flatMap { HAL.string($0, kAudioDevicePropertyDeviceUID) }
        if sound == nil {
            // Neither a Sound takeover nor a standard capture can safely start
            // until Core Audio can identify the default.
            guard current != nil else {
                if let attempt = soundRetry.attempt(at: .now()) {
                    logSoundRetryAttempt(attempt)
                    recordSoundFailure(SoundSession.Problem.defaultOutputUnavailable, target: nil)
                }
                return true
            }
            if soundRetry.waitingForDefault { resetSoundRetry() }
        }
        if let current, current != SoundOutput.uid {
            let transport = currentID.flatMap { HAL.get($0, kAudioDevicePropertyTransportType, UInt32(0)) }.map(AudioTransport.init)
            if current.hasPrefix("gg.tico.whopper.") || current == WhopperMic.uid || transport == .virtual || transport == .aggregate {
                if sound != nil { finishHandBack(primed: nil, settings: settings) }
                soundMainFallbackUID = nil
                return false
            }
        }
        let selected = current.flatMap {
            let renderer = sound?.output.uid ?? ($0 == SoundOutput.uid ? SoundRecovery.previousOutputUID() : nil)
            return soundSelection.select(picker: settings.targetUID, current: $0, renderer: renderer)
        } ?? settings.targetUID ?? soundAttempt?.uid
        if let sound, let current, current != SoundOutput.uid, !soundRendererNeedsRestart {
            guard sound.canReclaimDefault else {
                let output = SoundOutput.current()
                if let output, SoundOutput.physical(output) {
                    soundMainFallbackUID = output.uid
                    blockedSoundOutputUID = output.uid
                }
                finishHandBack(primed: nil, settings: settings)
                onSoundState?(.failed(SoundSession.Problem.stoppedRendering.errorDescription ?? "Whoprrr Sound stopped."))
                return false
            }
            do {
                try sound.reclaimDefault(from: current)
                soundPhysical.pauseDirectRoutes()
            } catch {
                if SoundOutput.currentUID() == SoundOutput.uid {
                    giveSoundBack(to: sound.handBackOutput, reason: "macOS did not return to Sound")
                } else {
                    finishHandBack(primed: nil, settings: settings)
                }
                return false
            }
        }
        let outputs = system.devices().filter(SoundOutput.physical)
        if sound != nil, let current, current != SoundOutput.uid, selected == current,
           !soundRendererNeedsRestart,
           !outputs.contains(where: { $0.uid == current }) {
            // Bluetooth can temporarily have no output channels while changing profiles.
            scheduleReconcile(after: .milliseconds(100))
            return true
        }
        let target = outputs.first(where: { $0.uid == selected })
            ?? outputs.first(where: { $0.transport == .builtIn }) ?? outputs.first
        let uid = selected ?? soundAttempt?.uid ?? target?.uid
        if let fallbackUID = target?.uid ?? uid {
            soundMainFallbackUID = fallbackUID
            if blockedSoundOutputUID == fallbackUID { return false }
            blockedSoundOutputUID = nil
        }
        if let previous = soundAttempt, previous.readback != readback
            || (previous.uid != nil && uid != nil && previous.uid != uid) {
            resetSoundRetry(serviceRestarted: soundRendererNeedsRestart)
        }
        soundAttempt = SoundAttempt(uid: uid, readback: readback)
        if let target, !SoundPhysicalRoutes.canUseSound(target) {
            resetSoundRetry()
            giveSoundBack(to: target, reason: "output uses standard playback")
            return false
        }
        guard let attempt = soundRetry.attempt(at: .now()) else {
            return sound == nil && soundRetry.isPending && current == SoundOutput.uid
        }
        guard let current, let target else {
            logSoundRetryAttempt(attempt)
            return recordSoundFailure(SoundSession.Problem.missingOutput, target: target)
        }
        // A restarted renderer must rebuild its gain table before it can take the default.
        if soundRendererNeedsRestart, current != SoundOutput.uid {
            logSoundRetryAttempt(attempt)
            recordSoundFailure(SoundSession.Problem.stoppedRendering, target: target, reason: "Core Audio restarted")
            return false
        }
        let nominal = Self.sampleRate(target.objectID)
        observeRate(on: target.objectID)
        if target.transport == .bluetooth, nominal != nil || (sound != nil && !soundRendererNeedsRestart) {
            switch soundBluetoothProfile.observe(deviceID: target.objectID, rate: nominal, now: .now()) {
            case .settling:
                if let sound, sound.output.uid == target.uid, nominal.map({ target.isHandsFree(at: $0) }) == true {
                    sound.pauseRendererForBluetooth()
                }
                scheduleReconcile(after: .milliseconds(100))
                // A crash can leave Sound selected while this app waits for the
                // Bluetooth clock. Keep the inherited default for the renderer.
                return sound != nil || current == SoundOutput.uid
            case .handsFree:
                resetSoundRetry()
                giveSoundBack(to: target, reason: "Bluetooth hands-free",
                              failure: SoundSession.Problem.handsFreeOutput.errorDescription)
                return false
            case .stereo: break
            }
        }
        guard nominal != nil else {
            logSoundRetryAttempt(attempt)
            return recordSoundFailure(SoundSession.Problem.missingOutput, target: target)
        }
        logSoundRetryAttempt(attempt)

        let processes = processChanges.observed
        if (attempt > 0 || soundRendererNeedsRestart), !mix.apps.isEmpty, processes == nil {
            return recordSoundFailure(SoundSession.Problem.processesUnavailable, target: target)
        }
        let calls = Set(callBypass.processIDs).union(processes?.soundCallProcesses ?? [])
        let pids = Set(calls.compactMap {
            HAL.get($0, kAudioProcessPropertyPID, pid_t(0)).flatMap { $0 > 1 ? $0 : nil }
        }).sorted()
        let moving = current != SoundOutput.uid || sound?.output.uid != target.uid
        do {
            if moving { soundPhysical.pauseDirectRoutes() }
            try soundPhysical.arm(devices: outputs, target: target, moving: moving, mix: mix,
                                  apps: liveApps, processes: processes?.ids ?? [], excluding: calls,
                                  keeping: sound?.output.uid)

            if let sound {
                let restarted = soundRendererNeedsRestart
                let rebuilt = try sound.follow(settings, mix: mix, apps: liveApps, target: target,
                                               callPIDs: pids, processes: processes, serviceRestarted: restarted) {
                    onSoundState?(.reconnecting(output: target.name, uid: target.uid))
                }
                if rebuilt {
                    if SoundRecovery.restoreVolume(on: sound.output) { sound.volumeBridge.synchronize(output: sound.output) }
                    observeSoundVolume(sound, renew: restarted)
                    recordSoundReadback(sound)
                    onSoundState?(.running(output: target.name, uid: target.uid))
                    onState?(.running(device: target.name, muted: true))
                }
            } else {
                if attempt == 0 { onSoundState?(.starting) }
                let primed = chain != nil
                _ = updateTransitionHold(mix: mix, arm: false)
                observeSoundDefault(true)
                let session = try SoundSession(settings: settings, mix: mix, apps: liveApps, rack: rack,
                                               watchdog: nil, preferredReadback: readback, target: target,
                                               callPIDs: pids, processes: processes, primed: primed) {
                    self.startStillRequested(settings, mix: mix, readback: readback, watchdog: nil)
                }
                teardown(reason: "switch to Whoprrr Sound", keepRack: true, trace: currentTrace)
                attemptedRoute = nil; fallback = nil; attemptedFallback = nil; restartRequested = false
                gapStart = nil; currentTrace = nil
                if primed { session.activateRenderer() }
                attachSound(session)
                releaseMuteCoverage()
                scheduleReconcile(after: .milliseconds(350))
            }
            soundRendererNeedsRestart = false
            if attempt > 0 { MixerTrace.logger.notice("sound route retry recovered attempt=\(attempt)") }
            resetSoundRetry()
            if let soundID = HAL.defaultDevice(SoundOutput.defaultOutput), SoundOutput.currentUID() == SoundOutput.uid {
                if protectingHandBack {
                    protectingHandBack = false
                    soundPhysical.releaseTransitionHold()
                    _ = updateTransitionHold(mix: mix, arm: false)
                }
                reportFailures(soundPhysical.updateDirectRoutes(devices: outputs, sound: soundID, settings: settings,
                                                                mix: mix, apps: liveApps, calls: calls))
                soundPhysical.releaseCovered(on: soundPhysical.coveredDirectOutputs, keeping: target.uid)
            }
            onCallBypass?(callBypass.names)
            return true
        } catch {
            if case .recoveryTimeout = error as? SoundSession.Problem { recoveryDefaultUID = current }
            return recordSoundFailure(error, target: target)
        }
    }

    private func logSoundRetryAttempt(_ attempt: Int) {
        if attempt > 0 { MixerTrace.logger.notice("sound route retry attempt=\(attempt)") }
    }

    private func logSoundHandBack(output: String, hold: SoundHandBack.Hold, reason: String, outcome: String) {
        let level: OSLogType = hold == .failed ? .error : .default
        MixerTrace.logger.log(level: level, "sound route hand-back output=\(output, privacy: .public) hold=\(hold.rawValue, privacy: .public) reason=\(reason, privacy: .public) outcome=\(outcome, privacy: .public)")
    }

    private func updateTransitionHold(mix: MixSettings, arm: Bool) -> SoundHandBack.Hold {
        let snapshot = processChanges.observed
        let calls = Set(callBypass.processIDs).union(snapshot?.soundCallProcesses ?? [])
        let adjusted = tapPlan(for: mix).adjusted(by: mix)
        let unresolved = processChanges.unresolvedAdjusted(in: adjusted, mix: mix, applied: appliedProcessIdentities,
                                                           held: soundPhysical.transitionProcesses, bypassed: calls)
        let hold = soundPhysical.transitionHold(mix: mix, apps: liveApps, unresolved: unresolved,
                                                excluding: calls, arm: arm)
        return snapshot == nil && !mix.apps.isEmpty ? .pending : hold
    }

    private func protectExternalSoundChange(current: String?, mix: MixSettings) -> SoundHandBack.Hold? {
        let hold = SoundHandBack.protectExternalChange(to: current, soundUID: SoundOutput.uid) {
            protectingHandBack = !mix.apps.isEmpty
            return updateTransitionHold(mix: mix, arm: true)
        }
        guard let current, let hold else {
            lastExternalOutput = nil
            return nil
        }
        let status: SoundHandBack.Hold = hold == .pending && !soundRendererHealthy ? .failed : hold
        if lastExternalOutput?.uid != current || lastExternalOutput?.hold != status {
            lastExternalOutput = (current, status)
            logSoundHandBack(output: SoundOutput.current()?.name ?? current, hold: status,
                             reason: soundHandBack?.reason ?? "macOS changed output", outcome: "default already changed")
        }
        return hold
    }

    private var soundRendererHealthy: Bool {
        !soundRendererNeedsRestart && sound?.rendererHealthy == true
    }

    private func handBackTarget(for handBack: SoundHandBack) -> AudioDeviceInfo {
        if let target = HAL.device(uid: handBack.device.uid), SoundOutput.physical(target) { return target }
        if handBack.device.transport == .bluetooth, DispatchTime.now() < handBack.deadline { return handBack.device }
        let outputs = system.devices().filter(SoundOutput.physical)
        return outputs.first { $0.transport == .builtIn } ?? outputs.first ?? handBack.device
    }

    /// True while a hand-back is waiting for protection or the default switch.
    private func advanceSoundHandBack(settings: OutputEQSettings, mix: MixSettings) -> Bool {
        guard let handBack = soundHandBack else { return false }
        let target = handBackTarget(for: handBack)
        let primed = chain.flatMap { c in
            c.isPrimed && c.deviceUID == target.uid && c.renderedAt != 0 && !c.suspended
                && c.muted && !c.layoutFailed && c.failedApps.isEmpty && fallback == nil
                && processChanges.observed != nil && appliedSettings?.permissionVerified == true
                && unresolvedAdjusted(tapPlan(for: mix).adjusted(by: mix), mix: mix).isEmpty
                && Set(tapPlan(for: mix).adjusted(by: mix).apps.map(\.id)).isSubset(of: c.appIDs) ? c : nil
        }
        let current = SoundOutput.currentUID()
        if let current, current != SoundOutput.uid {
            _ = protectExternalSoundChange(current: current, mix: mix)
            pausedOutputUID = nil
            soundMainFallbackUID = current
            resetSoundRetry()
            blockedSoundOutputUID = current
            finishHandBack(primed: target.uid == current ? primed : nil, settings: settings)
            return false
        }

        let action = handBack.action(now: .now(), standardReady: primed != nil,
                                     rendererHealthy: soundRendererHealthy) {
            let hold = updateTransitionHold(mix: mix, arm: true)
            return hold == .notNeeded && !mix.apps.isEmpty ? .failed : hold
        }
        let hold: SoundHandBack.Hold
        switch action {
        case .prime:
            if DispatchTime.now() >= handBack.deadline {
                showWaitingForHandBack(output: target, reason: handBack.reason, outcome: "waiting for standard mixer")
            }
            return false
        case .waitForHold:
            waitForHandBackHold(output: target, reason: handBack.reason)
            return true
        case .keepSound:
            if !soundRendererHealthy { pauseHandBack(to: target.uid); return true }
            return keepSoundAfterStandardHandBack(to: target, reason: handBack.reason)
        case .verifyVolume: hold = .limited
        case .switchOutput(let confirmed): hold = confirmed
        }
        let output: AudioDeviceInfo
        if handBack.isStandardPlayback {
            guard DispatchTime.now() < handBack.deadline else {
                return keepSoundAfterStandardHandBack(to: target, reason: handBack.reason)
            }
            guard let live = HAL.device(uid: target.uid), SoundOutput.physical(live) else {
                scheduleReconcile(after: .milliseconds(100))
                return true
            }
            output = live
        } else {
            soundPhysical.pauseDirectRoutes()
            output = target
        }
        let floor: SoundRecovery.LevelFloor = hold == .limited ? .init(mix: mix) : .unity
        guard configuration().mix == mix,
              SoundRecovery.handBack(to: output, floor: floor, reason: handBack.reason) else {
            if !handBack.isStandardPlayback && (hold == .limited || DispatchTime.now() >= handBack.deadline) {
                pauseHandBack(to: output.uid)
            } else { scheduleReconcile(after: .milliseconds(100)) }
            return true
        }
        pausedOutputUID = nil
        protectingHandBack = !mix.apps.isEmpty
        soundMainFallbackUID = target.uid
        logSoundHandBack(output: target.name, hold: hold, reason: handBack.reason, outcome: "default confirmed")
        finishHandBack(primed: primed, settings: settings)
        return false
    }

    private func keepSoundAfterStandardHandBack(to target: AudioDeviceInfo, reason: String) -> Bool {
        guard let sound else { return false }
        // A manual selection may have arrived while the hold was arming.
        if let current = SoundOutput.currentUID(), current != SoundOutput.uid {
            scheduleReconcile(after: .nanoseconds(0), urgent: true)
            return true
        }
        soundHandBack = nil
        handBackWaiting = false
        standardHandBackBlocked = true
        if !protectingHandBack { soundPhysical.releaseTransitionHold() }
        logSoundHandBack(output: target.name, hold: .failed, reason: reason, outcome: "switch unconfirmed; staying on Sound")
        onSoundState?(.waitingToReturn(output: sound.output.name, uid: sound.output.uid,
                                     failure: "Whoprrr Sound stayed on to keep your apps at their saved levels."))
        return true
    }

    private func showWaitingForHandBack(output: AudioDeviceInfo, reason: String, outcome: String) {
        guard !handBackWaiting, let sound else { return }
        handBackWaiting = true
        logSoundHandBack(output: output.name, hold: .pending, reason: reason, outcome: outcome)
        onSoundState?(.waitingToReturn(output: sound.output.name, uid: sound.output.uid))
    }

    private func waitForHandBackHold(output: AudioDeviceInfo, reason: String) {
        showWaitingForHandBack(output: output, reason: reason, outcome: "waiting for mute")
        scheduleReconcile(after: .milliseconds(100))
    }

    private func finishHandBack(primed: TapChain?, settings: OutputEQSettings) {
        guard let current = SoundOutput.currentUID(), current != SoundOutput.uid else {
            scheduleReconcile(after: .milliseconds(100))
            return
        }
        let restartDuringHandBack = soundRendererNeedsRestart && soundAttempt == nil
        let failure = soundHandBack?.failure
        let standardPlayback = soundHandBack?.isStandardPlayback == true
        stopSound()
        soundPhysical.keepHandBackHold(on: current)
        if standardPlayback {
            soundMainFallbackUID = current
            watchStandardHandBackRender()
        }
        if let primed, current == primed.deviceUID {
            rack.apply(slots: settings.plugins, sampleRate: primed.sampleRate)
            primed.activate()
        } else if chain?.isPrimed == true {
            teardown(reason: "Sound hand-back renderer unavailable", keepRack: true, trace: currentTrace)
            attemptedRoute = nil
        }
        if let failure { onSoundState?(.failed(failure)) }
        if restartDuringHandBack || (soundRetry.isPending && soundRetry.attempt(at: .now()) != nil) {
            scheduleReconcile()
        }
    }

    private func watchStandardHandBackRender() {
        let deadline = DispatchTime.now() + .seconds(5)
        standardHandBackRenderDeadline = deadline
        standardHandBackRenderTimedOut = false
        work.asyncAfter(deadline: deadline) { [weak self] in
            guard let self, self.standardHandBackRenderDeadline == deadline else { return }
            self.standardHandBackRenderDeadline = nil
            self.standardHandBackRenderTimedOut = true
            self.restartRequested = false
            if let c = self.chain, !c.renderedAfterActivation || c.suspended || c.layoutFailed {
                self.teardown(reason: "standard hand-back timed out", trace: self.currentTrace)
            }
            MixerTrace.logger.error("sound route standard mixer outcome=render coverage timed out")
            self.onState?(.failed("Standard playback could not restore your saved app levels."))
        }
    }

    private func giveSoundBack(to target: AudioDeviceInfo, reason: String, failure: String? = nil,
                               needsPriming: Bool = true) {
        guard sound != nil else { return }
        soundMainFallbackUID = target.uid
        let handBack = SoundHandBack(device: target, reason: reason, failure: failure,
                                     needsPriming: needsPriming && reason != "Bluetooth hands-free")
        soundHandBack = handBack
        handBackWaiting = false
        work.asyncAfter(deadline: handBack.deadline) { [weak self] in
            guard let self, self.soundHandBack?.deadline == handBack.deadline else { return }
            self.reconcile()
        }
        MixerTrace.logger.notice("sound route fallback output=\(target.name, privacy: .public) reason=\(reason, privacy: .public)")
    }

    private func startStillRequested(_ original: OutputEQSettings, mix: MixSettings,
                                     readback: SoundReadback?, watchdog: URL?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return settings.enabled && settings.targetUID == original.targetUID
            && settings.permissionVerified == original.permissionVerified && self.mix == mix
            && soundMainReadback == readback && soundWatchdog == watchdog
    }

    private func runSound(_ settings: OutputEQSettings, mix: MixSettings, watchdog: URL) throws {
        if let sound {
            guard sound.settings.targetUID == settings.targetUID else { throw SoundSession.Problem.changedOutput }
            try refreshSoundRenderer(sound, checkDevices: true)
            observeRate(on: sound.output.objectID)
            try sound.update(settings, mix: mix, apps: liveApps, processes: processChanges.observed)
            return
        }
        onSoundState?(.starting)
        let primed = chain != nil
        let current = SoundOutput.currentUID()
        if recoveryDefaultUID != nil, !mix.apps.isEmpty, processChanges.observed == nil {
            throw SoundSession.Problem.processesUnavailable
        }
        _ = updateTransitionHold(mix: mix, arm: false)
        observeSoundDefault(true)
        let session: SoundSession
        do {
            session = try SoundSession(settings: settings, mix: mix, apps: liveApps, rack: rack, watchdog: watchdog,
                                       processes: processChanges.observed, primed: primed) {
                self.startStillRequested(settings, mix: mix, readback: nil, watchdog: watchdog)
            }
        } catch {
            if case .recoveryTimeout = error as? SoundSession.Problem { recoveryDefaultUID = current }
            throw error
        }
        resetSoundRetry()
        teardown(reason: "switch to Whoprrr Sound", keepRack: true, trace: currentTrace)
        attemptedRoute = nil; fallback = nil; attemptedFallback = nil; restartRequested = false
        gapStart = nil; currentTrace = nil
        if primed { session.activateRenderer() }
        attachSound(session)
    }

    private func observeSoundVolume(_ session: SoundSession?, renew: Bool = false) {
        let device = session?.volumeBridge.deviceID
        guard renew || soundVolumeDevice != device else { return }
        var volumeProperty = HAL.address(SoundVolumeBridge.selector)
        if let soundVolumeDevice {
            AudioObjectRemovePropertyListenerBlock(soundVolumeDevice, &volumeProperty, work, soundVolumeListener)
            self.soundVolumeDevice = nil
        }
        if let device, AudioObjectAddPropertyListenerBlock(device, &volumeProperty, work, soundVolumeListener) == noErr {
            soundVolumeDevice = device
        }
    }

    private func attachSound(_ session: SoundSession) {
        pausedOutputUID = nil
        sound = session
        _ = protectExternalSoundChange(current: SoundOutput.currentUID(), mix: configuration().mix)
        observeSoundVolume(session)
        observeSoundRestart(true)
        soundPhysical.onBluetoothChange = { [weak self] in
            self?.bluetoothDirectChanged = true
            self?.scheduleReconcile(after: .nanoseconds(0), urgent: true)
        }
        observeRate(on: session.output.objectID)
        reportFailures([])
        onState?(.running(device: session.output.name, muted: true))
        recordSoundReadback(session)
        onSoundState?(.running(output: session.output.name, uid: session.output.uid))
        let timer = DispatchSource.makeTimerSource(queue: work)
        timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250), leeway: .milliseconds(30))
        var checksDirectRoutes = false
        timer.setEventHandler { [weak self] in
            guard let self, let sound = self.sound else { return }
            do {
                let (settings, mix, _) = self.configuration()
                if self.soundServiceRestarted { self.scheduleReconcile(after: .nanoseconds(0), urgent: true); return }
                sound.pollDiagnostics()
                try sound.update(settings, mix: mix, apps: self.liveApps, processes: self.processChanges.observed)
                if sound.isMainRoute {
                    try sound.checkHeartbeat()
                    checksDirectRoutes.toggle()
                    // The process can change its output device without a process-list or activity event.
                    if checksDirectRoutes { self.scheduleReconcile() }
                } else {
                    try self.refreshSoundRenderer(sound)
                    self.observeRate(on: sound.output.objectID)
                }
                sound.volumeBridge.synchronize(output: sound.output)
            } catch {
                if sound.isMainRoute { self.scheduleReconcile() }
                else {
                    self.failSound(error)
                    self.reconcile()
                }
            }
        }
        timer.resume()
        soundMeter = timer
    }

    private func refreshSoundRenderer(_ sound: SoundSession, checkDevices: Bool = false) throws {
        let restarted = soundRendererNeedsRestart
        if !sound.rendererHealthy, SoundOutput.currentUID() == SoundOutput.uid, !protectingHandBack {
            let mix = configuration().mix
            protectingHandBack = !mix.apps.isEmpty
            _ = updateTransitionHold(mix: mix, arm: true)
        }
        let recovered = try sound.ensureHealthy(checkDevices: checkDevices, serviceRestarted: restarted,
                                                mix: configuration().mix, apps: liveApps, processes: processChanges.observed) {
            onSoundState?(.reconnecting(output: sound.output.name, uid: sound.output.uid))
        }
        if recovered {
            soundRendererNeedsRestart = false
            if SoundOutput.currentUID() == SoundOutput.uid, protectingHandBack {
                protectingHandBack = false
                soundPhysical.releaseTransitionHold()
                _ = updateTransitionHold(mix: configuration().mix, arm: false)
            }
            observeSoundVolume(sound, renew: restarted)
            recordSoundReadback(sound)
            onSoundState?(.running(output: sound.output.name, uid: sound.output.uid))
        }
    }

    /// On quit we can leave Sound selected when no safe switch exists.
    private func stopSound() {
        guard let sound else { return }
        soundMeter?.cancel(); soundMeter = nil
        observeSoundVolume(nil)
        observeSoundDefault(false)
        soundServiceRestarted = false
        soundRendererNeedsRestart = false
        soundHandBack = nil
        handBackWaiting = false
        standardHandBackBlocked = false
        lastExternalOutput = nil
        soundPhysical.pauseDirectRoutes()
        sound.stop()
        self.sound = nil
        if !protectingHandBack { soundPhysical.releaseTransitionHold() }
        if chain == nil { rack.clear() }
        if pausedOutputUID == nil { onSoundState?(.off) }
    }

    private func failSound(_ error: Error) {
        let message = (error as? LocalizedError)?.errorDescription ?? String(describing: error)
        MixerTrace.logger.error("Sound stopped: \(message, privacy: .public)")
        resetSoundRetry()
        lock.lock(); soundWatchdog = nil; lock.unlock()
        if let sound {
            // A recurring meter error must not keep pushing the deadline out.
            if soundHandBack == nil {
                giveSoundBack(to: sound.handBackOutput, reason: "renderer unavailable", failure: message)
            }
        } else {
            observeSoundDefault(false)
            recoverUnownedSound(preferredUID: configuration().settings.targetUID)
            if chain == nil { rack.clear() }
            if pausedOutputUID == nil { onSoundState?(.failed(message)) }
        }
    }

    private func releaseTransitionWhenCovered(by c: TapChain) {
        guard sound == nil, protectingHandBack, c.muted, !c.layoutFailed, !c.suspended,
              c.failedApps.isEmpty, let route = attemptedRoute else { return }
        let mix = configuration().mix
        guard c.renderedAfterActivation, SoundOutput.currentUID() == c.deviceUID,
              updateTransitionHold(mix: mix, arm: true) != .pending else { return }
        let dedicated = (fallback?.separate ?? route.plan).adjusted(by: mix).apps
        let routed = Set(dedicated.filter { c.appIDs.contains($0.id) }.flatMap(\.processes))
        if SoundHandBack.standardCovers(held: soundPhysical.transitionProcesses, routed: routed,
                                        outputMatches: SoundOutput.currentUID() == c.deviceUID,
                                        rendering: c.renderedAfterActivation) {
            protectingHandBack = false
            standardHandBackRenderDeadline = nil
            standardHandBackRenderTimedOut = false
            soundPhysical.releaseTransitionHold()
            MixerTrace.logger.notice("sound route transition hold released output=\(c.deviceUID, privacy: .public) reason=standard mixer rendering")
        }
    }

    private func startMeter() {
        let t = DispatchSource.makeTimerSource(queue: work)
        t.schedule(deadline: .now() + .milliseconds(10), repeating: .milliseconds(50))
        var ticks = 0
        var saidIdle = false
        t.setEventHandler { [weak self] in
            guard let self, let c = self.chain else { return }
            c.logOverloads()
            if c.layoutFailed { self.reconcile(); return }
            self.releaseTransitionWhenCovered(by: c)
            if self.sound == nil, self.soundPhysical.hasHolds, c.muted, !c.isPrimed,
               c.renderedAt != 0, !c.suspended, c.failedApps.isEmpty {
                self.soundPhysical.releaseCovered(on: [c.deviceUID])
            }
            if let deadline = self.readyDeadline, !c.suspended {
                let mix = self.configuration().mix
                let adjusted = Set(self.tapPlan(for: mix).adjusted(by: mix).apps.map(\.id))
                switch MixerReadiness(rendered: c.renderedAt != 0 && !c.suspended && self.fadeDeadline == nil,
                                      deadlinePassed: .now() >= deadline,
                                      adjustedAppPlaying: self.liveApps.contains { $0.isPlaying && adjusted.contains($0.id) }) {
                case .ready:
                    if c.isPrimed {
                        self.scheduleReconcile(after: .nanoseconds(0), urgent: true)
                        return
                    }
                    if c.tracksStandardHandBackIO {
                        c.logStandardHandBackIO(event: "render confirmed", defaultUID: SoundOutput.currentUID(),
                                                soundRendererHealthy: self.soundRendererHealthy)
                    }
                    if !self.protectingHandBack {
                        self.standardHandBackRenderDeadline = nil
                        self.standardHandBackRenderTimedOut = false
                    }
                    self.currentTrace?.log("rendering", reason: "first IO", kind: c.kind, gapStart: self.gapStart, at: c.renderedAt)
                    self.gapStart = nil
                    self.readyDeadline = nil
                    if c.muted {
                        self.muteCoverage.replacementConfirmed(on: c.deviceUID)
                        self.heldProcessIdentities = self.heldProcessIdentities.filter { $0.key == c.deviceUID }
                        // Restore the crash floor only once the physical mixer
                        // covers the live adjusted apps on that output.
                        if self.processChanges.observed != nil, self.fallback == nil, c.failedApps.isEmpty,
                           c.renderedAfterActivation, self.unresolvedAdjusted(self.tapPlan(for: mix).adjusted(by: mix), mix: mix).isEmpty,
                           adjusted.isSubset(of: c.appIDs), SoundOutput.currentUID() == c.deviceUID,
                           let output = HAL.device(uid: c.deviceUID) {
                            SoundRecovery.restoreVolume(on: output)
                        }
                    }
                    self.onState?(.running(device: self.currentTrace?.device ?? "unknown", muted: c.muted))
                case .wait: break
                case .idle:
                    // Keep the route and keep looking; a turned-down app that starts now gets a fresh deadline.
                    self.readyDeadline = .now() + .milliseconds(1500)
                    if !saidIdle {
                        if !c.isPrimed { self.standardHandBackRenderDeadline = nil }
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
