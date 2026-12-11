import XCTest
@testable import AudioCore

final class SoundMainSelectionTests: XCTestCase {
    func testSoundIsOffForAnExistingProfileAndPersistsWhenEnabled() throws {
        let existing = try JSONDecoder().decode(AudioSettings.self, from: Data("{}".utf8))
        XCTAssertFalse(existing.useSoundByDefault)
        var enabled = existing
        enabled.useSoundByDefault = true
        let saved = try JSONEncoder().encode(enabled)
        XCTAssertTrue(try JSONDecoder().decode(AudioSettings.self, from: saved).useSoundByDefault)
    }

    func testMacOSSelectionSurvivesRetakeAndPickerCanOverrideIt() {
        var selection = SoundMainSelection()
        XCTAssertEqual(selection.select(picker: "usb", current: "speakers", renderer: nil), "usb")
        XCTAssertEqual(selection.select(picker: "usb", current: SoundOutput.uid, renderer: "usb"), "usb")
        XCTAssertEqual(selection.select(picker: "usb", current: "airpods", renderer: "usb"), "airpods")
        XCTAssertEqual(selection.select(picker: "usb", current: SoundOutput.uid, renderer: "airpods"), "airpods")
        XCTAssertEqual(selection.select(picker: "speakers", current: SoundOutput.uid, renderer: "airpods"), "speakers")
    }

    func testFollowSystemKeepsCurrentRendererAfterRetake() {
        var selection = SoundMainSelection()
        XCTAssertEqual(selection.select(picker: nil, current: "speakers", renderer: nil), "speakers")
        XCTAssertEqual(selection.select(picker: nil, current: SoundOutput.uid, renderer: "speakers"), "speakers")
        XCTAssertEqual(selection.select(picker: nil, current: "hdmi", renderer: "speakers"), "hdmi")
    }

    func testRestartWithSoundStillDefaultUsesThePhysicalTargetForHandBack() throws {
        let sound = AudioDeviceInfo(objectID: 1, uid: SoundOutput.uid, name: "Whoprrr Sound",
                                    transport: .virtual, inputChannels: 2, outputChannels: 2)
        let speaker = AudioDeviceInfo(objectID: 2, uid: "speaker", name: "Bluetooth speaker",
                                      transport: .bluetooth, inputChannels: 0, outputChannels: 2)
        XCTAssertEqual(try SoundSession.previousOutput(current: sound, target: speaker, canAdoptSound: true), speaker)
        XCTAssertThrowsError(try SoundSession.previousOutput(current: sound, target: nil, canAdoptSound: true))
        XCTAssertThrowsError(try SoundSession.previousOutput(current: sound, target: speaker, canAdoptSound: false))
        XCTAssertEqual(try SoundSession.previousOutput(current: speaker, target: nil, canAdoptSound: false), speaker)
    }
}
