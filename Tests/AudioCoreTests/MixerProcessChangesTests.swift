import Foundation
import XCTest
@testable import AudioCore

final class MixerProcessChangesTests: XCTestCase {
    func testConfirmedExitKeepsOtherDedicatedMembersAndLogsOnce() throws {
        let before = snapshot([1: process(1, "browser"), 2: process(2, "browser"), 3: process(3, "music")])
        let after = snapshot([2: process(2, "browser"), 3: process(3, "music")])
        let applied = plan("browser", [1, 2], "music", [3])
        let desired = plan("browser", [2], "music", [3])
        var changes = MixerProcessChanges()
        changes.observe(before)
        changes.didReconcile()
        changes.observe(after)

        func retain() -> MixerRetainedRoute? {
            project(applied, before: before, after: after, desired: desired, mix: adjusted("browser"),
                    handled: changes.handled, exited: [1])
        }

        let first = try XCTUnwrap(retain())
        XCTAssertEqual(first.stale, [1])
        XCTAssertEqual(first.exits, ["browser": 1])
        XCTAssertTrue(first.joins.isEmpty)
        changes.didReconcile()
        let next = try XCTUnwrap(retain())
        XCTAssertEqual(next.stale, [1])
        XCTAssertTrue(next.exits.isEmpty)
    }

    func testLastHelperCanLeaveAnAdjustedAppWithoutDroppingItsSlot() throws {
        let before = snapshot([1: process(1, "browser"), 2: process(2, "music")])
        let after = snapshot([2: process(2, "music")])
        let applied = plan("browser", [1], "music", [2])
        let retained = try XCTUnwrap(project(applied, before: before, after: after, desired: plan("music", [2]),
                                             mix: adjusted("browser"), exited: [1]))
        XCTAssertEqual(retained.stale, [1])
        XCTAssertEqual(retained.exits, ["browser": 1])
    }

    func testFailedLookupAndLivePIDAreNeverAnExit() {
        let before = snapshot([1: process(1, "browser")])
        let applied = plan("browser", [1])
        XCTAssertNil(project(applied, before: before, after: snapshot([:], unread: [1]), desired: plan(),
                             mix: adjusted("browser"), exited: [1]))
        XCTAssertNil(project(applied, before: before, after: snapshot([:]), desired: plan(), mix: adjusted("browser")))
        XCTAssertNil(project(applied, before: snapshot([:], unread: [1]), after: snapshot([:]), desired: plan(),
                             mix: adjusted("browser"), exited: [1]))
        let next = route(plan())
        XCTAssertEqual(next.rebuildReason(after: route(applied), restart: false, retry: false, layoutFailed: false),
                       "audio processes changed")
    }

    func testUnresolvedAdjustedClientRemainsProtectedWhileStillListed() {
        let before = snapshot([1: process(1, "browser")])
        let mix = adjusted("browser")
        var changes = MixerProcessChanges()
        changes.observe(before)
        changes.didReconcile()
        changes.observe(snapshot([:], unread: [1]))

        func unresolved(bypassed: Set<UInt32> = []) -> Set<UInt32> {
            changes.unresolvedAdjusted(in: plan(), mix: mix, applied: before.identities, held: [1],
                                       bypassed: bypassed)
        }

        XCTAssertEqual(unresolved(), [1])
        changes.observe(nil)
        XCTAssertEqual(unresolved(), [1])
        XCTAssertTrue(unresolved(bypassed: [1]).isEmpty)
        changes.observe(snapshot([:]))
        XCTAssertTrue(unresolved().isEmpty)
        changes.observe(snapshot([1: process(2, "player")]))
        XCTAssertTrue(unresolved().isEmpty)
    }

    func testReuseIsDetectedAcrossMissingReadsAndReconcileDebounce() {
        let previous = process(10, "browser")
        let before = snapshot([1: previous])
        var changes = MixerProcessChanges()
        changes.observe(before)
        changes.didReconcile()
        changes.observe(nil)
        changes.observe(snapshot([:], unread: [1]))
        changes.observe(snapshot([1: process(20, "player")]))
        changes.observe(before)
        XCTAssertEqual(changes.reassignments(from: before.identities, stale: []), [1])
        changes.didReconcile()
        XCTAssertTrue(changes.reassignments(from: before.identities, stale: []).isEmpty)
    }

    func testOwnershipAndProcessGenerationChangesInvalidateCoverage() {
        let original = process(10, "browser")
        let before = snapshot([1: original])
        let applied = plan("browser", [1])
        for replacement in [process(10, "player"), process(10, "browser", started: 2),
                            process(10, "browser", ownerPID: 200), process(20, "browser")] {
            let after = snapshot([1: replacement])
            let desired = plan(replacement.owner!, [1])
            var changes = MixerProcessChanges()
            changes.observe(after)
            let mix = adjusted(replacement.owner!)
            let reassigned = changes.reassignments(from: before.identities, stale: [])
            XCTAssertEqual(reassigned, [1])
            XCTAssertNil(project(applied, before: before, after: after, desired: desired, mix: mix, exited: [10]))
            XCTAssertEqual(route(applied).unprotected(desired, routedApps: ["browser"], fallback: nil,
                                                      mix: mix, reassigned: reassigned), desired)
            let fallback = MixerFallback(plan: desired, mix: mix)
            XCTAssertEqual(route(applied).unprotected(desired, routedApps: [], fallback: fallback,
                                                      mix: mix, reassigned: reassigned), desired)
        }
    }

