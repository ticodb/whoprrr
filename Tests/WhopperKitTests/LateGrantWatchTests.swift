import XCTest
@testable import WhopperKit

final class LateGrantWatchTests: XCTestCase {
    func testRestartsOnceWhenAMissingPermissionArrives() {
        var watch = LateGrantWatch()
        XCTAssertFalse(watch.grantArrived(.notDetermined))
        XCTAssertFalse(watch.grantArrived(.denied))
        XCTAssertTrue(watch.grantArrived(.granted))
        XCTAssertFalse(watch.grantArrived(.granted))
    }

    func testAPermissionAlreadyThereOrUnreadableNeverRestarts() {
        var watch = LateGrantWatch()
        XCTAssertFalse(watch.grantArrived(.granted))
        XCTAssertFalse(watch.grantArrived(.unknown))
        XCTAssertFalse(watch.grantArrived(.granted))
        XCTAssertFalse(watch.wasMissing)
    }
}
