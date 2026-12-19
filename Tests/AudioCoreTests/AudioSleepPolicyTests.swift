import CoreAudio
import XCTest
@testable import AudioCore

final class AudioSleepPolicyTests: XCTestCase {
    func testLegacyAudioSettingsAllowSleepByDefault() throws {
        let legacyAudio = try JSONEncoder().encode(AudioSettings())
        let settings = try JSONDecoder().decode(AudioPowerSettings.self, from: legacyAudio)
        XCTAssertFalse(settings.keepMacAwake)
        XCTAssertFalse(AudioPowerSettings().keepMacAwake)
    }

    func testPowerSettingsRoundTrip() throws {
        for keepMacAwake in [false, true] {
            let settings = AudioPowerSettings(keepMacAwake: keepMacAwake)
            let data = try JSONEncoder().encode(settings)
            XCTAssertEqual(try JSONDecoder().decode(AudioPowerSettings.self, from: data), settings)
        }
    }

    func testPolicyWritesHALSystemPropertyOnChangeAndReapply() {
        var allowed: [UInt32] = []
        let policy = AudioSleepPolicy { object, selector, value in
            XCTAssertEqual(object, AudioObjectID(kAudioObjectSystemObject))
            XCTAssertEqual(selector, kAudioHardwarePropertySleepingIsAllowed)
            allowed.append(value)
            return noErr
        }

        policy.update(keepMacAwake: false)
        policy.update(keepMacAwake: true)
        policy.update(keepMacAwake: true)
        policy.reapply()
        policy.update(keepMacAwake: false)
        XCTAssertEqual(allowed, [1, 0, 0, 1])
    }
}
