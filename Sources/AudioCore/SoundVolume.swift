import AudioToolbox
import CoreAudio
import Foundation

struct SoundVolumeValues: Equatable {
    var volume: Float?
    var muted: Bool?

    func hasSameControls(as other: Self) -> Bool {
        (volume != nil) == (other.volume != nil) && (muted != nil) == (other.muted != nil)
    }
}

struct SoundVolumeState {
    var values: SoundVolumeValues
    let volumeRevision: Int64
    let muteRevision: Int64

    func replacingValues(_ values: SoundVolumeValues) -> Self {
        Self(values: values, volumeRevision: volumeRevision, muteRevision: muteRevision)
    }

    func requests(since previous: Self) -> SoundVolumeValues {
        SoundVolumeValues(volume: volumeRevision != previous.volumeRevision ? values.volume : nil,
                          muted: muteRevision != previous.muteRevision ? values.muted : nil)
    }
}

/// Uses the listening device's existing controls. This never sets gain on the renderer.
final class SoundHardwareVolume {
    private enum Elements {
        case main, stereo(UInt32, UInt32)

        var channels: [UInt32] {
            switch self {
            case .main: [kAudioObjectPropertyElementMain]
            case .stereo(let left, let right): [left, right]
            }
        }
    }

    struct Snapshot: Codable, Equatable {
        let levels: [UInt32: Float]
        let mutes: [UInt32: UInt32]

        var volume: Float? { levels.values.max() }

        func canLimit(to floor: SoundRecovery.LevelFloor) -> Bool {
            !floor.muted && floor.gain > 0 && floor.gain <= 1 && !levels.isEmpty
        }

        func changes(for floor: SoundRecovery.LevelFloor) -> Bool {
            if floor.muted, !mutes.isEmpty { return mutes.values.contains(0) }
            return floor.gain < 1 && levels.values.contains { $0 > 0 }
        }
    }

    let id: AudioObjectID
    private let volume: Elements?
    private let mute: Elements?
    private var stereoBalance: (left: Float, right: Float) = (1, 1)

    init(id: AudioObjectID) {
        self.id = id
        let stereo: (UInt32, UInt32)? = HAL.get(
            id, kAudioDevicePropertyPreferredChannelsForStereo, scope: kAudioObjectPropertyScopeOutput, (UInt32(0), UInt32(0)))
        volume = Self.elements(id: id, selector: kAudioDevicePropertyVolumeScalar, stereo: stereo)
        mute = Self.elements(id: id, selector: kAudioDevicePropertyMute, stereo: stereo)
    }

    var values: SoundVolumeValues? {
        let scalar = currentVolume()
        let muted = currentMute()
        guard volume == nil || scalar != nil, mute == nil || muted != nil else { return nil }
        return SoundVolumeValues(volume: scalar, muted: muted)
    }

    func snapshot() -> Snapshot? {
        var levels: [UInt32: Float] = [:]
        var mutes: [UInt32: UInt32] = [:]
        for channel in volume?.channels ?? [] {
            guard let level = self.volume(at: channel) else { return nil }
            levels[channel] = level
        }
        for channel in mute?.channels ?? [] {
            guard let muted = read(kAudioDevicePropertyMute, channel, UInt32(0)) else { return nil }
            mutes[channel] = muted
        }
        return Snapshot(levels: levels, mutes: mutes)
    }

    func limit(to floor: SoundRecovery.LevelFloor, original: Snapshot) -> Bool {
        guard original.canLimit(to: floor) else { return false }
        let volumeSelector = kAudioDevicePropertyVolumeScalar
        guard floor.gain < 1 else { return true }
        let targets = original.levels.map { channel, level in
            (channel, recoveryLevel(level, gain: floor.gain, channel: channel))
        }
        for (channel, target) in targets {
            guard let level = volume(at: channel) else { return false }
            if level > target, !write(volumeSelector, channel, target) { return false }
        }
        return targets.allSatisfy { channel, target in
            volume(at: channel).map { $0 <= target } ?? false
        }
    }

