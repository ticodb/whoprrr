import CoreAudio
import Darwin
import Foundation
import CMixerDSP

/// This beta changes only the default media output. The alert output and input stay as selected in macOS.
public enum SoundOutput {
    public static let uid = "gg.tico.whopper.sound"
    public static let driverPath = "/Library/Audio/Plug-Ins/HAL/WhopperSound.driver"
    public static let driverBundle = "WhopperSound.driver"
    static let defaultOutput = kAudioHardwarePropertyDefaultOutputDevice

    public static func diagnostics() -> [[Int64]]? {
        guard let device = HAL.device(uid: uid),
              let result = HAL.get(device.objectID, 0x77736467, Optional<Unmanaged<CFArray>>.none),
              let values = result?.takeRetainedValue() as? [[NSNumber]] else { return nil }
        return values.map { $0.map(\.int64Value) }
    }

    static func current() -> AudioDeviceInfo? { HAL.defaultDevice(defaultOutput).flatMap(HAL.info) }
    static func currentUID() -> String? {
        HAL.defaultDevice(defaultOutput).flatMap { HAL.string($0, kAudioDevicePropertyDeviceUID) }
    }

    static func physical(_ device: AudioDeviceInfo) -> Bool {
        device.hasOutput && !device.isWhopperInternal && device.uid != WhopperMic.uid
            && device.transport != .virtual && device.transport != .aggregate
    }

    static func recover(previousUID: String, reason: String = "session ended") {
        guard currentUID() == uid else { return }
        let outputs = HAL.allDevices().filter(physical)
        let candidates = outputs.filter { $0.uid == previousUID }
            + outputs.filter { $0.uid != previousUID && $0.transport == .builtIn }
            + outputs.filter { $0.uid != previousUID && $0.transport != .builtIn }
        for output in candidates {
            guard currentUID() == uid else { return }
            if HAL.set(HAL.system, defaultOutput, output.objectID) == noErr {
                MixerTrace.logger.notice("sound route hand-back output=\(output.name, privacy: .public) reason=\(reason, privacy: .public)")
                return
            }
        }
    }

    /// Runs in the independent helper before enabling Sound. EOF also arrives if the app is killed.
    public static func watchParent(previousUID: String) {
        _ = FileHandle.standardInput.readDataToEndOfFile()
        recover(previousUID: previousUID)
    }
}

/// The driver input remains available for comparing macOS permission and latency in QA.
public enum SoundReadback: String, Sendable {
    case tap
    case driverInput
}

final class SoundLoopback: EQRouting {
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
    private var readbackTap: ProcessTap?

