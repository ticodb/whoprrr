import XCTest
@testable import AudioCore

final class SoundMainSelectionTests: XCTestCase {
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
}
