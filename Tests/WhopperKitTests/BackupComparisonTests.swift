import AudioCore
import DisplayCore
import WindowCore
import XCTest
@testable import WhopperKit

final class BackupComparisonTests: XCTestCase {
    func testOnlySelectedRecipePartPresetAndDisconnectedDeviceAreRestored() throws {
        let encoder = JSONEncoder()
        let recipe = Recipe(name: "Desk", sections: ["audio": Data("{}".utf8), "windows": Data("{}".utf8)])
        var oldRecipe = recipe
        oldRecipe.sections = ["audio": Data("{\"gain\":2}".utf8), "windows": Data("{\"gap\":2}".utf8)]
        let currentRecipes = RecipeFile(recipes: [recipe], activeID: recipe.id)
        let oldRecipes = RecipeFile(recipes: [oldRecipe], activeID: recipe.id)
        let own = SavedPreset(name: "Late night", data: Data("{}".utf8))
        var catalog = PresetCatalog()
        catalog.yours["windows"] = [own]
        var audio = AudioSettings()
        audio.eq.profiles["unplugged"] = .flat
        audio.eq.profiles["connected"] = .flat
        var oldAudio = audio
        oldAudio.eq.profiles["unplugged"]?.bands[1].gainDB = 2
        oldAudio.eq.profiles["connected"]?.bands[1].gainDB = 5
        let current = WhopperBackup(madeWithKeyID: "local", appVersion: "1", files: [
            .recipes: try encoder.encode(currentRecipes), .presets: try encoder.encode(PresetFile(catalog: catalog)),
            .audio: try encoder.encode(audio)
        ])
        let target = WhopperBackup(madeWithKeyID: "local", appVersion: "1", files: [
            .recipes: try encoder.encode(oldRecipes), .audio: try encoder.encode(oldAudio)
        ])
        let comparison = try BackupComparison(current: current, target: target)
        let deviceLine = try XCTUnwrap(comparison.lines.first { $0.device == "audio:unplugged" })
        XCTAssertEqual(deviceLine.after, "64 Hz 2 dB")
        let picked = comparison.lines.filter { $0.title == "Desk · Windows" || $0.title.contains("Late night") || $0 == deviceLine }
        XCTAssertEqual(picked.count, 3)
        let partial = comparison.restoring(Set(picked.map(\.id)))
        let sections = try XCTUnwrap(try partial.recipeContents().first?.sections)
        XCTAssertEqual(sections["windows"], oldRecipe.sections["windows"])
        XCTAssertEqual(sections["audio"], recipe.sections["audio"])
        XCTAssertEqual(try partial.presetCount(), 0)
        let restored = try JSONDecoder().decode(AudioSettings.self, from: XCTUnwrap(partial[.audio]))
        XCTAssertEqual(restored.eq.profiles["unplugged"], oldAudio.eq.profiles["unplugged"])
        XCTAssertEqual(restored.eq.profiles["connected"], audio.eq.profiles["connected"])
        XCTAssertTrue(comparison.restoring([]).hasSameSettings(as: current))
    }

    func testRestoringOneDisplayPresetToFreshMacKeepsFileReadable() throws {
        let id = UUID()
        let display = Data("""
            {"version":1,"presets":[{"id":"\(id)","name":"Reading","identity":{"vendor":1,"model":2,"serial":3,"productName":"Monitor"},"values":{},"maximums":{},"notes":"","createdAt":"2025-01-01T00:00:00Z"}]}
            """.utf8)
        let current = WhopperBackup(madeWithKeyID: "local", appVersion: "1", files: [:])
        let target = WhopperBackup(madeWithKeyID: "local", appVersion: "1", files: [.displayPresets: display])
        let comparison = try BackupComparison(current: current, target: target)
        XCTAssertEqual(comparison.lines.count, 1)
        let result = comparison.restoring(Set(comparison.lines.map(\.id)))
        XCTAssertEqual(try PresetStore.decode(XCTUnwrap(result[.displayPresets])).map(\.id), [id])
    }
}
