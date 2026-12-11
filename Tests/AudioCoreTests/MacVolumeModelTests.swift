import AudioCore
import Combine
import XCTest

final class MacVolumeModelTests: XCTestCase {
    @MainActor
    func testFollowsExternalVolumeAndPublishesOnlyChanges() {
        let fake = FakeMacVolume()
        let model = MacVolumeModel(control: fake)
        var states: [MacVolumeState] = []
        let observation = model.$state.dropFirst().sink { states.append($0) }
        defer { observation.cancel() }

        model.start()
        model.start()
        let original = MacVolumeState(deviceID: 1, volume: 0.5, muted: false)
        let changed = MacVolumeState(deviceID: 1, volume: 0.75, muted: false)
        fake.emit(original)
        fake.emit(original)
        fake.emit(changed)

        XCTAssertEqual(fake.starts, 1)
        XCTAssertEqual(states, [original, changed])
        XCTAssertEqual(model.state, changed)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    @MainActor
    func testDragKeepsThumbUnderPointerAndFlushesLatestLevelOnRelease() {
        let fake = FakeMacVolume()
        var time = 0.0
        let model = MacVolumeModel(control: fake, now: { time })
        model.start()
        fake.emit(MacVolumeState(deviceID: 1, volume: 0.5, muted: false))

        model.editingChanged(true)
        model.setVolume(0.6)
        time += 0.01
        model.setVolume(0.65)
        fake.finishWrite(readback: MacVolumeState(deviceID: 1, volume: 0.59, muted: false))
        fake.emit(MacVolumeState(deviceID: 1, volume: 0.25, muted: false))
        XCTAssertEqual(model.state.volume, 0.65)
        XCTAssertEqual(fake.writes.map(\.level), [0.6])

        time += 0.04
        model.setVolume(0.7)
        time += 0.01
        model.setVolume(0.8)
        model.editingChanged(false)
        XCTAssertEqual(fake.writes.map(\.level), [0.6, 0.7, 0.8])
        fake.finishWrite(readback: MacVolumeState(deviceID: 1, volume: 0.7, muted: false))
        XCTAssertEqual(model.state.volume, 0.8)
        fake.finishWrite(readback: MacVolumeState(deviceID: 1, volume: 0.79, muted: false))
        XCTAssertEqual(model.state.volume, 0.79)
        XCTAssertEqual(fake.writes.count, 3)
    }

    @MainActor
    func testExternalChangeDuringDragAppliesOnReleaseIfThereIsNoLaterSliderInput() {
        let fake = FakeMacVolume()
        let model = MacVolumeModel(control: fake)
        model.start()
        fake.emit(MacVolumeState(deviceID: 1, volume: 0.5, muted: false))
        model.editingChanged(true)
        model.setVolume(0.6)
        fake.finishWrite(readback: MacVolumeState(deviceID: 1, volume: 0.6, muted: false))
        fake.emit(MacVolumeState(deviceID: 1, volume: 0.25, muted: true))

        XCTAssertEqual(model.state.volume, 0.6)
        XCTAssertEqual(model.state.muted, true)
        model.editingChanged(false)
        XCTAssertEqual(model.state.volume, 0.25)
        XCTAssertEqual(fake.writes.map(\.level), [0.6])
    }

    @MainActor
    func testOutputChangeDiscardsAnInProgressDrag() {
        let fake = FakeMacVolume()
        let model = MacVolumeModel(control: fake, now: { 0 })
        model.start()
        let first = MacVolumeState(deviceID: 1, volume: 0.5, muted: false)
        let second = MacVolumeState(deviceID: 2, volume: 0.22, muted: true)
        fake.emit(first)
        model.editingChanged(true)
        model.setVolume(0.6)
        model.setVolume(0.75)
        fake.emit(second)
        XCTAssertEqual(model.state, second)
        model.setVolume(0.85)
        model.editingChanged(false)
        fake.finishWrite(readback: second)
        XCTAssertEqual(fake.writes.map(\.deviceID), [1])
        XCTAssertEqual(fake.writes.map(\.level), [0.6])

        model.setVolume(0.3)
        XCTAssertEqual(fake.writes.map(\.deviceID), [1, 2])
        fake.emit(first)
        XCTAssertEqual(model.state, first)
    }

    @MainActor
    func testVolumeAndMuteAvailabilityCanChangeOnTheSameOutput() {
        let fake = FakeMacVolume()
        let model = MacVolumeModel(control: fake)
        model.start()
        fake.emit(MacVolumeState(deviceID: 1, volume: 0.5))
        model.toggleMute()
        XCTAssertTrue(fake.muteRequests.isEmpty)

        let fixed = MacVolumeState(deviceID: 1, muted: false)
        fake.emit(fixed)
        model.setVolume(0.7)
        model.toggleMute()
        XCTAssertEqual(model.state, fixed)
        XCTAssertTrue(fake.writes.isEmpty)
        XCTAssertTrue(fake.muteRequests.isEmpty)

        fake.emit(MacVolumeState(deviceID: 1, volume: 0.25, muted: false))
        model.setVolume(0.4)
        model.toggleMute()
        XCTAssertEqual(fake.writes.map(\.level), [0.4])
        XCTAssertEqual(fake.muteRequests, [1])
    }

    @MainActor
    func testMuteFollowsTheDefaultOutputAndLeavesTheLevelInPlace() {
        let fake = FakeMacVolume()
        let model = MacVolumeModel(control: fake)
        model.start()
        fake.emit(MacVolumeState(deviceID: 1, volume: 0.5, muted: true))
        model.toggleMute()
        XCTAssertEqual(fake.muteRequests, [1])
        fake.emit(MacVolumeState(deviceID: 1, volume: 0.5, muted: false))
        XCTAssertEqual(model.state.muted, false)
        fake.emit(MacVolumeState(deviceID: 1, volume: 0.5, muted: true))
        XCTAssertEqual(model.state.muted, true)
        XCTAssertEqual(model.state.volume, 0.5)
        XCTAssertTrue(fake.writes.isEmpty)
    }

    @MainActor
    func testStopCancelsObservationAndIgnoresLateCallbacks() {
        let fake = FakeMacVolume()
        let model = MacVolumeModel(control: fake)
        model.start()
        let lateUpdate = fake.update
        let output = MacVolumeState(deviceID: 1, volume: 0.5, muted: false)
        fake.emit(output)
        model.stop()
        XCTAssertEqual(fake.stops, 1)
        model.start()
        lateUpdate?(output)
        XCTAssertEqual(model.state, MacVolumeState())
        fake.emit(output)
        XCTAssertEqual(model.state, output)
    }
}

private final class FakeMacVolume: MacVolumeControlling {
    var update: (@MainActor (MacVolumeState) -> Void)?
    var starts = 0
    var stops = 0
    var writes: [(level: Double, deviceID: UInt32)] = []
    var muteRequests: [UInt32] = []
    private var pendingWrites: [@MainActor () -> Void] = []

    func observe(_ update: @escaping @MainActor (MacVolumeState) -> Void) -> AnyCancellable {
        self.update = update
        starts += 1
        return AnyCancellable { [weak self] in
            self?.update = nil
            self?.stops += 1
        }
    }

    func setVolume(_ value: Double, on deviceID: UInt32, finished: @escaping @MainActor () -> Void) {
        writes.append((value, deviceID))
        pendingWrites.append(finished)
    }

    func toggleMute(on deviceID: UInt32) { muteRequests.append(deviceID) }

    @MainActor func emit(_ state: MacVolumeState) { update?(state) }

    @MainActor func finishWrite(readback: MacVolumeState) {
        emit(readback)
        pendingWrites.removeFirst()()
    }
}
