import AppKit
import CoreAudio
import Darwin
import Foundation
import CMixerDSP

/// This beta changes only the default media output. The alert output and input stay as selected in macOS.
public enum SoundOutput {
    public static let uid = "gg.tico.whopper.sound"
    public static let driverPath = "/Library/Audio/Plug-Ins/HAL/WhopperSound.driver"
    public static let driverBundle = "WhopperSound.driver"
    public static let minimumDriverVersion = 7
    static let defaultOutput = kAudioHardwarePropertyDefaultOutputDevice

    public static func diagnostics() -> [[Int64]]? {
        guard let device = HAL.device(uid: uid) else { return nil }
        return diagnostics(on: device.objectID)
    }

    static func diagnostics(on device: AudioObjectID) -> [[Int64]]? {
        guard let result = HAL.get(device, 0x77736467, Optional<Unmanaged<CFArray>>.none), // 'wsdg'
              let values = result?.takeRetainedValue() as? [[NSNumber]] else { return nil }
        return values.map { $0.map(\.int64Value) }
    }

    public static var otherCopyIsRunning: Bool {
        NSWorkspace.shared.runningApplications.contains { app in
            app.processIdentifier != getpid() && !app.isTerminated
                && (app.bundleIdentifier == "gg.tico.whopper" || app.bundleIdentifier?.hasPrefix("gg.tico.whopper.qa.") == true)
        }
    }

    static func current() -> AudioDeviceInfo? { HAL.defaultDevice(defaultOutput).flatMap(HAL.info) }
    static func currentUID() -> String? {
        HAL.defaultDevice(defaultOutput).flatMap { HAL.string($0, kAudioDevicePropertyDeviceUID) }
    }

    static func physical(_ device: AudioDeviceInfo) -> Bool {
        device.hasOutput && !device.isWhopperInternal && device.uid != WhopperMic.uid
            && device.transport != .virtual && device.transport != .aggregate
    }

    @discardableResult
    static func recover(previousUID: String, reason: String = "session ended", log: Bool = true,
                        protecting: (AudioDeviceInfo) -> Bool = { _ in true }) -> AudioDeviceInfo? {
        guard currentUID() == uid else { return nil }
        for output in recoveryOutputs(previousUID: previousUID) {
            guard currentUID() == uid else { return nil }
            if protecting(output), handBack(to: output, reason: reason, log: log) { return output }
        }
        return nil
    }

    static func recoveryOutputs(previousUID: String) -> [AudioDeviceInfo] {
        let outputs = HAL.allDevices().filter(physical)
        let preferred = previousUID.isEmpty ? SoundRecovery.previousOutputUID() : previousUID
        return outputs.filter { $0.uid == preferred }
            + outputs.filter { $0.uid != preferred && $0.transport == .builtIn }
            + outputs.filter { $0.uid != preferred && $0.transport != .builtIn }
    }

    static func handBack(to output: AudioDeviceInfo, reason: String, log: Bool = true) -> Bool {
        let before = currentUID()
        if before == output.uid { return true }
        guard before == uid, HAL.set(HAL.system, defaultOutput, output.objectID) == noErr else { return false }
        let deadline = DispatchTime.now() + .milliseconds(350)
        repeat {
            let current = currentUID()
            if current == output.uid {
                if log { MixerTrace.logger.notice("sound route hand-back output=\(output.name, privacy: .public) reason=\(reason, privacy: .public)") }
                return true
            }
            guard current == uid || current == nil else { return false }
            Thread.sleep(forTimeInterval: 0.010)
        } while DispatchTime.now() < deadline
        return false
    }

}

/// Sound prefers the shared mix. QA can opt into the aggregate paths.
public enum SoundReadback: String, Sendable {
    case sharedRing
    case tap
    case driverInput

    public static func preferred(isQA: Bool, override: String?) -> Self {
        if isQA, let override, let readback = Self(rawValue: override) { return readback }
        return .sharedRing
    }
}

protocol SoundRendererRouting: EQRouting {
    var readback: SoundReadback { get }
    var ring: SoundRing? { get }
    var callReturnBuffer: Int? { get }
    var verificationTap: WhoprrrTapStream? { get }
}

extension SoundRendererRouting {
    var ring: SoundRing? { nil }
    var callReturnBuffer: Int? { nil }
    var verificationTap: WhoprrrTapStream? { nil }
}

final class SoundPhysicalOutput: SoundRendererRouting {
    let aggregateID: AudioObjectID
    let hardwareInputStreams = 0 // The direct IOProc disables every input at start.
    let ring: SoundRing?
    let readback = SoundReadback.sharedRing
    let inputBufferCount: UInt32 = 0
    let streams: [WhoprrrTapStream] = []
    let appIDs: [String] = []
    let failedApps: Set<String> = []
    let kind = "Whoprrr Sound direct output"

