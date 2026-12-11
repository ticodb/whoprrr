import CoreAudio
import XCTest
@testable import AudioCore

final class SoundTransitionHoldTests: XCTestCase {
    func testOwnIOAndTransientHelpersDoNotRebuildPreparedHold() {
        let clock = AudioDeviceInfo(objectID: 10, uid: "speakers", name: "Speakers",
                                    transport: .builtIn, inputChannels: 0, outputChannels: 2)
        var holds: [TestHold] = []
        let routes = SoundPhysicalRoutes(queue: DispatchQueue(label: "test.hold"), transitionClock: { clock }) {
            ids, clockUID, _ in
            XCTAssertEqual(clockUID, clock.uid)
            let hold = TestHold(ids)
            holds.append(hold)
            return hold
        }
        var mix = MixSettings()
        mix.set("player", volume: 0.2, muted: false, name: "Player")
        var changes = MixerProcessChanges()
        let player = MixProcessIdentity(pid: 100, startedAtSeconds: 1, startedAtMicroseconds: 0,
                                        owner: "player", ownerPID: 100)
        let plan = MixTapPlan(apps: [.init(id: "player", processes: [1])])

        for step in 0..<24 {
            let helperID = UInt32(step + 20)
            let ownIO = MixProcessMonitor.isInternalIO(pid: 200, ownPID: 200, parents: [], bundleID: nil) { [] }
            let privateAggregate = MixProcessMonitor.isInternalIO(pid: nil, ownPID: 200, parents: [], bundleID: nil) {
                [SoundOutput.uid, MuteHold.aggregateUIDPrefix + "test"]
            }
            let appOnSound = MixProcessMonitor.isInternalIO(pid: 100, ownPID: 200, parents: [], bundleID: "player") {
                [SoundOutput.uid]
            }
            XCTAssertTrue(ownIO)
            XCTAssertTrue(privateAggregate)
            XCTAssertFalse(appOnSound)
            let internalIDs = Set([UInt32(2): ownIO, 3: privateAggregate, 1: appOnSound]
                .filter { $0.value }.keys)
            let listed = Set([1, 2, 3, helperID]).subtracting(internalIDs)
            changes.observe(MixProcessSnapshot(ids: listed, identities: [1: player], idle: false))
            // A previous route can still have the old object IDs when HAL replaces
            // them with internal IO. The transient helper has no adjusted history.
            let unresolved = changes.unresolvedAdjusted(in: plan, mix: mix, applied: [2: player, 3: player],
                                                       held: [2, 3], bypassed: [])
            XCTAssertTrue(unresolved.isEmpty)
            let processes = step.isMultiple(of: 2) ? [1] : [1, helperID]
            let app = MixApp(id: "player", name: "Player", isPlaying: true, processIDs: processes)
            XCTAssertEqual(routes.transitionHold(mix: mix, apps: [app], unresolved: unresolved, excluding: [], arm: false),
                           .pending)
        }
        XCTAssertEqual(holds.count, 1)
        XCTAssertEqual(holds.first?.armCount, 0)
        XCTAssertEqual(holds.first?.processes, [1, 43])

        let app = MixApp(id: "player", name: "Player", isPlaying: true, processIDs: [1])
        XCTAssertEqual(routes.transitionHold(mix: mix, apps: [app], unresolved: [], excluding: [], arm: true), .transition)
        XCTAssertEqual(holds.count, 1)
        XCTAssertEqual(holds.first?.armCount, 1)
        XCTAssertEqual(routes.transitionProcesses, [1])
    }

    func testArmWaitsForTapBufferAndReusesThePreparedHold() {
        let clock = AudioDeviceInfo(objectID: 10, uid: "speakers", name: "Speakers",
                                    transport: .builtIn, inputChannels: 0, outputChannels: 2)
        let hold = TestHold([1])
        hold.confirmOnArm = false
        var builds = 0
        let routes = SoundPhysicalRoutes(queue: DispatchQueue(label: "test.hold"), transitionClock: { clock }) { _, _, _ in
            builds += 1
            return hold
        }
        var mix = MixSettings()
        mix.set("player", volume: 0.2, muted: false, name: "Player")
        let app = MixApp(id: "player", name: "Player", isPlaying: true, processIDs: [1])
        XCTAssertEqual(routes.transitionHold(mix: mix, apps: [app], unresolved: [], excluding: [], arm: true), .pending)
        XCTAssertTrue(routes.transitionProcesses.isEmpty)
        hold.confirmOnArm = true
        XCTAssertEqual(routes.transitionHold(mix: mix, apps: [app], unresolved: [], excluding: [], arm: true), .transition)
        XCTAssertEqual(builds, 1)
        XCTAssertEqual(hold.armCount, 2)
    }

    private final class TestHold: SoundTransitionMute {
        var processes: Set<AudioObjectID>
        var confirmed = false
        var armCount = 0
        var confirmOnArm = true

        init(_ processes: Set<AudioObjectID>) { self.processes = processes }

        func updateProcesses(_ processes: Set<AudioObjectID>) -> Bool {
            self.processes = processes
            return true
        }

        func arm(timeout: DispatchTimeInterval) throws {
            armCount += 1
            confirmed = confirmOnArm
        }
    }
}
