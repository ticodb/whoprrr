import Foundation
import XCTest
@testable import AudioCore

final class CallRoutingTests: XCTestCase {
    func testInputClientsStayBypassedThroughAnIORestart() {
        var activity = CallActivity()
        let now = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        let playback = MixProcess(objectID: 1, pid: 10, bundleID: "music", ancestors: [], isPlaying: true)
        let recorder = MixProcess(objectID: 2, pid: 11, bundleID: "recorder", ancestors: [],
                                  isPlaying: false, isRecording: true)
        var call = MixProcess(objectID: 3, pid: 12, bundleID: "call", ancestors: [],
                              isPlaying: true, isRecording: true)

        XCTAssertEqual(activity.update([playback, recorder], now: now), [2])
        XCTAssertEqual(activity.update([playback, recorder, call], now: now), [2, 3])
        call.isRecording = false
        XCTAssertEqual(activity.update([playback, recorder, call], now: now + .milliseconds(700)), [2, 3])
        call.isRecording = true
        XCTAssertEqual(activity.update([playback, recorder, call], now: now + .seconds(1)), [2, 3])
        call.isRecording = false
        XCTAssertEqual(activity.update([playback, recorder, call], now: now + .seconds(2)), [2, 3])
        XCTAssertEqual(activity.update([playback, recorder, call], now: now + .seconds(3)), [2])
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

    func testHandsFreeMutePlanProtectsReducedAndMutedAppsButSkipsTheCall() {
        let apps = [
            MixApp(id: "music", name: "Music", isPlaying: true, processIDs: [1]),
            MixApp(id: "browser", name: "Browser", isPlaying: false, processIDs: [2, 3]),
            MixApp(id: "call", name: "Call", isPlaying: true, processIDs: [4]),
            MixApp(id: "player", name: "Player", isPlaying: true, processIDs: [5]),
        ]
        var mix = MixSettings()
        mix.set("music", volume: 0.08, muted: false, name: "Music")
        mix.set("browser", volume: 1, muted: true, name: "Browser")
        mix.set("call", volume: 0.5, muted: false, name: "Call")

        func mutedProcesses() -> Set<UInt32> {
            Set(MixTapPlan(mix: mix, live: apps, bypassing: [3, 4])
                .adjusted(by: mix).apps.flatMap(\.processes))
        }
        XCTAssertEqual(mutedProcesses(), [1, 2])
        mix.reset("music")
        XCTAssertEqual(mutedProcesses(), [2])
    }
}
