import XCTest
@testable import WindowCore

final class PanelPlacementTests: XCTestCase {
    let screen = CGRect(x: 0, y: 0, width: 3440, height: 1380)          // visible area under the menu bar
    let drawer = CGRect(x: 3000, y: 640, width: 400, height: 740)       // hangs from the menu bar at the right

    func testSitsLeftOfTheDrawerWithTopEdgesAligned() {
        let f = PanelPlacement.frame(beside: drawer, size: CGSize(width: 940, height: 700), visible: screen)
        XCTAssertEqual(f.maxX, drawer.minX - 8)
        XCTAssertEqual(f.maxY, drawer.maxY)
        XCTAssertEqual(f.size, CGSize(width: 940, height: 700))
    }

    func testShrinksToFitUnderTheDrawerTop() {
        let short = CGRect(x: 3000, y: 900, width: 400, height: 480)     // drawer top at 1380, room below it is plenty
        let f = PanelPlacement.frame(beside: short, size: CGSize(width: 940, height: 2000), visible: screen)
        XCTAssertLessThanOrEqual(f.height, screen.height); XCTAssertEqual(f.maxY, 1380)
    }

    func testNeverLeavesTheScreen() {
        let narrow = CGRect(x: 0, y: 0, width: 1200, height: 780)
        let d = CGRect(x: 800, y: 40, width: 400, height: 740)
        let f = PanelPlacement.frame(beside: d, size: CGSize(width: 940, height: 700), visible: narrow)
        XCTAssertGreaterThanOrEqual(f.minX, narrow.minX); XCTAssertLessThanOrEqual(f.maxX, narrow.maxX)
        XCTAssertGreaterThanOrEqual(f.minY, narrow.minY); XCTAssertLessThanOrEqual(f.maxY, narrow.maxY)
    }

    func testUsesTheRightSideWhenTheLeftHasNoRoom() {
        let d = CGRect(x: 20, y: 40, width: 400, height: 740)            // drawer near the left edge
        let f = PanelPlacement.frame(beside: d, size: CGSize(width: 940, height: 700), visible: screen)
        XCTAssertEqual(f.minX, d.maxX + 8)
    }

    func testDrawerGrowsLeftAndDownAndReturnsToOriginalFrame() throws {
        let overview = CGRect(x: 3000, y: 900, width: 400, height: 480)
        let corner = CGPoint(x: overview.maxX, y: overview.maxY)
        let section = try XCTUnwrap(PanelPlacement.drawerFrame(current: overview, size: CGSize(width: 720, height: 720), anchoredAt: corner))
        XCTAssertEqual(section, CGRect(x: 2680, y: 660, width: 720, height: 720))
        XCTAssertEqual(PanelPlacement.drawerFrame(current: section, size: overview.size, anchoredAt: corner), overview)
        XCTAssertNil(PanelPlacement.drawerFrame(current: overview, size: overview.size, anchoredAt: corner))
    }

    func testDrawerFitCorrectsMovesEvenWhenItsContentHasNotChanged() {
        let target = CGRect(x: -1100, y: -630, width: 720, height: 720)
        let corner = CGPoint(x: target.maxX, y: target.maxY)
        let moved = target.offsetBy(dx: -160, dy: 12)
        XCTAssertEqual(PanelPlacement.drawerFrame(current: moved, size: target.size, anchoredAt: corner), target)
        XCTAssertNil(PanelPlacement.drawerFrame(current: moved, size: .zero, anchoredAt: corner))
    }

    func testMainWindowUsesDrawerCornerNearRightEdge() {
        let corner = CGPoint(x: drawer.maxX, y: drawer.maxY)
        let frame = PanelPlacement.frame(anchoredAt: corner, size: CGSize(width: 940, height: 700), visible: screen)
        XCTAssertEqual(frame, CGRect(x: 2460, y: 680, width: 940, height: 700))
    }

    func testMainWindowUsesTheSecondaryScreenWithNegativeOrigin() {
        let secondary = CGRect(x: -1920, y: -360, width: 1920, height: 1050)
        let corner = CGPoint(x: -80, y: 670)
        let frame = PanelPlacement.frame(anchoredAt: corner, size: CGSize(width: 940, height: 700), visible: secondary)
        XCTAssertEqual(frame, CGRect(x: -1020, y: -30, width: 940, height: 700))
    }

    func testMainWindowShiftsOnlyAsNeededWhenThereIsTooLittleRoomFromTheCorner() {
        let visible = CGRect(x: 0, y: 0, width: 1200, height: 780)
        let size = CGSize(width: 940, height: 700)
        XCTAssertEqual(PanelPlacement.frame(anchoredAt: CGPoint(x: 750, y: 760), size: size, visible: visible),
                       CGRect(x: 0, y: 60, width: 940, height: 700))
        XCTAssertEqual(PanelPlacement.frame(anchoredAt: CGPoint(x: 1150, y: 600), size: size, visible: visible),
                       CGRect(x: 210, y: 0, width: 940, height: 700))
    }

    func testMainWindowLargerThanItsScreenFitsTheVisibleFrame() {
        let visible = CGRect(x: -1280, y: 40, width: 1280, height: 780)
        let corner = CGPoint(x: -30, y: 840)
        let frame = PanelPlacement.frame(anchoredAt: corner, size: CGSize(width: 1600, height: 1000), visible: visible)
        XCTAssertEqual(frame, visible)
    }

    func testMenuIconNearMiddleKeepsBothWindowsAwayFromTheScreenEdges() throws {
        let overview = CGRect(x: 1540, y: 1060, width: 400, height: 320)
        let corner = CGPoint(x: overview.maxX, y: overview.maxY)
        let section = try XCTUnwrap(PanelPlacement.drawerFrame(current: overview, size: CGSize(width: 720, height: 720), anchoredAt: corner))
        XCTAssertEqual(section, CGRect(x: 1220, y: 660, width: 720, height: 720))
        XCTAssertEqual(PanelPlacement.frame(anchoredAt: corner, size: CGSize(width: 940, height: 700), visible: screen),
                       CGRect(x: 1000, y: 680, width: 940, height: 700))
    }
}
