import AudioCore
import InputCore
import WhopperKit
import WindowCore
import XCTest
@testable import Whopper

final class RecipeItemTests: XCTestCase {
    @MainActor
    func testOnlyTheChosenRuleIsSharedAndItsReviewUsesPlainNames() throws {
        var rule = Rule(name: "Private name", trigger: .logi(0xED), tap: .command("clipboard.open"))
        rule.scope = Scope(mode: .except, bundleIDs: ["com.apple.Terminal"])
        rule.keyboardTypes = [42]
        let item = RecipeItem.rule(rule)
        let setup = try XCTUnwrap(item.export(title: item.title, line: "A shortcut for my desk.",
                                              gear: SharedGear(role: "mouse", model: "MX Ergo"))?.setup)
        let wire = String(decoding: setup.encoded(), as: UTF8.self)
        let review = ([item.title] + item.details).joined(separator: "\n")
        XCTAssertEqual(setup.parts, ["mouse-rule"])
        XCTAssertFalse(wire.contains("Private name"))
        XCTAssertFalse(wire.contains(rule.id.uuidString))
        XCTAssertTrue(review.contains("Precision button → Open clipboard history"))
        XCTAssertFalse(review.contains("0x00ED"))
        XCTAssertFalse(review.contains("clipboard.open"))
        XCTAssertFalse(review.contains("com.apple.Terminal"))
        XCTAssertFalse(review.contains("42"))
    }

