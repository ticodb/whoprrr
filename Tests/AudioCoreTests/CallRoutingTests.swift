import Foundation
import XCTest
@testable import AudioCore

final class CallRoutingTests: XCTestCase {
    func testDuplexAudioStaysBypassedThroughAnIORestart() {
        var activity = CallActivity()
        let now = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        let playback = MixProcess(objectID: 1, pid: 10, bundleID: "music", ancestors: [], isPlaying: true)
        let recorder = MixProcess(objectID: 2, pid: 11, bundleID: "recorder", ancestors: [],
                                  isPlaying: false, isRecording: true)
        var call = MixProcess(objectID: 3, pid: 12, bundleID: "call", ancestors: [],
                              isPlaying: true, isRecording: true)

        XCTAssertEqual(activity.update([playback, recorder], now: now), [])
        XCTAssertEqual(activity.update([playback, recorder, call], now: now), [3])
        call.isRecording = false
        XCTAssertEqual(activity.update([playback, recorder, call], now: now + .milliseconds(700)), [3])
        call.isRecording = true
        XCTAssertEqual(activity.update([playback, recorder, call], now: now + .seconds(1)), [3])
        call.isRecording = false
        XCTAssertEqual(activity.update([playback, recorder, call], now: now + .seconds(2)), [3])
        XCTAssertEqual(activity.update([playback, recorder, call], now: now + .seconds(3)), [])
    }

    func testExitedCallStopsBeingExcluded() {
        var activity = CallActivity()
        let now = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        let call = MixProcess(objectID: 3, pid: 12, bundleID: "call", ancestors: [],
                              isPlaying: true, isRecording: true)
        XCTAssertEqual(activity.update([call], now: now), [3])
        XCTAssertEqual(activity.update([], now: now + .milliseconds(100)), [])
    }

    func testSharedTapExclusionChangesTheRouteWithoutDedicatedTaps() {
        let original = MixerRoute(uid: "speaker", deviceID: 9, rate: 48_000, verified: true,
                                  scopedOnly: false, plan: MixTapPlan(apps: []))
        var bypass = original
        bypass.bypassedProcesses = [3]
        XCTAssertEqual(bypass.rebuildReason(after: original, restart: false, retry: false, layoutFailed: false),
                       "call routes changed")
        XCTAssertNil(bypass.rebuildReason(after: bypass, restart: false, retry: false, layoutFailed: false))
    }

    func testDedicatedTapKeepsOtherProcessesInTheSameMixerRow() {
        let app = MixApp(id: "conference", name: "Conference", isPlaying: true, processIDs: [5, 3])
        let plan = MixTapPlan(mix: MixSettings(), live: [app], bypassing: [3])
        XCTAssertEqual(plan.apps, [.init(id: "conference", processes: [5])])
        XCTAssertTrue(MixTapPlan(mix: MixSettings(), live: [app], bypassing: [3, 5]).apps.isEmpty)
    }

    func testHandsFreeRateCheckOnlyAppliesToBluetoothOutputs() {
        let bluetooth = AudioDeviceInfo(objectID: 9, uid: "bt", name: "Speaker", transport: .bluetooth,
                                        inputChannels: 0, outputChannels: 2)
        let usb = AudioDeviceInfo(objectID: 10, uid: "usb", name: "Speaker", transport: .usb,
                                  inputChannels: 1, outputChannels: 2)

        XCTAssertTrue(bluetooth.isHandsFree(at: 16_000))
        XCTAssertTrue(bluetooth.isHandsFree(at: 32_000))
        XCTAssertFalse(bluetooth.isHandsFree(at: 44_100))
        XCTAssertFalse(bluetooth.isHandsFree(at: 48_000))
        XCTAssertFalse(usb.isHandsFree(at: 16_000))
    }
}
