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
        case missingDriver, missingOutput, gainTable(OSStatus), watchdog, changedOutput, switchFailed, stoppedRendering

        var errorDescription: String? {
            switch self {
            case .missingDriver: "Whoprrr Sound isn’t available. Install the driver and try again."
            case .missingOutput: "Choose a physical stereo output before starting Whoprrr Sound."
            case .gainTable(let status): "Could not set the app levels in Whoprrr Sound (OSStatus \(status))."
            case .watchdog: "Could not start the helper that restores your output."
            case .changedOutput: "Your output changed in macOS. Whoprrr Sound stopped."
            case .switchFailed: "macOS didn’t switch playback to Whoprrr Sound."
            case .stoppedRendering: "Whoprrr Sound stopped receiving audio callbacks."
            }
        }
    }

    let chain: TapChain
    let output: AudioDeviceInfo
    private(set) var settings: OutputEQSettings
    private let sound: AudioDeviceInfo
    private let previous: AudioDeviceInfo
    private let guardProcess = Process()
    private let guardPipe = Pipe()
    private var closed = false
    private var switchedOutput = false
    private var gains: [String: Float]?
    private static let gainSelector: AudioObjectPropertySelector = 0x7773676e // 'wsgn'

    init(settings: OutputEQSettings, mix: MixSettings, rack: PluginRack, watchdog: URL) throws {
        guard let sound = HAL.device(uid: SoundOutput.uid) else { throw Problem.missingDriver }
        guard let previous = SoundOutput.current(), SoundOutput.physical(previous) else { throw Problem.missingOutput }
        let selected = settings.targetUID ?? previous.uid
        guard let output = HAL.device(uid: selected), SoundOutput.physical(output) else { throw Problem.missingOutput }
        let rate = HAL.get(output.objectID, kAudioDevicePropertyNominalSampleRate, Double(0)) ?? 0
        guard rate.isFinite, rate > 0 else { throw Problem.missingOutput }

        let routing = try SoundLoopback(sound: sound, output: output)
        self.sound = sound
        self.output = output
        self.previous = previous
        self.settings = settings
        let trace = MixerTrace(device: output.name, rate: rate, mix: mix)
        chain = try TapChain(deviceUID: output.uid, sampleRate: rate, muted: true, renders: true,
                             profile: settings.profile(for: output.uid), dynamics: settings.dynamics, rack: rack,
                             trace: trace, reason: "start Whoprrr Sound", gapStart: nil, sound: routing)
        do {
            try updateGains(mix)
            rack.apply(slots: settings.plugins, sampleRate: rate)
            try chain.start()
            let deadline = DispatchTime.now() + .milliseconds(1250)
            while chain.renderedAt == 0 && !chain.layoutFailed && DispatchTime.now() < deadline {
                Thread.sleep(forTimeInterval: 0.010)
            }
            guard chain.renderedAt != 0, !chain.layoutFailed else { throw TapChain.BuildError.noRender }
            try launchGuard(watchdog)
            guard SoundOutput.currentUID() == previous.uid else { throw Problem.changedOutput }
            guard HAL.set(HAL.system, SoundOutput.defaultOutput, sound.objectID) == noErr else { throw Problem.switchFailed }
            switchedOutput = true
            guard SoundOutput.currentUID() == SoundOutput.uid else { throw Problem.switchFailed }
        } catch {
            stop()
            throw error
        }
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

    func updateGains(_ mix: MixSettings) throws {
        let next = mix.apps.mapValues(\.gain)
        guard next != gains else { return }
        let table = next as NSDictionary
        let status = HAL.set(sound.objectID, Self.gainSelector, Unmanaged.passUnretained(table))
        guard status == noErr else { throw Problem.gainTable(status) }
        gains = next
    }

    func update(_ next: OutputEQSettings, mix: MixSettings) throws {
        try updateGains(mix)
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
            guard SoundOutput.currentUID() == SoundOutput.uid else { throw Problem.changedOutput }
            guard HAL.get(output.objectID, kAudioDevicePropertyNominalSampleRate, Double(0)) == chain.sampleRate else {
                throw Problem.stoppedRendering
            }
        }
        let now = DispatchTime.now().uptimeNanoseconds
        guard !chain.layoutFailed, now - min(now, chain.renderedAt) < 1_500_000_000 else { throw Problem.stoppedRendering }
    }

    func stop() {
        guard !closed else { return }
        closed = true
        if switchedOutput { SoundOutput.recover(previousUID: previous.uid) }
        // Once the default has left Sound, an old helper must not act on a later session.
        if let current = SoundOutput.currentUID(), current != SoundOutput.uid, guardProcess.isRunning {
            guardProcess.terminate()
        }
        try? guardPipe.fileHandleForWriting.close()
        if gains != nil { try? updateGains(MixSettings()) }
        chain.stop(reason: "stop Whoprrr Sound")
    }

    deinit { stop() }
}
