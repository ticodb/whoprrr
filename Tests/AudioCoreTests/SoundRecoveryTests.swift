import Foundation
import XCTest
@testable import AudioCore

final class SoundRecoveryTests: XCTestCase {
    func testLateAcknowledgementSucceedsAfterOneKickstart() {
        let start = DispatchTime(uptimeNanoseconds: 10_000_000_000)
        var time = start
        var kickstarts: [DispatchTime] = []

        XCTAssertTrue(SoundRecovery.waitForAcknowledgement(
            now: { time },
            sleepUntil: { time = $0 },
            acknowledged: { time >= start + .milliseconds(2_200) },
            kickstartAgain: { _ in kickstarts.append(time) }
        ))
        XCTAssertEqual(time, start + .milliseconds(2_200))
        XCTAssertEqual(kickstarts, [start + .milliseconds(750)])
    }

    func testMissingAcknowledgementTimesOutWithoutAnotherBootstrap() {
        let start = DispatchTime(uptimeNanoseconds: 10_000_000_000)
        var time = start

        XCTAssertFalse(SoundRecovery.waitForAcknowledgement(
            now: { time },
            sleepUntil: { time = $0 },
            acknowledged: { false },
            kickstartAgain: nil
        ))
        XCTAssertEqual(time, start + .seconds(3))
    }

    func testPromptAcknowledgementSkipsKickstartAndSleep() {
        let time = DispatchTime(uptimeNanoseconds: 10_000_000_000)

        XCTAssertTrue(SoundRecovery.waitForAcknowledgement(
            now: { time },
            sleepUntil: { _ in XCTFail("An acknowledged lease should not wait") },
            acknowledged: { true },
            kickstartAgain: { _ in XCTFail("An acknowledged lease should not restart the helper") }
        ))
    }

    func testWakeAfterDeadlineCannotAcceptLateAcknowledgement() {
        let start = DispatchTime(uptimeNanoseconds: 10_000_000_000)
        var time = start

        XCTAssertFalse(SoundRecovery.waitForAcknowledgement(
            now: { time },
            sleepUntil: { _ in time = start + .milliseconds(3_001) },
            acknowledged: { time > start },
            kickstartAgain: { _ in XCTFail("The kickstart cannot run after the deadline") }
        ))
    }