    private func recoveryLevel(_ level: Float, gain: Float, channel: UInt32) -> Float {
        let scalar = level * gain
        guard scalar > 0, gain < 1,
              let db = converted(level, using: kAudioDevicePropertyVolumeScalarToDecibels, channel: channel),
              let converted = converted(db + 20 * log10(gain),
                                        using: kAudioDevicePropertyVolumeDecibelsToScalar, channel: channel)
        else { return scalar }
        return min(scalar, max(0, converted))
    }

    private func converted(_ value: Float, using selector: AudioObjectPropertySelector, channel: UInt32) -> Float? {
        read(selector, channel, value).flatMap { $0.isFinite ? $0 : nil }
    }

    func restore(_ saved: Snapshot) -> Bool {
        // Replaying an interrupted restore must not write a channel twice.
        guard let current = snapshot(), current.levels.keys == saved.levels.keys,
              current.mutes.keys == saved.mutes.keys else { return false }
        for (channel, value) in saved.mutes where value != 0 && current.mutes[channel] != value {
            guard write(kAudioDevicePropertyMute, channel, value) else { return false }
        }
        for (channel, level) in saved.levels where current.levels[channel] != level {
            guard write(kAudioDevicePropertyVolumeScalar, channel, level) else { return false }
        }
        for (channel, value) in saved.mutes where value == 0 && current.mutes[channel] != value {
            guard write(kAudioDevicePropertyMute, channel, value) else { return false }
        }
        // HAL writes can be asynchronous. Confirm before consuming the saved
        // record so an interrupted restore can be resumed on the next launch.
        let deadline = DispatchTime.now() + .milliseconds(250)
        repeat {
            if snapshot() == saved { return true }
            Thread.sleep(forTimeInterval: 0.01)
        } while DispatchTime.now() < deadline
        return false
    }

    // Keep hardware mute engaged while changing a muted output's level.
    func apply(_ requests: SoundVolumeValues) -> Bool {
        var wrote = false
        if requests.muted == true { wrote = setMute(true) }
        if let scalar = requests.volume { wrote = setVolume(scalar) || wrote }
        if requests.muted == false { wrote = setMute(false) || wrote }
        return wrote
    }

    private func currentVolume() -> Float? {
        switch volume {
        case .main:
            return volume(at: kAudioObjectPropertyElementMain)
        case .stereo(let left, let right):
            guard let l = volume(at: left), let r = volume(at: right) else { return nil }
            let level = max(l, r)
            // Keep the last known channel balance when both channels reach zero.
            if level > 0 { stereoBalance = (l / level, r / level) }
            return level
        case nil:
            return nil
        }
    }

    private func volume(at element: UInt32) -> Float? {
        guard let value = read(kAudioDevicePropertyVolumeScalar, element, Float(0)), value.isFinite, (0...1).contains(value)
        else { return nil }
        return value
    }

    private func currentMute() -> Bool? {
        switch mute {
        case .main:
            return read(kAudioDevicePropertyMute, kAudioObjectPropertyElementMain, UInt32(0)).map { $0 != 0 }
        case .stereo(let left, let right):
            guard let l = read(kAudioDevicePropertyMute, left, UInt32(0)),
                  let r = read(kAudioDevicePropertyMute, right, UInt32(0)) else { return nil }
            return l != 0 && r != 0
        case nil:
            return nil
        }
    }

    private func setVolume(_ requested: Float) -> Bool {
        guard let current = currentVolume(), current != requested else { return false }
        switch volume {
        case .main:
            return write(kAudioDevicePropertyVolumeScalar, kAudioObjectPropertyElementMain, requested)
        case .stereo(let left, let right):
            let changedLeft = write(kAudioDevicePropertyVolumeScalar, left, requested * stereoBalance.left)
            let changedRight = write(kAudioDevicePropertyVolumeScalar, right, requested * stereoBalance.right)
            return changedLeft || changedRight
        case nil:
            return false
        }
    }

