import XCTest
@testable import AudioCore

final class SoundVolumeTests: XCTestCase {
    func testControlAvailabilityIgnoresVolumeLevelAndMuteState() {
        let silent = SoundVolumeValues(volume: 0, muted: false)
        XCTAssertTrue(silent.hasSameControls(as: SoundVolumeValues(volume: 0.4, muted: true)))
        XCTAssertFalse(silent.hasSameControls(as: SoundVolumeValues(volume: 0, muted: nil)))
        XCTAssertFalse(silent.hasSameControls(as: SoundVolumeValues(volume: nil, muted: false)))
        XCTAssertTrue(SoundVolumeValues().hasSameControls(as: SoundVolumeValues()))
    }

    func testStartupAndHardwareReadbackDoNotBecomeRequests() {
        let stale = SoundVolumeState(values: SoundVolumeValues(volume: 0.9, muted: false), volumeRevision: 4, muteRevision: 6)
        let initial = stale.replacingValues(SoundVolumeValues(volume: 0.25, muted: true))
        XCTAssertEqual(initial.requests(since: stale), SoundVolumeValues())

        let physicalChange = initial.replacingValues(SoundVolumeValues(volume: 0.18, muted: false))
        XCTAssertEqual(physicalChange.requests(since: initial), SoundVolumeValues())
    }

    func testOnlyChangesFromMacOSAreForwardedToThePhysicalDevice() {
        let initial = SoundVolumeState(values: SoundVolumeValues(volume: 0.25, muted: true), volumeRevision: 4, muteRevision: 6)
        let volumeKey = SoundVolumeState(values: SoundVolumeValues(volume: 0.32, muted: true), volumeRevision: 5, muteRevision: 6)
        let unmute = SoundVolumeState(values: SoundVolumeValues(volume: 0.32, muted: false), volumeRevision: 5, muteRevision: 7)
        XCTAssertEqual(volumeKey.requests(since: initial), SoundVolumeValues(volume: 0.32))
        XCTAssertEqual(unmute.requests(since: volumeKey), SoundVolumeValues(muted: false))
        XCTAssertEqual(unmute.requests(since: initial), SoundVolumeValues(volume: 0.32, muted: false))
        XCTAssertEqual(unmute.requests(since: unmute), SoundVolumeValues())
    }
}