    func testJobKeepsTheSameExecutableAcrossAppUpdates() throws {
        let files = FileManager.default
        let scratch = ProcessInfo.processInfo.environment["WHOPRRR_TEST_SCRATCH"].map { URL(fileURLWithPath: $0) }
            ?? files.temporaryDirectory
        let location = scratch.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: location, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: location) }

        let helper = location.appendingPathComponent("Installed Guard/WhoprrrSoundGuard")
        let bundled = location.appendingPathComponent("Bundled Guard")
        let job = SoundRecovery.Job(bundleID: "gg.tico.whopper.qa.sound", helper: helper,
                                    launchAgents: location.appendingPathComponent("LaunchAgents"))
        let original = Data("first signature".utf8)
        try original.write(to: bundled)
        try files.setAttributes([.posixPermissions: 0o755], ofItemAtPath: bundled.path)
        try job.install(from: bundled)
        let plist = try Data(contentsOf: job.plist)
        let manifest = try XCTUnwrap(PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])
        XCTAssertEqual(manifest["Label"] as? String, "gg.tico.whopper.qa.sound.sound-recovery-v4")
        XCTAssertEqual(manifest["ProgramArguments"] as? [String],
                       [helper.path, "sound-recovery-agent-v4", "gg.tico.whopper.qa.sound", job.powerSettings.path])
        XCTAssertEqual(manifest["AssociatedBundleIdentifiers"] as? [String], ["gg.tico.whopper.qa.sound"])
        XCTAssertEqual(manifest["RunAtLoad"] as? Bool, true)
        XCTAssertNil(manifest["KeepAlive"])
        XCTAssertNil(manifest["BundleProgram"])
        let directory = try files.attributesOfItem(atPath: helper.deletingLastPathComponent().path)
        let executable = try files.attributesOfItem(atPath: helper.path)
        XCTAssertEqual(directory[.posixPermissions] as? Int, 0o711)
        XCTAssertEqual(executable[.posixPermissions] as? Int, 0o755)

        try Data("updated signature".utf8).write(to: bundled)
        try job.install(from: bundled)
        XCTAssertEqual(try Data(contentsOf: helper), original)
        XCTAssertTrue(files.isExecutableFile(atPath: helper.path))
        XCTAssertEqual(try Data(contentsOf: job.plist), plist)

        try files.setAttributes([.posixPermissions: 0o777], ofItemAtPath: helper.deletingLastPathComponent().path)
        XCTAssertThrowsError(try job.install(from: bundled))
    }

    func testV3FilesAreRemovedOnlyAfterTheJobIsUnloaded() throws {
        let files = FileManager.default
        let scratch = ProcessInfo.processInfo.environment["WHOPRRR_TEST_SCRATCH"].map { URL(fileURLWithPath: $0) }
            ?? files.temporaryDirectory
        let location = scratch.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: location, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: location) }
        let id = "gg.tico.whopper.qa.sound"
        let oldLabel = id + ".sound-recovery-v3"
        let oldHelper = location.appendingPathComponent("old guard")
        let oldPlist = location.appendingPathComponent(oldLabel + ".plist")
        let job = SoundRecovery.Job(bundleID: id, helper: location.appendingPathComponent("new guard"),
                                    launchAgents: location)
        try Data().write(to: oldHelper)
        try Data().write(to: oldPlist)
        XCTAssertThrowsError(try job.retire(version: "v3", domain: "gui/test", helper: oldHelper) { verb, _ in
            verb == "print" ? 0 : 1
        })
        XCTAssertTrue(files.fileExists(atPath: oldHelper.path))
        XCTAssertTrue(files.fileExists(atPath: oldPlist.path))

        var commands: [String] = []
        try job.retire(version: "v3", domain: "gui/test", helper: oldHelper) { verb, target in
            XCTAssertEqual(target, "gui/test/" + oldLabel)
            commands.append(verb)
            return 0
        }
        XCTAssertEqual(commands, ["print", "bootout"])
        XCTAssertFalse(files.fileExists(atPath: oldHelper.path))
        XCTAssertFalse(files.fileExists(atPath: oldPlist.path))
        try job.retire(version: "v3", domain: "gui/test", helper: oldHelper) { _, _ in 1 }
    }

    func testCurrentBootLeaseExpiresAndDeadOwnerIsStaleImmediately() {
        let lease = SoundRecovery.Lease(pid: 10, session: UUID(), output: "speakers", renderedAt: 20_000_000_000,
                                        boot: "current")
        XCTAssertTrue(lease.isLive(boot: "current", now: 22_499_999_999, ownerAlive: true))
        XCTAssertFalse(lease.isLive(boot: "current", now: 22_500_000_000, ownerAlive: true))
        XCTAssertFalse(lease.isLive(boot: "current", now: 19_999_999_999, ownerAlive: true))
        XCTAssertFalse(lease.isLive(boot: "current", now: 20_000_000_000, ownerAlive: false))
        XCTAssertFalse(lease.isLive(boot: "new boot", now: 20_000_000_000, ownerAlive: true))
    }

    func testBuild266LeaseDecodesAndCanBeRecoveredAtLogin() throws {
        let session = UUID()
        let oldLease: [String: Any] = ["pid": 42, "session": session.uuidString, "output": "speakers", "renderedAt": 100]
        let data = try PropertyListSerialization.data(fromPropertyList: oldLease, format: .binary, options: 0)
        let lease = try PropertyListDecoder().decode(SoundRecovery.Lease.self, from: data)
        XCTAssertEqual(lease.session, session)
        XCTAssertEqual(lease.output, "speakers")
        XCTAssertNil(lease.levelFloor)
        XCTAssertNil(lease.appPath)
        XCTAssertNil(lease.originalVolume)
        XCTAssertFalse(lease.isLive(boot: "current", now: 200, ownerAlive: true))
    }

    func testFloorUsesLiveAppsAndKeepsMuteSeparateFromZeroVolume() {
        var mix = MixSettings()
        mix.set("radio", volume: 0.35, muted: false, name: "Radio")
        mix.set("music", volume: 0.42, muted: false, name: "Music")
        mix.set("browser", volume: 0.08, muted: true, name: "Browser")
        mix.set("player", volume: 0, muted: false, name: "Player")
        let radio = MixApp(id: "radio", name: "Radio", isPlaying: true)
        let music = MixApp(id: "music", name: "Music", isPlaying: false)
        let browser = MixApp(id: "browser", name: "Browser", isPlaying: false)
        let player = MixApp(id: "player", name: "Player", isPlaying: true)
        XCTAssertEqual(SoundRecovery.LevelFloor(mix: mix, apps: []), .unity)
        XCTAssertEqual(SoundRecovery.LevelFloor(mix: mix, apps: [radio, music]), .init(gain: 0.35, muted: false))
        XCTAssertEqual(SoundRecovery.LevelFloor(mix: mix, apps: [radio, music, browser]), .init(gain: 0, muted: true))
        XCTAssertEqual(SoundRecovery.LevelFloor(mix: mix, apps: [player]), .init(gain: 0, muted: false))
    }

    func testHandBackRequiresHardwareControlForTheLeaseFloor() {
        let noControls = SoundHardwareVolume.Snapshot(levels: [:], mutes: [:])
        let muteOnly = SoundHardwareVolume.Snapshot(levels: [:], mutes: [0: 0])
        let volumeOnly = SoundHardwareVolume.Snapshot(levels: [0: 0.5], mutes: [:])
        let reduced = SoundRecovery.LevelFloor(gain: 0.08, muted: false)
        let muted = SoundRecovery.LevelFloor(gain: 0.08, muted: true)

        XCTAssertFalse(noControls.canLimit(to: reduced))
        XCTAssertFalse(noControls.canLimit(to: .unity))
        XCTAssertFalse(muteOnly.canLimit(to: reduced))
        XCTAssertTrue(muteOnly.canLimit(to: muted))
        XCTAssertTrue(volumeOnly.canLimit(to: reduced))
        XCTAssertFalse(volumeOnly.canLimit(to: muted))
    }

    func testRecoveryLeasePreservesChannelLevelsAndMuteForRestoration() throws {
        let snapshot = SoundHardwareVolume.Snapshot(levels: [1: 0.6, 2: 0.4], mutes: [1: 1, 2: 0])
        let lease = SoundRecovery.Lease(pid: 42, session: UUID(), output: "speakers", renderedAt: 100, boot: "current",
                                        levelFloor: .init(gain: 0, muted: true), appPath: "/Whoprrr.app",
                                        originalVolume: .init(output: "fallback-speakers", controls: snapshot))
        let encoded = try PropertyListEncoder().encode(lease)
        let decoded = try PropertyListDecoder().decode(SoundRecovery.Lease.self, from: encoded)
        XCTAssertEqual(decoded, lease)
        XCTAssertEqual(decoded.originalVolume?.controls.volume, 0.6)
        XCTAssertTrue(snapshot.changes(for: .init(gain: 0, muted: true)))
        XCTAssertTrue(snapshot.changes(for: .init(gain: 0.2, muted: false)))
        XCTAssertFalse(snapshot.changes(for: .unity))
        XCTAssertFalse(SoundHardwareVolume.Snapshot(levels: [:], mutes: [:]).changes(for: .init(gain: 0, muted: true)))
    }
}