    private func setMute(_ requested: Bool) -> Bool {
        guard let current = currentMute(), current != requested else { return false }
        let value: UInt32 = requested ? 1 : 0
        switch mute {
        case .main:
            return write(kAudioDevicePropertyMute, kAudioObjectPropertyElementMain, value)
        case .stereo(let left, let right):
            let changedLeft = write(kAudioDevicePropertyMute, left, value)
            let changedRight = write(kAudioDevicePropertyMute, right, value)
            return changedLeft || changedRight
        case nil:
            return false
        }
    }

    private static func address(_ selector: AudioObjectPropertySelector, _ element: UInt32) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeOutput, mElement: element)
    }

    private static func elements(id: AudioObjectID, selector: AudioObjectPropertySelector, stereo: (UInt32, UInt32)?) -> Elements? {
        func writable(_ element: UInt32) -> Bool {
            var address = address(selector, element)
            var settable = DarwinBoolean(false)
            return AudioObjectIsPropertySettable(id, &address, &settable) == noErr && settable.boolValue
        }
        if writable(kAudioObjectPropertyElementMain) { return .main }
        guard let (left, right) = stereo, left != 0, right != 0, left != right,
              writable(left), writable(right) else { return nil }
        return .stereo(left, right)
    }

    private func read<T>(_ selector: AudioObjectPropertySelector, _ element: UInt32, _ initial: T) -> T? {
        var address = Self.address(selector, element)
        var value = initial
        var size = UInt32(MemoryLayout<T>.size)
        return withUnsafeMutablePointer(to: &value) { pointer in
            AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer) == noErr
        } ? value : nil
    }

    private func write<T>(_ selector: AudioObjectPropertySelector, _ element: UInt32, _ value: T) -> Bool {
        var address = Self.address(selector, element)
        var value = value
        let status = withUnsafePointer(to: &value) { pointer in
            AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<T>.size), pointer)
        }
        if status != noErr { MixerTrace.logger.error("Sound could not change hardware volume or mute: \(status)") }
        return status == noErr
    }
}

final class SoundVolumeBridge {
    static let selector: AudioObjectPropertySelector = 0x77737663 // 'wsvc'
    private static let visibilityQueue = DispatchQueue(label: "gg.tico.whopper.sound-volume-visibility")
    private static let visibilityDeadline = DispatchTimeInterval.milliseconds(250)
    let deviceID: AudioObjectID

    private var hardware: SoundHardwareVolume?
    private var previous: SoundVolumeState?
    private var readbackAfter = DispatchTime(uptimeNanoseconds: 0)
    private var visibilityCheck: DispatchWorkItem?

    init(deviceID: AudioObjectID) { self.deviceID = deviceID }

    /// Seed from the real device before Sound is selected. Old requests must never be replayed.
    func attach(to output: AudioDeviceInfo, beforeTakeover: Bool = false) -> Bool {
        let hardware = SoundHardwareVolume(id: output.objectID)
        guard let physical = hardware.values else { return false }
        for _ in 0..<3 {
            guard let state = read() else { return false }
            let status = mirror(state.replacingValues(physical))
            if status == kAudioHardwareNotReadyError { continue }
            guard status == noErr else { return false }
            self.hardware = hardware
            previous = state
            readbackAfter = DispatchTime(uptimeNanoseconds: 0)
            checkVisibility(expected: physical, beforeTakeover: beforeTakeover)
            return true
        }
        return false
    }

    func synchronize(output: AudioDeviceInfo) {
        guard SoundOutput.currentUID() == SoundOutput.uid,
              let hardware, hardware.id == output.objectID,
              HAL.string(hardware.id, kAudioDevicePropertyDeviceUID) == output.uid,
              let previous, let state = read() else { return }
        self.previous = state
        if hardware.apply(state.requests(since: previous)) {
            // Device writes can complete asynchronously. Leave the requested step visible until readback.
            readbackAfter = .now() + .milliseconds(200)
        }
        guard DispatchTime.now() >= readbackAfter, let physical = hardware.values, physical != state.values else { return }
        _ = mirror(state.replacingValues(physical))
    }

