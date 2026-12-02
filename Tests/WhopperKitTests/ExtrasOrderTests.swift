import XCTest
@testable import WhopperKit

final class ExtrasOrderTests: XCTestCase {
    private func order(_ usage: LicenseDeviceUsage?, tv: Bool = false, pick: Bool = false) -> ExtrasOrder {
        let pass = LicensePass(v: 1, kid: "test", dev: "mac", kind: "mac", mac: true, tv: tv, pick: pick, iat: 0, exp: 1)
        return ExtrasOrder(deviceUsage: usage, pass: pass)
    }

    func testSingleShowsSharedSetupsAndUpgrade() {
        let single = order(.init(tier: .single, used: 1, limit: 1))
        XCTAssertEqual(single.deviceLine, "1 of 1 used")
        XCTAssertNil(single.picklsssOwnedDetail)
        XCTAssertNil(single.fullMessage)
        XCTAssertEqual(single.offers.map(\.item), [.picklsss, .upgrade])
        XCTAssertEqual(single.offers[0].button, "Get Picklsss · $5")
        XCTAssertTrue(single.offers[0].detail.contains("$5, paid once, for every device on your key."))
        XCTAssertEqual(single.offers[1].button, "Upgrade to The Combo")
        XCTAssertFalse(single.offers[1].detail.contains("$"))
    }

    func testSingleWithPicklsssOnlyOffersAnUpgrade() {
        let single = order(.init(tier: .single, used: 1, limit: 1), pick: true)
        XCTAssertEqual(single.deviceLine, "1 of 1 used")
        XCTAssertEqual(single.picklsssOwnedDetail, "On your key. Take setups other people shared.")
        XCTAssertEqual(single.offers.map(\.item), [.upgrade])
        XCTAssertFalse(single.offers[0].detail.contains("$"))
    }

    func testComboShowsSharedUsageAndNothingToBuy() {
        let combo = order(.init(tier: .combo, used: 3, limit: 5), tv: true, pick: true)
        XCTAssertEqual(combo.deviceLine, "3 of 5 devices used")
        XCTAssertNotNil(combo.picklsssOwnedDetail)
        XCTAssertFalse(combo.canUpgrade)
        XCTAssertTrue(combo.offers.isEmpty)
        XCTAssertNil(combo.fullMessage)
    }

    func testFullComboShowsHowToSwap() {
        let combo = order(.init(tier: .combo, used: 5, limit: 5), tv: true, pick: true)
        XCTAssertEqual(combo.deviceLine, "5 of 5 devices used")
        XCTAssertTrue(combo.offers.isEmpty)
        XCTAssertEqual(combo.fullMessage, "This key is on 5 devices. Remove one on your downloads page, then try again. Swapping is free and unlimited.")
    }

    func testBetaAndOlderResponsesPreserveLegacyOffers() {
        let beta = order(nil)
        XCTAssertNil(beta.deviceLine)
        XCTAssertNil(beta.fullMessage)
        XCTAssertEqual(beta.offers.map(\.item), [.combo, .frrries, .picklsss, nil])
        XCTAssertTrue(beta.offers[0].detail.contains("$2"))
        XCTAssertTrue(beta.offers[1].detail.contains("4 more devices, Macs or TVs in any mix · $4"))
        XCTAssertTrue(beta.offers[2].detail.contains("$4, paid once"))

        let betaWithBoth = order(nil, tv: true, pick: true)
        XCTAssertEqual(betaWithBoth.offers.map(\.item), [.frrries, nil])
        XCTAssertNotNil(betaWithBoth.picklsssOwnedDetail)
    }
}
