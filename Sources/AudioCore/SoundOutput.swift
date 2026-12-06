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

    static func current() -> AudioDeviceInfo? { HAL.defaultDevice(defaultOutput).flatMap(HAL.info) }
    static func currentUID() -> String? {
        HAL.defaultDevice(defaultOutput).flatMap { HAL.string($0, kAudioDevicePropertyDeviceUID) }
    }

    static func physical(_ device: AudioDeviceInfo) -> Bool {
        device.hasOutput && !device.isWhopperInternal && device.uid != WhopperMic.uid
            && device.transport != .virtual && device.transport != .aggregate
    }

    static func recover(previousUID: String) {
        guard currentUID() == uid else { return }
        let outputs = HAL.allDevices().filter(physical)
        let candidates = outputs.filter { $0.uid == previousUID }
            + outputs.filter { $0.uid != previousUID && $0.transport == .builtIn }
            + outputs.filter { $0.uid != previousUID && $0.transport != .builtIn }
        for output in candidates {
            guard currentUID() == uid else { return }
            if HAL.set(HAL.system, defaultOutput, output.objectID) == noErr { return }
        }
    }

    /// Runs in the independent helper before enabling Sound. EOF also arrives if the app is killed.
    public static func watchParent(previousUID: String) {
        _ = FileHandle.standardInput.readDataToEndOfFile()
        recover(previousUID: previousUID)
    }
}

/// The speaker is first in the aggregate. The Sound return is the only input included in the EQ.
final class SoundLoopback: EQRouting {
    private(set) var aggregateID: AudioObjectID = 0
    private(set) var streams: [WhoprrrTapStream] = []
    private(set) var inputBufferCount: UInt32 = 0
    let hardwareInputStreams: Int
    let appIDs: [String] = []
    let failedApps: Set<String> = []
    let kind = "Whoprrr Sound"

    init(sound: AudioDeviceInfo, output: AudioDeviceInfo) throws {
        let properties: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Whoprrr Sound Renderer",
            kAudioAggregateDeviceUIDKey: "gg.tico.whopper.sound.render.\(UUID().uuidString)",
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: output.uid,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: output.uid],
                [kAudioSubDeviceUIDKey: sound.uid, kAudioSubDeviceDriftCompensationKey: true],
            ],
        ]
        var id = AudioObjectID(0)
        let status = AudioHardwareCreateAggregateDevice(properties as CFDictionary, &id)
        guard status == noErr, id != 0 else { throw TapChain.BuildError.aggregate(status) }
        guard let physicalInputs = HAL.inputBufferChannels(output.objectID),
              HAL.inputBufferChannels(sound.objectID) == [2],
              HAL.inputBufferChannels(id) == physicalInputs + [2],
              let physicalOutputs = HAL.bufferChannels(output.objectID, scope: kAudioObjectPropertyScopeOutput),
              let aggregateOutputs = HAL.bufferChannels(id, scope: kAudioObjectPropertyScopeOutput),
              (physicalOutputs.first ?? 0) >= 2 || physicalOutputs.starts(with: [1, 1]),
              aggregateOutputs == physicalOutputs + [2] else {
            AudioHardwareDestroyAggregateDevice(id)
            throw TapChain.BuildError.mixLayout
        }
        hardwareInputStreams = HAL.inputStreamCount(output.objectID)
        streams = [WhoprrrTapStream(firstBuffer: UInt32(physicalInputs.count), planar: false, gain: 1)]
        inputBufferCount = UInt32(physicalInputs.count + 1)
        aggregateID = id
    }

    func close(reason: String, trace: MixerTrace, gapStart: UInt64?) {
        close()
    }

    private func close() {
        if aggregateID != 0 { AudioHardwareDestroyAggregateDevice(aggregateID); aggregateID = 0 }
    }

    deinit { close() }
}

/// Owns one explicitly started Sound session. All lifecycle calls run on the EQ control queue.
final class SoundSession {
    enum Problem: LocalizedError {
        case missingDriver, missingOutput, handsFreeOutput, gainTable(OSStatus), volumeControl, watchdog, changedOutput, switchFailed, stoppedRendering

        var errorDescription: String? {
            switch self {
            case .missingDriver: "Whoprrr Sound isn’t available. Install the driver and try again."
            case .handsFreeOutput: "Your Bluetooth device is in call mode. Audio plays directly until stereo returns."
            case .missingOutput: "Choose a physical stereo output before starting Whoprrr Sound."
            case .gainTable(let status): "Could not set the app levels in Whoprrr Sound (OSStatus \(status))."
            case .volumeControl: "Could not connect Whoprrr Sound to this output’s macOS volume controls."
            case .watchdog: "Could not start the helper that restores your output."
            case .changedOutput: "Your output changed in macOS. Whoprrr Sound stopped."
            case .switchFailed: "macOS didn’t switch playback to Whoprrr Sound."
            case .stoppedRendering: "Whoprrr Sound stopped receiving audio callbacks."
            }
        }
    }

