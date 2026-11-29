import AudioCore
import DisplayCore
import InputCore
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
        XCTAssertEqual(deviceLine.after, "64 Hz +2 dB")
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

    func testActiveRecipeChangesCanBeSelectedIndependentlyWhenReplacingRecipes() throws {
        let desk = Recipe(name: "Desk"), studio = Recipe(name: "Studio")
        let currentFile = RecipeFile(recipes: [desk], activeID: desk.id, appliedSections: ["audio": Data([1])])
        let targetFile = RecipeFile(recipes: [studio], activeID: studio.id, appliedSections: ["audio": Data([2])])
        let encoder = JSONEncoder()
        let current = WhopperBackup(madeWithKeyID: "local", appVersion: "1", files: [.recipes: try encoder.encode(currentFile)])
        let target = WhopperBackup(madeWithKeyID: "local", appVersion: "1", files: [.recipes: try encoder.encode(targetFile)])
        let comparison = try BackupComparison(current: current, target: target)
        XCTAssertEqual(comparison.lines.count, 2)
        let add = try XCTUnwrap(comparison.lines.first { $0.title == "Studio" })
        let remove = try XCTUnwrap(comparison.lines.first { $0.title == "Desk" })
        func selected(_ ids: Set<Int>) throws -> RecipeFile {
            let backup = comparison.restoring(ids)
            return try JSONDecoder().decode(RecipeFile.self, from: XCTUnwrap(backup[.recipes]))
        }
        XCTAssertEqual(try selected([add.id]).recipes.map(\.id), [desk.id, studio.id])
        XCTAssertEqual(try selected([add.id]).activeID, studio.id)
        XCTAssertNil(try selected([remove.id]).activeID)
        XCTAssertEqual(try selected([add.id, remove.id]).appliedSections, targetFile.appliedSections)
    }

    func testRealSettingsUsePlainWordsAndRestoreIndependently() throws {
        let encoder = JSONEncoder(), decoder = JSONDecoder()
        let speaker = "88-C9-E8-25-60-6E:output"
        let unknownSpeaker = "12:34:56:78:9A:BC:output"
        let mic = "AppleUSBAudioEngine:Vendor:1234:1,2"
        var now = AudioSettings()
        now.eq.profiles[speaker] = .flat
        now.eq.profiles[speaker]?.bands[1].gainDB = 4
        now.eq.profiles[unknownSpeaker] = .flat
        now.eq.dynamics.compressor.enabled = true
        now.eq.dynamics.compressor.makeupDB = 2.02999
        now.mic.sourceUID = mic
        now.inputPin = InputPinPolicy(enabled: true, preferredUIDs: [mic])
        var after = now
        after.knownNames[speaker] = "Xiaomi Speaker"
        after.eq.profiles[speaker]?.bands[1].gainDB = 2
        after.eq.profiles[unknownSpeaker] = nil
        after.eq.dynamics.compressor.makeupDB = 3
        after.mic.sourceUID = nil
        after.inputPin = InputPinPolicy(enabled: false, preferredUIDs: [])

        var desk = Recipe(name: "Desk", devices: [DeviceSignature(kind: .audioInput, key: mic, name: "USB Microphone")])
        desk.sections["audio"] = try encoder.encode(now)
        var savedDesk = desk
        savedDesk.sections["audio"] = try encoder.encode(after)
        savedDesk.previous = RecipeVersion(sections: desk.sections, savedAt: .distantPast, replacedAt: .now)
        savedDesk.updatedAt = .now
        let road = Recipe(name: "On the road")
        let recipes = RecipeFile(recipes: [desk, road], activeID: desk.id, appliedSections: desk.sections)
        let savedRecipes = RecipeFile(recipes: [savedDesk, road], activeID: road.id)

        struct SoundPreset: Codable {
            var profile: EQProfile
            var mix: MixSettings
        }
        var mix = MixSettings()
        mix.set("com.apple.Music", volume: 0.5, muted: false, name: "Music")
        var curve = EQProfile.flat
        curve.bands[1].gainDB = 4
        let loud = SavedPreset(name: "Xiaomi SO", data: try encoder.encode(SoundPreset(profile: curve, mix: mix)))
        curve.bands[1].gainDB = 2
        var savedLoud = loud
        savedLoud.data = try encoder.encode(SoundPreset(profile: curve, mix: mix))
        savedLoud.date = .distantPast
        let soft = SavedPreset(name: "Night listening", data: savedLoud.data)
        var catalog = PresetCatalog()
        catalog.yours["audio.eq"] = [loud, soft]
        let location = PresetLocation("audio.eq", device: speaker)
        catalog.select(.personal(loud.id), at: location)
        var savedCatalog = catalog
        savedCatalog.yours["audio.eq"] = [savedLoud, soft]
        savedCatalog.select(.personal(soft.id), at: location)

        var windows = WindowSettings()
        windows.gap = 12
        windows.drawerActions = ["center", "firstThird", "firstTwoThirds"]
        var savedWindows = windows
        savedWindows.gap = 0
        savedWindows.drawerActions = ["center", "leftHalf", "maximize"]
        var input = InputSettings()
        input.rules = [Rule(name: "Back button", trigger: .mouse(3), tap: .command("common.back"))]
        var savedInput = input
        savedInput.rules[0].enabled = false

        func backup(_ audio: AudioSettings, _ recipes: RecipeFile, _ presets: PresetCatalog,
                    _ windows: WindowSettings, _ input: InputSettings) throws -> WhopperBackup {
            WhopperBackup(madeWithKeyID: "local", appVersion: "1", files: [
                .audio: try encoder.encode(audio), .recipes: try encoder.encode(recipes),
                .presets: try encoder.encode(PresetFile(catalog: presets)), .windows: try encoder.encode(windows),
                .input: try encoder.encode(input)
            ])
        }
        let current = try backup(now, recipes, catalog, windows, input)
        let target = try backup(after, savedRecipes, savedCatalog, savedWindows, savedInput)
        let comparison = try BackupComparison(current: current, target: target)
        XCTAssertTrue(comparison.restoring([]).hasSameSettings(as: current))
        XCTAssertTrue(comparison.restoring(Set(comparison.lines.map(\.id))).hasSameSettings(as: target))

        let pattern = #"(?i:[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}|(?:[0-9a-f]{2}[:-]){5}[0-9a-f]{2}|AppleUSBAudioEngine|Uid|[A-Za-z0-9+/]{32,}={0,2})|\b(?!dB\b)[a-z]+[A-Z]\w*\b"#
        for line in comparison.lines {
            let summary = "\(line.title) | \(line.now) -> \(line.after)"
            XCTAssertNil(summary.range(of: pattern, options: .regularExpression), summary)
            XCTAssertNotEqual(line.now, line.after, summary)
            let partial = comparison.restoring([line.id])
            _ = try decoder.decode(AudioSettings.self, from: XCTUnwrap(partial[.audio]))
            _ = try decoder.decode(RecipeFile.self, from: XCTUnwrap(partial[.recipes]))
            _ = try partial.recipeContents()
            _ = try decoder.decode(PresetFile.self, from: XCTUnwrap(partial[.presets]))
            _ = try decoder.decode(WindowSettings.self, from: XCTUnwrap(partial[.windows]))
            _ = try decoder.decode(InputSettings.self, from: XCTUnwrap(partial[.input]))
        }
        let examples = [
            "Active recipe | Desk -> On the road",
            "Xiaomi Speaker · Equalizer | 64 Hz +4 dB -> 64 Hz +2 dB",
            "an audio device · Equalizer | Exists -> Removed",
            "Equalizer · Dynamics | Compressor make-up +2 dB -> Compressor make-up +3 dB",
            "Microphone | USB Microphone -> No microphone selected",
            "System sound · Preset in use | Xiaomi SO -> Night listening",
            "Windows · Gap | Gap 12 pt -> Gap 0 pt",
            "Windows · Drawer buttons | First third, First two thirds -> Left half, Maximize",
            "Remapping · Back button | On -> Off",
            "Preset “Xiaomi SO” · System sound | 64 Hz +4 dB -> 64 Hz +2 dB"
        ]
        let summaries = comparison.lines.map { "\($0.title) | \($0.now) -> \($0.after)" }
        for example in examples { XCTAssertTrue(summaries.contains(example), summaries.joined(separator: "\n")) }
        let part = try XCTUnwrap(comparison.lines.first { $0.title == "Desk · Audio" })
        XCTAssertTrue(part.now.contains("64 Hz +4 dB"))
        XCTAssertTrue(part.after.contains("64 Hz +2 dB"))
        let partial = comparison.restoring([part.id])
        let restoredDesk = try XCTUnwrap(try partial.recipeContents().first)
        XCTAssertEqual(restoredDesk.previous, savedDesk.previous)
        XCTAssertFalse(comparison.lines.contains { $0.title.contains("Saved versions") || $0.title.contains("Recipe details") })
    }

    func testEquivalentSettingsAndBookkeepingDoNotCreateRows() throws {
        let encoder = JSONEncoder()
        let a = Data(#"{"gap":12.01,"drawerActions":["center","leftHalf"]}"#.utf8)
        let b = Data(#"{"drawerActions":["leftHalf","center"],"gap":12.04}"#.utf8)
        var recipe = Recipe(name: "Desk", sections: ["windows": a])
        let now = RecipeFile(recipes: [recipe], activeID: recipe.id)
        recipe.sections["windows"] = b
        recipe.updatedAt = .distantPast
        let saved = RecipeFile(recipes: [recipe], activeID: recipe.id, appliedSections: ["windows": b], changedAt: .now)
        let current = WhopperBackup(madeWithKeyID: "local", appVersion: "1", files: [
            .recipes: try encoder.encode(now), .windows: a
        ])
        let target = WhopperBackup(madeWithKeyID: "local", appVersion: "1", files: [
            .recipes: try encoder.encode(saved), .windows: b
        ])
        let comparison = try BackupComparison(current: current, target: target)
        XCTAssertTrue(comparison.lines.isEmpty)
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
