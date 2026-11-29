import XCTest
@testable import WhopperKit

final class ShelfKindTests: XCTestCase {
    func testKindsUsePartsAndHavePlainLabels() {
        let cook = ShelfCook(handle: "sam.k")
        let cards = [
            ShelfCard(id: "92c7058d-62a8-4179-a413-8ea496fc5ada", title: "Desk", line: "For a work desk.", parts: ["audio", "keys"], cook: cook),
            ShelfCard(id: "deck-speakers", title: "Desk speakers", line: "For small speakers.", parts: ["audio"], cook: cook),
            ShelfCard(id: "voice", title: "Spoken voice", line: "For a dynamic mic.", parts: ["microphone"], cook: cook),
            ShelfCard(id: "mouse", title: "Mouse shortcuts", line: "For an MX Ergo.", parts: ["keys"], cook: cook),
            ShelfCard(id: "window", title: "Writing windows", line: "For a wide display.", parts: ["windows"], cook: cook),
            ShelfCard(id: "clip", title: "Text only", line: "Keeps copied text.", parts: ["clipboard"], cook: cook),
            ShelfCard(id: "monitor", title: "Evening monitor", line: "For a dim room.", parts: ["display"], cook: cook),
            ShelfCard(id: "future", title: "Future file", line: "Newer settings.", parts: ["futurePartUID"], cook: cook)
        ]
        XCTAssertEqual(ShelfKind.allCases.map(\.rawValue), ["Everything", "Recipes", "Equalizer", "Microphone", "Keys and mouse", "Windows", "Clipboard",
                                                            "Mouse buttons", "Keys", "Window layouts", "Plugin chains"])
        XCTAssertEqual(cards.filter(ShelfKind.everything.includes), cards)
        for (offset, kind) in ShelfKind.allCases.dropFirst().filter({ $0.itemParts.isEmpty }).enumerated() {
            XCTAssertEqual(cards.filter(kind.includes), [cards[offset]])
        }
        XCTAssertEqual(PicklsssWords.partList(cards.last!.parts), "Other settings")
    }

    func testSingleItemsHaveTheirOwnFilters() {
        let cards = SharedItemKind.allCases.map {
            ShelfCard(id: $0.rawValue, title: "One item", line: "For my desk.", parts: [$0.rawValue], cook: ShelfCook(handle: "sam.k"))
        }
        XCTAssertEqual(cards.filter(ShelfKind.mouseButtons.includes).map(\.kindLabel), ["Mouse button rule"])
        XCTAssertEqual(cards.filter(ShelfKind.keys.includes).map(\.kindLabel), ["Key rule"])
        XCTAssertEqual(cards.filter(ShelfKind.windowLayouts.includes).map(\.kindLabel), ["Window layout"])
        XCTAssertEqual(cards.filter(ShelfKind.pluginChains.includes).map(\.kindLabel), ["System output plugin chain", "Microphone plugin chain"])
        XCTAssertTrue(cards.filter(ShelfKind.recipes.includes).isEmpty)
        XCTAssertTrue(cards.filter(ShelfKind.keysAndMouse.includes).isEmpty)
        var mouse = cards.first { $0.parts == ["mouse-rule"] }!
        mouse.gear = [SharedGear(role: "mouse", model: "MX Ergo")]
        XCTAssertEqual(ShelfRanking.inShelfOrder([mouse], gear: []).first?.listGear, mouse.gear)
    }

    func testSingleSectionListOmitsLegacyGearAndFitClaim() {
        let device = DeviceSignature(kind: .audioOutput, key: "speakers", name: "Desk speakers")
        let gear = [SharedGear(device)]
        var card = ShelfCard(id: "old", title: "Old upload", line: "", parts: ["audio"],
                             gear: gear, cook: ShelfCook(handle: "cook"))
        let single = ShelfRanking.inShelfOrder([card], gear: [device])[0]
        XCTAssertEqual(single.card.kindLabel, "Audio only")
        XCTAssertEqual(single.summary.matched, 1)
        XCTAssertTrue(single.listGear.isEmpty)
        XCTAssertNil(single.listFit)

        card.parts.append("windows")
        let whole = ShelfRanking.inShelfOrder([card], gear: [device])[0]
        XCTAssertEqual(whole.listGear, gear)
        XCTAssertNotNil(whole.listFit)
    }

    func testSharingReviewLeavesOutDocumentFieldPathsAndKeepsPlainLimitDetails() {
        var setup = Personal.setup()
        var fields = setup.settings["audio"]!.object!
        fields["AppleUSBAudioEngine:Focusrite:20DB0092"] = .string("private")
        setup.settings["audio"] = .object(fields)
        let violations = SharedSetupLimits.check(setup).violations
        XCTAssertTrue(violations.contains { $0.line.contains("AppleUSBAudioEngine") })
        XCTAssertEqual(Set(violations.map(\.reviewMessage)), ["Whoprrr couldn’t read some of these settings."])
    }
}

extension ShelfKindTests {
    func testCategoryRequestsUseTheSamePartsAsTheView() {
        XCTAssertNil(ShelfKind.everything.queryCategory)
        XCTAssertEqual(ShelfKind.recipes.queryCategory, "recipes")
        XCTAssertEqual(ShelfKind.equalizer.queryCategory, "single")
        XCTAssertEqual(ShelfKind.equalizer.queryParts, ["audio"])
        XCTAssertEqual(ShelfKind.keysAndMouse.queryParts, ["keys"])
        XCTAssertEqual(ShelfKind.pluginChains.queryParts, ["output-chain", "microphone-chain"])
    }
}
