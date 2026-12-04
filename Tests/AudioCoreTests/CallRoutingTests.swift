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

    func testBluetoothHoldsAreOnlyOpenedOnConfirmedStereoAndReusedInHandsFree() {
        let events = MuteEvents()
        var coverage = MixerMuteCoverage<FakeHold>()
        var profile = BluetoothMixerProfile()
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)

        func update(_ rate: Double?, at offset: Int, processes: Set<UInt32>) -> Bool {
            let phase = profile.observe(deviceID: 9, rate: rate, now: start + .milliseconds(offset))
            return coverage.protect(processes, on: "bt", profile: phase) {
                FakeHold(on: "bt", processes: $0, events: events)
            }
        }

        XCTAssertFalse(update(44_100, at: 0, processes: [1, 2]))
        XCTAssertTrue(update(44_100, at: 300, processes: [1, 2]))
        XCTAssertFalse(update(nil, at: 500, processes: [1, 2, 3]))
        XCTAssertFalse(update(16_000, at: 600, processes: [1, 2, 3]))
        XCTAssertFalse(update(16_000, at: 900, processes: [1, 2, 3]))
        XCTAssertTrue(coverage.covers([1, 2], on: "bt"))

        coverage.retain([1, 3]) // The late input client is allowed out.
        XCTAssertTrue(coverage.covers([1], on: "bt"))
        XCTAssertEqual(events.steps, ["open bt [1, 2]", "retain bt [1]"])

        XCTAssertFalse(update(44_100, at: 1_000, processes: [1, 3]))
        XCTAssertFalse(update(16_000, at: 1_250, processes: [1, 3]))
        XCTAssertFalse(update(44_100, at: 1_400, processes: [1, 3]))
        XCTAssertTrue(update(44_100, at: 1_700, processes: [1, 3]))
        XCTAssertEqual(events.steps.last, "open bt [3]")
    }

    func testColdHandsFreeOutputLeavesPlaybackDirectUntilStereo() {
        var profile = BluetoothMixerProfile()
        var coverage = MixerMuteCoverage<FakeHold>()
        let start = DispatchTime(uptimeNanoseconds: 1_000_000_000)

        XCTAssertEqual(profile.observe(deviceID: 9, rate: 16_000, now: start), .settling)
        let handsFree = profile.observe(deviceID: 9, rate: 16_000, now: start + .milliseconds(300))
        XCTAssertEqual(handsFree, .handsFree)
        XCTAssertFalse(coverage.protect([1], on: "bt", profile: handsFree) { _ in
            XCTFail("Hands-free must never create a hold")
            return nil
        })
        profile.streamsChanged()
        XCTAssertEqual(profile.observe(deviceID: 9, rate: 44_100, now: start + .seconds(1)), .settling)
    }

    func testConfirmedHoldOverlapsRendererStopsAndSurvivesCallChurn() {
        let events = MuteEvents()
        var coverage = MixerMuteCoverage<FakeHold>()
        let desired: Set<UInt32> = [1]

        func replaceRenderer(on uid: String, confirmed: Bool, rendered: Bool) {
            guard coverage.protect(desired, on: uid, profile: .stereo, create: {
                FakeHold(on: uid, processes: $0, confirmed: confirmed, events: events)
            }) else { return }

            events.steps.append("stop renderer")
            XCTAssertTrue(coverage.covers(desired, on: uid))
            if rendered {
                events.steps.append("render " + uid)
                coverage.replacementConfirmed(on: uid)
            }
        }

        replaceRenderer(on: "bt", confirmed: true, rendered: true)
        replaceRenderer(on: "bt", confirmed: true, rendered: true) // Bypass starts.
        replaceRenderer(on: "bt", confirmed: true, rendered: true) // Bypass ends.
        XCTAssertEqual(events.steps, [
            "open bt [1]", "stop renderer", "render bt",
            "stop renderer", "render bt", "stop renderer", "render bt",
        ])
        XCTAssertTrue(coverage.covers(desired, on: "bt"))

        replaceRenderer(on: "usb", confirmed: false, rendered: false)
        XCTAssertEqual(events.steps.suffix(2), ["open usb [1]", "close usb"])
        XCTAssertTrue(coverage.covers(desired, on: "bt"))
        replaceRenderer(on: "usb", confirmed: true, rendered: false)
        XCTAssertTrue(coverage.covers(desired, on: "bt"))
        events.steps.append("render usb")
        coverage.replacementConfirmed(on: "usb")
        XCTAssertEqual(events.steps.suffix(4), ["open usb [1]", "stop renderer", "render usb", "close bt"])
        XCTAssertTrue(coverage.covers(desired, on: "usb"))
    }

    private let bluetoothOutput = BluetoothAudioDevice(id: 178, uid: "84-26-7A-2D-0F-3B:output")
    private let bluetoothInput = BluetoothAudioDevice(id: 184, uid: "84-26-7A-2D-0F-3B:input")

    private func fakeBluetoothInput(_ id: UInt32) -> BluetoothAudioDevice? {
        if id == bluetoothInput.id { return bluetoothInput }
        if id == bluetoothOutput.id { return bluetoothOutput }
        return nil
    }

    func testSpeakerWarningRecognizesPairedInputAndIgnoresEchoReferenceAndWhoprrr() {
        var warnings = BluetoothMicWarnings()
        let now = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        let speaker = BluetoothMicWarnings.Speaker(device: bluetoothOutput, name: "Xiaomi SO New", nominalRate: 44_100)
        let echoReference = BluetoothMicWarnings.Capture(appBundleID: "net.whatsapp.WhatsApp", appPID: 123, appName: "WhatsApp",
                                                         inputDevices: [42, bluetoothOutput.id], belongsToWhoprrr: false)
        let ownCapture = BluetoothMicWarnings.Capture(appBundleID: "gg.tico.whopper.qa.call", appPID: 456, appName: "Whoprrr Call QA",
                                                      inputDevices: [bluetoothInput.id], belongsToWhoprrr:
                                                        BluetoothMicWarnings.isWhoprrr("gg.tico.whopper.qa.call"))
        XCTAssertNil(warnings.update(captures: [echoReference], speaker: speaker, now: now, inputDevice: fakeBluetoothInput))
        XCTAssertNil(warnings.update(captures: [ownCapture], speaker: speaker, now: now, inputDevice: fakeBluetoothInput))

        let headsetCapture = BluetoothMicWarnings.Capture(appBundleID: "net.whatsapp.WhatsApp", appPID: 123, appName: "WhatsApp",
                                                          inputDevices: [bluetoothInput.id], belongsToWhoprrr: false)
        XCTAssertNil(warnings.update(captures: [headsetCapture], speaker: nil, now: now, inputDevice: fakeBluetoothInput))
        XCTAssertEqual(warnings.update(captures: [headsetCapture], speaker: speaker, now: now, inputDevice: fakeBluetoothInput),
                       BluetoothMicUse(appName: "WhatsApp", appBundleID: "net.whatsapp.WhatsApp", appPID: 123,
                                       speakerName: "Xiaomi SO New", speakerUID: bluetoothOutput.uid))
    }

    func testSpeakerWarningFallsBackWhenOutputDropsToHandsFreeDuringRecording() {
        var warnings = BluetoothMicWarnings()
        let now = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        let stereo = BluetoothMicWarnings.Speaker(device: bluetoothOutput, name: "Xiaomi SO New", nominalRate: 44_100)
        let handsFree = BluetoothMicWarnings.Speaker(device: bluetoothOutput, name: "Xiaomi SO New", nominalRate: 16_000)
        let recording = BluetoothMicWarnings.Capture(appBundleID: "net.whatsapp.WhatsApp", appPID: 123, appName: "WhatsApp",
                                                      inputDevices: [bluetoothOutput.id], belongsToWhoprrr: false)

        // An output first seen in hands-free mode does not establish a rate drop.
        XCTAssertNil(warnings.update(captures: [recording], speaker: handsFree, now: now, inputDevice: fakeBluetoothInput))
        XCTAssertNil(warnings.update(captures: [], speaker: stereo, now: now, inputDevice: fakeBluetoothInput))
        XCTAssertNil(warnings.update(captures: [], speaker: handsFree, now: now, inputDevice: fakeBluetoothInput))
        XCTAssertNil(warnings.update(captures: [recording], speaker: handsFree, now: now, inputDevice: fakeBluetoothInput))
        XCTAssertNil(warnings.update(captures: [recording], speaker: stereo, now: now, inputDevice: fakeBluetoothInput))
        XCTAssertEqual(
            warnings.update(captures: [recording], speaker: handsFree, now: now + .seconds(1), inputDevice: fakeBluetoothInput),
            BluetoothMicUse(appName: "WhatsApp", appBundleID: "net.whatsapp.WhatsApp", appPID: 123,
                            speakerName: "Xiaomi SO New", speakerUID: bluetoothOutput.uid)
        )
    }

    func testSpeakerWarningRateLimitsNewCallsAndDoesNotRepeatDuringTheSameCall() {
        var warnings = BluetoothMicWarnings()
        let now = DispatchTime(uptimeNanoseconds: 1_000_000_000)
        let speaker = BluetoothMicWarnings.Speaker(device: bluetoothOutput, name: "Xiaomi SO New", nominalRate: 44_100)
        let wrong = BluetoothMicWarnings.Capture(appBundleID: "app", appPID: 123, appName: "App",
                                                 inputDevices: [bluetoothInput.id], belongsToWhoprrr: false)
        let corrected = BluetoothMicWarnings.Capture(appBundleID: "app", appPID: 123, appName: "App",
                                                     inputDevices: [42], belongsToWhoprrr: false)

        func update(_ captures: [BluetoothMicWarnings.Capture], after seconds: Int, playing: Set<String> = []) -> BluetoothMicUse? {
            warnings.update(captures: captures, activePlayback: playing, speaker: speaker,
                            now: now + .seconds(seconds), inputDevice: fakeBluetoothInput)
        }

        XCTAssertNotNil(update([wrong], after: 0))
        XCTAssertNil(update([], after: 2))
        XCTAssertNil(update([corrected], after: 3))
        XCTAssertNil(update([], after: 63, playing: ["app"]))
        XCTAssertNil(update([wrong], after: 65))

        XCTAssertNil(update([], after: 80))
        XCTAssertNotNil(update([wrong], after: 81))
        XCTAssertNil(update([], after: 90))
        XCTAssertNil(update([wrong], after: 91))
    }

    private final class MuteEvents {
        var steps: [String] = []
    }

    private final class FakeHold: MixerMuteHold {
        let deviceUID: String
        var processes: Set<UInt32>
        let confirmed: Bool
        private let events: MuteEvents

        init(on uid: String, processes: Set<UInt32>, confirmed: Bool = true, events: MuteEvents) {
            deviceUID = uid
            self.processes = processes
            self.confirmed = confirmed
            self.events = events
            events.steps.append("open \(uid) \(processes.sorted())")
        }

        func retain(_ desired: Set<UInt32>) -> Bool {
            let kept = processes.intersection(desired)
            if kept != processes { events.steps.append("retain \(deviceUID) \(kept.sorted())") }
            processes = kept
            return !kept.isEmpty
        }

        deinit { events.steps.append("close " + deviceUID) }
    }

}
