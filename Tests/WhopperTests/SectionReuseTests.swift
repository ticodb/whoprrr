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
    func testEffectPresetsUpdateTheChosenCopyAndUndoWithoutChangingTheRecipe() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = AudioModel(store: JSONStore(url: dir.appendingPathComponent("audio.json")))
        let recipes = RecipeStore(url: dir.appendingPathComponent("recipes.json"))
        let library = PresetLibrary(url: dir.appendingPathComponent("presets.json"), recipes: recipes)
        let bar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("draft.json"))
        let reuse = SectionReuse("audio.outputfx")
        recipes.register(audio)
        bar.start(sections: SaveBarSurfaces.sections)

        audio.settings.eq.dynamics.limiterEnabled = false
        XCTAssertTrue(reuse.saveCopy(named: "Listening", notes: "", in: library, recipes: recipes))
        audio.settings.eq.dynamics.limiterEnabled = true
        XCTAssertTrue(reuse.saveCopy(named: "Calls", notes: "", in: library, recipes: recipes))
        let saved = reuse.savedCopies(in: library)
        let listening = try XCTUnwrap(saved.first { $0.name == "Listening" })
        let calls = try XCTUnwrap(saved.first { $0.name == "Calls" })
        XCTAssertEqual(library.selectedID(at: PresetLocation(reuse.key)), calls.entry?.id)

        audio.settings.eq.defaultProfile.preampDB = -4
        audio.settings.eq.targetUID = "speakers"
        audio.settings.mix.set("com.example.music", volume: 0.4, muted: false, name: "Music")
        let live = audio.settings
        let recipe = recipes.create(name: "Desk", symbol: "house", includes: ["audio"], devices: [], autoApply: false)

        reuse.replaceCopy(listening, in: library, bar: bar)
        let updated = reuse.savedCopies(in: library)
        XCTAssertEqual(updated.first { $0.name == "Listening" }?.data, calls.data)
        XCTAssertEqual(updated.first { $0.name == "Calls" }?.data, calls.data)
        XCTAssertEqual(recipes.active?.sections, recipe.sections)
        XCTAssertTrue(bar.undoSave())
        XCTAssertEqual(reuse.savedCopies(in: library).first { $0.name == "Listening" }?.data, listening.data)

        XCTAssertFalse(bar.copySection(reuse.section, expectedRecipe: nil) { reuse.replacing($0, with: listening) })
        XCTAssertTrue(bar.copySection(reuse.section, expectedRecipe: recipe.id) { reuse.replacing($0, with: listening) })
        var applied = live
        applied.eq.dynamics.limiterEnabled = false
        XCTAssertEqual(audio.settings, applied)
        let savedAudio = try XCTUnwrap(recipes.active?.sections["audio"].flatMap { RecipeJSON.decode(AudioSettings.self, from: $0) })
        XCTAssertEqual(savedAudio, applied)
        XCTAssertTrue(bar.undoSave())
        XCTAssertEqual(audio.settings, live)
        XCTAssertEqual(recipes.active?.sections, recipe.sections)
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
