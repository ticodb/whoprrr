import Foundation
import XCTest
@testable import AudioCore

final class SoundRecoveryTests: XCTestCase {
    func testLegacyJobKeepsTheSameExecutableAcrossAppUpdates() throws {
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
        XCTAssertEqual(manifest["Label"] as? String, "gg.tico.whopper.qa.sound.sound-recovery-v1")
        XCTAssertEqual(manifest["ProgramArguments"] as? [String],
                       [helper.path, "sound-recovery-agent", "gg.tico.whopper.qa.sound"])
        XCTAssertEqual(manifest["AssociatedBundleIdentifiers"] as? [String], ["gg.tico.whopper.qa.sound"])
        XCTAssertEqual(manifest["RunAtLoad"] as? Bool, true)
        XCTAssertNil(manifest["KeepAlive"])
        XCTAssertNil(manifest["BundleProgram"])

        try Data("updated signature".utf8).write(to: bundled)
        try job.install(from: bundled)
        XCTAssertEqual(try Data(contentsOf: helper), original)
        XCTAssertTrue(files.isExecutableFile(atPath: helper.path))
        XCTAssertEqual(try Data(contentsOf: job.plist), plist)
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
        XCTAssertFalse(lease.isLive(boot: "current", now: 200, ownerAlive: true))
    }
}