    init(output: AudioDeviceInfo, ring: SoundRing, rate: Double, sound: AudioObjectID) throws {
        let id = output.objectID
        let scope = kAudioObjectPropertyScopeOutput
        let streams = HAL.objectIDs(id, kAudioDevicePropertyStreams, scope: scope)
        guard let channels = HAL.bufferChannels(id, scope: scope),
              (channels.first ?? 0) >= 2 || channels.starts(with: [1, 1]),
              let frames = HAL.get(id, kAudioDevicePropertyBufferFrameSize, UInt32(0)), frames > 0,
              !streams.isEmpty else { throw TapChain.BuildError.mixLayout }
        let stereoStreams = (channels.first ?? 0) >= 2 ? 1 : 2
        for stream in streams.prefix(stereoStreams) {
            guard let format = HAL.get(stream, kAudioStreamPropertyVirtualFormat, AudioStreamBasicDescription()),
                  format.mFormatID == kAudioFormatLinearPCM,
                  format.mFormatFlags & kAudioFormatFlagIsFloat != 0,
                  format.mFormatFlags & kAudioFormatFlagIsBigEndian == 0,
                  format.mBitsPerChannel == 32, format.mSampleRate == rate else {
                throw TapChain.BuildError.outputFormat
            }
            let packedChannels = format.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
                ? format.mChannelsPerFrame : 1
            guard packedChannels > 0, UInt64(format.mBytesPerFrame) == 4 * UInt64(packedChannels) else {
                throw TapChain.BuildError.outputFormat
            }
        }
        aggregateID = id
        self.ring = ring
        let driverFrames = HAL.get(sound, kAudioDevicePropertyBufferFrameSize, UInt32(0))
        whoprrr_sound_ring_configure(ring.reader, rate, frames, driverFrames.flatMap { $0 > 0 ? $0 : nil } ?? 512)
    }

    func close(reason: String, trace: MixerTrace, gapStart: UInt64?) {}
}

final class SoundLoopback: SoundRendererRouting {
    private(set) var aggregateID: AudioObjectID = 0
    private(set) var streams: [WhoprrrTapStream] = []
    private(set) var inputBufferCount: UInt32 = 0
    let hardwareInputStreams: Int
    let disabledExtraInputs: Set<Int>
    let callReturnBuffer: Int?
    let appIDs: [String] = []
    let failedApps: Set<String> = []
    let kind = "Whoprrr Sound"
    let readback: SoundReadback
    let verificationTap: WhoprrrTapStream?
    private var readbackTap: ProcessTap?

    @available(macOS 14.2, *)
    init(sound: AudioDeviceInfo, output: AudioDeviceInfo, readback: SoundReadback, callLane: Bool) throws {
        self.readback = readback
        let subdevices: [[String: Any]] = [
            [kAudioSubDeviceUIDKey: output.uid],
            [kAudioSubDeviceUIDKey: sound.uid, kAudioSubDeviceDriftCompensationKey: true],
        ]
        var properties: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Whoprrr Sound Renderer",
            kAudioAggregateDeviceUIDKey: "gg.tico.whopper.sound.render.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: output.uid,
        ]
        guard let soundInputs = HAL.inputBufferChannels(sound.objectID) else { throw TapChain.BuildError.deviceUnavailable }
        guard soundInputs == [2, 2],
              HAL.inputStreamCount(sound.objectID) == 2 else { throw TapChain.BuildError.mixLayout }
        let planar: Bool
        switch readback {
        case .tap:
            let description = CATapDescription(excludingProcesses: [], deviceUID: sound.uid, stream: 0)
            let tap = try ProcessTap(description, name: "Whoprrr Sound readback", behavior: .unmuted)
            guard let tapPlanar = tap.planar else { throw TapChain.BuildError.mixLayout }
            planar = tapPlanar
            readbackTap = tap
            properties[kAudioAggregateDeviceTapListKey] = [[kAudioSubTapUIDKey: tap.uid, kAudioSubTapDriftCompensationKey: true]]
            properties[kAudioAggregateDeviceTapAutoStartKey] = true
        case .driverInput:
            planar = false
        case .sharedRing:
            throw TapChain.BuildError.mixLayout
        }
        properties[kAudioAggregateDeviceSubDeviceListKey] = subdevices

        var id = AudioObjectID(0)
        let status = AudioHardwareCreateAggregateDevice(properties as CFDictionary, &id)
        guard status == noErr, id != 0 else { throw TapChain.BuildError.aggregate(status) }
        do {
            guard let physicalInputs = HAL.inputBufferChannels(output.objectID),
                  let physicalOutputs = HAL.bufferChannels(output.objectID, scope: kAudioObjectPropertyScopeOutput),
                  let aggregateOutputs = HAL.bufferChannels(id, scope: kAudioObjectPropertyScopeOutput),
                  let aggregateInputs = HAL.inputBufferChannels(id) else { throw TapChain.BuildError.deviceUnavailable }
            guard (physicalOutputs.first ?? 0) >= 2 || physicalOutputs.starts(with: [1, 1]),
                  aggregateOutputs == physicalOutputs + [2] else {
                throw TapChain.BuildError.mixLayout
            }
            let tapChannels: [UInt32] = readback == .tap ? (planar ? [1, 1] : [2]) : []
            let expected = physicalInputs + [2, 2] + tapChannels
            guard aggregateInputs == expected else { throw TapChain.BuildError.mixLayout }
            if let readbackTap, HAL.aggregateTapUIDs(id) != [readbackTap.uid] { throw TapChain.BuildError.mixLayout }
            hardwareInputStreams = HAL.inputStreamCount(output.objectID)
            disabledExtraInputs = callLane ? [] : [hardwareInputStreams + 1]
            callReturnBuffer = callLane ? physicalInputs.count + 1 : nil
            streams = [WhoprrrTapStream(firstBuffer: UInt32(physicalInputs.count), planar: false, gain: 1)]
            verificationTap = readback == .tap
                ? WhoprrrTapStream(firstBuffer: UInt32(physicalInputs.count + 2), planar: planar, gain: 1)
                : nil
            inputBufferCount = UInt32(expected.count)
            aggregateID = id
        } catch {
            AudioHardwareDestroyAggregateDevice(id)
            throw error
        }
    }

    func close(reason: String, trace: MixerTrace, gapStart: UInt64?) { close() }

    private func close() {
        if aggregateID != 0 { AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = 0 }
        readbackTap = nil
    }

    deinit { close() }
}

