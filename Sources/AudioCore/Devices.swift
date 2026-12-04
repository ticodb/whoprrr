import Foundation
import CoreAudio

public enum AudioTransport: String, Sendable, Codable {
    case builtIn, usb, bluetooth, virtual, aggregate, displayPort, hdmi, airplay, other

    init(_ raw: UInt32) {
        switch raw {
        case kAudioDeviceTransportTypeBuiltIn: self = .builtIn
        case kAudioDeviceTransportTypeUSB: self = .usb
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: self = .bluetooth
        case kAudioDeviceTransportTypeVirtual: self = .virtual
        case kAudioDeviceTransportTypeAggregate: self = .aggregate
        case kAudioDeviceTransportTypeDisplayPort: self = .displayPort
        case kAudioDeviceTransportTypeHDMI: self = .hdmi
        case kAudioDeviceTransportTypeAirPlay: self = .airplay
        default: self = .other
        }
    }

    func isHandsFree(at rate: Double) -> Bool {
        self == .bluetooth && rate > 0 && rate < 44_100
    }
}

struct BluetoothAudioDevice: Equatable {
    let id: AudioObjectID
    let uid: String

    private var address: String? {
        // HAL can expose separate input and output UIDs for the same Bluetooth address.
        let parts = uid.lowercased().split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        guard let prefix = parts.first, parts.count == 1 || parts[1] == "input" || parts[1] == "output" else { return nil }
        let octets = prefix.split(separator: "-", omittingEmptySubsequences: false)
        guard octets.count == 6, octets.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }) else { return nil }
        return String(prefix)
    }

    func sharesHardware(with other: Self) -> Bool {
        if self == other { return true }
        guard let address else { return false }
        return address == other.address
    }
}

public struct AudioDeviceInfo: Equatable, Identifiable, Sendable {
    public var id: String { uid }
    public let objectID: UInt32
    public let uid: String
    public let name: String
    public let transport: AudioTransport
    public let inputChannels: Int
    public let outputChannels: Int
    public var hasInput: Bool { inputChannels > 0 }
    public var hasOutput: Bool { outputChannels > 0 }

    func isHandsFree(at rate: Double) -> Bool {
        transport.isHandsFree(at: rate)
    }
    /// Our own aggregate/virtual helpers must never be offered as real devices.
    public var isWhopperInternal: Bool { uid.hasPrefix("gg.tico.whopper.") }

    public init(objectID: UInt32, uid: String, name: String, transport: AudioTransport,
                inputChannels: Int, outputChannels: Int) {
        self.objectID = objectID; self.uid = uid; self.name = name; self.transport = transport
        self.inputChannels = inputChannels; self.outputChannels = outputChannels
    }
}

/// Thin typed wrappers over the Core Audio property API. Every call here can block while
/// coreaudiod reconfigures a device, so callers keep them off the main thread.
enum HAL {
    static let system = AudioObjectID(kAudioObjectSystemObject)

