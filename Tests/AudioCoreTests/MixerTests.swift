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
            MixProcess(objectID: 72, pid: 702, bundleID: "org.browser.helper", ancestors: [701, 700], isPlaying: false, started: 3),
            MixProcess(objectID: 71, pid: 701, bundleID: "com.apple.WebKit.GPU", ancestors: [700], isPlaying: true, started: 2),
            MixProcess(objectID: 80, pid: 800, bundleID: "org.unowned.helper", ancestors: [], isPlaying: true, name: "Orphan Helper"),
            MixProcess(objectID: 90, pid: 900, bundleID: "com.apple.alertd", ancestors: [], isPlaying: true),
            MixProcess(objectID: 91, pid: 901, bundleID: nil, ancestors: [], isPlaying: false),
            MixProcess(objectID: 30, pid: 300, bundleID: "gg.tico.whopper", ancestors: [], isPlaying: true),
            MixProcess(objectID: 31, pid: 301, bundleID: nil, ancestors: [300], isPlaying: true),
        ], apps: [
            MixRunningApp(pid: 700, id: "org.browser", name: "Browser", started: 1),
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

    func testAnIdleRouteIsKeptAndPlaybackExposesAStall() {
        XCTAssertEqual(MixerReadiness(rendered: true, deadlinePassed: true, anyAppPlaying: true), .ready)
        XCTAssertEqual(MixerReadiness(rendered: false, deadlinePassed: false, anyAppPlaying: true), .wait)
        // Trial 4 tore the equalizer down here, with nothing playing.
        XCTAssertEqual(MixerReadiness(rendered: false, deadlinePassed: true, anyAppPlaying: false), .idle)
        XCTAssertEqual(MixerReadiness(rendered: false, deadlinePassed: true, anyAppPlaying: true), .failed)
    }

    func testALevelSavedForSystemSoundsIsDropped() throws {
        let saved = Data(#"{"gg.tico.whopper.system-sounds":{"volume":0.2,"muted":false,"name":"System sounds"},"org.music":{"volume":0.5,"muted":false,"name":"Music"}}"#.utf8)
        let mix = try JSONDecoder().decode(MixSettings.self, from: saved)
        XCTAssertEqual(Array(mix.apps.keys), ["org.music"])
    }

    func testAudioProcessBundleWinsOverTheLauncherAndKeepsBrowserHelpersTogether() throws {
        let apps = [
            MixRunningApp(pid: 10, id: "net.whatsapp.WhatsApp", name: "WhatsApp"),
            MixRunningApp(pid: 20, id: "gg.tico.brwsrrr", name: "brwsrrr", started: 1),
            MixRunningApp(pid: 30, id: "com.apple.Terminal", name: "Terminal"),
        ]
        let groups = groupMixProcesses([
            MixProcess(objectID: 101, pid: 11, bundleID: "net.whatsapp.WhatsApp", ancestors: [30], isPlaying: false),
            MixProcess(objectID: 102, pid: 21, bundleID: "com.apple.WebKit.GPU", ancestors: [20], isPlaying: true, started: 2),
            MixProcess(objectID: 103, pid: 22, bundleID: "com.apple.WebKit.WebContent", ancestors: [20], isPlaying: false, started: 3),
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
        // "closed" is turned down but not running: it keeps an empty tap, and failing to make one is no failure.
        XCTAssertEqual(plan.apps.map(\.id), ["a", "b", "closed", "new"])
        XCTAssertEqual(plan.apps.first { $0.id == "closed" }?.processes, [])
        let resolved = plan.resolve(own: [1]) { $0.id == "a" ? $0.processes : nil }
        XCTAssertEqual(resolved.taps, [[10, 20]])
        XCTAssertEqual(resolved.ids, ["a"])
        XCTAssertEqual(resolved.exclusions, [1, 10, 20])
        XCTAssertEqual(resolved.failed, ["b", "new"])
        XCTAssertNotEqual(plan, MixTapPlan(mix: mix, live: Array(live.dropLast())))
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

        XCTAssertEqual(fallback.separate.unprotected(plan, fallback: fallback, mix: mix).apps, [])
        let changed = MixTapPlan(apps: [
            .init(id: "alerts", processes: [1, 4]), .init(id: "music", processes: [2, 5]),
        ])
        XCTAssertEqual(fallback.separate.unprotected(changed, fallback: fallback, mix: mix).apps.map(\.id), ["alerts"])
        XCTAssertEqual(plan.unprotected(changed, fallback: nil, mix: mix).apps, changed.apps)
        mix.set("music", volume: 0.12, muted: false, name: "Music")
        XCTAssertEqual(fallback.separate.unprotected(changed, fallback: fallback, mix: mix).apps, changed.apps)
    }

    func testOnlyAnAppListChangeCanBeHandedOver() {
        func route(uid: String = "a", device: UInt32 = 1, rate: Double = 48000, scoped: Bool = true, apps: [String] = ["x"]) -> MixerRoute {
            MixerRoute(uid: uid, deviceID: device, rate: rate, verified: true, scopedOnly: scoped,
                       plan: MixTapPlan(apps: apps.map { .init(id: $0, processes: [1]) }))
        }
        XCTAssertTrue(route().differsOnlyInApps(from: route(apps: ["x", "y"])))
        XCTAssertFalse(route().differsOnlyInApps(from: route()))
        XCTAssertFalse(route().differsOnlyInApps(from: route(uid: "b", apps: [])))
        XCTAssertFalse(route().differsOnlyInApps(from: route(device: 2, apps: [])))
        XCTAssertFalse(route().differsOnlyInApps(from: route(rate: 44100, apps: [])))
        XCTAssertFalse(route().differsOnlyInApps(from: route(scoped: false, apps: [])))
    }

    func testStandingByIsOffUntilAskedAndCanBeLifted() throws {
        let streams = [WhoprrrTapStream(firstBuffer: 0, planar: false, gain: 1)]
        let mixer = try XCTUnwrap(whoprrr_mixer_create(streams, 1, 1, 2, true))
        defer { whoprrr_mixer_destroy(mixer) }
        XCTAssertFalse(whoprrr_mixer_is_standby(mixer))
        whoprrr_mixer_set_standby(mixer, true)
        XCTAssertTrue(whoprrr_mixer_is_standby(mixer))
        whoprrr_mixer_set_standby(mixer, false)
        XCTAssertFalse(whoprrr_mixer_is_standby(mixer))
    }

    func testTurnedDownAppsKeepATapWhileNotRunning() {
        var mix = MixSettings()
        mix.set("browser", volume: 0.12, muted: false, name: "Browser")
        let plan = MixTapPlan(mix: mix, live: [MixApp(id: "music", name: "Music", isPlaying: true, processIDs: [7])])
        XCTAssertEqual(plan.apps, [.init(id: "browser", processes: []), .init(id: "music", processes: [7])])

        // Nothing to protect until it runs, even where no tap could be made for it.
        XCTAssertEqual(plan.unprotected(plan.adjusted(by: mix), fallback: nil, mix: mix).apps, [])
        let resolved = plan.resolve(own: []) { $0.id == "music" ? $0.id : nil }
        XCTAssertEqual(resolved.ids, ["music"])
        XCTAssertEqual(resolved.failed, [])

        XCTAssertEqual(MixerFallback(plan: plan, mix: mix).sharedGain, 1, "an app that is not running quietens nothing")

        // Once it runs, a route that has its tap must take the new process before it counts as covered.
        let opened = MixTapPlan(apps: [.init(id: "browser", processes: [9]), .init(id: "music", processes: [7])])
        XCTAssertEqual(plan.unprotected(opened.adjusted(by: mix), fallback: nil, mix: mix).apps,
                       [.init(id: "browser", processes: [9])])
        XCTAssertEqual(opened.unprotected(opened.adjusted(by: mix), fallback: nil, mix: mix).apps, [])
    }

    func testProcessMoveUsesAProtectedRebuild() throws {
        let old = MixTapPlan(apps: [.init(id: "browser", processes: [5, 9]), .init(id: "music", processes: [7])])
        let desired = MixTapPlan(apps: [.init(id: "music", processes: [7, 9])])
        let next = try XCTUnwrap(desired.replacing(old, alive: [5, 7, 9]))
        XCTAssertFalse(next.onlyAddsTaps(to: old), "a move must never edit or swap live taps")

        var mix = MixSettings()
        mix.set("browser", volume: 0.16, muted: false, name: "Browser")
        let required = next.protectionWhenReplacing(old, mix: mix)
        XCTAssertEqual(required, [5, 9], "cover the source before removing its tap, even when the destination is unadjusted")
        XCTAssertFalse(Set([UInt32(5)]).isSuperset(of: required))
        XCTAssertTrue(Set([UInt32(5), 9]).isSuperset(of: required))

        let joined = MixTapPlan(apps: old.apps + [.init(id: "tab", processes: [20])])
        XCTAssertTrue(joined.onlyAddsTaps(to: old))
    }

    func testFailedProcessListReadAbortsAndReplacementCarriesEffectiveMembershipForward() throws {
        let old = MixTapPlan(apps: [.init(id: "browser", processes: [5, 8]), .init(id: "music", processes: [7])])
        let requested = MixTapPlan(apps: [.init(id: "music", processes: [7])])
        XCTAssertNil(requested.replacing(old, alive: nil))
        let next = try XCTUnwrap(requested.replacing(old, alive: [5, 7]))
        XCTAssertEqual(next.apps, [.init(id: "browser", processes: [5]), .init(id: "music", processes: [7])])
        XCTAssertEqual(requested.replacing(next, alive: [5, 7]), next, "the next rebuild must retain 5 too")
        XCTAssertEqual(requested.replacing(next, alive: [7]), requested)
    }

    func testRememberedOwnerCannotBeReplacedByAReusedPID() {
        let owner = MixRunningApp(pid: 3, id: "browser", name: "Browser", started: 1)
        var known = MixProcess(objectID: 1, pid: 10, bundleID: "browser.helper", ancestors: [3], isPlaying: true, started: 2)
        known.rememberedOwner = owner.identity
        let blank = MixProcess(objectID: 1, pid: 10, bundleID: nil, ancestors: [], isPlaying: false, started: 2)
        let remembered = blank.remembering(known, owners: [owner])
        XCTAssertEqual(remembered.owner(in: [owner], byPID: [3: owner])?.id, "browser")
        XCTAssertEqual(remembered.ancestors, [])
        XCTAssertFalse(remembered.isPlaying)

        let reused = MixRunningApp(pid: 3, id: "other", name: "Other", started: 3)
        let stale = MixProcess(objectID: 1, pid: 10, bundleID: nil, ancestors: [3], isPlaying: true, started: 2)
            .remembering(known, owners: [reused])
        XCTAssertNil(stale.owner(in: [reused], byPID: [3: reused]))
        XCTAssertTrue(groupMixProcesses([stale], apps: [reused], ownPID: 99).flatMap(\.processIDs).isEmpty)

        let other = MixProcess(objectID: 1, pid: 10, bundleID: nil, ancestors: [], isPlaying: false, started: 4)
            .remembering(known, owners: [owner])
        XCTAssertNil(other.bundleID)
        XCTAssertNil(other.rememberedOwner)
    }

    func testCancelledBuildCannotStartIO() throws {
        let token = MixerBuildCancellation()
        var starts = 0
        try token.start { starts += 1 }
        token.cancel()
        XCTAssertTrue(token.isCancelled)
        XCTAssertThrowsError(try token.start { starts += 1 }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertEqual(starts, 1)
    }

    func testEmptyTapRetryPreservesEveryLiveTap() throws {
        let plan = MixTapPlan(apps: [.init(id: "closed", processes: []), .init(id: "music", processes: [7])])
        var attempts: [MixTapPlan] = []
        let (built, droppedEmptyTaps) = try plan.buildWithoutEmptyTapsOnFailure { attempt in
            attempts.append(attempt)
            if attempt == plan { throw TapChain.BuildError.mixLayout }
            return attempt
        }
        XCTAssertTrue(droppedEmptyTaps)
        XCTAssertEqual(attempts, [plan, plan.withoutEmptyTaps])
        XCTAssertEqual(built.apps, [.init(id: "music", processes: [7])])
        XCTAssertThrowsError(try plan.buildWithoutEmptyTapsOnFailure { _ in throw CancellationError() })
    }

    func testOnlyFreshActiveIOCanConfirmAHandOver() throws {
        let mixer = try XCTUnwrap(whoprrr_mixer_create(nil, 0, 0, 4, true))
        defer { whoprrr_mixer_destroy(mixer) }
        whoprrr_mixer_note_render(mixer, 5, false, true)
        XCTAssertEqual(whoprrr_mixer_first_render(mixer), 0)
        XCTAssertEqual(whoprrr_mixer_last_render(mixer, true, true), 0)
        whoprrr_mixer_note_render(mixer, 10, true, true)
        XCTAssertEqual(whoprrr_mixer_first_render(mixer), 10)
        XCTAssertEqual(whoprrr_mixer_last_render(mixer, true, true), 10)
        XCTAssertTrue(MixerIOHealth.fresh(10, now: 20))
        XCTAssertFalse(MixerIOHealth.fresh(10, now: 400_000_000))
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