/// HAL can restart its driver without changing the device ID. A new renderer never
/// inherits the previous renderer's assumptions about the driver.
struct SoundDriverState {
    private var gains: [String: Float]?
    private(set) var callPIDs: [pid_t] = []

    mutating func publish(gains next: [String: Float], calls: [pid_t],
                          rebuilding: Bool = false,
                          writeGains: ([String: Float]) throws -> Void,
                          writeCalls: ([pid_t]) throws -> Void) throws {
        if rebuilding || gains != next {
            try writeGains(next)
            gains = next
        }
        if rebuilding || callPIDs != calls {
            try writeCalls(calls)
            callPIDs = calls
        }
    }
}

struct SoundDriverIOCounters: Equatable {
    let underflowFrames: Int64
    let overflowFrames: Int64
    let lifecycleContentions: Int64

    init?(rows: [[Int64]]) {
        guard let row = rows.first(where: { $0.count == 4 && $0[0] == -1 }),
              row.dropFirst().allSatisfy({ $0 >= 0 }) else { return nil }
        self.init(underflowFrames: row[1], overflowFrames: row[2], lifecycleContentions: row[3])
    }

    private init(underflowFrames: Int64, overflowFrames: Int64, lifecycleContentions: Int64) {
        self.underflowFrames = underflowFrames
        self.overflowFrames = overflowFrames
        self.lifecycleContentions = lifecycleContentions
    }

    var isNonzero: Bool { underflowFrames > 0 || overflowFrames > 0 || lifecycleContentions > 0 }

    func changes(since previous: Self) -> Self {
        func delta(_ value: Int64, _ old: Int64) -> Int64 { value >= old ? value - old : value }
        return Self(underflowFrames: delta(underflowFrames, previous.underflowFrames),
                    overflowFrames: delta(overflowFrames, previous.overflowFrames),
                    lifecycleContentions: delta(lifecycleContentions, previous.lifecycleContentions))
    }
}

/// Owns one explicitly started Sound session. All lifecycle calls run on the EQ control queue.
final class SoundSession {
    enum Problem: LocalizedError {
        case missingDriver, missingOutput, defaultOutputUnavailable, handsFreeOutput, gainTable(OSStatus), volumeControl, watchdog, recoveryTimeout, loginGuard,
             changedOutput, switchFailed, stoppedRendering, rateChange, callLane, protection(Error), processesUnavailable

        var errorDescription: String? {
            switch self {
            case .missingDriver: "Whoprrr Sound isn’t available. Install the driver and try again."
            case .handsFreeOutput: "Your Bluetooth device is in call mode. Audio plays directly until stereo returns."
            case .missingOutput: "Choose a physical stereo output before starting Whoprrr Sound."
            case .defaultOutputUnavailable: "macOS hasn’t made the playback output available yet."
            case .gainTable(let status): "Could not set the app levels in Whoprrr Sound (OSStatus \(status))."
            case .volumeControl: "Could not connect Whoprrr Sound to this output’s macOS volume controls."
            case .recoveryTimeout: "Whoprrr Sound took too long to start. Try again when your Mac is less busy."
            case .watchdog: "Playback recovery is unavailable. Whoprrr Sound can’t run safely."
            case .loginGuard: "Allow Whoprrr under System Settings → General → Login Items & Extensions, then retry Whoprrr Sound."
            case .changedOutput: "Your output changed in macOS. Whoprrr Sound stopped."
            case .switchFailed: "macOS didn’t switch playback to Whoprrr Sound."
            case .stoppedRendering: "Whoprrr Sound stopped receiving audio callbacks."
            case .rateChange: "Could not switch to this output’s audio format."
            case .callLane: "Could not play call audio without effects."
            case .protection: "Could not protect saved app levels on this output."
            case .processesUnavailable: "Could not read the apps playing audio."
            }
        }
    }

    private(set) var chain: TapChain
    private(set) var output: AudioDeviceInfo
    private(set) var settings: OutputEQSettings
    private(set) var volumeBridge: SoundVolumeBridge
    private var sound: AudioDeviceInfo
    private let previous: AudioDeviceInfo
    var handBackOutput: AudioDeviceInfo { isMainRoute ? output : previous }
    private let recovery: SoundRecovery
    private let preferredReadback: SoundReadback?
    private var hasCallLane = false
    private var rendererPaused = false
    var isMainRoute: Bool { preferredReadback != nil }
    var readback: SoundReadback { chain.soundReadback ?? .driverInput }
    private var rateLocked = false
    private var publishedRingDelay: UInt32 = 0
    private var closed = false
    private var switchedOutput = false
    private var driverState = SoundDriverState()
    private var prescanned: [String: [SoundClientAddress]] = [:]
    private var nextScan = DispatchTime(uptimeNanoseconds: 0)
    private var earliestScan = DispatchTime(uptimeNanoseconds: 0)
    private var scannedProcessIDs: Set<AudioObjectID>?
    private var lastReadbackEvidence: UInt32 = 0
    private var nextDiagnostics = DispatchTime.now() + .seconds(1)
    private var driverCounters: SoundDriverIOCounters?
    private var attemptsDriverCounters = true
    private var nextGuardCheck = DispatchTime(uptimeNanoseconds: 0)
    private var lastRendererRestart: DispatchTime?
    private static let gainSelector: AudioObjectPropertySelector = 0x7773676e // 'wsgn'

    static func previousOutput(current: AudioDeviceInfo, target: AudioDeviceInfo?,
                               canAdoptSound: Bool) throws -> AudioDeviceInfo {
        if SoundOutput.physical(current) { return current }
        // The default can still be Sound after a restart or an interrupted
        // session. Its physical renderer target is also the hand-back output.
        if current.uid == SoundOutput.uid, canAdoptSound, let target, SoundOutput.physical(target) {
            return target
        }
        throw Problem.missingOutput
    }

