import XCTest
@testable import AudioCore

final class SoundHandBackTests: XCTestCase {
    private let start = DispatchTime(uptimeNanoseconds: 10_000_000_000)

    func testStandardPlaybackArmsBeforeSwitchingWithoutPrimingOnEveryTransport() {
        for transport in [AudioTransport.bluetooth, .airplay, .usb, .builtIn, .hdmi, .displayPort] {
            let handBack = SoundHandBack(device: device(transport), reason: SoundHandBack.standardPlaybackReason, now: start)
            XCTAssertFalse(handBack.needsPriming, transport.rawValue)
            XCTAssertEqual(handBack.action(now: start, standardReady: false, rendererHealthy: true) { .pending },
                           .waitForHold, transport.rawValue)
            XCTAssertEqual(handBack.action(now: start, standardReady: false, rendererHealthy: true) { .transition },
                           .switchOutput(hold: .transition), transport.rawValue)
            XCTAssertEqual(handBack.action(now: start, standardReady: false, rendererHealthy: true) { .notNeeded },
                           .switchOutput(hold: .notNeeded), transport.rawValue)
        }
    }

    func testStandardPlaybackKeepsSoundWhenHoldFailsOrDeadlineExpires() {
        let handBack = SoundHandBack(device: device(.bluetooth), reason: SoundHandBack.standardPlaybackReason, now: start)
        XCTAssertEqual(handBack.action(now: start, standardReady: false, rendererHealthy: true) { .failed },
                       .keepSound)
        XCTAssertEqual(handBack.action(now: start, standardReady: false, rendererHealthy: false) { .pending },
                       .waitForHold)
        for rendererHealthy in [true, false] {
            XCTAssertEqual(handBack.action(now: handBack.deadline, standardReady: false, rendererHealthy: rendererHealthy) {
                XCTFail("The expired switch must not rearm the hold")
                return .pending
            }, .keepSound)
        }
    }

    func testRendererRecoveryStillPrimesWhileSoundIsHealthy() {
        let handBack = SoundHandBack(device: device(.bluetooth), reason: "renderer unavailable", now: start)
        XCTAssertEqual(handBack.action(now: handBack.deadline, standardReady: false, rendererHealthy: true) {
            XCTFail("Recovery still primes before arming while Sound is healthy")
            return .pending
        }, .prime)
    }

    func testDeadRendererTriesTheHoldBeforeFallingBackWithoutIt() {
        let handBack = SoundHandBack(device: device(.airplay), reason: "renderer unavailable", now: start)
        var armed = false
        XCTAssertEqual(handBack.action(now: start, standardReady: false, rendererHealthy: false) {
            armed = true
            return .transition
        }, .prime)
        XCTAssertTrue(armed)
        XCTAssertEqual(handBack.action(now: start, standardReady: true, rendererHealthy: false) { .pending },
                       .waitForHold)
        XCTAssertEqual(handBack.action(now: handBack.deadline, standardReady: false, rendererHealthy: false) { .pending },
                       .verifyVolume)
        XCTAssertEqual(handBack.action(now: handBack.deadline, standardReady: false, rendererHealthy: false) { .failed },
                       .verifyVolume)
        XCTAssertEqual(handBack.action(now: handBack.deadline, standardReady: true, rendererHealthy: false) { .failed },
                       .switchOutput(hold: .standard))
        XCTAssertEqual(handBack.action(now: handBack.deadline, standardReady: false, rendererHealthy: false) { .transition },
                       .switchOutput(hold: .transition))
    }

    func testHandsFreeArmsWithoutPrimingAStandardRenderer() {
        let handBack = SoundHandBack(device: device(.bluetooth), reason: "Bluetooth hands-free",
                                     needsPriming: false, now: start)
        XCTAssertEqual(handBack.action(now: start, standardReady: false, rendererHealthy: true) { .failed },
                       .verifyVolume)
        XCTAssertEqual(handBack.action(now: start, standardReady: false, rendererHealthy: true) { .transition },
                       .switchOutput(hold: .transition))
        XCTAssertEqual(handBack.action(now: start, standardReady: false, rendererHealthy: true) { .notNeeded },
                       .switchOutput(hold: .notNeeded))
    }

    func testDefaultAlreadyChangedArmsImmediately() {
        let sound = "virtual-output"
        var armed = false
        XCTAssertEqual(SoundHandBack.protectExternalChange(to: "bluetooth", soundUID: sound) {
            armed = true
            return .transition
        }, .transition)
        XCTAssertTrue(armed)
        XCTAssertNil(SoundHandBack.protectExternalChange(to: sound, soundUID: sound) {
            XCTFail("Sound still owns the default")
            return .pending
        })
    }

    func testHoldStaysUntilTheActiveStandardMixerRendersEveryHeldProcessOnTheDefault() {
        let held: Set<UInt32> = [1, 2]
        XCTAssertFalse(SoundHandBack.standardCovers(held: held, routed: held, outputMatches: true, rendering: false))
        XCTAssertFalse(SoundHandBack.standardCovers(held: held, routed: held, outputMatches: false, rendering: true))
        XCTAssertFalse(SoundHandBack.standardCovers(held: held, routed: [1], outputMatches: true, rendering: true))
        XCTAssertTrue(SoundHandBack.standardCovers(held: held, routed: held, outputMatches: true, rendering: true))
    }

    func testHandBackLogValuesIdentifyCoverageAndFailure() {
        XCTAssertEqual(SoundHandBack.Hold.transition.rawValue, "transition")
        XCTAssertEqual(SoundHandBack.Hold.notNeeded.rawValue, "not-needed")
        XCTAssertEqual(SoundHandBack.Hold.pending.rawValue, "pending")
        XCTAssertEqual(SoundHandBack.Hold.failed.rawValue, "failed")
        XCTAssertNil(SoundHandBack.Hold(rawValue: "unavailable"))
    }

    private func device(_ transport: AudioTransport) -> AudioDeviceInfo {
        AudioDeviceInfo(objectID: 10, uid: transport.rawValue, name: transport.rawValue,
                        transport: transport, inputChannels: 0, outputChannels: 2)
    }
}