    private(set) var chain: TapChain
    private(set) var output: AudioDeviceInfo
    private(set) var settings: OutputEQSettings
    let volumeBridge: SoundVolumeBridge
    private let sound: AudioDeviceInfo
    private let previous: AudioDeviceInfo
    private let guardProcess = Process()
    private let guardPipe = Pipe()
    private var closed = false
    private var switchedOutput = false
    private var gains: [String: Float]?
    private var prescanned: [String: [SoundClientAddress]] = [:]
    private var nextScan = DispatchTime(uptimeNanoseconds: 0)
    private var lastRendererRestart: DispatchTime?
    private static let gainSelector: AudioObjectPropertySelector = 0x7773676e // 'wsgn'

    init(settings: OutputEQSettings, mix: MixSettings, apps: [MixApp] = [], rack: PluginRack, watchdog: URL) throws {
        guard let sound = HAL.device(uid: SoundOutput.uid) else { throw Problem.missingDriver }
        guard let previous = SoundOutput.current(), SoundOutput.physical(previous) else { throw Problem.missingOutput }
        let selected = settings.targetUID ?? previous.uid
        guard let output = HAL.device(uid: selected), SoundOutput.physical(output) else { throw Problem.missingOutput }
        self.sound = sound
        self.output = output
        self.previous = previous
        self.settings = settings
        self.volumeBridge = SoundVolumeBridge(deviceID: sound.objectID)
        chain = try Self.makeRenderer(sound: sound, output: output, settings: settings, rack: rack)
        do {
            try updateGains(gainTable(mix, apps: apps))
            try Self.startRenderer(chain)
            publishTiming(for: chain, output: output)
            try launchGuard(watchdog)
            guard SoundOutput.currentUID() == previous.uid else { throw Problem.changedOutput }
            guard volumeBridge.attach(to: output) else { throw Problem.volumeControl }
            guard SoundOutput.currentUID() == previous.uid else { throw Problem.changedOutput }
            guard HAL.set(HAL.system, SoundOutput.defaultOutput, sound.objectID) == noErr else { throw Problem.switchFailed }
            switchedOutput = true
            let deadline = DispatchTime.now() + .milliseconds(350)
            while true {
                let current = SoundOutput.currentUID()
                if current == SoundOutput.uid { break }
                guard current == previous.uid || current == nil else { throw Problem.changedOutput }
                guard DispatchTime.now() < deadline else { throw Problem.switchFailed }
                Thread.sleep(forTimeInterval: 0.010)
            }
            MixerTrace.logger.notice("Sound started output=\(output.name, privacy: .private) hardware_input_channels=\(output.inputChannels)")
        } catch {
            stop()
            throw error
        }
    }

    private static func makeRenderer(sound: AudioDeviceInfo, output: AudioDeviceInfo, settings: OutputEQSettings,
                                     rack: PluginRack, fadeIn: Bool = false) throws -> TapChain {
        let rate = HAL.get(output.objectID, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0
        guard rate.isFinite, rate > 0 else { throw Problem.missingOutput }
        guard !output.isHandsFree(at: rate) else { throw Problem.handsFreeOutput }
        let routing = try SoundLoopback(sound: sound, output: output)
        let trace = MixerTrace(device: output.name, rate: rate, mix: MixSettings())
        let renderer = try TapChain(deviceUID: output.uid, sampleRate: rate, muted: true, renders: true,
                                    profile: settings.profile(for: output.uid), dynamics: settings.dynamics, rack: rack,
                                    fadeIn: fadeIn, trace: trace, reason: "start Whoprrr Sound", gapStart: nil, sound: routing)
        rack.apply(slots: settings.plugins, sampleRate: rate)
        return renderer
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
        if status != noErr {
            MixerTrace.logger.error("sound route timing update failed status=\(status, privacy: .public)")
        }
    }

    private func updateGains(_ next: [String: Float]) throws {
        guard next != gains else { return }
        let table = next as NSDictionary
        let status = HAL.set(sound.objectID, Self.gainSelector, Unmanaged.passUnretained(table))
        guard status == noErr else { throw Problem.gainTable(status) }
        gains = next
    }

    private func gainTable(_ mix: MixSettings, apps: [MixApp]) -> [String: Float] {
        let now = DispatchTime.now()
        if now >= nextScan {
            prescanned = SoundAttribution.scan()
            nextScan = now + .milliseconds(300)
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
            let replacement = try Self.makeRenderer(sound: sound, output: currentOutput, settings: settings, rack: rack, fadeIn: true)
            try Self.startRenderer(replacement)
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

    func stop() {
        guard !closed else { return }
        closed = true
        if switchedOutput {
            volumeBridge.synchronize(output: output)
            SoundOutput.recover(previousUID: previous.uid)
            MixerTrace.logger.notice("Sound session ended")
        }
        volumeBridge.detach()
        // Once the default has left Sound, an old helper must not act on a later session.
        if let current = SoundOutput.currentUID(), current != SoundOutput.uid, guardProcess.isRunning {
            guardProcess.terminate()
        }
        try? guardPipe.fileHandleForWriting.close()
        if gains != nil { try? updateGains([:]) }
        chain.stop(reason: "stop Whoprrr Sound")
    }

    deinit { stop() }
}
