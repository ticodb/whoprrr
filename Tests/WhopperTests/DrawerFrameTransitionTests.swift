import CoreGraphics
import XCTest
@testable import Whopper

final class DrawerFrameTransitionTests: XCTestCase {
    private let visible = CGRect(x: -1920, y: -300, width: 1920, height: 820)
    private let corner = CGPoint(x: -120, y: 490)
    private let overview = CGRect(x: -520, y: 140, width: 400, height: 350)

    func testSectionFrameChangesOriginAndSizeTogether() throws {
        var resize = DrawerFrameTransition()
        let size = CGSize(width: 720, height: 720)
        let section = try XCTUnwrap(resize.begin(from: overview, size: size, corner: corner, visible: visible))
        XCTAssertEqual(section.frame, CGRect(x: -840, y: -230, width: 720, height: 720))
        XCTAssertNil(resize.begin(from: overview, size: size, corner: corner, visible: visible))
        XCTAssertTrue(resize.finish(section))
        XCTAssertNil(resize.begin(from: section.frame, size: size, corner: corner, visible: visible))
    }

    func testReversalSupersedesTheOriginalCompletion() throws {
        var resize = DrawerFrameTransition()
        let size = CGSize(width: 720, height: 720)
        let section = try XCTUnwrap(resize.begin(from: overview, size: size, corner: corner, visible: visible))
        let progress = CGRect(x: -680, y: -45, width: 560, height: 535)
        let back = try XCTUnwrap(resize.begin(from: progress, size: overview.size, corner: corner, visible: visible))
        XCTAssertEqual(back.frame, overview)
        XCTAssertFalse(resize.finish(section))
        XCTAssertEqual(resize.pending, back)
        XCTAssertTrue(resize.finish(back))
        XCTAssertNil(resize.pending)
    }

    func testDrawerStaysWithinTheDisplayAtItsLeftEdge() throws {
        var resize = DrawerFrameTransition()
        let edge = CGPoint(x: -1500, y: 490)
        let change = try XCTUnwrap(resize.begin(from: overview, size: CGSize(width: 720, height: 720),
                                               corner: edge, visible: visible))
        XCTAssertTrue(visible.contains(change.frame))
        XCTAssertEqual(change.frame.minX, visible.minX)
        XCTAssertEqual(change.frame.maxY, edge.y)
    }
}
