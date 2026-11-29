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
        XCTAssertEqual(ShelfKind.allCases.map(\.rawValue), ["Everything", "Recipes", "Equalizer", "Microphone", "Keys and mouse", "Windows", "Clipboard"])
        XCTAssertEqual(cards.filter(ShelfKind.everything.includes), cards)
        for (offset, kind) in ShelfKind.allCases.dropFirst().enumerated() {
            XCTAssertEqual(cards.filter(kind.includes), [cards[offset]])
        }
        XCTAssertEqual(PicklsssWords.partList(cards.last!.parts), "Other settings")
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
