import Foundation
import XCTest
@testable import AudioCore

final class SoundRecoveryTests: XCTestCase {
    func testCommittedQuitSurvivesBlockedQueueAndRestoresAfterInterruptedSwitch() throws {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            for ext in ["lease", "quit", "lock"] { try? FileManager.default.removeItem(at: location.appendingPathExtension(ext)) }
        }
        let gate = SoundRecovery.QuitGate()
        let saved = SoundRecovery.OriginalVolume(output: "speakers", controls: .init(levels: [1: 0.75], mutes: [1: 0]))
        let lease = SoundRecovery.Lease(pid: getpid(), session: UUID(), output: "headphones", renderedAt: 0,
                                        boot: "boot", levelFloor: .init(gain: 0, muted: true), originalVolume: saved, version: 6)
        try gate.publish(lease, at: location)
        XCTAssertFalse(SoundRecovery.quitting(lease, at: location))
        let queue = DispatchQueue(label: "test.quit")
        queue.suspend()
        defer { queue.resume() }
        let id = try XCTUnwrap(gate.begin(at: location, boot: "boot"))
        XCTAssertFalse(OutputEQEngine.waitForQuit(on: queue, until: .now() + .milliseconds(10), stop: {}))
        XCTAssertTrue(SoundRecovery.quitting(lease, at: location))
        XCTAssertThrowsError(try gate.publish(lease, at: location))
        XCTAssertFalse(SoundRecovery.finishQuit(at: location, session: id, switchOutput: { _ in false },
                                                restore: { _ in XCTFail("Still on Sound"); return true }))
        var events: [String] = []
        for succeeds in [false, true] {
            XCTAssertEqual(SoundRecovery.finishQuit(at: location, session: id, switchOutput: {
                events.append($0); return true
            }, restore: {
                XCTAssertEqual($0, saved)
                events.append($0.output)
                return succeeds
            }), succeeds)
        }
        XCTAssertEqual(events, ["headphones", "speakers", "headphones", "speakers"])
        XCTAssertFalse(SoundRecovery.quitting(lease, at: location))
        XCTAssertFalse(FileManager.default.fileExists(atPath: location.appendingPathExtension("lease").path))
    }

    func testPreviousQuitCannotSuppressCrashRecoveryOrSwitchANewerSession() throws {
        let location = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            for ext in ["lease", "quit", "lock"] { try? FileManager.default.removeItem(at: location.appendingPathExtension(ext)) }
        }
        let first = SoundRecovery.QuitGate()
        let old = SoundRecovery.Lease(pid: getpid(), session: UUID(), output: "speakers", renderedAt: 0, boot: "boot")
        try first.publish(old, at: location)
        XCTAssertEqual(try first.begin(at: location, boot: "boot"), old.session)
        let next = SoundRecovery.Lease(pid: getpid(), session: UUID(), output: "speakers", renderedAt: 0, boot: "boot")
        try SoundRecovery.QuitGate().publish(next, at: location)
        XCTAssertFalse(SoundRecovery.quitting(next, at: location))
        XCTAssertFalse(SoundRecovery.finishQuit(at: location, session: old.session, switchOutput: {
            _ in XCTFail("Stale quit"); return true
        }))
        XCTAssertTrue(OutputEQEngine.waitForQuit(on: .global(), until: .now() + .seconds(5), stop: {}))
    }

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
        XCTAssertEqual(manifest["Label"] as? String, "gg.tico.whopper.qa.sound.sound-recovery-v6")
        XCTAssertEqual(manifest["ProgramArguments"] as? [String],
                       [helper.path, "sound-recovery-agent-v6", "gg.tico.whopper.qa.sound", job.powerSettings.path])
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

    func testV5FilesAreRemovedOnlyAfterTheJobIsUnloaded() throws {
        let files = FileManager.default
        let scratch = ProcessInfo.processInfo.environment["WHOPRRR_TEST_SCRATCH"].map { URL(fileURLWithPath: $0) }
            ?? files.temporaryDirectory
        let location = scratch.appendingPathComponent(UUID().uuidString)
        try files.createDirectory(at: location, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: location) }
        let id = "gg.tico.whopper.qa.sound"
        let oldLabel = id + ".sound-recovery-v5"
        let oldHelper = location.appendingPathComponent("old guard")
        let oldPlist = location.appendingPathComponent(oldLabel + ".plist")
        let job = SoundRecovery.Job(bundleID: id, helper: location.appendingPathComponent("new guard"),
                                    launchAgents: location)
        try Data().write(to: oldHelper)
        try Data().write(to: oldPlist)
        XCTAssertThrowsError(try job.retire(version: "v5", domain: "gui/test", helper: oldHelper) { verb, _ in
            verb == "print" ? 0 : 1
        })
        XCTAssertTrue(files.fileExists(atPath: oldHelper.path))
        XCTAssertTrue(files.fileExists(atPath: oldPlist.path))

        var commands: [String] = []
        try job.retire(version: "v5", domain: "gui/test", helper: oldHelper) { verb, target in
            XCTAssertEqual(target, "gui/test/" + oldLabel)
            commands.append(verb)
            return 0
        }
        XCTAssertEqual(commands, ["print", "bootout"])
        XCTAssertFalse(files.fileExists(atPath: oldHelper.path))
        XCTAssertFalse(files.fileExists(atPath: oldPlist.path))
        try job.retire(version: "v5", domain: "gui/test", helper: oldHelper) { _, _ in 1 }
    }

    func testOneMinuteOfCallbacksWritesOnlyTheInitialLease() throws {
        let session = UUID()
        let writer = try SoundRecovery.LeaseWriter(heartbeat: .init(session: session), output: "speakers",
                                                   boot: "current", appPath: "/Whoprrr.app")
        var saved: SoundRecovery.Lease?
        var writes = 0
        for tick in 0...120 {
            let time = 10_000_000_000 + UInt64(tick) * 500_000_000
            try writer.refresh(floor: .unity, renderedAt: time, now: time, previous: saved) { lease in
                writes += 1
                let data = try PropertyListEncoder().encode(lease)
                saved = try PropertyListDecoder().decode(SoundRecovery.Lease.self, from: data)
            }
        }
        XCTAssertEqual(writes, 1)
        let lease = try XCTUnwrap(saved)
        let reader = try SoundRecovery.Heartbeat(session: session)
        XCTAssertEqual(reader.timestamp, 70_000_000_000)
        XCTAssertTrue(lease.isLive(boot: "current", now: 70_000_000_000, ownerAlive: lease.ownerAlive(boot: "current"),
                                   heartbeat: reader.timestamp))
        XCTAssertEqual(try SoundRecovery.Heartbeat(session: UUID()).timestamp, 0)
    }

    func testFloorAndOutputChangesKeepSavedVolumeAndRetryBeforePublishing() throws {
        let heartbeat = try SoundRecovery.Heartbeat(session: UUID())
        let writer = SoundRecovery.LeaseWriter(heartbeat: heartbeat, output: "speakers", boot: "current", appPath: "/app")
        let original = SoundRecovery.OriginalVolume(output: "speakers", controls: .init(levels: [1: 0.5], mutes: [:]))
        var saved = SoundRecovery.Lease(pid: getpid(), session: heartbeat.session, output: "headphones", renderedAt: 0,
                                        boot: "current", levelFloor: .unity, appPath: "/app", originalVolume: original, version: 6)
        try writer.refresh(floor: .unity, renderedAt: 10, now: 10, previous: saved) { saved = $0 }
        XCTAssertEqual(saved.output, "speakers")
        let reduced = SoundRecovery.LevelFloor(gain: 0.1, muted: true)
        XCTAssertThrowsError(try writer.refresh(floor: reduced, renderedAt: 20, now: 20, previous: saved) { _ in
            throw CocoaError(.fileWriteOutOfSpace)
        })
        XCTAssertEqual(heartbeat.timestamp, 10)
        try writer.refresh(floor: reduced, renderedAt: 30, now: 30, previous: saved) { saved = $0 }
        XCTAssertEqual(saved.levelFloor, reduced)
        XCTAssertEqual(saved.originalVolume, original)
        XCTAssertEqual(heartbeat.timestamp, 30)
        try writer.refresh(floor: reduced, renderedAt: 40, now: 40, previous: saved) { _ in XCTFail("Duplicate write") }
        XCTAssertThrowsError(try writer.refresh(floor: reduced, renderedAt: 40, now: 2_500_000_040, previous: saved) { _ in
            XCTFail("Stale callback")
        })
        let muted = SoundRecovery.LevelFloor(gain: 0, muted: true)
        XCTAssertThrowsError(try writer.refresh(floor: muted, renderedAt: 40, now: 2_500_000_040,
                                                previous: saved) { saved = $0 })
        XCTAssertEqual(saved.levelFloor, muted)
        XCTAssertEqual(heartbeat.timestamp, 40)
    }

    func testDeadOwnerExpiresEvenWithFreshHeartbeat() throws {
        // Use a reaped child so this exercises the same PID probe as the guard.
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        try child.run()
        let lease = SoundRecovery.Lease(pid: child.processIdentifier, session: UUID(), output: "speakers",
                                        renderedAt: 0, boot: "current", version: 6)
        child.waitUntilExit()
        XCTAssertGreaterThan(lease.pid, 1)
        XCTAssertFalse(lease.isLive(boot: "current", now: 100, ownerAlive: lease.ownerAlive(boot: "current"), heartbeat: 100))
    }

    func testV6RequiresFreshCallbackFromThisBoot() {
        let lease = SoundRecovery.Lease(pid: 10, session: UUID(), output: "speakers", renderedAt: 0,
                                        boot: "current", version: 6)
        let last: UInt64 = 20_000_000_000
        XCTAssertTrue(lease.isLive(boot: "current", now: last + 2_499_999_999, ownerAlive: true, heartbeat: last))
        XCTAssertFalse(lease.isLive(boot: "current", now: last + 2_500_000_000, ownerAlive: true, heartbeat: last))
        XCTAssertFalse(lease.isLive(boot: "current", now: last - 1, ownerAlive: true, heartbeat: last))
        XCTAssertFalse(lease.isLive(boot: "current", now: last, ownerAlive: true))
        XCTAssertFalse(lease.isLive(boot: "new", now: last, ownerAlive: true, heartbeat: last))
    }

    func testV4ReadsAnExpiredLeaseWithTheV6Floor() throws {
        let heartbeat = try SoundRecovery.Heartbeat(session: UUID())
        let writer = SoundRecovery.LeaseWriter(heartbeat: heartbeat, output: "speakers", boot: "current", appPath: "/app")
        let floor = SoundRecovery.LevelFloor(gain: 0.08, muted: true)
        var plist = Data()
        try writer.refresh(floor: floor, renderedAt: 100, now: 100, previous: nil) { lease in
            plist = try PropertyListEncoder().encode(lease)
        }
        // Remove the key ignored by the v4 decoder.
        var fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: plist, format: nil) as? [String: Any])
        XCTAssertEqual(fields.removeValue(forKey: "version") as? Int, 6)
        let data = try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
        let legacy = try PropertyListDecoder().decode(SoundRecovery.Lease.self, from: data)
        XCTAssertEqual(legacy.levelFloor, floor)
        XCTAssertEqual(legacy.output, "speakers")
        XCTAssertEqual(legacy.renderedAt, 0)
        XCTAssertFalse(legacy.isLive(boot: "current", now: 100, ownerAlive: true, heartbeat: 100))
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

    func testFloorIncludesSavedAppsEvenWhenTheProcessSnapshotIsEmpty() {
        var mix = MixSettings()
        XCTAssertEqual(SoundRecovery.LevelFloor(mix: mix), .unity)
        mix.set("radio", volume: 0.35, muted: false, name: "Radio")
        mix.set("music", volume: 0.42, muted: false, name: "Music")
        XCTAssertEqual(SoundRecovery.LevelFloor(mix: mix), .init(gain: 0.35, muted: false))
        mix.set("browser", volume: 0.08, muted: true, name: "Browser")
        XCTAssertEqual(SoundRecovery.LevelFloor(mix: mix), .init(gain: 0, muted: true))
    }

    func testNoAutomaticFallbackWithoutConfirmedProtection() {
        var lease = SoundRecovery.Lease(pid: 42, session: UUID(), output: "speakers", renderedAt: 0, boot: "boot")
        let controls = SoundHardwareVolume.Snapshot(levels: [0: 0.6], mutes: [0: 0])
        let reduced = SoundRecovery.LevelFloor(gain: 0.25, muted: false)
        for floor in [SoundRecovery.LevelFloor(gain: 0, muted: true), .init(gain: 0, muted: false)] {
            XCTAssertFalse(lease.protect(output: "speakers", floor: floor, observed: controls,
                                         persist: { _ in XCTFail() }, limit: { _ in XCTFail(); return true }))
        }
        XCTAssertTrue(lease.protect(output: "speakers", floor: .unity, observed: nil,
                                    persist: { _ in XCTFail() }, limit: { _ in XCTFail(); return false }))
        XCTAssertFalse(lease.protect(output: "speakers", floor: reduced, observed: nil,
                                     persist: { _ in XCTFail() }, limit: { _ in XCTFail(); return true }))
        XCTAssertFalse(lease.protect(output: "speakers", floor: reduced, observed: controls,
                                     persist: { _ in throw CocoaError(.fileWriteOutOfSpace) },
                                     limit: { _ in XCTFail(); return true }))
        XCTAssertNil(lease.originalVolume)
    }

    func testFailedReadbackAndRelaunchKeepOneOriginalUntilCovered() throws {
        var lease = SoundRecovery.Lease(pid: 42, session: UUID(), output: "speakers", renderedAt: 0, boot: "boot")
        let controls = SoundHardwareVolume.Snapshot(levels: [0: 0.6], mutes: [:])
        let reduced = SoundRecovery.LevelFloor(gain: 0.25, muted: false)
        var data = Data()
        XCTAssertFalse(lease.protect(output: "speakers", floor: reduced, observed: controls,
                                     persist: { data = try PropertyListEncoder().encode($0) },
                                     limit: { _ in XCTAssertFalse(data.isEmpty); return false }))
        var next = try PropertyListDecoder().decode(SoundRecovery.Lease.self, from: data)
        XCTAssertFalse(next.protect(output: "other", floor: reduced, observed: controls,
                                    persist: { _ in XCTFail() }, limit: { _ in XCTFail(); return true }))
        XCTAssertTrue(next.protect(output: "speakers", floor: reduced, observed: .init(levels: [0: 0.15], mutes: [:]),
                                   persist: { _ in XCTFail() }, limit: { $0 == controls }))
        XCTAssertFalse(next.restore(output: "other", apply: { _ in XCTFail(); return true }, persist: { _ in XCTFail() }))
        XCTAssertFalse(next.restore(output: "speakers", apply: { _ in false }, persist: { _ in XCTFail() }))
        XCTAssertTrue(next.restore(output: "speakers", apply: { $0 == controls },
                                   persist: { data = try PropertyListEncoder().encode($0) }))
        var restored = try PropertyListDecoder().decode(SoundRecovery.Lease.self, from: data)
        XCTAssertFalse(restored.restore(output: "speakers", apply: { _ in XCTFail(); return true }, persist: { _ in XCTFail() }))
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
        XCTAssertFalse(muteOnly.canLimit(to: muted))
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
