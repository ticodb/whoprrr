import XCTest
import AudioCore
import WhopperKit
@testable import Whopper

final class MixerRecipeTests: XCTestCase {
    @MainActor
    func testMixerWritesSettleAndCannotOverwriteRestoredAudioSettings() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = JSONStore<AudioSettings>(url: dir.appendingPathComponent("audio.json"))
        let audio = AudioModel(store: store)
        let app = "com.example.music"

        audio.settings.mix.set(app, volume: 0.7, muted: false, name: "Music")
        audio.settings.mix.set(app, volume: 0.2, muted: true, name: "Music")
        XCTAssertNil(store.load(default: AudioSettings()).mix.apps[app])
        audio.flushMixerSettings()
        XCTAssertEqual(store.load(default: AudioSettings()).mix.apps[app]?.volume, 0.2)

        audio.settings.mix.set(app, volume: 0.8, muted: false, name: "Music")
        var restored = AudioSettings()
        restored.mix.set(app, volume: 0.3, muted: true, name: "Music")
        XCTAssertTrue(store.save(restored))
        audio.reloadAfterBackup(preservePermission: false)
        try await Task.sleep(for: .milliseconds(360))
        XCTAssertEqual(store.load(default: AudioSettings()), restored)
        XCTAssertEqual(audio.settings, restored)
    }

    @MainActor
    func testAudioRecipeCapturesAppliesAndMarksChangesToTheMix() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = AudioModel(store: JSONStore(url: dir.appendingPathComponent("audio.json")))
        let recipes = RecipeStore(url: dir.appendingPathComponent("recipes.json"))
        recipes.register(audio)
        let saveBar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("save-draft.json"))
        saveBar.start(sections: SaveBarSurfaces.sections)
        let music = "com.apple.Music"

        audio.settings.mix.set(music, volume: 0.4, muted: false, name: "Music")
        let home = recipes.create(name: "Home Office", symbol: "house", includes: ["audio"], devices: [], autoApply: false)
        let captured = try XCTUnwrap(home.sections["audio"].flatMap { RecipeJSON.decode(AudioSettings.self, from: $0) })
        XCTAssertEqual(captured.mix.apps[music]?.volume, 0.4)
        XCTAssertTrue(recipes.changedParts().isEmpty)

        audio.settings.mix.set(music, volume: 0.4, muted: false, name: "Renamed Music")
        saveBar.settingsDidChange()
        XCTAssertTrue(saveBar.changedSections.isEmpty)

        audio.settings.mix.set(music, volume: 0.7, muted: true, name: "Music")
        saveBar.settingsDidChange()
        XCTAssertEqual(saveBar.changedTitles, ["Mixer"])
        XCTAssertEqual(recipes.changedParts(), ["audio"])
        saveBar.putBack("audio.mix")
        XCTAssertEqual(audio.settings.mix, captured.mix)
        XCTAssertTrue(saveBar.changedSections.isEmpty)
        saveBar.undoSave()
        XCTAssertEqual(audio.settings.mix.apps[music]?.volume, 0.7)
        XCTAssertEqual(saveBar.changedTitles, ["Mixer"])
        XCTAssertTrue(saveBar.flush())
        let saved = try XCTUnwrap(recipes.active)

        XCTAssertTrue(recipes.apply(home.id).isEmpty)
        XCTAssertTrue(saveBar.changedSections.isEmpty)
        XCTAssertEqual(recipes.active?.sections, saved.sections)
        XCTAssertEqual(audio.settings.mix.apps[music]?.volume, 0.7)
        XCTAssertEqual(audio.settings.mix.apps[music]?.muted, true)
    }

    @MainActor
    func testSystemSoundPresetRestoresItsMixAndAnOldCurveKeepsTheLiveMix() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let audio = AudioModel(store: JSONStore(url: dir.appendingPathComponent("audio.json")))
        let surface = PresetSurfaces.eq(audio)
        audio.settings.mix.set("com.apple.Music", volume: 0.35, muted: false, name: "Music")
        let mix = audio.settings.mix
        let recipes = RecipeStore(url: dir.appendingPathComponent("recipes.json"))
        recipes.register(audio)
        let bar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("save-draft.json"))
        bar.start(sections: SaveBarSurfaces.sections)
        let preset = try XCTUnwrap(surface.capture())
        audio.settings.mix.reset("com.apple.Music")
        let recipe = recipes.create(name: "Desk", symbol: "house", includes: ["audio"], devices: [], autoApply: false)
        XCTAssertTrue(surface.apply(preset))
        bar.settingsDidChange()
        XCTAssertTrue(bar.pending)
        XCTAssertTrue(bar.flush())
        let saved = try XCTUnwrap(recipes.recipe(recipe.id)?.sections["audio"])
        XCTAssertEqual(RecipeJSON.decode(AudioSettings.self, from: saved)?.mix, mix)
        XCTAssertEqual(audio.settings.mix, mix)

        let oldCurve = try XCTUnwrap(RecipeJSON.encode(EQProfile.tenBand([2], preampDB: -2)))
        XCTAssertTrue(surface.apply(oldCurve))
        XCTAssertEqual(audio.eqProfile.preampDB, -2)
        XCTAssertEqual(audio.settings.mix, mix)
    }
}