    func testAStaleObjectIDReappearingWithoutPIDIsReuse() {
        var changes = MixerProcessChanges()
        changes.observe(snapshot([:], unread: [1]))
        XCTAssertEqual(changes.reassignments(from: [:], stale: [1]), [1])
    }

    func testUnityJoinStaysSharedEvenWhenThereAreNoDedicatedLanes() throws {
        let saved = Data(#"{"player":{"volume":1,"muted":false,"name":"Player"}}"#.utf8)
        let unity = try JSONDecoder().decode(MixSettings.self, from: saved)
        let retained = try XCTUnwrap(project(plan(), before: snapshot([:]), after: snapshot([1: process(1, "player")]),
                                             desired: plan("player", [1]), mix: unity))
        XCTAssertEqual(retained.joins, ["player"])
        XCTAssertTrue(retained.stale.isEmpty)
    }

    func testNewUnityHelperCanStaySharedBesideItsOldDedicatedLane() throws {
        let before = snapshot([1: process(1, "browser")])
        let after = snapshot([1: process(1, "browser"), 2: process(2, "browser")])
        let retained = try XCTUnwrap(project(plan("browser", [1]), before: before, after: after,
                                             desired: plan("browser", [1, 2])))
        XCTAssertEqual(retained.joins, ["browser"])
        XCTAssertTrue(retained.stale.isEmpty)
    }

    func testUnitySharedExitLeavesNoStaleSlot() throws {
        let retained = try XCTUnwrap(project(plan(), before: snapshot([1: process(1, "player")]), after: snapshot([:]),
                                             desired: plan(), exited: [1]))
        XCTAssertEqual(retained.exits, ["player": 1])
        XCTAssertTrue(retained.stale.isEmpty)
    }

    func testTurnedDownHelperUsesProtectedPathEvenBelowFloatRounding() {
        let before = snapshot([1: process(1, "browser")])
        let after = snapshot([1: process(1, "browser"), 2: process(2, "browser")])
        let applied = plan("browser", [1])
        let desired = plan("browser", [1, 2])
        for volume in [0.08, 1.0.nextDown] {
            let mix = adjusted("browser", volume: volume)
            XCTAssertNil(project(applied, before: before, after: after, desired: desired, mix: mix))
            XCTAssertEqual(route(applied).unprotected(desired, routedApps: ["browser"], fallback: nil, mix: mix), desired)
        }
    }

    func testMutedRelaunchStillNeedsDedicatedCoverageAfterExit() {
        let before = snapshot([1: process(1, "browser")])
        let after = snapshot([2: process(2, "browser")])
        let applied = plan("browser", [1])
        let desired = plan("browser", [2])
        let mix = adjusted("browser", volume: 1, muted: true)
        XCTAssertNil(project(applied, before: before, after: after, desired: desired, mix: mix, exited: [1]))
        XCTAssertEqual(route(applied).unprotected(desired, routedApps: ["browser"], fallback: nil, mix: mix), desired)
    }

    func testExitAndJoinCanShareOneRefresh() throws {
        let before = snapshot([1: process(1, "browser"), 2: process(2, "music")])
        let after = snapshot([2: process(2, "music"), 3: process(3, "player")])
        let applied = plan("browser", [1], "music", [2])
        let desired = plan("music", [2], "player", [3])
        let retained = try XCTUnwrap(project(applied, before: before, after: after, desired: desired,
                                             mix: adjusted("browser"), exited: [1]))
        XCTAssertEqual(retained.stale, [1])
        XCTAssertEqual(retained.exits, ["browser": 1])
        XCTAssertEqual(retained.joins, ["player"])
        XCTAssertNil(project(applied, before: before, after: after, desired: desired,
                             mix: adjusted("player"), exited: [1]))
    }

    func testStaleSlotsRespectCountAndIdleLimits() throws {
        let limit = UInt32(MixerRetainedRoute.staleLimit)
        let ids = Array(1...limit)
        let before = snapshot(Dictionary(uniqueKeysWithValues: ids.map { ($0, process(Int32($0), "browser")) }))
        let applied = plan("browser", ids)
        let exited = Set(ids.map(Int32.init))
        XCTAssertEqual(try XCTUnwrap(project(applied, before: before, after: snapshot([:]), desired: plan(),
                                             exited: exited)).stale.count, Int(limit))
        XCTAssertNil(project(applied, before: before, after: snapshot([:], idle: true), desired: plan(), exited: exited))

        let next = limit + 1
        let larger = snapshot(before.identities.merging([next: process(Int32(next), "browser")]) { old, _ in old })
        XCTAssertNil(project(plan("browser", ids + [next]), before: larger, after: snapshot([:]), desired: plan(),
                             exited: exited.union([Int32(next)])))
    }

    func testRequiredRebuildsUseFreshMembershipWithStaleSlots() {
        let original = route(plan("browser", [1], "music", [2]))
        let fresh = plan("music", [2])
        let output = route(fresh, deviceID: 20)
        XCTAssertEqual(output.plan.apps.flatMap(\.processes), [2])
        func reason(_ next: MixerRoute, restart: Bool = false, retry: Bool = false, layoutFailed: Bool = false) -> String? {
            next.rebuildReason(after: original, restart: restart, retry: retry, layoutFailed: layoutFailed,
                               ignoringProcessChanges: true)
        }
        XCTAssertEqual(reason(output), "output changed")
        XCTAssertEqual(reason(route(fresh, rate: 44_100)), "sample rate changed")
        XCTAssertEqual(reason(route(fresh, verified: false)), "capture permission verified")
        XCTAssertEqual(reason(route(fresh, scopedOnly: false)), "output tap scope changed")
        XCTAssertEqual(reason(route(fresh, bypassed: [4])), "call routes changed")
        XCTAssertEqual(reason(route(fresh), restart: true), "capture restart")
        XCTAssertEqual(reason(route(fresh), retry: true), "retry mixer routing") // Includes fallback changes.
        XCTAssertEqual(reason(route(fresh), layoutFailed: true), "IO layout failed")
    }

    func testFailedHoldMembershipWriteKeepsUncertainClientProtected() {
        var coverage = MixerMuteCoverage<TestHold>()
        XCTAssertTrue(coverage.protect([1, 2], on: "output", profile: .stereo) { TestHold($0) })
        coverage.retain([], uncertain: [1])
        XCTAssertTrue(coverage.covers([1], on: "output"))
        coverage.retain([])
        XCTAssertFalse(coverage.covers([1], on: "output"))
    }

    func testReusedIDDoesNotBorrowOldHoldConfirmation() {
        var coverage = MixerMuteCoverage<TestHold>()
        XCTAssertTrue(coverage.protect([1], on: "output", profile: .stereo) { TestHold($0) })
        XCTAssertFalse(coverage.covers([1], on: "output", refreshing: [1]))
        XCTAssertTrue(coverage.protect([1], on: "output", profile: .stereo, refreshing: [1]) {
            XCTAssertEqual($0, [1])
            return TestHold($0)
        })
    }

    private final class TestHold: MixerMuteHold {
        let deviceUID = "output"
        let confirmed = true
        let processes: Set<UInt32>
        init(_ processes: Set<UInt32>) { self.processes = processes }
        func retain(_ desired: Set<UInt32>) -> Bool { processes.isSubset(of: desired) }
    }

    private func process(_ pid: Int32, _ owner: String, started: UInt64 = 1, ownerPID: Int32? = nil) -> MixProcessIdentity {
        MixProcessIdentity(pid: pid, startedAtSeconds: started, startedAtMicroseconds: 0, owner: owner, ownerPID: ownerPID)
    }

    private func snapshot(_ identities: [UInt32: MixProcessIdentity], unread: Set<UInt32> = [],
                          idle: Bool = false) -> MixProcessSnapshot {
        MixProcessSnapshot(ids: Set(identities.keys).union(unread), identities: identities, idle: idle)
    }

    private func plan(_ app: String = "", _ processes: [UInt32] = [],
                      _ other: String = "", _ otherProcesses: [UInt32] = []) -> MixTapPlan {
        MixTapPlan(apps: [(app, processes), (other, otherProcesses)].compactMap { id, ids in
            ids.isEmpty ? nil : .init(id: id, processes: ids)
        })
    }

    private func route(_ plan: MixTapPlan, deviceID: UInt32 = 10, rate: Double = 48_000, verified: Bool = true,
                       scopedOnly: Bool = true, bypassed: [UInt32] = []) -> MixerRoute {
        MixerRoute(uid: "speakers", deviceID: deviceID, rate: rate, verified: verified, scopedOnly: scopedOnly,
                   plan: plan, bypassedProcesses: bypassed)
    }

    private func adjusted(_ id: String, volume: Double = 0.08, muted: Bool = false) -> MixSettings {
        var mix = MixSettings()
        mix.set(id, volume: volume, muted: muted, name: id)
        return mix
    }

    private func project(_ applied: MixTapPlan, before: MixProcessSnapshot, after: MixProcessSnapshot,
                         desired: MixTapPlan, mix: MixSettings = MixSettings(), handled: MixProcessSnapshot? = nil,
                         exited: Set<Int32> = []) -> MixerRetainedRoute? {
        MixerRetainedRoute(applied: applied, identities: before.identities, desired: desired, mix: mix,
                           observed: after, handled: handled ?? before, hasExited: exited.contains)
    }
}