    @MainActor
    func testCopyAndPutBackReplaceOnlyTheSameTriggerAndScope() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recipes = RecipeStore(url: dir.appendingPathComponent("recipes.json"))
        let bar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("draft.json"))
        let changes = RecipeItemStore(recipes: recipes, saveBar: bar)
        var input = InputSettings()
        let matching = Rule(trigger: .mouse(2), tap: .command("common.newTab"))
        let logitech = Rule(trigger: .logi(0x52), tap: .command("system.missionControl"))
        let back = Rule(trigger: .mouse(3), tap: .command("common.back"))
        let shifted = Rule(trigger: .mouse(2), requiredMods: .shift, tap: .command("system.showDesktop"))
        let scoped = Rule(trigger: .mouse(2), tap: .command("common.nextTab"),
                          scope: Scope(mode: .only, bundleIDs: ["com.apple.Safari"]))
        let layered = Rule(trigger: .mouse(2), tap: .command("common.prevTab"), layer: "nav")
        input.rules = [logitech, back, matching, shifted, scoped, layered]
        input.invertMouseWheel = true
        let original = try XCTUnwrap(RecipeJSON.encode(input))
        let recipe = recipes.addTaken(Recipe(name: "Desk", sections: ["input": original]))
        let item = RecipeItem.rule(Rule(trigger: .mouse(2), tap: .command("clipboard.open")))
        let target = try XCTUnwrap(changes.target(for: item, in: recipe.id, fromShelf: true))
        XCTAssertEqual(target.occupied.count, 1)
        XCTAssertTrue(target.occupied.first?.contains("New tab") == true)
        XCTAssertNil(target.problem)
        let saved = try XCTUnwrap(changes.save(item, in: target, fromShelf: true))
        let current = try XCTUnwrap(recipes.recipe(recipe.id))
        let section = try XCTUnwrap(current.sections["input"])
        var applied = try XCTUnwrap(RecipeJSON.decode(InputSettings.self, from: section))
        XCTAssertEqual(applied.rules.map(\.tap), [logitech.tap, back.tap, .command("clipboard.open"), shifted.tap, scoped.tap, layered.tap])
        XCTAssertTrue(applied.invertMouseWheel)
        XCTAssertTrue(RecipeItem.isPresent(saved.location, in: current))

        applied.enabled = false
        XCTAssertTrue(recipes.saveInactiveSection(RecipeJSON.encode(applied), key: "input", recipeID: recipe.id, replacing: section))
        XCTAssertTrue(saved.undo())
        let restored = try XCTUnwrap(recipes.recipe(recipe.id))
        let decoded = try XCTUnwrap(restored.sections["input"].flatMap { RecipeJSON.decode(InputSettings.self, from: $0) })
        XCTAssertEqual(decoded.rules, input.rules)
        XCTAssertTrue(decoded.invertMouseWheel)
        XCTAssertFalse(decoded.enabled)
        XCTAssertFalse(RecipeItem.isPresent(saved.location, in: restored))
    }

    @MainActor
    func testTakingARuleIsRefusedIfAWorkingReturnBecomesSilent() throws {
        let original = Rule(trigger: .mouse(2), tap: .chord(Chord(0)), hold: .modifiers(.shift))
        let localDisable = Rule(trigger: .key(36), tap: .nothing)
        let localReturn = Rule(trigger: .key(36), requiredMods: .shift, tap: .chord(Chord(36)))
        var input = InputSettings()
        input.rules = [original, localDisable, localReturn]
        let item = RecipeItem.rule(Rule(trigger: .mouse(2), tap: .chord(Chord(0))))
        let data = try XCTUnwrap(RecipeJSON.encode(input))
        XCTAssertTrue(item.block(in: data, fromShelf: true)?.contains("Return") == true)
    }

    @MainActor
    func testUnsupportedLogitechButtonCannotReplaceWorkingMouseButton() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recipes = RecipeStore(url: dir.appendingPathComponent("recipes.json"))
        let bar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("draft.json"))
        var available = Set<Int>()
        let changes = RecipeItemStore(recipes: recipes, saveBar: bar, availableLogitechControls: { available })
        var input = InputSettings()
        input.rules = [Rule(trigger: .mouse(2), tap: .command("common.back"))]
        let original = try XCTUnwrap(RecipeJSON.encode(input))
        let desk = recipes.addTaken(Recipe(name: "Desk", sections: ["input": original]))
        let item = RecipeItem.rule(Rule(trigger: .logi(0x52), tap: .command("clipboard.open")))
        let target = try XCTUnwrap(changes.target(for: item, in: desk.id, fromShelf: true))
        XCTAssertTrue(target.problem?.contains("Logitech") == true)
        XCTAssertNil(changes.save(item, in: target, fromShelf: true))
        XCTAssertEqual(recipes.recipe(desk.id)?.sections["input"], original)

        available.insert(0x52)
        let supported = try XCTUnwrap(changes.target(for: item, in: desk.id, fromShelf: true))
        XCTAssertNil(supported.problem)
        XCTAssertTrue(supported.occupied.isEmpty, "The ordinary middle button is a different trigger")
        available.removeAll()
        XCTAssertNil(changes.save(item, in: supported, fromShelf: true), "The mouse can disconnect after review")
        XCTAssertEqual(recipes.recipe(desk.id)?.sections["input"], original)

        available.insert(0x52)
        XCTAssertNotNil(changes.save(item, in: supported, fromShelf: true))
        let updated = try XCTUnwrap(recipes.recipe(desk.id)?.sections["input"].flatMap { RecipeJSON.decode(InputSettings.self, from: $0) })
        XCTAssertEqual(updated.rules.map(\.trigger), [.mouse(2), .logi(0x52)])
    }

    @MainActor
    func testAnEarlierCatchAllAndKeyboardFiltersCanMakeAMouseRuleUnusable() throws {
        var input = InputSettings()
        var catchAll = Rule(trigger: .logi(0x52), tap: .command("common.back"))
        catchAll.allowExtraModifiers = true
        let theirs = Rule(trigger: .logi(0x52), requiredMods: .shift, tap: .command("clipboard.open"))
        input.rules = [catchAll]
        let shadowed = try XCTUnwrap(RecipeJSON.encode(input))
        XCTAssertNotNil(RecipeItem.rule(theirs).block(in: shadowed, fromShelf: true))

        // A higher-ranked app-specific rule still gets its turn.
        var inSafari = theirs
        inSafari.scope = Scope(mode: .only, bundleIDs: ["com.apple.Safari"])
        XCTAssertNil(RecipeItem.rule(inSafari).block(in: shadowed, fromShelf: true))

        input.rules.removeAll()
        let empty = try XCTUnwrap(RecipeJSON.encode(input))
        var needsKeyboard = theirs
        needsKeyboard.layouts = [.ansi]
        XCTAssertNotNil(RecipeItem.rule(needsKeyboard).block(in: empty, fromShelf: true))
        needsKeyboard.layouts = []
        needsKeyboard.keyboardTypes = [40]
        XCTAssertNotNil(RecipeItem.rule(needsKeyboard).block(in: empty, fromShelf: true))
    }

    @MainActor
    func testFirstItemInAnActiveRecipeKeepsTheMacsOtherSettings() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recipes = RecipeStore(url: dir.appendingPathComponent("recipes.json"))
        let bar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("draft.json"))
        let live = InputSurface()
        live.settings.defaultsVersion = InputSettings.currentDefaultsVersion
        live.settings.rules = [Rule(trigger: .mouse(3), tap: .command("common.back"))]
        live.settings.invertMouseWheel = true
        recipes.register(live)
        let desk = recipes.addTaken(Recipe(name: "Desk"))
        XCTAssertEqual(recipes.apply(desk.id), [])
        bar.start()
        let item = RecipeItem.rule(Rule(trigger: .mouse(2), tap: .command("clipboard.open")))
        let changes = RecipeItemStore(recipes: recipes, saveBar: bar)
        let target = try XCTUnwrap(changes.target(for: item, in: desk.id, fromShelf: true))
        let saved = try XCTUnwrap(changes.save(item, in: target, fromShelf: true))
        XCTAssertNil(recipes.active?.sections["input"])
        XCTAssertEqual(live.settings.rules.map(\.trigger), [.mouse(3), .mouse(2)])
        XCTAssertTrue(live.settings.invertMouseWheel)
        XCTAssertTrue(saved.undo())
        XCTAssertNil(recipes.active?.sections["input"])
        XCTAssertEqual(live.settings.rules.map(\.trigger), [.mouse(3)])
    }

    @MainActor
    func testPutBackOfFirstItemPreservesLaterEditsInEitherRecipe() throws {
        for active in [true, false] {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }
            let recipes = RecipeStore(url: dir.appendingPathComponent("recipes.json"))
            let bar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("draft.json"))
            let live = InputSurface()
            let existing = Rule(trigger: .mouse(3), tap: .command("common.back"))
            live.settings.rules = [existing]
            live.settings.invertMouseWheel = true
            recipes.register(live)
            let desk = recipes.addTaken(Recipe(name: "Desk"))
            if active { XCTAssertEqual(recipes.apply(desk.id), []) }
            bar.start()
            let item = RecipeItem.rule(Rule(trigger: .mouse(2), tap: .command("clipboard.open")))
            let changes = RecipeItemStore(recipes: recipes, saveBar: bar)
            let target = try XCTUnwrap(changes.target(for: item, in: desk.id, fromShelf: true))
            let saved = try XCTUnwrap(changes.save(item, in: target, fromShelf: true))
            if !active {
                XCTAssertEqual(live.settings.rules, [existing], "An inactive recipe leaves the Mac as it is until applied")
                XCTAssertEqual(recipes.apply(desk.id), [])
            }
            XCTAssertNil(recipes.active?.sections["input"])
            XCTAssertEqual(live.settings.rules.map(\.trigger), [.mouse(3), .mouse(2)])
            XCTAssertTrue(live.settings.invertMouseWheel)

            let later = Rule(trigger: .mouse(4), tap: .command("common.forward"))
            live.settings.rules.append(later)
            bar.settingsDidChange()
            XCTAssertTrue(saved.undo(), "Put back works after an unrelated edit")
            XCTAssertEqual(live.settings.rules, [existing, later])
            XCTAssertTrue(live.settings.invertMouseWheel)
            XCTAssertNil(recipes.active?.sections["input"])
        }
    }

    @MainActor
    func testStandaloneItemAppliesToCurrentSettingsAndSurvivesCopiesAndRestore() throws {
        struct OldRecipe: Decodable {
            let name: String
            let sections: [String: Data]
        }
        struct OldRecipeFile: Decodable {
            let formatVersion: Int
            let recipes: [OldRecipe]
        }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("recipes.json")
        let files = WhopperBackupFiles(urls: [.recipes: url], journal: dir.appendingPathComponent("journal.json"))
        let recipes = RecipeStore(url: url)
        let bar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("draft.json"))
        let live = InputSurface()
        let audio = AudioSurface()
        recipes.register(live)
        recipes.register(audio)
        let existing = Rule(trigger: .mouse(2), tap: .command("common.newTab"))
        let unrelated = Rule(trigger: .mouse(4), tap: .command("common.forward"))
        live.settings.rules = [existing]
        live.settings.invertMouseWheel = true
        let desk = recipes.addTaken(Recipe(name: "Desk", sections: ["audio": try XCTUnwrap(audio.captureLiveRecipeData())]))
        bar.start(sections: SaveBarSurfaces.sections)
        let changes = RecipeItemStore(recipes: recipes, saveBar: bar)
        let item = RecipeItem.rule(Rule(trigger: .mouse(2), tap: .command("clipboard.open")))
        let target = try XCTUnwrap(changes.target(for: item, in: desk.id, fromShelf: true))
        let saved = try XCTUnwrap(changes.save(item, in: target, fromShelf: true))
        let stored = try XCTUnwrap(recipes.recipe(desk.id)?.items?.first)
        XCTAssertTrue(RecipeItem.isPresent(saved.location, in: try XCTUnwrap(recipes.recipe(desk.id))))
        XCTAssertNil(recipes.recipe(desk.id)?.sections["input"])

        live.settings.rules.insert(unrelated, at: 0)
        live.settings.invertMouseWheel = false
        XCTAssertEqual(recipes.apply(desk.id), [])
        XCTAssertEqual(live.settings.rules.map(\.tap), [unrelated.tap, .command("clipboard.open")])
        XCTAssertFalse(live.settings.invertMouseWheel)
        // A second apply must keep the information needed to undo the first.
        XCTAssertEqual(recipes.apply(desk.id), [])
        live.settings.invertMouseWheel = true
        audio.settings.mic.gainDB += 1
        bar.settingsDidChange()
        XCTAssertTrue(bar.flush())
        XCTAssertNil(recipes.active?.sections["input"])
        XCTAssertEqual(recipes.active?.items, [stored])

        let backup = try WhopperBackup.decode(files.capture(keyID: "local", appVersion: "test").encoded())
        XCTAssertEqual(try backup.recipeContents().first?.items, [stored])
        XCTAssertNotNil(backup[.recipeItems])
        let oldFile = try JSONDecoder().decode(OldRecipeFile.self, from: Data(contentsOf: url))
        XCTAssertEqual(oldFile.formatVersion, 2)
        XCTAssertEqual(oldFile.recipes.map(\.name), ["Desk"])
        XCTAssertNil(oldFile.recipes.first?.sections["input"])
        // Simulate an older version reading and saving its known fields in the main file.
        let originalRecipes = try Data(contentsOf: url)
        var oldJSON = try XCTUnwrap(JSONValue.parse(originalRecipes)?.object)
        let oldRecipes = try XCTUnwrap(oldJSON["recipes"]?.array)
        XCTAssertTrue(oldRecipes.allSatisfy { $0["items"] == nil && $0["previous"]?["items"] == nil })
        oldJSON["recipes"] = .array(oldRecipes.map { recipe in
            var known = recipe.object ?? [:]
            known["items"] = nil
            if var previous = known["previous"]?.object {
                previous["items"] = nil
                known["previous"] = .object(previous)
            }
            return .object(known)
        })
        oldJSON["itemApplications"] = nil
        try XCTUnwrap(JSONValue.object(oldJSON).encoded()).write(to: url)
        recipes.reloadAfterBackup()
        XCTAssertEqual(recipes.recipe(desk.id)?.items, [stored])
        try originalRecipes.write(to: url)
        recipes.reloadAfterBackup()

        let duplicate = try XCTUnwrap(recipes.saveAsNew(from: desk.id, name: "Copy"))
        XCTAssertNil(duplicate.sections["input"])
        XCTAssertEqual(duplicate.items?.first?.value, stored.value)

        let current = try files.capture(keyID: "local", appVersion: "test")
        try files.restore(backup, keeping: current, at: dir.appendingPathComponent("restore-point.whoprrr-backup"))
        recipes.reloadAfterBackup()
        XCTAssertNil(recipes.recipe(duplicate.id))
        XCTAssertTrue(recipes.changeStoredItem(in: desk.id, replacing: stored, with: nil))
        XCTAssertEqual(live.settings.rules, [unrelated, existing])
        XCTAssertTrue(live.settings.invertMouseWheel)
        XCTAssertNil(recipes.active?.items)
        XCTAssertNil(recipes.active?.sections["input"])

        XCTAssertEqual(recipes.goBack(desk.id), [])
        XCTAssertEqual(recipes.active?.items, [stored])
        XCTAssertEqual(live.settings.rules.map(\.tap), [unrelated.tap, .command("clipboard.open")])
        XCTAssertEqual(recipes.goBack(desk.id), [])
        XCTAssertEqual(live.settings.rules, [unrelated, existing])
        recipes.delete(desk.id)
        let remaining = try files.capture(keyID: "local", appVersion: "test")
        let itemFile = try XCTUnwrap(remaining[.recipeItems].flatMap(JSONValue.parse))
        XCTAssertEqual(itemFile["byRecipe"]?.object, [:])
    }

    @MainActor
    func testLayoutPreservesGlobalsAndOtherLayoutsAndRejectsShortcutCollision() throws {
        var windows = WindowSettings()
        windows.gap = 18
        windows.shortcutsEnabled = false
        windows.custom[WindowAction.center.rawValue] = Shortcut(90, Shortcut.opt)
        let data = try XCTUnwrap(RecipeJSON.encode(windows))
        let item = RecipeItem.layout(LayoutItem(action: .maximize, inDrawer: true, shortcut: Shortcut(36, Shortcut.ctrl | Shortcut.opt)))
        XCTAssertNil(item.block(in: data, fromShelf: true))
        let changed = try XCTUnwrap(item.inserting(in: data))
        let updated = try XCTUnwrap(RecipeJSON.decode(WindowSettings.self, from: changed))
        XCTAssertEqual(updated.gap, 18)
        XCTAssertFalse(updated.shortcutsEnabled)
        XCTAssertEqual(updated.custom[WindowAction.center.rawValue], windows.custom[WindowAction.center.rawValue])
        XCTAssertEqual(updated.drawer.count, windows.drawer.count + 1)
        let collision = RecipeItem.layout(LayoutItem(action: .maximize, inDrawer: true, shortcut: Shortcut(90, Shortcut.opt)))
        XCTAssertTrue(collision.block(in: data, fromShelf: true)?.contains("Center") == true)
    }

    @MainActor
    func testOutputChainTakeAndPutBackKeepUnsyncedMicrophoneEdits() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recipes = RecipeStore(url: dir.appendingPathComponent("recipes.json"))
        let bar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("draft.json"))
        let audio = AudioSurface()
        let original = PluginSlot(name: "Original output", manufacturer: "Apple", type: 1, subtype: 2, manufacturerCode: 3)
        let incoming = PluginSlot(name: "Shared output", manufacturer: "Apple", type: 1, subtype: 4, manufacturerCode: 3)
        let microphone = PluginSlot(name: "Microphone effect", manufacturer: "Apple", type: 1, subtype: 5, manufacturerCode: 3)
        audio.settings.eq.plugins = [original]
        audio.settings.eq.dynamics.limiterEnabled = true
        audio.settings.mic.plugins = [microphone]
        recipes.register(audio)
        let desk = recipes.addTaken(Recipe(name: "Desk", sections: ["audio": try XCTUnwrap(audio.captureLiveRecipeData())]))
        XCTAssertEqual(recipes.apply(desk.id), [])
        bar.start()
        let changes = RecipeItemStore(recipes: recipes, saveBar: bar)
        let item = RecipeItem.chain(.outputChain, [incoming])
        let target = try XCTUnwrap(changes.target(for: item, in: desk.id, fromShelf: true))
        let firstMicEdit = Data([1, 2, 3])
        audio.unsyncedMicState = firstMicEdit
        let saved = try XCTUnwrap(changes.save(item, in: target, fromShelf: true))
        XCTAssertEqual(audio.settings.eq.plugins.map(\.name), [incoming.name])
        XCTAssertEqual(audio.settings.mic.plugins[0].state, firstMicEdit)
        let stored = try XCTUnwrap(recipes.active?.sections["audio"].flatMap { RecipeJSON.decode(AudioSettings.self, from: $0) })
        XCTAssertEqual(stored.mic.plugins, [microphone])

        let secondMicEdit = Data([4, 5, 6])
        audio.unsyncedMicState = secondMicEdit
        XCTAssertTrue(saved.undo())
        XCTAssertEqual(audio.settings.eq.plugins, [original])
        XCTAssertEqual(audio.settings.mic.plugins[0].state, secondMicEdit)
    }

    @MainActor
    func testOutputChainRequiresSafeLimiterAndChangesOnlyItsSlots() throws {
        var audio = AudioSettings()
        audio.mic.gainDB = 4
        audio.eq.defaultProfile.preampDB = -5
        let plugin = PluginSlot(name: "AUDynamicsProcessor", manufacturer: "Apple", type: 1, subtype: 2, manufacturerCode: 3)
        let item = RecipeItem.chain(.outputChain, [plugin])
        XCTAssertNotNil(item.block(in: try XCTUnwrap(RecipeJSON.encode(audio)), fromShelf: true))
        audio.eq.dynamics.limiterEnabled = true
        let safe = try XCTUnwrap(RecipeJSON.encode(audio))
        XCTAssertNil(item.block(in: safe, fromShelf: true))
        let updated = try XCTUnwrap(RecipeJSON.decode(AudioSettings.self, from: XCTUnwrap(item.inserting(in: safe))))
        XCTAssertEqual(updated.eq.dynamics, audio.eq.dynamics)
        XCTAssertEqual(updated.eq.defaultProfile, audio.eq.defaultProfile)
        XCTAssertEqual(updated.mic, audio.mic)
        XCTAssertEqual(updated.eq.plugins.map(\.name), [plugin.name])
    }
}


