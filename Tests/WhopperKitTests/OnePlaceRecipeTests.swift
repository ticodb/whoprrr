import XCTest
@testable import WhopperKit

final class OnePlaceRecipeTests: XCTestCase {
    func testRecipeListKeepsActiveSeparateAndSortsOthers() {
        let desk = Recipe(name: "Desk")
        let studio = Recipe(name: "Studio")
        let road = Recipe(name: "On the road")
        XCTAssertEqual(RecipeWording.otherRecipes([studio, desk, road], activeID: desk.id), [road, studio])
        XCTAssertEqual(RecipeWording.otherRecipesTitle(1), "1 other recipe")
        XCTAssertEqual(RecipeWording.otherRecipesTitle(2), "2 other recipes")
    }

    func testGearStatusUsesCountsAndHidesDeviceIdentifiers() {
        let mic = DeviceSignature(kind: .audioInput, key: "AppleUSBAudioEngine:Focusrite:20DB0092", name: "Scarlett 2i2")
        let mouse = DeviceSignature(kind: .logitech, key: "046d:b034", name: "MX Ergo")
        let desk = Recipe(name: "Desk", devices: [mic, mouse])
        XCTAssertEqual(RecipeWording.gearStatus(desk, connected: [mic]), "1 of 2 gear connected")
        XCTAssertEqual(RecipeWording.gearStatus(desk, connected: []), "Not connected")
        XCTAssertEqual(RecipeWording.gearStatus(desk, connected: [mic, mouse]), "All gear connected")
        XCTAssertEqual(RecipeWording.gearStatus(Recipe(name: "Travel"), connected: [mouse]), "Not tied to any gear")
    }
}

final class RecipeNewGearTests: XCTestCase {
    func testOnlyConnectedDevicesWithNewIdentitiesAreOffered() {
        let saved = DeviceSignature(kind: .audioOutput, key: "desk", name: "Speakers")
        let renamed = DeviceSignature(kind: .audioOutput, key: "desk", name: "Desk speakers")
        let extra = DeviceSignature(kind: .audioOutput, key: "travel", name: "Speakers")
        let recipe = Recipe(name: "Desk", devices: [saved])

        XCTAssertTrue(recipe.newGear(connected: []).isEmpty)
        XCTAssertTrue(recipe.newGear(connected: [renamed]).isEmpty)
        XCTAssertEqual(recipe.newGear(connected: [renamed, extra]), [extra])
        XCTAssertEqual(Recipe(name: "Travel").newGear(connected: [extra]), [extra])
    }
}
