import CoreAudio
import Foundation
import WhopperKit

/// Stored beside audio.json. Recipes and backups only capture the portable audio settings.
public struct AudioPowerSettings: Codable, Equatable, Sendable {
    public static var localURL: URL { JSONStore<Self>.directory().appendingPathComponent(fileName) }
    public static let fileName = "audio-power.json"
    public var keepMacAwake: Bool

    private enum CodingKeys: String, CodingKey { case keepMacAwake }

    public init(keepMacAwake: Bool = false) {
        self.keepMacAwake = keepMacAwake
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        keepMacAwake = try values.decodeIfPresent(Bool.self, forKey: .keepMacAwake) ?? false
    }
}

/// One instance per audio process. Setting changes and HAL resets are serialized
/// without calling any of the audio engines.
public final class AudioSleepPolicy: @unchecked Sendable {
    private let queue = DispatchQueue(label: "gg.tico.whoprrr.audio.sleep-policy")
    private let setProperty: (AudioObjectID, AudioObjectPropertySelector, UInt32) -> OSStatus
    private var keepMacAwake: Bool?
    private var listening = false
    private lazy var restartListener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
        self?.serviceRestarted()
    }

    public convenience init(keepMacAwake: Bool) {
        self.init(setProperty: { HAL.set($0, $1, $2) })
        queue.sync {
            observeRestart()
            updateIfNeeded(keepMacAwake)
        }
    }

    init(setProperty: @escaping (AudioObjectID, AudioObjectPropertySelector, UInt32) -> OSStatus) {
        self.setProperty = setProperty
    }

    public func update(keepMacAwake: Bool) {
        queue.sync { updateIfNeeded(keepMacAwake) }
    }

    private func updateIfNeeded(_ value: Bool) {
        guard keepMacAwake != value else { return }
        keepMacAwake = value
        apply(value)
    }

    private func apply(_ keepMacAwake: Bool) {
        let allowed: UInt32 = keepMacAwake ? 0 : 1
        let status = setProperty(HAL.system, kAudioHardwarePropertySleepingIsAllowed, allowed)
        MixerTrace.logger.notice("audio idle sleep allowed=\(allowed) OSStatus=\(status)")
        if status != noErr {
            MixerTrace.logger.error("Core Audio refused the idle sleep preference OSStatus=\(status)")
        }
    }

    func serviceRestarted() {
        // The HAL listener already runs on queue.
        stopObservingRestart()
        observeRestart()
        applyCurrent()
    }

    func reapply() { queue.sync { applyCurrent() } }

    private func applyCurrent() {
        if let keepMacAwake { apply(keepMacAwake) }
    }

    private func observeRestart() {
        var address = HAL.address(kAudioHardwarePropertyServiceRestarted)
        let status = AudioObjectAddPropertyListenerBlock(HAL.system, &address, queue, restartListener)
        listening = status == noErr
        if !listening {
            MixerTrace.logger.error("Could not observe Core Audio resets for idle sleep OSStatus=\(status)")
        }
    }

    private func stopObservingRestart() {
        guard listening else { return }
        var address = HAL.address(kAudioHardwarePropertyServiceRestarted)
        AudioObjectRemovePropertyListenerBlock(HAL.system, &address, queue, restartListener)
        listening = false
    }

    deinit { stopObservingRestart() }
}
