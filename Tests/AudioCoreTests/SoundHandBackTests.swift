import XCTest
@testable import AudioCore

final class SoundHandBackTests: XCTestCase {
    private let start = DispatchTime(uptimeNanoseconds: 10_000_000_000)

    func testEveryTransportPrimesThenArmsBeforeSwitching() {
        for transport in [AudioTransport.bluetooth, .airplay, .usb, .builtIn, .hdmi, .displayPort] {
            let handBack = SoundHandBack(device: device(transport), reason: "standard playback selected", now: start)
            let prime = handBack.action(now: start, standardReady: false, rendererHealthy: true) {
                XCTFail("The standard mixer must prime before the hold is armed")
                return .pending
            }
            XCTAssertEqual(prime, .prime, transport.rawValue)
            let waiting = handBack.action(now: start, standardReady: true, rendererHealthy: true) { .pending }
            XCTAssertEqual(waiting, .waitForHold, transport.rawValue)
            let covered = handBack.action(now: start, standardReady: true, rendererHealthy: true) { .transition }
            XCTAssertEqual(covered, .switchOutput(hold: .transition), transport.rawValue)
        }
    }

    func testHealthyRendererNeverSwitchesWithAnUnconfirmedHold() {
        let handBack = SoundHandBack(device: device(.bluetooth), reason: "standard playback selected", now: start)
        let afterDeadline = start + .seconds(60)
        XCTAssertEqual(handBack.action(now: afterDeadline, standardReady: false, rendererHealthy: true) { .pending },
                       .prime)
        XCTAssertEqual(handBack.action(now: afterDeadline, standardReady: true, rendererHealthy: true) { .pending },
                       .waitForHold)
        XCTAssertEqual(handBack.action(now: afterDeadline, standardReady: true, rendererHealthy: true) { .transition },
                       .switchOutput(hold: .transition))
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
                       .switchOutput(hold: .failed))
        XCTAssertEqual(handBack.action(now: handBack.deadline, standardReady: false, rendererHealthy: false) { .transition },
                       .switchOutput(hold: .transition))
    }

    func testHandsFreeArmsWithoutPrimingAStandardRenderer() {
        let handBack = SoundHandBack(device: device(.bluetooth), reason: "Bluetooth hands-free",
                                     needsPriming: false, now: start)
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