    static func address(_ sel: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func get<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ initial: T) -> T? {
        var a = address(sel, scope)
        var v = initial
        var size = UInt32(MemoryLayout<T>.size)
        let st = AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v)
        return st == noErr ? v : nil
    }

    static func set<T>(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ value: T) -> OSStatus {
        var a = address(sel, scope)
        var v = value
        return AudioObjectSetPropertyData(obj, &a, 0, nil, UInt32(MemoryLayout<T>.size), &v)
    }

    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                       scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String? {
        var a = address(sel, scope)
        var cf: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &cf) == noErr, let cf else { return nil }
        return cf.takeRetainedValue() as String
    }

    static func objectIDs(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                          scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
        var a = address(sel, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &ids) == noErr else { return [] }
        return Array(ids.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    static func channelCount(_ dev: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var a = address(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    static func info(_ dev: AudioObjectID) -> AudioDeviceInfo? {
        guard let uid = string(dev, kAudioDevicePropertyDeviceUID) else { return nil }
        let name = string(dev, kAudioObjectPropertyName) ?? uid
        let t: UInt32 = get(dev, kAudioDevicePropertyTransportType, UInt32(0)) ?? 0
        return AudioDeviceInfo(objectID: dev, uid: uid, name: name, transport: AudioTransport(t),
                               inputChannels: channelCount(dev, scope: kAudioObjectPropertyScopeInput),
                               outputChannels: channelCount(dev, scope: kAudioObjectPropertyScopeOutput))
    }

    static func allDevices() -> [AudioDeviceInfo] {
        objectIDs(system, kAudioHardwarePropertyDevices).compactMap { id in
            if let hidden: UInt32 = get(id, kAudioDevicePropertyIsHidden, UInt32(0)), hidden != 0 { return nil }
            return info(id)
        }
    }

    static func device(uid: String) -> AudioDeviceInfo? { allDevices().first { $0.uid == uid } }

    static func defaultDevice(_ sel: AudioObjectPropertySelector) -> AudioObjectID? {
        guard let id: AudioObjectID = get(system, sel, AudioObjectID(0)), id != 0 else { return nil }
        return id
    }

    static func bluetoothDevice(_ id: AudioObjectID) -> BluetoothAudioDevice? {
        guard let transport = get(id, kAudioDevicePropertyTransportType, UInt32(0)),
              AudioTransport(transport) == .bluetooth,
              let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        return BluetoothAudioDevice(id: id, uid: uid)
    }
}

/// Everything the pinner and keep-alive need from the audio system, so they can be tested
/// against a fake. The live implementation is `CoreAudioSystem`.
public protocol AudioSystem: AnyObject, Sendable {
    func devices() -> [AudioDeviceInfo]
    func defaultInputUID() -> String?
    func defaultOutputUID() -> String?
    @discardableResult func setDefaultInput(uid: String) -> Bool
    /// Calls `handler` (on an arbitrary queue) when devices or defaults change. Returns a cancel closure.
    func observe(_ handler: @escaping @Sendable () -> Void) -> @Sendable () -> Void
    func observeInputRouting(on queue: DispatchQueue, _ handler: @escaping @Sendable (Bool) -> Void) -> @Sendable () -> Void
    func restorePinnedInputIfUsingBluetoothOutput(_ preferred: AudioDeviceInfo) -> String?

}

public final class CoreAudioSystem: AudioSystem, @unchecked Sendable {
    public static let shared = CoreAudioSystem()
    /// All HAL traffic is serialised here; a device being reconfigured can stall a read.
    let queue = DispatchQueue(label: "gg.tico.whopper.audio.hal", qos: .userInitiated)
    private let lock = NSLock()
    private var handlers: [UUID: @Sendable () -> Void] = [:]
    private var installed = false
    private static let selectors: [AudioObjectPropertySelector] = [
        kAudioHardwarePropertyDevices, kAudioHardwarePropertyDefaultInputDevice, kAudioHardwarePropertyDefaultOutputDevice,
    ]

    public init() {}

    public func devices() -> [AudioDeviceInfo] { queue.sync { HAL.allDevices().filter { !$0.isWhopperInternal } } }

    public func defaultInputUID() -> String? {
        queue.sync { HAL.defaultDevice(kAudioHardwarePropertyDefaultInputDevice).flatMap { HAL.string($0, kAudioDevicePropertyDeviceUID) } }
    }
    public func defaultOutputUID() -> String? {
        queue.sync { HAL.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice).flatMap { HAL.string($0, kAudioDevicePropertyDeviceUID) } }
    }

    @discardableResult
    public func setDefaultInput(uid: String) -> Bool {
        queue.sync {
            guard let d = HAL.device(uid: uid), d.hasInput else { return false }
            return HAL.set(HAL.system, kAudioHardwarePropertyDefaultInputDevice, d.objectID) == noErr
        }
    }

    public func observe(_ handler: @escaping @Sendable () -> Void) -> @Sendable () -> Void {
        let token = UUID()
        lock.lock(); handlers[token] = handler; let needInstall = !installed; installed = true; lock.unlock()
        if needInstall {
            for sel in Self.selectors {
                var a = HAL.address(sel)
                AudioObjectAddPropertyListenerBlock(HAL.system, &a, DispatchQueue(label: "gg.tico.whopper.audio.listen")) { [weak self] _, _ in
                    self?.fire()
                }
            }
        }
        return { [weak self] in
            self?.lock.lock(); self?.handlers[token] = nil; self?.lock.unlock()
        }
    }

    public func observeInputRouting(on queue: DispatchQueue, _ handler: @escaping @Sendable (Bool) -> Void) -> @Sendable () -> Void {
        let listener: AudioObjectPropertyListenerBlock = { count, addresses in
            let changedInput = UnsafeBufferPointer(start: addresses, count: Int(count)).contains {
                $0.mSelector == kAudioHardwarePropertyDefaultInputDevice
            }
            handler(changedInput)
        }
        for selector in Self.selectors {
            var address = HAL.address(selector)
            AudioObjectAddPropertyListenerBlock(HAL.system, &address, queue, listener)
        }
        return {
            for selector in Self.selectors {
                var address = HAL.address(selector)
                AudioObjectRemovePropertyListenerBlock(HAL.system, &address, queue, listener)
            }
        }
    }

    public func restorePinnedInputIfUsingBluetoothOutput(_ preferred: AudioDeviceInfo) -> String? {
        // This runs on the pin's listener queue, ahead of a full device
        // refresh. Avoid queuing behind the shared device enumeration.
        Self.restorePinnedInputIfUsingBluetoothOutput(
            preferred,
            defaultInput: { HAL.defaultDevice(kAudioHardwarePropertyDefaultInputDevice) },
            defaultOutput: { HAL.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice) },
            bluetoothDevice: HAL.bluetoothDevice,
            deviceUID: { HAL.string($0, kAudioDevicePropertyDeviceUID) },
            setDefaultInput: { HAL.set(HAL.system, kAudioHardwarePropertyDefaultInputDevice, $0) == noErr }
        )
    }

    static func restorePinnedInputIfUsingBluetoothOutput(
        _ preferred: AudioDeviceInfo,
        defaultInput: () -> AudioObjectID?,
        defaultOutput: () -> AudioObjectID?,
        bluetoothDevice: (AudioObjectID) -> BluetoothAudioDevice?,
        deviceUID: (AudioObjectID) -> String?,
        setDefaultInput: (AudioObjectID) -> Bool
    ) -> String? {
        guard let inputID = defaultInput(), inputID != preferred.objectID,
              let outputID = defaultOutput(), let input = bluetoothDevice(inputID),
              let output = inputID == outputID ? input : bluetoothDevice(outputID),
              input.sharesHardware(with: output),
              deviceUID(preferred.objectID) == preferred.uid,
              defaultOutput() == outputID, defaultInput() == inputID,
              setDefaultInput(preferred.objectID) else { return nil }
        return input.uid
    }

    private func fire() {
        lock.lock(); let hs = Array(handlers.values); lock.unlock()
        hs.forEach { $0() }
    }
}
