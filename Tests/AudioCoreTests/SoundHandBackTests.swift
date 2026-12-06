import XCTest
@testable import AudioCore

final class SoundHandBackTests: XCTestCase {
    private let start = DispatchTime(uptimeNanoseconds: 10_000_000_000)

    func testTurningSoundOffRechecksTheWiredHoldBeforeSwitching() {
        assertWiredHandBack(.builtIn, reason: "standard playback selected")
    }

    func testRendererFailureWaitsForAConfirmedUSBHold() {
        assertWiredHandBack(.usb, reason: "renderer unavailable")
    }

    func testUnsupportedDisplayOutputsRequireAHoldBeforeSwitching() {
        for transport in [AudioTransport.hdmi, .displayPort] {
            let target = device(transport)
            XCTAssertFalse(SoundPhysicalRoutes.canUseSound(target))
            assertWiredHandBack(transport, reason: "output uses standard playback")
        }
    }

    func testWiredHandBackCanProceedWithNoAdjustedClients() {
        let handBack = SoundHandBack(device: device(.usb), reason: "standard playback selected", now: start)
        XCTAssertEqual(handBack.action(now: start, standardReady: false) { .notNeeded },
                       .switchOutput(hold: .notNeeded, timedOut: false))
    }

    func testAirPlayAndBluetoothCanPrimeButTimeOutAfterTwoSeconds() {
        for transport in [AudioTransport.airplay, .bluetooth] {
            let handBack = SoundHandBack(device: device(transport), reason: "renderer unavailable", now: start)
            let arm: () -> SoundHandBack.Hold = {
                XCTFail("Opening a wired hold on a wireless output")
                return .unconfirmed
            }
            XCTAssertEqual(handBack.deadline, start + .seconds(2))
            XCTAssertEqual(handBack.action(now: start + .milliseconds(1999), standardReady: false, arm: arm), .prime)
            XCTAssertEqual(handBack.action(now: start + .milliseconds(1999), standardReady: true, arm: arm),
                           .switchOutput(hold: .unavailable, timedOut: false))
            XCTAssertEqual(handBack.action(now: start + .seconds(2), standardReady: false, arm: arm),
                           .switchOutput(hold: .unavailable, timedOut: true))
        }
    }

    func testHandsFreeSkipsOpeningAStandardRenderer() {
        let handBack = SoundHandBack(device: device(.bluetooth), reason: "Bluetooth hands-free",
                                     needsPriming: false, now: start)
        XCTAssertEqual(handBack.action(now: start, standardReady: false) {
            XCTFail("Opening a wired hold on a hands-free output")
            return .unconfirmed
        }, .switchOutput(hold: .unavailable, timedOut: false))
    }

    private func assertWiredHandBack(_ transport: AudioTransport, reason: String,
                                     file: StaticString = #filePath, line: UInt = #line) {
        let handBack = SoundHandBack(device: device(transport), reason: reason, now: start)
        let afterOldCoverageExpired = start + .seconds(6)
        XCTAssertEqual(handBack.action(now: afterOldCoverageExpired, standardReady: true) { .unconfirmed },
                       .waitForHold, file: file, line: line)
        XCTAssertEqual(handBack.action(now: afterOldCoverageExpired, standardReady: false) { .confirmed },
                       .switchOutput(hold: .confirmed, timedOut: false), file: file, line: line)
    }

    private func device(_ transport: AudioTransport) -> AudioDeviceInfo {
        AudioDeviceInfo(objectID: 10, uid: transport.rawValue, name: transport.rawValue,
                        transport: transport, inputChannels: 0, outputChannels: 2)
    }
}