    init(settings: OutputEQSettings, mix: MixSettings, apps: [MixApp] = [], rack: PluginRack,
         watchdog: URL?, preferredReadback: SoundReadback? = nil, target: AudioDeviceInfo? = nil,
         callPIDs: [pid_t] = [], processes: MixProcessSnapshot? = nil, primed: Bool = false,
         stillRequested: () -> Bool = { true }) throws {
        guard let current = SoundOutput.current() else { throw Problem.defaultOutputUnavailable }
        let adopting = current.uid == SoundOutput.uid && preferredReadback != nil && !SoundOutput.otherCopyIsRunning
        let previous = try Self.previousOutput(current: current, target: target, canAdoptSound: adopting)
        guard let sound = HAL.device(uid: SoundOutput.uid) else { throw Problem.missingDriver }
        let selected = settings.targetUID ?? previous.uid
        guard let output = target ?? HAL.device(uid: selected), SoundOutput.physical(output) else { throw Problem.missingOutput }
        self.sound = sound
        self.output = output
        self.previous = previous
        self.settings = settings
        self.preferredReadback = preferredReadback
        guard let recovery = SoundRecovery(bundledHelper: watchdog) else { throw Problem.watchdog }
        self.recovery = recovery
        self.volumeBridge = SoundVolumeBridge(deviceID: sound.objectID)

        let rate = try Self.outputRate(output)
        try recovery.prepare()
        let routeLock = try recovery.lockRoute()
        defer { try? routeLock.close() }
        // Read the default again after taking the lock. The guard may have
        // finished a hand-back while we initialized or migrated its job.
        let expected = SoundOutput.currentUID()
        guard expected == current.uid || (adopting && expected == previous.uid) else { throw Problem.changedOutput }
        let readback = preferredReadback ?? .sharedRing
        if preferredReadback != nil {
            try Self.lockRate(rate, on: sound)
            rateLocked = true
        }
        let scanned = SoundAttribution.scan()
        let initialGains = mix.soundGains(for: apps, prescanned: scanned, classified: processes?.soundClients ?? [:])
        var initialState = SoundDriverState()
        do {
            try Self.applyDriverState(&initialState, sound: sound, gains: initialGains, calls: callPIDs, rebuilding: true)
            let ring = try Self.openRingForTakeover(readback, on: sound, recovery: recovery)
            if ring != nil && !rateLocked {
                try Self.lockRate(rate, on: sound)
                rateLocked = true
            }
            chain = try Self.makeRenderer(sound: sound, output: output, rate: rate, settings: settings, rack: rack,
                                          readback: readback, ring: ring, calls: !callPIDs.isEmpty, primed: true)
        } catch {
            if SoundOutput.currentUID() != SoundOutput.uid {
                try? Self.writeCallPIDs([], on: sound)
                try? Self.writeGains([:], on: sound)
            }
            if rateLocked { try? Self.lockRate(0, on: sound) }
            throw error
        }
        prescanned = scanned
        nextScan = .now() + .seconds(1)
        earliestScan = .now() + .milliseconds(250)
        scannedProcessIDs = processes?.ids
        driverState = initialState
        baselineDriverCounters()
        hasCallLane = !callPIDs.isEmpty
        do {
            if hasCallLane { MixerTrace.logger.notice("sound route call lane active=true processes=\(callPIDs.count)") }
            publishTiming(for: chain, output: output)
            guard volumeBridge.attach(to: output, beforeTakeover: SoundOutput.currentUID() != SoundOutput.uid)
            else { throw Problem.volumeControl }
            try trackRecoveryRenderer(floor: .init(mix: mix, apps: apps))
            try routeLock.close()
            // Callback timestamps keep the lease alive while the primed renderer stays silent.
            try recovery.start()
            try checkHeartbeat()
            guard stillRequested() else { throw Problem.changedOutput }
            guard rendererHealthy else { throw Problem.stoppedRendering }
            try takeDefault(expected: current.uid, restoredUID: adopting ? previous.uid : nil)
            if SoundRecovery.restoreVolume(on: output) { volumeBridge.synchronize(output: output) }
            if !primed { activateRenderer() }
            MixerTrace.logger.notice("Sound started output=\(output.name, privacy: .private) hardware_input_channels=\(output.inputChannels)")
        } catch {
            stop()
            throw error
        }
    }