private final class InputSurface: RecipeSurface {
    let recipeKey = "input"
    let recipeTitle = "Keys and mouse"
    var settings = InputSettings()

    func captureRecipeData() -> Data? { RecipeJSON.encode(settings) }

    func applyRecipeData(_ data: Data) -> Bool {
        guard let value = RecipeJSON.decode(InputSettings.self, from: data) else { return false }
        settings = value
        return true
    }
}

private final class AudioSurface: RecipeSurface {
    let recipeKey = "audio"
    let recipeTitle = "Audio"
    var settings = AudioSettings()
    var unsyncedMicState: Data?

    func captureRecipeData() -> Data? {
        if let unsyncedMicState {
            settings.mic.plugins[0].state = unsyncedMicState
            self.unsyncedMicState = nil
        }
        return captureLiveRecipeData()
    }

    func captureLiveRecipeData() -> Data? { RecipeJSON.encode(settings) }

    func applyRecipeData(_ data: Data) -> Bool {
        guard let value = RecipeJSON.decode(AudioSettings.self, from: data) else { return false }
        settings = value
        return true
    }
}

extension RecipeItemTests {
    @MainActor
    func testStandaloneReplacementPutBackAndCopiesKeepTheLiveOwner() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recipes = RecipeStore(url: dir.appendingPathComponent("recipes.json"))
        let bar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("draft.json"))
        let live = InputSurface()
        let original = Rule(trigger: .mouse(2), tap: .chord(Chord(0)))
        live.settings.rules = [original]
        recipes.register(live)
        let desk = recipes.addTaken(Recipe(name: "Desk"))
        let blank = recipes.addTaken(Recipe(name: "Blank"))
        XCTAssertEqual(recipes.apply(desk.id), [])
        bar.start()
        let changes = RecipeItemStore(recipes: recipes, saveBar: bar)
        func take(_ code: Int) throws -> RecipeItemStore.Saved {
            let item = RecipeItem.rule(Rule(trigger: .mouse(2), tap: .chord(Chord(code))))
            return try XCTUnwrap(changes.save(item, in: XCTUnwrap(changes.target(for: item, in: desk.id, fromShelf: true)), fromShelf: true))
        }
        let first = try take(1)
        let firstRule = try XCTUnwrap(live.settings.rules.first)
        let second = try take(2)
        XCTAssertTrue(second.undo())
        XCTAssertEqual(live.settings.rules, [firstRule])
        XCTAssertTrue(RecipeItem.isPresent(first.location, in: try XCTUnwrap(recipes.recipe(desk.id))))
        XCTAssertEqual(recipes.apply(blank.id), [])
        XCTAssertEqual(recipes.goBack(desk.id), [])
        XCTAssertEqual(live.settings.rules, [original], "A section left live by another recipe can still be put back")
        XCTAssertEqual(recipes.goBack(desk.id), [])
        XCTAssertEqual(recipes.apply(desk.id), [])
        _ = try XCTUnwrap(recipes.saveAsNew(from: desk.id, name: "Copy"))
        XCTAssertTrue(first.undo())
        XCTAssertEqual(live.settings.rules, [firstRule], "The copy is still applying this rule")
    }
}

