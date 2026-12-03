import AppKit
import WhopperKit
import XCTest
@testable import Whopper

final class PermissionRefreshTests: XCTestCase {
    @MainActor
    func testLaunchActivationWakeAndOpeningSurfacesReadFreshStatuses() async {
        let checker = CountingChecker()
        let activation = NotificationCenter()
        let wake = NotificationCenter()
        let refresh = PermissionRefresh(checker: checker)
        var events: [PermissionRefresh.Event] = []
        let notified = expectation(description: "activation and wake refreshed")
        notified.expectedFulfillmentCount = 2
        refresh.onRefresh = { event, statuses in
            events.append(event)
            XCTAssertEqual(Set(statuses.keys), Set(Permission.allCases))
            if event == .activation || event == .wake { notified.fulfill() }
        }

        refresh.start(activationCenter: activation, wakeCenter: wake)
        activation.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        wake.post(name: NSWorkspace.didWakeNotification, object: nil)
        await fulfillment(of: [notified], timeout: 1)
        refresh.refresh(.drawerOpened)
        refresh.refresh(.windowOpened)

        XCTAssertEqual(events, [.launch, .activation, .wake, .drawerOpened, .windowOpened])
        for permission in Permission.allCases { XCTAssertEqual(checker.reads[permission], 5) }
    }

    @MainActor
    func testPollingReadsOnlyVisibleGrantsAndStopsWhenSurfacesClose() async throws {
        let checker = CountingChecker()
        let refresh = PermissionRefresh(checker: checker, interval: 0.01)
        refresh.start(activationCenter: NotificationCenter(), wakeCenter: NotificationCenter())
        let initial = checker.reads
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(checker.reads, initial)

        let pending = expectation(description: "assistant observes a grant on the next tick")
        var observedGrant = false
        refresh.onRefresh = { event, statuses in
            XCTAssertEqual(event, .visibleGrant)
            XCTAssertEqual(Set(statuses.keys), [.accessibility, .microphone])
            if statuses[.accessibility] == .granted, !observedGrant {
                observedGrant = true
                pending.fulfill()
            }
        }
        refresh.setVisible(.assistant) { [.accessibility] }
        refresh.setVisible(.setup) { [.microphone] }
        checker.statuses[.accessibility] = .granted
        await fulfillment(of: [pending], timeout: 1)
        XCTAssertEqual(checker.reads[.camera], initial[.camera])
        XCTAssertGreaterThan(checker.reads[.accessibility, default: 0], initial[.accessibility, default: 0])

        let setupOnly = expectation(description: "setup keeps polling after assistant closes")
        let beforeClose = checker.reads[.microphone, default: 0]
        refresh.onRefresh = { _, statuses in
            XCTAssertEqual(Set(statuses.keys), [.microphone])
            if checker.reads[.microphone] == beforeClose + 1 { setupOnly.fulfill() }
        }
        refresh.setVisible(.assistant, grants: nil)
        await fulfillment(of: [setupOnly], timeout: 1)
        refresh.setVisible(.setup, grants: nil)
        let afterClose = checker.reads
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(checker.reads, afterClose)
    }
}

private final class CountingChecker: PermissionChecking, @unchecked Sendable {
    var reads: [Permission: Int] = [:]
    var statuses: [Permission: PermissionStatus] = [:]

    func status(_ permission: Permission) -> PermissionStatus {
        reads[permission, default: 0] += 1
        return statuses[permission] ?? .denied
    }
}
