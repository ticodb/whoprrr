import AudioToolbox
import Combine
import CoreAudio
import Foundation

/// The default output's own controls. Core Audio calls and listener bookkeeping stay on a
/// private serial queue because the HAL can block while a device reconfigures.
public final class CoreAudioMacVolume: MacVolumeControlling, @unchecked Sendable {
    private let work = DispatchQueue(label: "gg.tico.whopper.mac-volume", qos: .userInitiated)
    private var update: (@MainActor (MacVolumeState) -> Void)?
    private var device: Device?
    private var listeners: Set<Property> = []
    private var channelBalance: (properties: [Property], ratios: [Float])?

    public init() {}

    public func observe(_ update: @escaping @MainActor (MacVolumeState) -> Void) -> AnyCancellable {
        work.async {
            self.update = update
            self.setListeners(Self.systemProperties)
            self.refreshTopology()
            self.publish()
        }
        return AnyCancellable {
            self.work.async {
                self.update = nil
                self.setListeners([])
                self.device = nil
                self.channelBalance = nil
            }
        }
    }

    public func setVolume(_ value: Double, on deviceID: UInt32, finished: @escaping @MainActor () -> Void) {
        work.async {
            self.refreshTopology(onlyIfOutputChanged: true)
            if let device = self.device, device.id == deviceID, let volume = self.readVolume() {
                let level = Float(value)
                let ratios = self.channelBalance.flatMap { $0.properties == volume.properties ? $0.ratios : nil }
                for (index, property) in volume.properties.enumerated() {
                    let requested = level * (ratios?[index] ?? 1)
                    if requested != volume.values[index] { property.write(requested) }
                }
            }
            self.publish(finished: finished)
        }
    }

    public func toggleMute(on deviceID: UInt32) {
        work.async {
            self.refreshTopology(onlyIfOutputChanged: true)
            if let device = self.device, device.id == deviceID, self.readVolume() != nil,
               let mute = device.read(device.muteChoices, as: UInt32(0)) {
                let value: UInt32 = mute.values.allSatisfy { $0 != 0 } ? 0 : 1
                for property in mute.properties { property.write(value) }
            }
            self.publish()
        }
    }

    private func readVolume() -> (properties: [Property], values: [Float])? {
        guard let device, let volume = device.read(device.volumeChoices, as: Float(0),
                                                   valid: { $0.isFinite && (0...1).contains($0) })
        else { return nil }
        // Virtual main volume maintains balance itself. Remember only the live channel ratio
        // for scalar fallback so taking both channels to zero doesn't reset their balance.
        if volume.properties.count > 1, let peak = volume.values.max(), peak > 0 {
            channelBalance = (volume.properties, volume.values.map { $0 / peak })
        }
        return volume
    }

    private func publish(finished: (@MainActor () -> Void)? = nil) {
        let update = update
        let volume = readVolume()?.values.max().map(Double.init)
        let mute = device.flatMap { $0.read($0.muteChoices, as: UInt32(0)) }
        let state = MacVolumeState(deviceID: device?.id, volume: volume,
                                   muted: mute.map { $0.values.allSatisfy { $0 != 0 } })
        DispatchQueue.main.async {
            update?(state)
            finished?()
        }
    }