extension RecipeItemTests {
    @MainActor
    func testPutBackLeavesARuleCapturedByAnotherRecipeAfterSwitchingAway() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let recipes = RecipeStore(url: dir.appendingPathComponent("recipes.json"))
        let bar = SaveBarController(store: recipes, draftURL: dir.appendingPathComponent("draft.json"))
        let live = InputSurface()
        recipes.register(live)
        let source = recipes.addTaken(Recipe(name: "Source"))
        let blank = recipes.addTaken(Recipe(name: "Blank"))
        XCTAssertEqual(recipes.apply(source.id), [])
        bar.start()
        let items = RecipeItemStore(recipes: recipes, saveBar: bar)
        let item = RecipeItem.rule(Rule(trigger: .mouse(2), tap: .chord(Chord(0))))
        let saved = try XCTUnwrap(items.save(item, in: XCTUnwrap(items.target(for: item, in: source.id, fromShelf: true)), fromShelf: true))
        let installed = live.settings.rules
        _ = try XCTUnwrap(recipes.saveAsNew(from: source.id, name: "Full copy", including: ["input"]))
        XCTAssertEqual(recipes.apply(blank.id), [])
        recipes.reloadAfterBackup()
        XCTAssertTrue(saved.undo())
        XCTAssertEqual(live.settings.rules, installed)
    }

}
