import CMixerDSP
import XCTest
@testable import AudioCore

final class SoundGlitchTests: XCTestCase {
    func testCallbackCountersTrackShortLongLateAndSlowBuffers() throws {
        let mixer = try XCTUnwrap(whoprrr_mixer_create(nil, 0, 0, 0, false))
        defer { whoprrr_mixer_destroy(mixer) }
        let period: UInt64 = 5_000_000
        whoprrr_mixer_record_callback(mixer, 1, 500_001, period, 256, 256, 0)
        whoprrr_mixer_record_callback(mixer, 5_000_001, 5_600_001, period, 100, 256, 0)
        whoprrr_mixer_record_callback(mixer, 15_000_001, 21_000_001, period, 512, 256, 1)
        let window = whoprrr_mixer_take_render_diagnostics(mixer)
        XCTAssertEqual(window.underflowFrames, 156)
        XCTAssertEqual(window.overflowFrames, 256)
        XCTAssertEqual(window.zeroFilledFrames, 156)
        XCTAssertEqual(window.lateCallbacks, 1)
        XCTAssertEqual(window.overBudgetCallbacks, 1)
        XCTAssertEqual(window.maxCallbackNS, 6_000_000)
        XCTAssertEqual(window.effectRenderFailures, 1)

        let drained = whoprrr_mixer_take_render_diagnostics(mixer)
        XCTAssertEqual(drained.underflowFrames, 0)
        XCTAssertEqual(drained.overflowFrames, 0)
        XCTAssertEqual(drained.zeroFilledFrames, 0)
        XCTAssertEqual(drained.lateCallbacks, 0)
        XCTAssertEqual(drained.overBudgetCallbacks, 0)
        XCTAssertEqual(drained.maxCallbackNS, 0)
        XCTAssertEqual(drained.effectRenderFailures, 0)
    }

    func testDriverCountersRemainCompatibleWithOlderClientRowsAndCounterResets() throws {
        let client: [Int64] = [42, 3, 100, 600, 500]
        XCTAssertNil(SoundDriverIOCounters(rows: [client]))
        XCTAssertNil(SoundDriverIOCounters(rows: [client, [-1, -1, 0, 0]]))
        let previous = try XCTUnwrap(SoundDriverIOCounters(rows: [client, [-1, 100, 50, 4]]))
        let latest = try XCTUnwrap(SoundDriverIOCounters(rows: [client, [-1, 108, 52, 7]]))
        let changes = latest.changes(since: previous)
        XCTAssertEqual(changes.underflowFrames, 8)
        XCTAssertEqual(changes.overflowFrames, 2)
        XCTAssertEqual(changes.lifecycleContentions, 3)
        XCTAssertFalse(latest.changes(since: latest).isNonzero)

        let afterRestart = try XCTUnwrap(SoundDriverIOCounters(rows: [[-1, 1, 0, 0]]))
        XCTAssertEqual(afterRestart.changes(since: latest), afterRestart)
    }

    func testPluginStateAndDisabledSlotsDoNotChangeRenderOrder() {
        let first = PluginSlot(name: "First", manufacturer: "Test", type: 1, subtype: 2, manufacturerCode: 3)
        let second = PluginSlot(name: "Second", manufacturer: "Test", type: 1, subtype: 3, manufacturerCode: 3)
        var edited = first
        edited.state = Data([1, 2, 3])
        var disabled = second
        disabled.enabled = false

        XCTAssertTrue(PluginSlot.sameRenderOrder([first], [disabled, edited]))
        XCTAssertFalse(PluginSlot.sameRenderOrder([first], [edited, second]))
        XCTAssertFalse(PluginSlot.sameRenderOrder([first, second], [second, first]))
        edited.inProcess = true
        XCTAssertFalse(PluginSlot.sameRenderOrder([first], [edited]))
        edited = first
        edited.subtype += 1
        XCTAssertFalse(PluginSlot.sameRenderOrder([first], [edited]))
    }

    func testEQAdoptsLatestFilterCountAndRetainsSameCountHistory() {
        let processor = EQProcessor(sampleRate: 48_000)
        let filter = EQProfile(bands: [EQBand(freq: 2_000, kind: .lowPass)])
        var left: Float = 1
        var right: Float = -1
        processor.update(EQProfile(preampDB: -18))
        processor.update(filter)
        processor.process(left: &left, right: &right, frames: 1)
        let first = left
        XCTAssertGreaterThan(first, 0)
        XCTAssertLessThan(first, 0.1)
        XCTAssertEqual(right, -left)

        processor.update(filter)
        left = 0
        right = 0
        processor.process(left: &left, right: &right, frames: 1)
        XCTAssertGreaterThan(left, first)
        XCTAssertEqual(right, -left)

        processor.update(.flat)
        left = 0.8
        right = -0.8
        processor.process(left: &left, right: &right, frames: 1)
        XCTAssertEqual(left, 0.8)
        XCTAssertEqual(right, -0.8)
    }
}
