import AudioCore
import InputCore
import WhopperKit
import XCTest
@testable import Whopper

final class SectionReuseTests: XCTestCase {
    @MainActor
    func testRuleChangesDescribeCountsWithoutIdentifiersOrCommandValues() {
        let middle = Rule(name: "Middle click", trigger: .mouse(2), tap: .command("system.missionControl"))
        let back = Rule(name: "Back button", trigger: .mouse(3), tap: .command("common.back"))
        let history = Rule(name: "Middle click", trigger: .mouse(2), tap: .command("clipboard.open"))
        let forward = Rule(trigger: .logi(0x56), tap: .command("common.forward"))
        XCTAssertEqual(SectionReuse.describeRules(before: [middle, back], after: [history, forward]),
                       "1 rule changes, 1 rule is added and 1 rule is removed.")
    }

    @MainActor
    func testLegacySystemSoundCopyKeepsMixerAndSystemEffectsIndependent() throws {
        var current = AudioSettings()
        current.mix.set("com.apple.Music", volume: 0.7, muted: false, name: "Music")
        current.eq.dynamics.limiterEnabled = false
        var oldMix = MixSettings()
        oldMix.set("com.apple.Music", volume: 0.3, muted: true, name: "Music")
        let curve = EQProfile(preampDB: -4)
        let old = try XCTUnwrap(RecipeJSON.encode(SystemSoundPreset(profile: curve, mix: oldMix)))
        let source = SectionReuse.Source(id: "legacy", name: "Quiet desk", data: old, kind: .savedCopy)
        let live = try XCTUnwrap(RecipeJSON.encode(current))
        let reuse = SectionReuse("audio.eq")
        let copied = try XCTUnwrap(reuse.replacing(live, with: source))
        let result = try XCTUnwrap(RecipeJSON.decode(AudioSettings.self, from: copied))
        XCTAssertEqual(result.eq.defaultProfile, curve)
        XCTAssertEqual(result.mix, current.mix)
        XCTAssertEqual(result.eq.dynamics, current.eq.dynamics)
        XCTAssertEqual(reuse.confirmation(source, recipeName: "Desk", current: live, candidate: copied),
                       "Replaces the equalizer curve in “Desk”.")
    }
}