    static func outputRate(_ output: AudioDeviceInfo) throws -> Double {
        let rate = HAL.get(output.objectID, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0
        guard rate.isFinite, rate > 0 else { throw Problem.missingOutput }
        guard !output.isHandsFree(at: rate) else { throw Problem.handsFreeOutput }
        return rate
    }

    private static func lockRate(_ rate: Double, on sound: AudioDeviceInfo) throws {
        let locked = NSNumber(value: rate)
        guard HAL.set(sound.objectID, 0x77737274, Unmanaged.passUnretained(locked)) == noErr else {
            throw Problem.rateChange
        }
        guard rate > 0 else { return }
        let selector = kAudioDevicePropertyNominalSampleRate
        if HAL.get(sound.objectID, selector, Double(0)) == rate { return }
        guard HAL.set(sound.objectID, selector, rate) == noErr else {
            try? lockRate(0, on: sound)
            throw Problem.rateChange
        }
        let deadline = DispatchTime.now() + .milliseconds(400)
        repeat {
            if HAL.get(sound.objectID, selector, Double(0)) == rate { return }
            Thread.sleep(forTimeInterval: 0.010)
        } while DispatchTime.now() < deadline
        try? lockRate(0, on: sound)
        throw Problem.rateChange
    }

    private func takeDefault(expected: String, device: AudioDeviceInfo? = nil, restoredUID: String? = nil) throws {
        guard let before = SoundOutput.currentUID() else { throw Problem.defaultOutputUnavailable }
        guard before == expected || before == restoredUID else {
            throw Problem.changedOutput
        }
        if before == SoundOutput.uid {
            switchedOutput = true
            MixerTrace.logger.notice("sound route takeover output=\(self.output.name, privacy: .public) inherited_default=true")
            return
        }
        guard HAL.set(HAL.system, SoundOutput.defaultOutput, (device ?? sound).objectID) == noErr else { throw Problem.switchFailed }
        switchedOutput = true
        let deadline = DispatchTime.now() + .milliseconds(350)
        while true {
            let current = SoundOutput.currentUID()
            if current == SoundOutput.uid { break }
            guard current == before || current == nil else { throw Problem.changedOutput }
            guard DispatchTime.now() < deadline else { throw Problem.switchFailed }
            Thread.sleep(forTimeInterval: 0.010)
        }
        MixerTrace.logger.notice("sound route takeover output=\(self.output.name, privacy: .public)")
    }

    private static func openRing(_ readback: SoundReadback, on sound: AudioDeviceInfo) -> SoundRing? {
        guard readback == .sharedRing else { return nil }
        do { return try SoundRing.attach(to: sound.objectID) }
        catch {
            MixerTrace.logger.notice("sound route ring unavailable driver=\(sound.objectID) reason=\(String(describing: error), privacy: .public)")
            return nil
        }
    }

    private static func openRingForTakeover(_ readback: SoundReadback, on sound: AudioDeviceInfo,
                                            recovery: SoundRecovery) throws -> SoundRing? {
        if recovery.helperIsPlaying {
            // A fresh attach makes the guard's callback go silent before our
            // renderer, including a QA aggregate, can write to the output.
            guard let ring = openRing(.sharedRing, on: sound) else { throw Problem.stoppedRendering }
            if readback == .sharedRing { return ring }
            ring.detach()
            return nil
        }
        return openRing(readback, on: sound)
    }

    private static func makeRenderer(sound: AudioDeviceInfo, output: AudioDeviceInfo, rate: Double,
                                     settings: OutputEQSettings, rack: PluginRack, readback: SoundReadback,
                                     ring: SoundRing?, calls: Bool, fadeIn: Bool = false, primed: Bool = false) throws -> TapChain {
        guard #available(macOS 14.2, *) else { throw TapChain.BuildError.unsupportedOS }
        let trace = MixerTrace(device: output.name, rate: rate, mix: MixSettings())
        func start(_ routing: any SoundRendererRouting) throws -> TapChain {
            let renderer = try TapChain(deviceUID: output.uid, sampleRate: rate, muted: true, renders: true,
                                        profile: settings.profile(for: output.uid), dynamics: settings.dynamics, rack: rack,
                                        fadeIn: fadeIn, trace: trace, reason: "start Whoprrr Sound", gapStart: nil, sound: routing,
                                        primed: primed)
            if !primed { rack.apply(slots: settings.plugins, sampleRate: rate) }
            trace.log("build", reason: "start Whoprrr Sound", kind: routing.kind, gapStart: nil)
            try startRenderer(renderer)
            MixerTrace.logger.notice("sound route renderer output=\(output.name, privacy: .public) readback=\(routing.readback.rawValue, privacy: .public) call_lane=\(calls) rate=\(rate)")
            return renderer
        }
        if let ring {
            do { return try start(SoundPhysicalOutput(output: output, ring: ring, rate: rate, sound: sound.objectID)) }
            catch {
                MixerTrace.logger.notice("sound route ring renderer failed reason=\(String(describing: error), privacy: .public)")
                ring.detach()
            }
        }
        if readback == .tap && !calls {
            do { return try start(SoundLoopback(sound: sound, output: output, readback: .tap, callLane: false)) }
            catch {
                MixerTrace.logger.error("sound route tap readback failed: \(String(describing: error), privacy: .public)")
            }
        }
        return try start(SoundLoopback(sound: sound, output: output, readback: .driverInput, callLane: calls))
    }

    static func startRenderer(_ renderer: TapChain) throws {
        try renderer.start()
        let deadline = DispatchTime.now() + .milliseconds(1250)
        while renderer.renderedAt == 0 && !renderer.layoutFailed && DispatchTime.now() < deadline {
            Thread.sleep(forTimeInterval: 0.010)
        }
        guard renderer.renderedAt != 0, !renderer.layoutFailed else { throw TapChain.BuildError.noRender }
    }

    private func publishTiming(for renderer: TapChain, output: AudioDeviceInfo) {
        let scope = kAudioObjectPropertyScopeOutput
        let deviceLatency = HAL.get(output.objectID, kAudioDevicePropertyLatency, scope: scope, UInt32(0)) ?? 0
        let streamLatency = HAL.objectIDs(output.objectID, kAudioDevicePropertyStreams, scope: scope)
            .compactMap { HAL.get($0, kAudioStreamPropertyLatency, UInt32(0)) }.max() ?? 0
        let safety = HAL.get(output.objectID, kAudioDevicePropertySafetyOffset, scope: scope, UInt32(0)) ?? 0
        let buffer = renderer.bufferFrameSize ?? 0
        let soundRate = HAL.get(sound.objectID, kAudioDevicePropertyNominalSampleRate, renderer.sampleRate)
            ?? renderer.sampleRate
        let ratio = soundRate.isFinite && soundRate > 0 ? soundRate / renderer.sampleRate : 1
        let ringDelay = renderer.soundRing.map { whoprrr_sound_ring_delay($0.reader) } ?? 0
        publishedRingDelay = ringDelay
        let hardwareLatency = (Double(deviceLatency) + Double(streamLatency) + Double(buffer)) * ratio
        let latencyFrames = UInt32(clamping: Int64(ceil(hardwareLatency + Double(ringDelay))))
        let safetyFrames = UInt32(clamping: Int64(ceil(Double(safety) * ratio)))
        let timing = [latencyFrames, safetyFrames] as NSArray
        let status = HAL.set(sound.objectID, 0x7773746d, Unmanaged.passUnretained(timing)) // 'wstm'
        if status == noErr {
            MixerTrace.logger.notice("sound route timing latency_frames=\(latencyFrames) safety_frames=\(safetyFrames) ring_delay_frames=\(ringDelay)")
        } else {
            MixerTrace.logger.error("sound route timing update failed status=\(status, privacy: .public)")
        }
    }

    private static func writeGains(_ gains: [String: Float], on sound: AudioDeviceInfo) throws {
        let table = gains as NSDictionary
        let started = whoprrr_mixer_uptime_ns()
        let status = HAL.set(sound.objectID, gainSelector, Unmanaged.passUnretained(table))
        let elapsed = (whoprrr_mixer_uptime_ns() - started) / 1_000
        MixerTrace.logger.notice("sound route gain table write entries=\(gains.count) status=\(status) elapsed_us=\(elapsed)")
        guard status == noErr else { throw Problem.gainTable(status) }
    }

    static func hasGainTable(on device: AudioObjectID) -> Bool {
        guard let result = HAL.get(device, gainSelector, Optional<Unmanaged<CFDictionary>>.none),
              let gains = result?.takeRetainedValue() as? [String: Float] else { return false }
        return gains["@pending"] != nil
    }

    private static func applyDriverState(_ state: inout SoundDriverState, sound: AudioDeviceInfo,
                                         gains: [String: Float], calls: [pid_t], rebuilding: Bool) throws {
        let previousCalls = state.callPIDs
        try state.publish(gains: gains, calls: calls, rebuilding: rebuilding,
                          writeGains: { try writeGains($0, on: sound) },
                          writeCalls: { try writeCallPIDs($0, on: sound) })
        if calls != previousCalls {
            MixerTrace.logger.notice("sound route call lane active=\(!calls.isEmpty) processes=\(calls.count)")
        }
    }

    private func gainTable(_ mix: MixSettings, apps: [MixApp], processes: MixProcessSnapshot?) -> [String: Float] {
        let now = DispatchTime.now()
        if now >= nextScan || (processes?.ids != scannedProcessIDs && now >= earliestScan) {
            let scanned = SoundAttribution.scan()
            for (owner, clients) in scanned {
                for client in clients where prescanned[owner]?.contains(client) != true {
                    MixerTrace.logger.notice("sound route pre-attributed app=\(owner, privacy: .public) helper=\(client.bundleID ?? "", privacy: .public) pid=\(client.pid)")
                }
            }
            prescanned = scanned
            scannedProcessIDs = processes?.ids
            nextScan = now + .seconds(1)
            earliestScan = now + .milliseconds(250)
        }
        return mix.soundGains(for: apps, prescanned: prescanned, classified: processes?.soundClients ?? [:])
    }

    func update(_ next: OutputEQSettings, mix: MixSettings, apps: [MixApp], processes: MixProcessSnapshot?) throws {
        let gains = gainTable(mix, apps: apps, processes: processes)
        let calls = driverState.callPIDs
        try Self.applyDriverState(&driverState, sound: sound, gains: gains, calls: calls, rebuilding: false)
        recovery.updateFloor(.init(mix: mix, apps: apps))
        let evidence = chain.readbackEvidence
        if evidence != lastReadbackEvidence {
            if evidence & 1 != 0 && lastReadbackEvidence & 1 == 0 {
                MixerTrace.logger.notice("sound route tap readback matched non-silent post-gain driver input")
            }
            if evidence & 2 != 0 && lastReadbackEvidence & 2 == 0 {
                MixerTrace.logger.notice("sound route tap readback differed from post-gain driver input")
            }
            lastReadbackEvidence = evidence
        }
        if let levels = chain.takeReadbackLevels() {
            MixerTrace.logger.notice("sound route tap probe driver_peak=\(levels.driverPeak, format: .fixed(precision: 6), privacy: .public) tap_peak=\(levels.tapPeak, format: .fixed(precision: 6), privacy: .public)")
        }
        updateEffects(next)
    }

    private func baselineDriverCounters() {
        let rows = SoundOutput.diagnostics(on: sound.objectID)
        driverCounters = rows.flatMap(SoundDriverIOCounters.init(rows:))
        // A five-column-only response identifies a working older driver.
        attemptsDriverCounters = rows == nil || driverCounters != nil
        if driverCounters != nil {
            MixerTrace.logger.notice("sound route driver diagnostics active")
        } else if !attemptsDriverCounters {
            MixerTrace.logger.notice("sound route driver diagnostics unavailable for installed driver")
        }
    }

    func pollDiagnostics() {
        chain.logOverloads()
        let now = DispatchTime.now()
        guard now >= nextDiagnostics else { return }
        nextDiagnostics = now + .seconds(1)
        chain.logRenderDiagnostics()
        if let ring = chain.soundRing, whoprrr_sound_ring_delay(ring.reader) != publishedRingDelay {
            publishTiming(for: chain, output: output)
        }
        logDriverDiagnostics()
    }

    private func logDriverDiagnostics() {
        guard attemptsDriverCounters, let rows = SoundOutput.diagnostics(on: sound.objectID) else { return }
        guard let current = SoundDriverIOCounters(rows: rows) else {
            attemptsDriverCounters = false
            MixerTrace.logger.notice("sound route driver diagnostics unavailable for installed driver")
            return
        }
        defer { driverCounters = current }
        guard let driverCounters else { return }
        let changes = current.changes(since: driverCounters)
        guard changes.isNonzero else { return }
        let export = rows.first { $0.count == 6 && $0[0] == -2 }
        let exportFields = export.map { " ring_writer_cycles=\($0[1]) ring_writer_gap_frames=\($0[2]) ring_writer_resets=\($0[3]) ring_epoch=\($0[4]) ring_io_running=\($0[5])" } ?? ""
        MixerTrace.logger.notice("sound route glitch driver=\(self.sound.objectID) driver_underflow_frames=\(changes.underflowFrames) driver_overflow_frames=\(changes.overflowFrames) io_lifecycle_mutex_contentions=\(changes.lifecycleContentions)\(exportFields, privacy: .public)")
    }

    private func updateEffects(_ next: OutputEQSettings) {
        if next.profile(for: output.uid) != settings.profile(for: output.uid) {
            chain.processor.update(next.profile(for: output.uid))
        }
        if next.dynamics != settings.dynamics { chain.dynamics.update(next.dynamics) }
        if next.plugins != settings.plugins { chain.rack.apply(slots: next.plugins, sampleRate: chain.sampleRate) }
        settings = next
    }

    private static func writeCallPIDs(_ calls: [pid_t], on sound: AudioDeviceInfo) throws {
        let pids = calls as NSArray
        guard HAL.set(sound.objectID, 0x77736362, Unmanaged.passUnretained(pids)) == noErr else {
            throw Problem.callLane
        }
    }

    func checkHeartbeat() throws {
        let tick = DispatchTime.now()
        if tick >= nextGuardCheck {
            try recovery.checkAgent()
            nextGuardCheck = tick + .seconds(2)
        }
        try recovery.checkLease()
    }

    private func trackRecoveryRenderer(floor: SoundRecovery.LevelFloor) throws {
        try recovery.trackRenderer(output: output.uid, floor: floor) { [chain] in chain.renderedAt }
    }

    var rendererHealthy: Bool {
        let now = DispatchTime.now().uptimeNanoseconds
        return !rendererPaused && !chain.layoutFailed
            && now - min(now, chain.renderedAt) < 1_500_000_000
    }

    var canReclaimDefault: Bool { rendererHealthy && (try? checkHeartbeat()) != nil }

    /// Reclaim the default before waiting for the destination to settle.
    func reclaimDefault(from currentUID: String) throws {
        if HAL.string(sound.objectID, kAudioDevicePropertyDeviceUID) == SoundOutput.uid {
            try takeDefault(expected: currentUID)
        } else {
            guard let device = HAL.device(uid: SoundOutput.uid) else { throw Problem.missingDriver }
            try takeDefault(expected: currentUID, device: device)
        }
    }

    func pauseRendererForBluetooth() {
        guard !rendererPaused else { return }
        rendererPaused = true
        chain.suspend()
        chain.stop(reason: "Bluetooth hands-free rate")
    }

    func follow(_ next: OutputEQSettings, mix: MixSettings, apps: [MixApp], target: AudioDeviceInfo,
                callPIDs: [pid_t], processes: MixProcessSnapshot?, serviceRestarted: Bool,
                onReconnect: () -> Void) throws -> Bool {
        guard let preferredReadback else { return false }
        guard let device = HAL.device(uid: SoundOutput.uid) else { throw Problem.missingDriver }
        let rate = try Self.outputRate(target)
        let gains = gainTable(mix, apps: apps, processes: processes)
        let wantsCalls = !callPIDs.isEmpty
        let deviceChanged = device.objectID != sound.objectID || target.objectID != output.objectID || target.uid != output.uid
        let rateChanged = rate != chain.sampleRate
        let layoutChanged = readback != .sharedRing && wantsCalls != hasCallLane
        let now = DispatchTime.now()
        let ringUsable = chain.soundRing?.isUsable(now: now) ?? true
        let stalled = !ringUsable || chain.layoutFailed || now.uptimeNanoseconds - min(now.uptimeNanoseconds, chain.renderedAt) >= 1_500_000_000
        let rebuild = deviceChanged || rateChanged || layoutChanged || stalled || serviceRestarted || rendererPaused
        if rebuild {
            if stalled && !deviceChanged && !rateChanged && !layoutChanged && !serviceRestarted && !rendererPaused,
               let lastRendererRestart, now < lastRendererRestart + .seconds(3) { throw Problem.stoppedRendering }
            lastRendererRestart = now
            let routeLock = try recovery.lockRoute()
            defer { try? routeLock.close() }
            onReconnect()
            let rack = chain.rack
            chain.suspend()
            chain.stop(reason: "reconnect Whoprrr Sound")
            if device.objectID != sound.objectID {
                volumeBridge.detach()
                volumeBridge = SoundVolumeBridge(deviceID: device.objectID)
            }
            let driverChanged = sound.objectID != device.objectID
            sound = device
            if driverChanged || serviceRestarted { baselineDriverCounters() }
            let ring = try reopenRing(preferredReadback, keeping: !driverChanged && !serviceRestarted && ringUsable)
            try Self.lockRate(rate, on: sound)
            try Self.applyDriverState(&driverState, sound: sound, gains: gains, calls: callPIDs, rebuilding: true)
            chain = try Self.makeRenderer(sound: sound, output: target, rate: rate, settings: next, rack: rack,
                                          readback: preferredReadback, ring: ring, calls: wantsCalls, fadeIn: true)
            output = target
            rendererPaused = false
            lastReadbackEvidence = 0
            settings = next
            hasCallLane = wantsCalls
            guard volumeBridge.attach(to: target) else { throw Problem.volumeControl }
            try trackRecoveryRenderer(floor: .init(mix: mix, apps: apps))
            try checkHeartbeat()
            publishTiming(for: chain, output: target)
        } else {
            try Self.applyDriverState(&driverState, sound: sound, gains: gains, calls: callPIDs, rebuilding: false)
            recovery.updateFloor(.init(mix: mix, apps: apps))
            hasCallLane = wantsCalls
            updateEffects(next)
            try checkHeartbeat()
        }
        return rebuild
    }

    private func reopenRing(_ readback: SoundReadback, keeping: Bool) throws -> SoundRing? {
        if let ring = chain.soundRing {
            if keeping && !ring.status.revoked && !recovery.helperIsPlaying { return ring }
            ring.detach()
        }
        return try Self.openRingForTakeover(readback, on: sound, recovery: recovery)
    }

    func checkHealth(checkDevices: Bool = false) throws {
        try checkHeartbeat()
        if checkDevices {
            if let current = SoundOutput.currentUID(), current != SoundOutput.uid { throw Problem.changedOutput }
            if let rate = HAL.get(output.objectID, kAudioDevicePropertyNominalSampleRate, Double(0)),
               rate.isFinite, rate > 0, rate != chain.sampleRate {
                throw Problem.stoppedRendering
            }
        }
        let now = DispatchTime.now().uptimeNanoseconds
        guard chain.soundRing?.isUsable() ?? true, !chain.layoutFailed,
              now - min(now, chain.renderedAt) < 1_500_000_000 else { throw Problem.stoppedRendering }
    }

    /// Recover the renderer on the same physical output while clients stay on
    /// the virtual device. Never take back an output the user changed in macOS.
    func ensureHealthy(checkDevices: Bool = false, serviceRestarted: Bool = false, mix: MixSettings,
                       apps: [MixApp], processes: MixProcessSnapshot?, onReconnect: () -> Void = {}) throws -> Bool {
        do {
            if serviceRestarted { throw Problem.stoppedRendering }
            try checkHealth(checkDevices: checkDevices)
        }
        catch Problem.stoppedRendering {
            guard SoundOutput.currentUID() == SoundOutput.uid else { throw Problem.changedOutput }
            let now = DispatchTime.now()
            if !serviceRestarted, let lastRendererRestart, now < lastRendererRestart + .seconds(3) {
                throw Problem.stoppedRendering
            }
            guard let device = HAL.device(uid: SoundOutput.uid) else { throw Problem.missingDriver }
            guard let currentOutput = HAL.device(uid: output.uid), SoundOutput.physical(currentOutput) else {
                throw Problem.missingOutput
            }
            lastRendererRestart = now
            let routeLock = try recovery.lockRoute()
            defer { try? routeLock.close() }
            onReconnect()
            MixerTrace.logger.notice("Sound renderer reconnecting")
            let rack = chain.rack
            chain.stop(reason: "reconnect Whoprrr Sound")
            let rate = try Self.outputRate(currentOutput)
            if device.objectID != sound.objectID {
                volumeBridge.detach()
                volumeBridge = SoundVolumeBridge(deviceID: device.objectID)
            }
            let driverChanged = sound.objectID != device.objectID
            sound = device
            if driverChanged || serviceRestarted { baselineDriverCounters() }
            let ring = try reopenRing(.sharedRing, keeping: !driverChanged && !serviceRestarted && (chain.soundRing?.isUsable() ?? false))
            if ring != nil || rateLocked {
                try Self.lockRate(rate, on: sound)
                rateLocked = true
            }
            let gains = gainTable(mix, apps: apps, processes: processes)
            try Self.applyDriverState(&driverState, sound: sound, gains: gains, calls: [], rebuilding: true)
            let replacement = try Self.makeRenderer(sound: sound, output: currentOutput, rate: rate, settings: settings,
                                                    rack: rack, readback: .sharedRing, ring: ring, calls: false, fadeIn: true)
            guard SoundOutput.currentUID() == SoundOutput.uid else { throw Problem.changedOutput }
            guard volumeBridge.attach(to: currentOutput) else { throw Problem.volumeControl }
            chain = replacement
            output = currentOutput
            try trackRecoveryRenderer(floor: .init(mix: mix, apps: apps))
            try checkHeartbeat()
            publishTiming(for: replacement, output: currentOutput)
            MixerTrace.logger.notice("Sound renderer reconnected")
            return true
        }
        return false
    }

    func activateRenderer() {
        chain.rack.apply(slots: settings.plugins, sampleRate: chain.sampleRate)
        chain.activate()
    }

    func stop() {
        guard !closed else { return }
        closed = true
        if switchedOutput {
            logDriverDiagnostics()
            volumeBridge.synchronize(output: output)
        }
        volumeBridge.detach()
        if switchedOutput { MixerTrace.logger.notice("Sound session ended") }
        recovery.didHandBack()
        chain.stop(reason: "stop Whoprrr Sound")
        chain.soundRing?.detach()
        if let current = SoundOutput.currentUID(), current != SoundOutput.uid,
           let device = HAL.device(uid: SoundOutput.uid) {
            try? Self.writeCallPIDs([], on: device)
            try? Self.writeGains([:], on: device)
            if rateLocked { try? Self.lockRate(0, on: device) }
        }
    }

    deinit { stop() }
}