    @available(macOS 14.2, *)
    init(sound: AudioDeviceInfo, output: AudioDeviceInfo, readback: SoundReadback, callLane: Bool) throws {
        self.readback = readback
        var subdevices: [[String: Any]] = [[kAudioSubDeviceUIDKey: output.uid]]
        var properties: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Whoprrr Sound Renderer",
            kAudioAggregateDeviceUIDKey: "gg.tico.whopper.sound.render.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: output.uid,
        ]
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
            guard HAL.inputBufferChannels(sound.objectID) == [2, 2],
                  HAL.inputStreamCount(sound.objectID) == 2 else { throw TapChain.BuildError.mixLayout }
            subdevices.append([kAudioSubDeviceUIDKey: sound.uid, kAudioSubDeviceDriftCompensationKey: true])
            planar = false
        }
        properties[kAudioAggregateDeviceSubDeviceListKey] = subdevices

        var id = AudioObjectID(0)
        let status = AudioHardwareCreateAggregateDevice(properties as CFDictionary, &id)
        guard status == noErr, id != 0 else { throw TapChain.BuildError.aggregate(status) }
        do {
            guard let physicalInputs = HAL.inputBufferChannels(output.objectID),
                  let physicalOutputs = HAL.bufferChannels(output.objectID, scope: kAudioObjectPropertyScopeOutput),
                  let aggregateOutputs = HAL.bufferChannels(id, scope: kAudioObjectPropertyScopeOutput),
                  (physicalOutputs.first ?? 0) >= 2 || physicalOutputs.starts(with: [1, 1]),
                  aggregateOutputs == physicalOutputs + (readback == .driverInput ? [2] : []) else {
                throw TapChain.BuildError.mixLayout
            }
            let expected = physicalInputs + (readback == .driverInput ? [2, 2] : (planar ? [1, 1] : [2]))
            guard HAL.inputBufferChannels(id) == expected else { throw TapChain.BuildError.mixLayout }
            if let readbackTap, HAL.aggregateTapUIDs(id) != [readbackTap.uid] { throw TapChain.BuildError.mixLayout }
            hardwareInputStreams = HAL.inputStreamCount(output.objectID)
            disabledExtraInputs = readback == .driverInput && !callLane ? [hardwareInputStreams + 1] : []
            callReturnBuffer = readback == .driverInput && callLane ? physicalInputs.count + 1 : nil
            streams = [WhoprrrTapStream(firstBuffer: UInt32(physicalInputs.count), planar: planar, gain: 1)]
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

/// Owns one explicitly started Sound session. All lifecycle calls run on the EQ control queue.
final class SoundSession {
    enum Problem: LocalizedError {
        case missingDriver, missingOutput, handsFreeOutput, gainTable(OSStatus), volumeControl, watchdog, loginGuard,
             changedOutput, switchFailed, stoppedRendering, rateChange, callLane, protection

        var errorDescription: String? {
            switch self {
            case .missingDriver: "Whoprrr Sound isn’t available. Install the driver and try again."
            case .handsFreeOutput: "Your Bluetooth device is in call mode. Audio plays directly until stereo returns."
            case .missingOutput: "Choose a physical stereo output before starting Whoprrr Sound."
            case .gainTable(let status): "Could not set the app levels in Whoprrr Sound (OSStatus \(status))."
            case .volumeControl: "Could not connect Whoprrr Sound to this output’s macOS volume controls."
            case .watchdog: "Could not start the helper that restores your output."
            case .loginGuard: "Allow Whoprrr to run in the background in System Settings, then try again."
            case .changedOutput: "Your output changed in macOS. Whoprrr Sound stopped."
            case .switchFailed: "macOS didn’t switch playback to Whoprrr Sound."
            case .stoppedRendering: "Whoprrr Sound stopped receiving audio callbacks."
            case .rateChange: "Whoprrr Sound couldn’t match the output’s sample rate."
            case .callLane: "Whoprrr Sound couldn’t play call audio without effects."
            case .protection: "Whoprrr Sound couldn’t protect your saved app levels on this output."
            }
        }
    }

    private(set) var chain: TapChain
    private(set) var output: AudioDeviceInfo
    private(set) var settings: OutputEQSettings
    let volumeBridge: SoundVolumeBridge
    private let sound: AudioDeviceInfo
    private let previous: AudioDeviceInfo
    private let recovery: SoundRecovery?
    private let preferredReadback: SoundReadback?
    private var callPIDs: [pid_t] = []
    private var hasCallLane = false
    private var lastHeartbeat: UInt64 = 0
    var isMainRoute: Bool { recovery != nil }
    private let guardProcess = Process()
    private let guardPipe = Pipe()
    private var closed = false
    private var switchedOutput = false
    private var gains: [String: Float]?
    private var prescanned: [String: [SoundClientAddress]] = [:]
    private var nextScan = DispatchTime(uptimeNanoseconds: 0)
    private var lastRendererRestart: DispatchTime?
    private static let gainSelector: AudioObjectPropertySelector = 0x7773676e // 'wsgn'

    init(settings: OutputEQSettings, mix: MixSettings, apps: [MixApp] = [], rack: PluginRack,
         watchdog: URL?, preferredReadback: SoundReadback? = nil, target: AudioDeviceInfo? = nil,
         callPIDs: [pid_t] = []) throws {
        guard let sound = HAL.device(uid: SoundOutput.uid) else { throw Problem.missingDriver }
        guard let previous = SoundOutput.current(), SoundOutput.physical(previous) else { throw Problem.missingOutput }
        let selected = settings.targetUID ?? previous.uid
        guard let output = target ?? HAL.device(uid: selected), SoundOutput.physical(output) else { throw Problem.missingOutput }
        self.sound = sound
        self.output = output
        self.previous = previous
        self.settings = settings
        self.preferredReadback = preferredReadback
        recovery = preferredReadback == nil ? nil : SoundRecovery()
        self.volumeBridge = SoundVolumeBridge(deviceID: sound.objectID)

        let rate = try Self.outputRate(output)
        if preferredReadback != nil {
            guard let recovery else { throw Problem.loginGuard }
            try recovery.start()
            try Self.lockRate(rate, on: sound)
        }
        let scanned = SoundAttribution.scan()
        let initialGains = mix.soundGains(for: apps, prescanned: scanned)
        do {
            try Self.writeGains(initialGains, on: sound)
            if preferredReadback != nil { try Self.writeCallPIDs(callPIDs, on: sound) }
            chain = try Self.makeRenderer(sound: sound, output: output, rate: rate, settings: settings, rack: rack,
                                          readback: preferredReadback ?? .driverInput, calls: !callPIDs.isEmpty)
        } catch {
            try? Self.writeCallPIDs([], on: sound)
            try? Self.writeGains([:], on: sound)
            if preferredReadback != nil { try? Self.lockRate(0, on: sound) }
            throw error
        }
        prescanned = scanned
        nextScan = .now() + .milliseconds(250)
        gains = initialGains
        self.callPIDs = callPIDs
        hasCallLane = !callPIDs.isEmpty
        do {
            if hasCallLane { MixerTrace.logger.notice("sound route call lane active=true processes=\(callPIDs.count)") }
            publishTiming(for: chain, output: output)
            if let watchdog, recovery == nil { try launchGuard(watchdog) }
            guard volumeBridge.attach(to: output) else { throw Problem.volumeControl }
            try heartbeat(force: true)
            try takeDefault(expected: previous.uid)
            MixerTrace.logger.notice("Sound started output=\(output.name, privacy: .private) hardware_input_channels=\(output.inputChannels)")
        } catch {
            stop()
            throw error
        }
    }

    private static func outputRate(_ output: AudioDeviceInfo) throws -> Double {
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

    private func takeDefault(expected: String) throws {
        guard SoundOutput.currentUID() == expected else { throw Problem.changedOutput }
        guard HAL.set(HAL.system, SoundOutput.defaultOutput, sound.objectID) == noErr else { throw Problem.switchFailed }
        switchedOutput = true
        let deadline = DispatchTime.now() + .milliseconds(350)
        while true {
            let current = SoundOutput.currentUID()
            if current == SoundOutput.uid { break }
            guard current == expected || current == nil else { throw Problem.changedOutput }
            guard DispatchTime.now() < deadline else { throw Problem.switchFailed }
            Thread.sleep(forTimeInterval: 0.010)
        }
        MixerTrace.logger.notice("sound route takeover output=\(self.output.name, privacy: .public)")
    }

    private static func makeRenderer(sound: AudioDeviceInfo, output: AudioDeviceInfo, rate: Double,
                                     settings: OutputEQSettings, rack: PluginRack, readback: SoundReadback,
                                     calls: Bool, fadeIn: Bool = false) throws -> TapChain {
        guard #available(macOS 14.2, *) else { throw TapChain.BuildError.unsupportedOS }
        let preferred: SoundReadback = calls ? .driverInput : readback
        let trace = MixerTrace(device: output.name, rate: rate, mix: MixSettings())
        func start(_ source: SoundReadback) throws -> TapChain {
            let routing = try SoundLoopback(sound: sound, output: output, readback: source, callLane: calls)
            let renderer = try TapChain(deviceUID: output.uid, sampleRate: rate, muted: true, renders: true,
                                        profile: settings.profile(for: output.uid), dynamics: settings.dynamics, rack: rack,
                                        fadeIn: fadeIn, trace: trace, reason: "start Whoprrr Sound", gapStart: nil, sound: routing)
            rack.apply(slots: settings.plugins, sampleRate: rate)
            trace.log("build", reason: "start Whoprrr Sound", kind: routing.kind, gapStart: nil)
            try startRenderer(renderer)
            MixerTrace.logger.notice("sound route renderer output=\(output.name, privacy: .public) readback=\(source.rawValue, privacy: .public) call_lane=\(calls) rate=\(rate)")
            return renderer
        }
        do { return try start(preferred) }
        catch where preferred == .tap {
            MixerTrace.logger.error("sound route tap readback failed: \(String(describing: error), privacy: .public)")
            return try start(.driverInput)
        }
    }

    private static func startRenderer(_ renderer: TapChain) throws {
        try renderer.start()
        let deadline = DispatchTime.now() + .milliseconds(1250)
        while renderer.renderedAt == 0 && !renderer.layoutFailed && DispatchTime.now() < deadline {
            Thread.sleep(forTimeInterval: 0.010)
        }
        guard renderer.renderedAt != 0, !renderer.layoutFailed else { throw TapChain.BuildError.noRender }
    }

    private func launchGuard(_ executable: URL) throws {
        let writeFD = guardPipe.fileHandleForWriting.fileDescriptor
        guard fcntl(writeFD, F_SETFD, FD_CLOEXEC) != -1 else { throw Problem.watchdog }
        guardProcess.executableURL = executable
        guardProcess.arguments = ["sound-guard", previous.uid]
        guardProcess.standardInput = guardPipe
        guardProcess.standardOutput = FileHandle.nullDevice
        guardProcess.standardError = FileHandle.nullDevice
        do { try guardProcess.run() }
        catch { throw Problem.watchdog }
        guard guardProcess.isRunning else { throw Problem.watchdog }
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
        let latencyFrames = UInt32(clamping: Int64(ceil((Double(deviceLatency) + Double(streamLatency) + Double(buffer)) * ratio)))
        let safetyFrames = UInt32(clamping: Int64(ceil(Double(safety) * ratio)))
        let timing = [latencyFrames, safetyFrames] as NSArray
        let status = HAL.set(sound.objectID, 0x7773746d, Unmanaged.passUnretained(timing)) // 'wstm'
        if status == noErr {
            MixerTrace.logger.notice("sound route timing latency_frames=\(latencyFrames) safety_frames=\(safetyFrames)")
        } else {
            MixerTrace.logger.error("sound route timing update failed status=\(status, privacy: .public)")
        }
    }

    private static func writeGains(_ gains: [String: Float], on sound: AudioDeviceInfo) throws {
        let table = gains as NSDictionary
        let status = HAL.set(sound.objectID, gainSelector, Unmanaged.passUnretained(table))
        guard status == noErr else { throw Problem.gainTable(status) }
    }

    private func updateGains(_ next: [String: Float]) throws {
        guard next != gains else { return }
        try Self.writeGains(next, on: sound)
        gains = next
    }

    private func gainTable(_ mix: MixSettings, apps: [MixApp]) -> [String: Float] {
        let now = DispatchTime.now()
        if now >= nextScan {
            let scanned = SoundAttribution.scan()
            for (owner, clients) in scanned {
                for client in clients where prescanned[owner]?.contains(client) != true {
                    MixerTrace.logger.notice("sound route pre-attributed app=\(owner, privacy: .public) helper=\(client.bundleID, privacy: .public) pid=\(client.pid)")
                }
            }
            prescanned = scanned
            nextScan = now + .milliseconds(250)
        }
        return mix.soundGains(for: apps, prescanned: prescanned)
    }

    func update(_ next: OutputEQSettings, mix: MixSettings, apps: [MixApp]) throws {
        try updateGains(gainTable(mix, apps: apps))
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

    private func updateCallPIDs(_ next: [pid_t]) throws {
        guard callPIDs != next else { return }
        try Self.writeCallPIDs(next, on: sound)
        callPIDs = next
        MixerTrace.logger.notice("sound route call lane active=\(!next.isEmpty) processes=\(next.count)")
    }

    func heartbeat(force: Bool = false) throws {
        guard let recovery else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if force || now - min(now, lastHeartbeat) >= 400_000_000 {
            try recovery.heartbeat(output: output.uid, renderedAt: chain.renderedAt)
            lastHeartbeat = now
        }
    }

    func follow(_ next: OutputEQSettings, mix: MixSettings, apps: [MixApp], target: AudioDeviceInfo,
                currentUID: String, callPIDs: [pid_t], onReconnect: () -> Void) throws -> Bool {
        guard let preferredReadback else { return false }
        guard HAL.device(uid: SoundOutput.uid)?.objectID == sound.objectID else { throw Problem.missingDriver }
        let rate = try Self.outputRate(target)
        try updateGains(gainTable(mix, apps: apps))
        let wantsCalls = !callPIDs.isEmpty
        let deviceChanged = target.objectID != output.objectID || target.uid != output.uid
        let rateChanged = rate != chain.sampleRate
        let layoutChanged = wantsCalls != hasCallLane
        let now = DispatchTime.now()
        let stalled = chain.layoutFailed || now.uptimeNanoseconds - min(now.uptimeNanoseconds, chain.renderedAt) >= 1_500_000_000
        let rebuild = deviceChanged || rateChanged || layoutChanged || stalled
        if rebuild {
            if stalled && !deviceChanged && !rateChanged && !layoutChanged,
               let lastRendererRestart, now < lastRendererRestart + .seconds(3) { throw Problem.stoppedRendering }
            lastRendererRestart = now
            onReconnect()
            let rack = chain.rack
            chain.suspend()
            if wantsCalls { try updateCallPIDs(callPIDs) }
            chain.stop(reason: "reconnect Whoprrr Sound")
            if rateChanged || deviceChanged { try Self.lockRate(rate, on: sound) }
            chain = try Self.makeRenderer(sound: sound, output: target, rate: rate, settings: next, rack: rack,
                                          readback: preferredReadback, calls: wantsCalls, fadeIn: true)
            output = target
            settings = next
            hasCallLane = wantsCalls
            guard volumeBridge.attach(to: target) else { throw Problem.volumeControl }
            publishTiming(for: chain, output: target)
        }
        try updateCallPIDs(callPIDs)
        try update(next, mix: mix, apps: apps)
        try heartbeat(force: rebuild || currentUID != SoundOutput.uid)
        if currentUID != SoundOutput.uid { try takeDefault(expected: currentUID) }
        return rebuild
    }

    func checkHealth(checkDevices: Bool = false) throws {
        guard guardProcess.isRunning else { throw Problem.watchdog }
        if checkDevices {
            if let current = SoundOutput.currentUID(), current != SoundOutput.uid { throw Problem.changedOutput }
            if let rate = HAL.get(output.objectID, kAudioDevicePropertyNominalSampleRate, Double(0)),
               rate.isFinite, rate > 0, rate != chain.sampleRate {
                throw Problem.stoppedRendering
            }
        }
        let now = DispatchTime.now().uptimeNanoseconds
        guard !chain.layoutFailed, now - min(now, chain.renderedAt) < 1_500_000_000 else { throw Problem.stoppedRendering }
    }

    /// Recover the renderer on the same physical output while clients stay on
    /// the virtual device. Never take back an output the user changed in macOS.
    func ensureHealthy(checkDevices: Bool = false, onReconnect: () -> Void = {}) throws -> Bool {
        do { try checkHealth(checkDevices: checkDevices) }
        catch Problem.stoppedRendering {
            guard SoundOutput.currentUID() == SoundOutput.uid else { throw Problem.changedOutput }
            let now = DispatchTime.now()
            if let lastRendererRestart, now < lastRendererRestart + .seconds(3) { throw Problem.stoppedRendering }
            guard let currentOutput = HAL.device(uid: output.uid), SoundOutput.physical(currentOutput) else {
                throw Problem.missingOutput
            }
            lastRendererRestart = now
            onReconnect()
            MixerTrace.logger.notice("Sound renderer reconnecting")
            let rack = chain.rack
            chain.stop(reason: "reconnect Whoprrr Sound")
            let rate = try Self.outputRate(currentOutput)
            let replacement = try Self.makeRenderer(sound: sound, output: currentOutput, rate: rate, settings: settings,
                                                    rack: rack, readback: .driverInput, calls: false, fadeIn: true)
            guard SoundOutput.currentUID() == SoundOutput.uid else { throw Problem.changedOutput }
            if currentOutput.objectID != output.objectID, !volumeBridge.attach(to: currentOutput) {
                throw Problem.volumeControl
            }
            chain = replacement
            output = currentOutput
            publishTiming(for: replacement, output: currentOutput)
            MixerTrace.logger.notice("Sound renderer reconnected")
            return true
        }
        return false
    }

    func stop(handBackTo uid: String? = nil, reason: String = "session ended") {
        guard !closed else { return }
        closed = true
        if switchedOutput { volumeBridge.synchronize(output: output) }
        volumeBridge.detach()
        if switchedOutput {
            SoundOutput.recover(previousUID: uid ?? (isMainRoute ? output.uid : previous.uid), reason: reason)
            MixerTrace.logger.notice("Sound session ended")
        }
        recovery?.didHandBack()
        // Once the default has left Sound, an old helper must not act on a later session.
        if let current = SoundOutput.currentUID(), current != SoundOutput.uid, guardProcess.isRunning {
            guardProcess.terminate()
        }
        try? guardPipe.fileHandleForWriting.close()
        try? updateCallPIDs([])
        if gains != nil { try? updateGains([:]) }
        if isMainRoute { try? Self.lockRate(0, on: sound) }
        chain.stop(reason: "stop Whoprrr Sound")
    }

    deinit { stop() }
}