    private static let defaultOutput = kAudioHardwarePropertyDefaultOutputDevice
    private static let systemProperties: Set<Property> = [
        Property(HAL.system, defaultOutput),
        Property(HAL.system, kAudioHardwarePropertyServiceRestarted),
    ]
    private static let valueSelectors: Set<AudioObjectPropertySelector> = [
        kAudioHardwareServiceDeviceProperty_VirtualMainVolume, kAudioDevicePropertyVolumeScalar,
        kAudioDevicePropertyMute, kAudioLevelControlPropertyScalarValue, kAudioBooleanControlPropertyValue,
    ]

    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] count, addresses in
        guard let self, self.update != nil else { return }
        let changed = UnsafeBufferPointer(start: addresses, count: Int(count))
        if changed.contains(where: { $0.mSelector == kAudioHardwarePropertyServiceRestarted }) {
            self.setListeners([])
            self.setListeners(Self.systemProperties)
        }
        if changed.contains(where: { !Self.valueSelectors.contains($0.mSelector) }) {
            self.refreshTopology()
        }
        self.publish()
    }

    private func refreshTopology(onlyIfOutputChanged: Bool = false) {
        guard update != nil else { return }
        let id = HAL.defaultDevice(Self.defaultOutput)
        if onlyIfOutputChanged, id == device?.id { return }
        if id != device?.id { channelBalance = nil }
        device = id.map(Device.init)
        setListeners(Self.systemProperties.union(device?.watched ?? []))
    }

    private func setListeners(_ properties: Set<Property>) {
        for property in listeners.subtracting(properties) {
            var address = property.address
            AudioObjectRemovePropertyListenerBlock(property.object, &address, work, listener)
            listeners.remove(property)
        }
        for property in properties.subtracting(listeners) {
            var address = property.address
            if AudioObjectAddPropertyListenerBlock(property.object, &address, work, listener) == noErr {
                listeners.insert(property)
            }
        }
    }

    private struct Property: Hashable {
        let object: AudioObjectID
        let selector: AudioObjectPropertySelector
        let scope: AudioObjectPropertyScope
        let element: AudioObjectPropertyElement

        init(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
             scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
             element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) {
            self.object = object
            self.selector = selector
            self.scope = scope
            self.element = element
        }

        var address: AudioObjectPropertyAddress {
            AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
        }

        var isSettable: Bool {
            var address = address
            var flag = DarwinBoolean(false)
            return AudioObjectIsPropertySettable(object, &address, &flag) == noErr && flag.boolValue
        }

        func read<T: BitwiseCopyable>(_ initial: T) -> T? {
            if element == kAudioObjectPropertyElementMain {
                return HAL.get(object, selector, scope: scope, initial)
            }
            var address = address
            var value = initial
            var size = UInt32(MemoryLayout<T>.size)
            return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
        }

        func write<T: BitwiseCopyable>(_ requested: T) {
            if element == kAudioObjectPropertyElementMain {
                _ = HAL.set(object, selector, scope: scope, requested)
                return
            }
            var address = address
            var value = requested
            AudioObjectSetPropertyData(object, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value)
        }
    }

    private struct Device {
        let id: AudioObjectID
        let volumeChoices: [[Property]]
        let muteChoices: [[Property]]
        let watched: Set<Property>

        init(id: AudioObjectID) {
            self.id = id
            let output = kAudioObjectPropertyScopeOutput
            let scalar = kAudioDevicePropertyVolumeScalar
            let mute = kAudioDevicePropertyMute
            let controlList = kAudioObjectPropertyControlList
            let preferredStereo = kAudioDevicePropertyPreferredChannelsForStereo
            let virtualMain = Property(id, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, scope: output)

            // The HAL normally maps the device properties to its controls. Also support drivers
            // such as Whoprrr Sound that publish those standard output-main controls as objects.
            let controls = HAL.objectIDs(id, controlList)
            func properties(for controlClass: AudioClassID, value: AudioObjectPropertySelector) -> [Property] {
                controls.compactMap { control in
                    guard HAL.get(control, kAudioObjectPropertyClass, AudioClassID(0)) == controlClass,
                          HAL.get(control, kAudioControlPropertyScope, AudioObjectPropertyScope(0)) == output,
                          HAL.get(control, kAudioControlPropertyElement, AudioObjectPropertyElement.max) == kAudioObjectPropertyElementMain
                    else { return nil }
                    return Property(control, value)
                }
            }

            let channels: [UInt32]
            if let (left, right) = HAL.get(id, preferredStereo, scope: output, (UInt32(0), UInt32(0))),
               left != 0, right != 0, left != right {
                channels = [left, right]
            } else {
                channels = HAL.channelCount(id, scope: output) == 1 ? [1] : []
            }
            func choices(_ selector: AudioObjectPropertySelector, controls: [Property]) -> [[Property]] {
                let main = Property(id, selector, scope: output)
                let channelProperties = channels.map { Property(id, selector, scope: output, element: $0) }
                return [[main]] + controls.map { [$0] } + (channels.isEmpty ? [] : [channelProperties])
            }
            let volumeControls = properties(for: kAudioVolumeControlClassID, value: kAudioLevelControlPropertyScalarValue)
            let muteControls = properties(for: kAudioMuteControlClassID, value: kAudioBooleanControlPropertyValue)
            volumeChoices = [[virtualMain]] + choices(scalar, controls: volumeControls)
            muteChoices = choices(mute, controls: muteControls)
            watched = Set(volumeControls + muteControls).union([
                virtualMain,
                Property(id, controlList),
                Property(id, controlList, scope: output),
                Property(id, kAudioDevicePropertyDeviceHasChanged),
                Property(id, preferredStereo, scope: output),
                Property(id, kAudioDevicePropertyStreamConfiguration, scope: output),
                Property(id, scalar, scope: output, element: kAudioObjectPropertyElementWildcard),
                Property(id, mute, scope: output, element: kAudioObjectPropertyElementWildcard),
            ])
        }

        func read<T: BitwiseCopyable>(_ choices: [[Property]], as initial: T, valid: (T) -> Bool = { _ in true })
            -> (properties: [Property], values: [T])? {
            for properties in choices where properties.allSatisfy(\.isSettable) {
                let values = properties.compactMap { $0.read(initial) }
                if values.count == properties.count, values.allSatisfy(valid) { return (properties, values) }
            }
            return nil
        }
    }
}
