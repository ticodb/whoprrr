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

    @MainActor
    func testMicPresetKeepsTheCurrentSourceAndEnabledStateIncludingLegacyCopies() throws {
        let reuse = SectionReuse("audio.mic")
        var saved = AudioSettings()
        saved.mic.sourceUID = "old input"
        saved.mic.enabled = false
        saved.mic.gainDB = 9
        saved.mic.gate.enabled = true
        var live = AudioSettings()
        live.mic.sourceUID = "current input"
        live.mic.enabled = true
        let snapshot = try XCTUnwrap(RecipeJSON.encode(saved))
        let scoped = try XCTUnwrap(reuse.personalData(snapshot))
        XCTAssertNil(JSONValue.parse(scoped)?["sourceUID"])
        XCTAssertNil(JSONValue.parse(scoped)?["enabled"])
        let full = try XCTUnwrap(RecipeJSON.encode(saved.mic))
        let current = try XCTUnwrap(RecipeJSON.encode(live))
        for data in [scoped, full] {
            let source = SectionReuse.Source(id: "mic", name: "Voice", data: data, kind: .savedCopy)
            let applied = try XCTUnwrap(reuse.replacing(current, with: source))
            let mic = try XCTUnwrap(RecipeJSON.decode(AudioSettings.self, from: applied)).mic
            XCTAssertEqual(mic.sourceUID, live.mic.sourceUID)
            XCTAssertEqual(mic.enabled, live.mic.enabled)
            XCTAssertEqual(mic.gainDB, saved.mic.gainDB)
            XCTAssertEqual(mic.gate, saved.mic.gate)
        }
    }

    @MainActor
    func testRoutingCopiesApplyOnlyTheSettingFromTheirPage() throws {
        var source = AudioSettings()
        source.inputPin = InputPinPolicy(enabled: true, preferredUIDs: ["usb-mic"])
        source.keepAlive = ["speaker": KeepAliveSettings(enabled: true, levelDB: -70)]
        var target = AudioSettings()
        target.inputPin = InputPinPolicy(enabled: true, preferredUIDs: ["built-in"])
        target.keepAlive = ["headphones": KeepAliveSettings(enabled: true)]
        target.mic.gainDB = 7
        target.eq.defaultProfile.preampDB = -2

        let from = try XCTUnwrap(RecipeJSON.encode(source))
        let into = try XCTUnwrap(RecipeJSON.encode(target))
        let legacy = try XCTUnwrap(RecipeJSON.encode(RoutingPayload(inputPin: source.inputPin, keepAlive: source.keepAlive)))
        for key in ["audio.inputPin", "audio.keepAlive"] {
            let reuse = SectionReuse(key)
            let saved = try XCTUnwrap(reuse.personalData(from))
            let choices: [SectionReuse.Source] = [
                .init(id: "recipe", name: "Other recipe", data: from, kind: .recipe),
                .init(id: "saved", name: "Saved copy", data: saved, kind: .savedCopy),
                .init(id: "legacy", name: "Old routing copy", data: legacy, kind: .savedCopy, legacyRouting: true),
            ]
            var expected = target
            if key == "audio.inputPin" {
                XCTAssertEqual(RecipeJSON.decode(InputPinPolicy.self, from: saved), source.inputPin)
                expected.inputPin = source.inputPin
            } else {
                XCTAssertEqual(RecipeJSON.decode([String: KeepAliveSettings].self, from: saved), source.keepAlive)
                expected.keepAlive = source.keepAlive
            }
            for choice in choices {
                let copied = try XCTUnwrap(reuse.replacing(into, with: choice))
                XCTAssertEqual(RecipeJSON.decode(AudioSettings.self, from: copied), expected, choice.id)
            }
            let updated = try XCTUnwrap(reuse.updatingLegacyRouting(legacy, from: into))
            let routing = try XCTUnwrap(RecipeJSON.decode(RoutingPayload.self, from: updated))
            XCTAssertEqual(routing.inputPin, key == "audio.inputPin" ? target.inputPin : source.inputPin)
            XCTAssertEqual(routing.keepAlive, key == "audio.keepAlive" ? target.keepAlive : source.keepAlive)
        }
    }
}
