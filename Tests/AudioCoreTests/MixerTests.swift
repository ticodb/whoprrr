import XCTest
import CoreAudio
import CMixerDSP
@testable import AudioCore

final class MixerTests: XCTestCase {
    func testOlderSettingsHaveAnEmptyMixAndKeepTheirBytes() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let clean = try encoder.encode(AudioSettings())
        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: clean) as? [String: Any])
        legacy.removeValue(forKey: "mix")
        let decoded = try JSONDecoder().decode(AudioSettings.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertTrue(decoded.mix.apps.isEmpty)
        XCTAssertEqual(try encoder.encode(decoded), clean)
    }

    func testOnlyAdjustedAppsAreStoredAndVolumesAreClamped() throws {
        var mix = MixSettings()
        mix.set("a", volume: 3, muted: false, name: "A")
        mix.set("b", volume: -1, muted: false, name: "B")
        mix.set("c", volume: 1, muted: true, name: "C")
        XCTAssertEqual(mix.apps.keys.sorted(), ["b", "c"])
        XCTAssertEqual(mix.apps["b"]?.volume, 0)
        XCTAssertEqual(mix.apps["c"]?.gain, 0)
        XCTAssertEqual(mix.apps["c"]?.volume, 1)
        mix.set("c", volume: 1, muted: false, name: "C")
        mix.reset("b")
        XCTAssertTrue(mix.apps.isEmpty)

        let saved = Data("""
        {"a":{"volume":4,"muted":false,"name":"A"},"b":{"volume":-2,"muted":true,"name":"B"}}
        """.utf8)
        let decoded = try JSONDecoder().decode(MixSettings.self, from: saved)
        XCTAssertEqual(decoded.apps.keys.sorted(), ["b"])
        XCTAssertEqual(decoded.apps["b"]?.volume, 0)
    }

    func testUnidentifiedAudioCeilingIgnoresSavedMutesAndZeroLevels() {
        var mix = MixSettings()
        mix.set("mute", volume: 0.05, muted: true, name: "Muted")
        mix.set("zero", volume: 0, muted: false, name: "Zero")
        XCTAssertEqual(mix.unidentifiedGainCeiling, 1)

        mix.set("quiet", volume: 0.16, muted: false, name: "Quiet")
        mix.set("louder", volume: 0.40, muted: false, name: "Louder")
        XCTAssertEqual(mix.unidentifiedGainCeiling, 0.16)
        mix.reset("quiet")
        XCTAssertEqual(mix.unidentifiedGainCeiling, 0.40)
    }

    func testTinySavedLevelsCanOnlyReduceSharedAudioToTheFloor() throws {
        let saved = Data("""
        {"quiet":{"volume":1e-45,"muted":false,"name":"Quiet"}}
        """.utf8)
        var mix = try JSONDecoder().decode(MixSettings.self, from: saved)
        XCTAssertEqual(mix.apps["quiet"]?.volume, 1e-45)
        XCTAssertEqual(mix.unidentifiedGainCeiling, 0.10)

        mix.set("quiet", volume: 0.01, muted: false, name: "Quiet")
        XCTAssertEqual(mix.apps["quiet"]?.gain, 0.01)
        XCTAssertEqual(mix.unidentifiedGainCeiling, 0.10)
    }

    func testEncodedOrderDoesNotDependOnTheOrderOfAdjustments() throws {
        func mix(_ ids: [String]) -> MixSettings {
            var result = MixSettings()
            for id in ids { result.set(id, volume: 0.4, muted: false, name: id) }
            return result
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        XCTAssertEqual(try encoder.encode(mix(["z", "a"])), try encoder.encode(mix(["a", "z"])))
    }

    func testGroupsHelpersByTheirOwnerAndKeepsSystemSoundsTogether() throws {
        let groups = groupMixProcesses([
            MixProcess(objectID: 70, pid: 700, bundleID: "org.browser", ancestors: [], isPlaying: false),
            MixProcess(objectID: 72, pid: 702, bundleID: "org.browser.helper", ancestors: [701, 700], isPlaying: false),
            MixProcess(objectID: 71, pid: 701, bundleID: "com.apple.WebKit.GPU", ancestors: [700], isPlaying: true),
            MixProcess(objectID: 80, pid: 800, bundleID: "org.unowned.helper", ancestors: [], isPlaying: true, name: "Orphan Helper"),
            MixProcess(objectID: 90, pid: 900, bundleID: "com.apple.alertd", ancestors: [], isPlaying: true),
            MixProcess(objectID: 91, pid: 901, bundleID: nil, ancestors: [], isPlaying: false),
            MixProcess(objectID: 30, pid: 300, bundleID: "gg.tico.whopper", ancestors: [], isPlaying: true),
            MixProcess(objectID: 31, pid: 301, bundleID: nil, ancestors: [300], isPlaying: true),
        ], apps: [
            MixRunningApp(pid: 700, id: "org.browser", name: "Browser"),
            MixRunningApp(pid: 750, id: "org.idle", name: "Idle"),
        ], ownPID: 300)

        let app = try XCTUnwrap(groups.first { $0.id == "org.browser" })
        XCTAssertEqual(app.name, "Browser")
        XCTAssertTrue(app.isPlaying)
        XCTAssertEqual(app.processIDs, [70, 71, 72])
        XCTAssertEqual(groups.first { $0.id == "org.unowned.helper" }?.name, "Orphan Helper")
        // System and alert sounds get no fader and no tap of their own: they follow the system volume.
        XCTAssertNil(groups.first { $0.id == MixApp.systemID })
        XCTAssertFalse(groups.flatMap(\.processIDs).contains { $0 == 90 || $0 == 91 })
        XCTAssertEqual(groups.first { $0.id == "org.idle" }?.isPlaying, false)
        XCTAssertEqual(groups.first { $0.id == "org.idle" }?.processIDs, [])
        XCTAssertEqual(groups.count, 3)
    }

    func testASilentRouteIsKeptAndOnlyAPlayingHeldAppCanFailIt() {
        XCTAssertEqual(MixerReadiness(rendered: true, deadlinePassed: true, adjustedAppPlaying: true), .ready)
        XCTAssertEqual(MixerReadiness(rendered: false, deadlinePassed: false, adjustedAppPlaying: true), .wait)
        // Trial 4 tore the equalizer down here, with nothing playing.
        XCTAssertEqual(MixerReadiness(rendered: false, deadlinePassed: true, adjustedAppPlaying: false), .idle)
        XCTAssertEqual(MixerReadiness(rendered: false, deadlinePassed: true, adjustedAppPlaying: true), .failed)
    }

    func testPrimingDiagnosticsDistinguishAnAbsentCallbackFromMissingTapInput() throws {
        let mixer = try XCTUnwrap(whoprrr_mixer_create(nil, 0, 0, 4, false))
        defer { whoprrr_mixer_destroy(mixer) }

        let beforeIO = whoprrr_mixer_priming_io(mixer)
        XCTAssertFalse(beforeIO.callbackSeen)
        XCTAssertFalse(beforeIO.inputFramesSeen)
        XCTAssertFalse(beforeIO.stereoOutputSeen)

        whoprrr_mixer_note_priming_io(mixer, false, true)
        let outputOnly = whoprrr_mixer_priming_io(mixer)
        XCTAssertTrue(outputOnly.callbackSeen)
        XCTAssertFalse(outputOnly.inputFramesSeen)
        XCTAssertTrue(outputOnly.stereoOutputSeen)
    }

    func testPrimingDiagnosticsPreserveInputAndOutputEvidenceAcrossCallbacks() throws {
        let mixer = try XCTUnwrap(whoprrr_mixer_create(nil, 0, 0, 4, false))
        defer { whoprrr_mixer_destroy(mixer) }

        whoprrr_mixer_note_priming_io(mixer, true, false)
        let inputOnly = whoprrr_mixer_priming_io(mixer)
        XCTAssertTrue(inputOnly.callbackSeen)
        XCTAssertTrue(inputOnly.inputFramesSeen)
        XCTAssertFalse(inputOnly.stereoOutputSeen)

        whoprrr_mixer_note_priming_io(mixer, false, true)
        let splitIO = whoprrr_mixer_priming_io(mixer)
        XCTAssertTrue(splitIO.callbackSeen)
        XCTAssertTrue(splitIO.inputFramesSeen)
        XCTAssertTrue(splitIO.stereoOutputSeen)
        XCTAssertEqual(whoprrr_mixer_first_render(mixer), 0)
    }

    func testALevelSavedForSystemSoundsIsDropped() throws {
        let saved = Data(#"{"gg.tico.whopper.system-sounds":{"volume":0.2,"muted":false,"name":"System sounds"},"org.music":{"volume":0.5,"muted":false,"name":"Music"}}"#.utf8)
        let mix = try JSONDecoder().decode(MixSettings.self, from: saved)
        XCTAssertEqual(Array(mix.apps.keys), ["org.music"])
    }

    func testAudioProcessBundleWinsOverTheLauncherAndKeepsBrowserHelpersTogether() throws {
        let apps = [
            MixRunningApp(pid: 10, id: "net.whatsapp.WhatsApp", name: "WhatsApp"),
            MixRunningApp(pid: 20, id: "gg.tico.brwsrrr", name: "brwsrrr"),
            MixRunningApp(pid: 30, id: "com.apple.Terminal", name: "Terminal"),
        ]
        let groups = groupMixProcesses([
            MixProcess(objectID: 101, pid: 11, bundleID: "net.whatsapp.WhatsApp", ancestors: [30], isPlaying: false),
            MixProcess(objectID: 102, pid: 21, bundleID: "com.apple.WebKit.GPU", ancestors: [20], isPlaying: true),
            MixProcess(objectID: 103, pid: 22, bundleID: "com.apple.WebKit.WebContent", ancestors: [20], isPlaying: false),
        ], apps: apps, ownPID: 50)

        XCTAssertEqual(groups.first { $0.id == "net.whatsapp.WhatsApp" }?.processIDs, [101])
        let browser = try XCTUnwrap(groups.first { $0.id == "gg.tico.brwsrrr" })
        XCTAssertEqual(browser.processIDs, [102, 103])
        XCTAssertTrue(browser.isPlaying)
        XCTAssertEqual(groups.first { $0.id == "com.apple.Terminal" }?.processIDs, [])
        var mix = MixSettings()
        mix.set(browser.id, volume: 0.3, muted: false, name: browser.name)
        XCTAssertEqual(MixTapPlan(mix: mix, live: groups).apps.first?.processes, [102, 103])
    }

    func testTapPlanFollowsHeardAndAdjustedProcessesAndKeepsFailedAppsInGlobalTap() {
        var mix = MixSettings()
        for id in ["a", "b", "closed"] { mix.set(id, volume: 0.5, muted: false, name: id) }
        let live = [
            MixApp(id: "new", name: "New App", isPlaying: true, processIDs: [40]),
            MixApp(id: "b", name: "B", isPlaying: true, processIDs: [30]),
            MixApp(id: "a", name: "A", isPlaying: false, processIDs: [20, 10]),
        ]
        XCTAssertEqual(MixTapPlan(mix: MixSettings(), live: live).apps.map(\.id), ["b", "new"])
        let plan = MixTapPlan(mix: mix, live: live)
        XCTAssertEqual(plan.apps.map(\.id), ["a", "b", "new"])
        let resolved = plan.resolve(own: [1]) { $0.id == "a" ? $0.processes : nil }
        XCTAssertEqual(resolved.taps, [[10, 20]])
        XCTAssertEqual(resolved.ids, ["a"])
        XCTAssertEqual(resolved.exclusions, [1, 10, 20])
        XCTAssertEqual(resolved.failed, ["b", "new"])
        XCTAssertNotEqual(plan, MixTapPlan(mix: mix, live: Array(live.dropLast())))
    }

    func testUnadjustedNewcomerDoesNotRebuildAWorkingDedicatedRoute() {
        var mix = MixSettings()
        mix.set("music", volume: 0.4, muted: false, name: "Music")
        let music = MixApp(id: "music", name: "Music", isPlaying: true, processIDs: [20])
        let call = MixApp(id: "call", name: "Call", isPlaying: true, processIDs: [30])
        let before = MixTapPlan(mix: mix, live: [music])
        XCTAssertEqual(MixTapPlan(mix: mix, live: [music, call]).preservingTaps(from: before, mix: mix), before)

        mix.set("call", volume: 1, muted: true, name: "Call")
        let adjusted = MixTapPlan(mix: mix, live: [music, call])
        XCTAssertEqual(adjusted.preservingTaps(from: before, mix: mix), adjusted)
    }

    func testSoundAppliesTheOwnersAdjustmentToOnlyItsWebKitClient() {
        let apps = [
            MixRunningApp(pid: 20, id: "gg.tico.brwsrrr", name: "brwsrrr"),
            MixRunningApp(pid: 30, id: "com.apple.Safari", name: "Safari"),
        ]
        let groups = groupMixProcesses([
            MixProcess(objectID: 51, pid: 21, bundleID: "com.apple.WebKit.GPU", ancestors: [20], isPlaying: true),
            MixProcess(objectID: 52, pid: 31, bundleID: "com.apple.WebKit.GPU", ancestors: [30], isPlaying: true),
            MixProcess(objectID: 53, pid: 41, bundleID: "com.apple.WebKit.GPU", ancestors: [], isPlaying: true),
        ], apps: apps, ownPID: 10)
        var playback = MixPlaybackHistory()
        var mix = MixSettings()
        mix.set("gg.tico.brwsrrr", volume: 0.25, muted: false, name: "brwsrrr")
        XCTAssertEqual(mix.soundGains(for: playback.update(groups)), [
            "gg.tico.brwsrrr": 0.25, "@prefix:gg.tico.brwsrrr.": 0.25, ":pid:21:com.apple.WebKit.GPU": 0.25,
            "com.apple.Safari": 1, "@prefix:com.apple.Safari.": 1, ":pid:31:com.apple.WebKit.GPU": 1, "@pending": 0.25,
        ])
    }

    func testClassifiedNonAppAudioEscapesPendingMuteWithoutRaisingSavedApps() {
        var mix = MixSettings()
        mix.set("com.spotify.client", volume: 1, muted: true, name: "Spotify")
        let spotify = MixRunningApp(pid: 10, id: "com.spotify.client", name: "Spotify")
        let processes = [
            MixProcess(objectID: 21, pid: 21, bundleID: nil, ancestors: [], isPlaying: true),
            MixProcess(objectID: 22, pid: 22, bundleID: "com.apple.avconferenced", ancestors: [], isPlaying: true),
            MixProcess(objectID: 23, pid: 23, bundleID: "com.apple.VoiceOver", ancestors: [], isPlaying: true),
            MixProcess(objectID: 24, pid: 24, bundleID: "org.mozilla.plugincontainer", ancestors: [], isPlaying: true),
            MixProcess(objectID: 25, pid: 25, bundleID: "us.zoom.CptHost", ancestors: [], isPlaying: true),
            MixProcess(objectID: 26, pid: 26, bundleID: nil, ancestors: [10], isPlaying: true),
            MixProcess(objectID: 27, pid: 27, bundleID: "com.spotify.client.helper", ancestors: [], isPlaying: true),
            MixProcess(objectID: 28, pid: 28, bundleID: "com.apple.WebKit.GPU", ancestors: [], isPlaying: true),
        ]
        let classifications = Dictionary(uniqueKeysWithValues: processes.map {
            (SoundClientAddress(pid: $0.pid, bundleID: $0.bundleID), $0.soundOwner(in: [spotify], byPID: [10: spotify]))
        })
        let levels = mix.soundGains(for: [], classified: classifications)
        XCTAssertEqual(levels["@pending"], 0)
        XCTAssertEqual(levels[":pid:21"], 1)
        XCTAssertEqual(levels[":pid:22:com.apple.avconferenced"], 1)
        XCTAssertEqual(levels[":pid:23:com.apple.VoiceOver"], 1)
        XCTAssertEqual(levels[":pid:24:org.mozilla.plugincontainer"], 1)
        XCTAssertEqual(levels[":pid:25:us.zoom.CptHost"], 1)
        XCTAssertEqual(levels[":pid:26"], 0)
        XCTAssertEqual(levels[":pid:27:com.spotify.client.helper"], 0)
        XCTAssertEqual(levels[":pid:28:com.apple.WebKit.GPU"], 0)

        mix.set("us.zoom.xos", volume: 0.25, muted: false, name: "Zoom")
        XCTAssertEqual(mix.soundGains(for: [], classified: classifications)[":pid:25:us.zoom.CptHost"], 0.25)
    }

    func testSoundReplaysTheWholeDriverStateOnASameDeviceRebuild() throws {
        var state = SoundDriverState()
        let table: [String: Float] = ["@pending": 0, "com.spotify.client": 0, ":pid:22": 1]
        let calls: [Int32] = [22]
        var gainWrites: [[String: Float]] = []
        var callWrites: [[Int32]] = []
        func apply(rebuilding: Bool, calls: [Int32]) throws {
            try state.publish(gains: table, calls: calls, rebuilding: rebuilding,
                              writeGains: { gainWrites.append($0) }, writeCalls: { callWrites.append($0) })
        }

        try apply(rebuilding: false, calls: calls)
        try apply(rebuilding: false, calls: calls)
        XCTAssertEqual(gainWrites, [table])
        XCTAssertEqual(callWrites, [calls])
        try apply(rebuilding: true, calls: calls)
        XCTAssertEqual(gainWrites, [table, table])
        XCTAssertEqual(callWrites, [calls, calls])

        try apply(rebuilding: false, calls: [])
        try apply(rebuilding: true, calls: [])
        XCTAssertEqual(gainWrites, [table, table, table])
        XCTAssertEqual(callWrites, [calls, calls, [], []])
    }

    func testTapReadbackReportsBothPeaksEvenWhenSamplesDiffer() throws {
        let mixer = try XCTUnwrap(whoprrr_mixer_create(nil, 0, 1, 4, false))
        defer { whoprrr_mixer_destroy(mixer) }
        let input = AudioBufferList.allocate(maximumBuffers: 1)
        defer { free(input.unsafeMutablePointer) }
        input.count = 1
        var levels = WhoprrrReadbackLevels()
        var stereo: [Float] = [0, -1, 0.75, 0]
        stereo.withUnsafeMutableBufferPointer { samples in
            input[0] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: samples.baseAddress)
            whoprrr_mixer_verify_readback(mixer, input.unsafePointer, 0, false,
                                         [0.125, 0], [0, -0.125], 2, 4)
            XCTAssertFalse(whoprrr_mixer_take_readback_levels(mixer, &levels))
            samples[1] = 0
            whoprrr_mixer_verify_readback(mixer, input.unsafePointer, 0, false,
                                         [0, 0], [0, 0], 2, 4)
        }
        XCTAssertEqual(whoprrr_mixer_readback_evidence(mixer), 2)
        XCTAssertTrue(whoprrr_mixer_take_readback_levels(mixer, &levels))
        XCTAssertEqual(levels.driverPeak, 0.125)
        XCTAssertEqual(levels.tapPeak, 1)
        XCTAssertFalse(whoprrr_mixer_take_readback_levels(mixer, &levels))
    }

    func testTapReadbackReportsSilenceWithoutCountingItAsAMatch() throws {
        let mixer = try XCTUnwrap(whoprrr_mixer_create(nil, 0, 2, 4, false))
        defer { whoprrr_mixer_destroy(mixer) }
        let input = AudioBufferList.allocate(maximumBuffers: 2)
        defer { free(input.unsafeMutablePointer) }
        input.count = 2
        var levels = WhoprrrReadbackLevels()
        var left: [Float] = [0, 0], right: [Float] = [0, 0]
        left.withUnsafeMutableBufferPointer { tapLeft in
            right.withUnsafeMutableBufferPointer { tapRight in
                input[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: tapLeft.baseAddress)
                input[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: tapRight.baseAddress)
                whoprrr_mixer_verify_readback(mixer, input.unsafePointer, 0, true, [0, 0], [0, 0], 2, 2)
                XCTAssertEqual(whoprrr_mixer_readback_evidence(mixer), 0)
                XCTAssertTrue(whoprrr_mixer_take_readback_levels(mixer, &levels))
                XCTAssertEqual(levels.driverPeak, 0)
                XCTAssertEqual(levels.tapPeak, 0)

                tapRight[1] = -0.25
                whoprrr_mixer_verify_readback(mixer, input.unsafePointer, 0, true, [0, 0], [0, -0.25], 2, 2)
                XCTAssertEqual(whoprrr_mixer_readback_evidence(mixer), 1)
                XCTAssertTrue(whoprrr_mixer_take_readback_levels(mixer, &levels))
                XCTAssertEqual(levels.driverPeak, 0.25)
                XCTAssertEqual(levels.tapPeak, 0.25)
            }
        }
    }

    func testCallKeepsItsSignalAndTheSumStaysWithinOutputRange() {
        var left: [Float] = [0, 1, -0.25]
        var right: [Float] = [0, -1, 0.25]
        let call: [Float] = [0.5, -0.5, 0.75, -0.75, 0.5, -0.5]
        whoprrr_mixer_add_call(&left, &right, call, 3)
        XCTAssertEqual(left, [0.5, 1, 0.25])
        XCTAssertEqual(right, [-0.5, -1, -0.25])
    }

    func testDormantAudioClientsStayHiddenAndHeardAppsSurvivePauses() throws {
        var history = MixPlaybackHistory()
        func app(_ id: String, playing: Bool = false) -> MixApp {
            MixApp(id: id, name: id, isPlaying: playing, processIDs: [UInt32(id == "music" ? 1 : 2)])
        }
        let idle = history.update([app("music"), app("mail")])
        XCTAssertTrue(idle.filter(\.hasPlayedAudio).isEmpty)
        XCTAssertTrue(MixTapPlan(mix: MixSettings(), live: idle).apps.isEmpty)

        let playing = history.update([app("music", playing: true), app("mail")])
        XCTAssertEqual(playing.filter(\.hasPlayedAudio).map(\.id), ["music"])
        let paused = history.update([app("music"), app("mail")])
        XCTAssertEqual(paused.filter(\.hasPlayedAudio).map(\.id), ["music"])
        XCTAssertEqual(MixTapPlan(mix: MixSettings(), live: playing), MixTapPlan(mix: MixSettings(), live: paused))

        _ = history.update([app("mail")]) // Quitting removes session playback history.
        let relaunched = history.update([app("music"), app("mail")])
        XCTAssertTrue(relaunched.filter(\.hasPlayedAudio).isEmpty)
    }

    func testFaderMuteAndResetKeepTheSameTapRoute() throws {
        var history = MixPlaybackHistory()
        let live = history.update([MixApp(id: "browser", name: "Browser", isPlaying: true, processIDs: [12, 11])])
        let original = MixTapPlan(mix: MixSettings(), live: live)
        XCTAssertEqual(original.apps.first?.processes, [11, 12])
        var mix = MixSettings()
        for volume in [0.99, 0.5, 0, 0.8, 1] {
            mix.set("browser", volume: volume, muted: false, name: "Browser")
            XCTAssertEqual(MixTapPlan(mix: mix, live: live), original)
        }
        mix.set("browser", volume: 1, muted: true, name: "Browser")
        XCTAssertEqual(MixTapPlan(mix: mix, live: live), original)
        mix = MixSettings()
        let paused = history.update([MixApp(id: "browser", name: "Browser", isPlaying: false, processIDs: [11, 12])])
        XCTAssertEqual(MixTapPlan(mix: mix, live: paused), original)
        let replaced = history.update([MixApp(id: "browser", name: "Browser", isPlaying: true, processIDs: [13])])
        XCTAssertNotEqual(MixTapPlan(mix: mix, live: replaced), original)
    }

    func testRebuildOnlyWhenRoutingChangesOrRecoveryNeedsIt() {
        let plan = MixTapPlan(apps: [])
        let current = MixerRoute(uid: "speakers", deviceID: 10, rate: 48000, verified: true, scopedOnly: true, plan: plan)
        func reason(_ next: MixerRoute, restart: Bool = false, retry: Bool = false, badLayout: Bool = false) -> String? {
            next.rebuildReason(after: current, restart: restart, retry: retry, layoutFailed: badLayout)
        }
        XCTAssertNil(reason(current))
        XCTAssertEqual(reason(current, restart: true), "capture restart")
        XCTAssertEqual(reason(current, retry: true), "retry mixer routing")
        XCTAssertEqual(reason(current, badLayout: true), "IO layout failed")
        XCTAssertEqual(reason(MixerRoute(uid: "speakers", deviceID: 11, rate: 48000, verified: true,
                                        scopedOnly: true, plan: plan)), "output changed")
        XCTAssertEqual(reason(MixerRoute(uid: "speakers", deviceID: 10, rate: 44100, verified: true,
                                        scopedOnly: true, plan: plan)), "sample rate changed")
        XCTAssertEqual(reason(MixerRoute(uid: "speakers", deviceID: 10, rate: 48000, verified: false,
                                        scopedOnly: true, plan: plan)), "capture permission verified")
        XCTAssertEqual(reason(MixerRoute(uid: "speakers", deviceID: 10, rate: 48000, verified: true,
                                        scopedOnly: false, plan: plan)), "output tap scope changed")
        let withProcess = MixTapPlan(apps: [.init(id: "music", processes: [10])])
        XCTAssertEqual(reason(MixerRoute(uid: "speakers", deviceID: 10, rate: 48000, verified: true,
                                        scopedOnly: true, plan: withProcess)), "audio processes changed")
    }

    func testRepeatedRenderFailureDoesNotRebuildTheSameFallback() {
        func path(sameRoute: Bool = true, restart: Bool = false, fallback: Bool = false, canReduce: Bool = true) -> MixerBuildPath {
            MixerBuildPath(sameRoute: sameRoute, ioFailed: true, restart: restart, usingFallback: fallback, canReduce: canReduce)
        }
        XCTAssertEqual(path(), .fallback)
        XCTAssertEqual(path(fallback: true), .exhausted)
        XCTAssertEqual(path(canReduce: false), .exhausted)
        XCTAssertEqual(path(sameRoute: false, fallback: true), .full)
        XCTAssertEqual(path(restart: true, fallback: true), .full)
    }

    func testFallbackKeepsMutesSeparateAndCapsSharedPlayback() {
        var mix = MixSettings()
        mix.set("music", volume: 0.14, muted: false, name: "Music")
        mix.set("video", volume: 0.5, muted: false, name: "Video")
        mix.set("alerts", volume: 1, muted: true, name: "Alerts")
        let plan = MixTapPlan(apps: [
            .init(id: "alerts", processes: [1]), .init(id: "music", processes: [2]), .init(id: "video", processes: [3]),
        ])
        let fallback = MixerFallback(plan: plan, mix: mix)
        XCTAssertEqual(fallback.separate.apps.map(\.id), ["alerts"])
        XCTAssertEqual(fallback.sharedGain, 0.14)

        let route = MixerRoute(uid: "speakers", deviceID: 10, rate: 48000, verified: true, scopedOnly: true, plan: plan)
        XCTAssertEqual(route.unprotected(plan, routedApps: ["alerts"], fallback: fallback, mix: mix).apps, [])
        let changed = MixTapPlan(apps: [
            .init(id: "alerts", processes: [1, 4]), .init(id: "music", processes: [2, 5]),
        ])
        XCTAssertEqual(route.unprotected(changed, routedApps: ["alerts"], fallback: fallback, mix: mix).apps.map(\.id), ["alerts"])
        XCTAssertEqual(route.unprotected(changed, routedApps: ["alerts", "music"], fallback: nil, mix: mix).apps, changed.apps)
        mix.set("music", volume: 0.12, muted: false, name: "Music")
        XCTAssertEqual(route.unprotected(changed, routedApps: ["alerts"], fallback: fallback, mix: mix).apps, changed.apps)
    }

    func testLinearGainRampRetargetsFromTheCurrentSample() {
        var ramp = WhoprrrGainRamp(gain: 1, target: 1, step: 0, remaining: 0)
        whoprrr_gain_target(&ramp, 0, 4)
        XCTAssertEqual(whoprrr_gain_next(&ramp), 0.75)
        XCTAssertEqual(whoprrr_gain_next(&ramp), 0.5)
        whoprrr_gain_target(&ramp, 1, 4)
        XCTAssertEqual(whoprrr_gain_next(&ramp), 0.625)
        XCTAssertEqual(whoprrr_gain_next(&ramp), 0.75)
        whoprrr_gain_target(&ramp, 1, 4)
        XCTAssertEqual(whoprrr_gain_next(&ramp), 0.875)
        XCTAssertEqual(whoprrr_gain_next(&ramp), 1)
        XCTAssertEqual(whoprrr_gain_next(&ramp), 1)
    }

    func testSharedCeilingRampsAcrossBlocksAfterMutingZeroingOrResetting() throws {
        var limited = MixSettings()
        limited.set("app", volume: 0.25, muted: false, name: "App")
        var muted = limited
        muted.set("app", volume: 0.25, muted: true, name: "App")
        var zeroed = limited
        zeroed.set("app", volume: 0, muted: false, name: "App")
        var reset = limited
        reset.reset("app")

        let mixer = try XCTUnwrap(whoprrr_mixer_create(nil, 0, 0, 4, false))
        defer { whoprrr_mixer_destroy(mixer) }
        func checkBlock(_ expected: [Float]) {
            var left: [Float] = [1, 1]
            var right: [Float] = [-1, -1]
            whoprrr_mixer_apply_shared_ceiling(mixer, 1, &left, &right, 2)
            XCTAssertEqual(left, expected)
            XCTAssertEqual(right, expected.map { -$0 })
        }
        for lifted in [muted, zeroed, reset] {
            whoprrr_mixer_set_shared_ceiling(mixer, limited.unidentifiedGainCeiling)
            checkBlock([0.25, 0.25])
            whoprrr_mixer_set_shared_ceiling(mixer, lifted.unidentifiedGainCeiling)
            checkBlock([0.4375, 0.625])
            checkBlock([0.8125, 1])
            checkBlock([1, 1])
        }
    }

    func testSharedCeilingTightensImmediatelyAndRespectsLowerFallbackGain() throws {
        let mixer = try XCTUnwrap(whoprrr_mixer_create(nil, 0, 0, 4, false))
        defer { whoprrr_mixer_destroy(mixer) }
        let fallback: Float = 0.0625
        func checkBlock(_ expected: [Float]) {
            var left: [Float] = [1, 1]
            var right = left
            whoprrr_mixer_apply_shared_ceiling(mixer, fallback, &left, &right, 2)
            XCTAssertEqual(left, expected)
            XCTAssertEqual(right, expected)
        }
        whoprrr_mixer_set_shared_ceiling(mixer, 0.10)
        checkBlock([fallback, fallback])
        whoprrr_mixer_set_shared_ceiling(mixer, 0.03125)
        checkBlock([0.03125, 0.03125])
        whoprrr_mixer_set_shared_ceiling(mixer, 1)
        checkBlock([0.0390625, 0.046875])
        whoprrr_mixer_set_shared_ceiling(mixer, 0.015625)
        checkBlock([0.015625, 0.015625])
    }

    func testSyntheticBuffersSumGlobalAndAppWithIndependentGain() throws {
        let streams = [
            WhoprrrTapStream(firstBuffer: 1, planar: false, gain: 1),
            WhoprrrTapStream(firstBuffer: 2, planar: true, gain: 0.5),
        ]
        let mixer = try XCTUnwrap(whoprrr_mixer_create(streams, 2, 4, 2, false))
        defer { whoprrr_mixer_destroy(mixer) }
        let input = AudioBufferList.allocate(maximumBuffers: 4)
        defer { input.unsafeMutablePointer.deallocate() }
        var global: [Float] = [1, 2, 3, 4]
        var appLeft: [Float] = [2, 4]
        var appRight: [Float] = [4, 8]
        var left: [Float] = [0, 0]
        var right: [Float] = [0, 0]
        // The first buffer is a physical input. Mixer channels must never use it.
        input[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 0, mData: nil)
        global.withUnsafeMutableBytes { global in
            appLeft.withUnsafeMutableBytes { appLeft in
                appRight.withUnsafeMutableBytes { appRight in
                    input[1] = AudioBuffer(mNumberChannels: 2, mDataByteSize: 16, mData: global.baseAddress)
                    input[2] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: appLeft.baseAddress)
                    input[3] = AudioBuffer(mNumberChannels: 1, mDataByteSize: 8, mData: appRight.baseAddress)
                    XCTAssertEqual(whoprrr_mixer_sum(mixer, input.unsafePointer, &left, &right, 2), 2)
                    XCTAssertEqual(left, [2, 5])
                    XCTAssertEqual(right, [4, 8])

                    whoprrr_mixer_set_gain(mixer, 1, 0)
                    XCTAssertEqual(whoprrr_mixer_sum(mixer, input.unsafePointer, &left, &right, 2), 2)
                    XCTAssertEqual(left, [1, 3])
                    XCTAssertEqual(right, [2, 4])

                    // A quiet tap may have no samples while still reserving its buffer slots.
                    input[2].mData = nil
                    XCTAssertEqual(whoprrr_mixer_sum(mixer, input.unsafePointer, &left, &right, 2), 2)
                    XCTAssertEqual(left, [1, 3])
                    XCTAssertEqual(right, [2, 4])
                    XCTAssertFalse(whoprrr_mixer_layout_failed(mixer))

                    input[2].mNumberChannels = 2
                    XCTAssertEqual(whoprrr_mixer_sum(mixer, input.unsafePointer, &left, &right, 2), 0)
                    XCTAssertTrue(whoprrr_mixer_layout_failed(mixer))
                }
            }
        }
    }

    func testOutputFadesOnBothSidesOfATopologyChange() throws {
        let mixer = try XCTUnwrap(whoprrr_mixer_create(nil, 0, 0, 4, true))
        defer { whoprrr_mixer_destroy(mixer) }
        var left: [Float] = [1, 1, 1, 1]
        var right = left
        whoprrr_mixer_finish(mixer, &left, &right, 4)
        XCTAssertEqual(left, [0.25, 0.5, 0.75, 1])
        XCTAssertEqual(right, left)
        whoprrr_mixer_fade_out(mixer)
        left = [1, 1, 1, 1]
        right = left
        whoprrr_mixer_finish(mixer, &left, &right, 4)
        XCTAssertEqual(left, [0.75, 0.5, 0.25, 0])
        XCTAssertEqual(right, left)
        XCTAssertTrue(whoprrr_mixer_is_faded_out(mixer))
    }
}
