import XCTest
@testable import WhopperKit

final class SectionCopyTests: RecipeHarnessCase {
    func testCopySavesOnlyTheChosenSectionAndPutBackKeepsAnEarlierEdit() {
        let h = harness()
        let desk = h.store.create(name: "Desk", symbol: "house", includes: ["audio", "windows"], devices: home, autoApply: false)
        h.bar.start()
        h.windows.value = "Large gap"
        h.bar.settingsDidChange()
        XCTAssertTrue(h.bar.copySection("audio", expectedRecipe: desk.id) { _ in
            RecipeStore.sections(["audio": "Headphone curve"])["audio"]
        })
        XCTAssertEqual(h.store.active?.sections, RecipeStore.sections(["audio": "Headphone curve", "windows": "Large gap"]))
        XCTAssertEqual(h.bar.confirmation?.undoTitle, "Put back")
        XCTAssertEqual(h.bar.confirmation?.message, "Saved to Desk")
        h.bar.undoSave()
        XCTAssertEqual(h.audio.value, "home-audio")
        XCTAssertEqual(h.store.active?.sections, RecipeStore.sections(["audio": "home-audio", "windows": "Large gap"]))
    }

    func testCopyWithNoRecipeAndAddingAnAbsentPartAreBothReversible() {
        let h = harness()
        h.bar.start()
        let copy = RecipeStore.sections(["windows": "Large gap"])["windows"]
        XCTAssertTrue(h.bar.copySection("windows", expectedRecipe: nil) { _ in copy })
        XCTAssertEqual(h.windows.value, "Large gap")
        XCTAssertNil(h.store.active)
        h.bar.undoSave()
        XCTAssertEqual(h.windows.value, "home-windows")

        let desk = h.store.create(name: "Desk", symbol: "house", includes: ["audio"], devices: home, autoApply: false)
        XCTAssertFalse(h.bar.copySection("windows", expectedRecipe: nil) { _ in copy })
        XCTAssertTrue(h.bar.copySection("windows", expectedRecipe: desk.id) { _ in copy })
        XCTAssertEqual(h.store.active?.sections["windows"], copy)
        h.bar.undoSave()
        XCTAssertNil(h.store.active?.sections["windows"])
        XCTAssertEqual(h.windows.value, "home-windows")
    }
}

extension SectionCopyTests {
    func testTakingIntoAnInactiveRecipeLeavesTheLiveRecipeAndOtherSectionsAlone() throws {
        let h = harness()
        let road = h.store.create(name: "On the road", symbol: "airplane", includes: ["audio", "windows"], devices: [], autoApply: false)
        let desk = h.store.create(name: "Desk", symbol: "house", includes: ["audio", "windows"], devices: home, autoApply: false)
        let key = "windows"
        let taken = RecipeStore.sections([key: "Split screen"])[key]
        XCTAssertTrue(h.store.saveInactiveSection(taken, key: key, recipeID: road.id, replacing: road.sections[key]))
        XCTAssertEqual(h.store.recipe(road.id)?.previous?.sections, road.sections)
        XCTAssertEqual(h.store.recipe(road.id)?.sections["audio"], road.sections["audio"])
        XCTAssertEqual(h.store.active, desk)
        XCTAssertEqual(h.windows.value, "home-windows")
        XCTAssertFalse(h.store.saveInactiveSection(taken, key: key, recipeID: desk.id, replacing: desk.sections[key]))
        XCTAssertTrue(h.store.saveInactiveSection(road.sections[key], key: key, recipeID: road.id, replacing: taken))
        XCTAssertEqual(h.store.recipe(road.id)?.sections, road.sections)
    }
}
