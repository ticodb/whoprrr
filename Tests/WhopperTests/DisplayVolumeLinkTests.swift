import AudioCore
import XCTest
@testable import DisplayCore
@testable import Whopper

final class DisplayVolumeLinkTests: XCTestCase {
    private let samsung = DisplayDescriptor(
        uuid: "samsung", edidUUID: nil, displayID: 1,
        identity: DisplayIdentity(vendor: 1, model: 2, serial: 3, alphaSerial: nil,
                                  productName: "Samsung Monitor", manufacturer: "Samsung"),
        isBuiltIn: false, hasEndpoint: true)

    func testOpensTheUniqueDisplayWithAReportedVolume() throws {
        let hdmi = output()
        let link = try XCTUnwrap(match(hdmi, displays: [samsung], reportedVolumeOn: target(for: samsung)))
        XCTAssertEqual(link.target, target(for: samsung))
        XCTAssertTrue(link.canOpen)
    }

    func testNoMatchForDifferentNameOrBuiltInDisplay() {
        var builtIn = samsung
        builtIn.isBuiltIn = true
        XCTAssertNil(match(output(name: "Samsung"), displays: [samsung]))
        XCTAssertNil(match(output(), displays: [builtIn]))
    }

    func testTwoDisplaysWithTheSameNameAreAmbiguousEvenIfOnlyOneHasAnEndpoint() {
        var other = samsung
        other.uuid = "other"
        other.displayID = 2
        other.hasEndpoint = false
        XCTAssertNil(match(output(), displays: [samsung, other], reportedVolumeOn: target(for: samsung)))
    }

    func testWrongTransportCannotOpenTheDisplay() {
        XCTAssertNil(match(output(transport: .usb), displays: [samsung], reportedVolumeOn: target(for: samsung)))
    }

    func testDisplayWithoutVolumeOrAnEndpointCannotOpen() throws {
        let link = try XCTUnwrap(match(output(), displays: [samsung]))
        XCTAssertFalse(link.canOpen)
        var disconnectedControl = samsung
        disconnectedControl.hasEndpoint = false
        XCTAssertNil(match(output(), displays: [disconnectedControl]))
    }

    func testSoundUsesItsPhysicalDisplayPortOutput() throws {
        let sound = output(name: "Whoprrr Sound", transport: .virtual, id: 22, uid: SoundOutput.uid)
        let physical = output(transport: .displayPort)
        let link = try XCTUnwrap(match(sound, displays: [samsung], devices: [physical],
                                       soundState: .running(output: physical.name, uid: physical.uid),
                                       reportedVolumeOn: target(for: samsung)))
        XCTAssertEqual(link.target.uuid, samsung.uuid)
        XCTAssertTrue(link.canOpen)
        XCTAssertNil(match(sound, displays: [samsung], devices: [physical]))
    }

    func testRequiresTheDisabledCurrentOutputAndAFreshDisplayReport() throws {
        let hdmi = output()
        let report = target(for: samsung)
        XCTAssertNil(match(hdmi, displays: [samsung], reportedVolumeOn: report, volume: 0.5))
        XCTAssertNil(match(hdmi, displays: [samsung], reportedVolumeOn: report, deviceID: 2))
        let staleReport = try XCTUnwrap(match(hdmi, displays: [samsung], generation: 2, reportedVolumeOn: report))
        XCTAssertFalse(staleReport.canOpen)
    }

    private func output(name: String = "Samsung Monitor", transport: AudioTransport = .hdmi,
                        id: UInt32 = 1, uid: String = "monitor") -> AudioDeviceInfo {
        AudioDeviceInfo(objectID: id, uid: uid, name: name, transport: transport, inputChannels: 0, outputChannels: 2)
    }

    private func target(for display: DisplayDescriptor) -> DisplayTarget {
        DisplayTarget(uuid: display.uuid, identity: display.identity, generation: 1)
    }

    private func match(_ output: AudioDeviceInfo, displays: [DisplayDescriptor], devices: [AudioDeviceInfo] = [],
                       soundState: OutputEQEngine.SoundState = .off, generation: UInt64 = 1,
                       reportedVolumeOn: DisplayTarget? = nil, volume: Double? = nil,
                       deviceID: UInt32? = nil) -> DisplayVolumeLink? {
        DisplayVolumeLink.match(volume: MacVolumeState(deviceID: deviceID ?? output.objectID, volume: volume),
                                defaultOutput: output, soundState: soundState, devices: devices,
                                snapshot: DisplayController.Snapshot(generation: generation, displays: displays),
                                reportedVolumeOn: reportedVolumeOn)
    }
}