    func detach() {
        visibilityCheck?.cancel()
        visibilityCheck = nil
        if hardware != nil, let state = read(), SoundOutput.currentUID() != SoundOutput.uid {
            _ = mirror(state.replacingValues(SoundVolumeValues()))
        }
        hardware = nil
        previous = nil
    }

    private func checkVisibility(expected: SoundVolumeValues, beforeTakeover: Bool) {
        visibilityCheck?.cancel()
        visibilityCheck = nil
        let id = deviceID
        guard !Self.exposedControls(on: id).hasSameControls(as: expected) else { return }
        if !beforeTakeover {
            let check = DispatchWorkItem { Self.reportVisibility(on: id, expected: expected) }
            visibilityCheck = check
            Self.visibilityQueue.asyncAfter(deadline: .now() + Self.visibilityDeadline, execute: check)
            return
        }

        // Give HAL a bounded chance to publish the controls while the physical device
        // is still the default. The listener uses a different queue from Sound startup.
        let ready = DispatchSemaphore(value: 0)
        let listener: AudioObjectPropertyListenerBlock = { _, _ in
            if Self.exposedControls(on: id).hasSameControls(as: expected) { ready.signal() }
        }
        let registered = [kAudioObjectPropertyControlList, kAudioDevicePropertyDeviceHasChanged].filter { selector in
            var address = HAL.address(selector)
            return AudioObjectAddPropertyListenerBlock(id, &address, Self.visibilityQueue, listener) == noErr
        }
        defer {
            for selector in registered {
                var address = HAL.address(selector)
                AudioObjectRemovePropertyListenerBlock(id, &address, Self.visibilityQueue, listener)
            }
        }
        if !Self.exposedControls(on: id).hasSameControls(as: expected) {
            _ = ready.wait(timeout: .now() + Self.visibilityDeadline)
        }
        Self.reportVisibility(on: id, expected: expected)
    }

    private static func exposedControls(on id: AudioObjectID) -> SoundVolumeValues {
        let output = kAudioObjectPropertyScopeOutput
        let volume = HAL.get(id, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: output, Float(0))
            ?? HAL.get(id, kAudioDevicePropertyVolumeScalar, scope: output, Float(0))
        let mute = HAL.get(id, kAudioDevicePropertyMute, scope: output, UInt32(0)).map { $0 != 0 }
        return SoundVolumeValues(volume: volume, muted: mute)
    }

    private static func reportVisibility(on id: AudioObjectID, expected: SoundVolumeValues) {
        let exposed = exposedControls(on: id)
        guard !exposed.hasSameControls(as: expected) else { return }
        MixerTrace.logger.error("Whoprrr Sound volume controls differ from the listening device. macOS volume=\(exposed.volume != nil) mute=\(exposed.muted != nil). Expected volume=\(expected.volume != nil) mute=\(expected.muted != nil).")
    }

    private func read() -> SoundVolumeState? {
        var address = HAL.address(Self.selector)
        var ref: Unmanaged<NSArray>?
        var size = UInt32(MemoryLayout.size(ofValue: ref))
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &ref) == noErr,
              let values = ref?.takeRetainedValue() as? [NSNumber], values.count == 4 else { return nil }
        let scalar = values[0].floatValue
        let mute = values[1].intValue
        guard scalar.isFinite, scalar == -1 || (0...1).contains(scalar), (-1...1).contains(mute) else { return nil }
        return SoundVolumeState(values: SoundVolumeValues(volume: scalar < 0 ? nil : scalar, muted: mute < 0 ? nil : mute == 1),
                                volumeRevision: values[2].int64Value, muteRevision: values[3].int64Value)
    }

    private func mirror(_ state: SoundVolumeState) -> OSStatus {
        let mute = state.values.muted.map { $0 ? 1 : 0 } ?? -1
        let values = [NSNumber(value: state.values.volume ?? -1), NSNumber(value: mute),
                      NSNumber(value: state.volumeRevision), NSNumber(value: state.muteRevision)] as NSArray
        return HAL.set(deviceID, Self.selector, Unmanaged.passUnretained(values))
    }
}
