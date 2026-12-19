import XCTest
@testable import WindowCore

private final class FakeWindow: ManagedWindow {
    var rect = CGRect(x: 80, y: 90, width: 840, height: 540)
    var afterNextRead: (() -> Void)?
    var frame: CGRect? {
        let read = rect
        let callback = afterNextRead
        afterNextRead = nil
        callback?()
        return read
    }
    var appName: String? { "Test app" }
    var isFullScreen = false, canResize = true, fails = false
    var minimum = CGSize.zero
    var delayed = false
    var writes = 0
    func matches(_ other: ManagedWindow) -> Bool { other as? FakeWindow === self }
    func setFrame(_ target: CGRect) -> Bool {
        writes += 1
        if fails { return false }
        if delayed { return true }
        rect = target
        rect.size = CGSize(width: max(target.width, minimum.width), height: max(target.height, minimum.height))
        return true
    }
    func move(to origin: CGPoint) -> Bool { rect.origin = origin; return true }
}

@MainActor
final class WindowOperationTests: XCTestCase {
    private let visible = CGRect(x: 0, y: 30, width: 1200, height: 900)
    private let window = FakeWindow()
    private var reports: [WindowManager.Outcome] = []
    private var nextReport: XCTestExpectation?
    private func waitForReport(count: Int = 1) async {
        guard reports.count < count else { return }
        let report = expectation(description: "Window outcome #\(count)")
        report.expectedFulfillmentCount = count - reports.count
        nextReport = report
        await fulfillment(of: [report], timeout: 5)
        nextReport = nil
    }

    private lazy var manager: WindowManager = {
        let manager = WindowManager()
        manager.trusted = { true }
        manager.focused = { [window] in window }
        manager.displays = { [visible] in [ScreenRect(frame: visible, visible: visible)] }
        manager.onOutcome = { [weak self] outcome, _ in
            self?.reports.append(outcome)
            self?.nextReport?.fulfill()
        }
        return manager
    }()

    func testShortcutReportsFailures() async {
        manager.trusted = { false }
        manager.perform(.leftHalf)
        manager.trusted = { true }
        window.isFullScreen = true
        manager.perform(.leftHalf)
        window.isFullScreen = false
        window.canResize = false
        manager.perform(.leftHalf)
        window.canResize = true
        window.fails = true
        manager.perform(.leftHalf)
        XCTAssertEqual(reports, [.noAccess, .fullScreen, .notResizable, .failed])
    }

    func testIgnoredResizeAtTargetOriginIsLimitedWithoutRepositioning() async {
        let original = window.rect
        window.delayed = true
        manager.perform(.rightHalf)
        window.rect = CGRect(x: 600, y: 30, width: 450, height: 500)
        await waitForReport()
        XCTAssertEqual(reports, [.limited])
        XCTAssertEqual(window.rect.origin, CGPoint(x: 600, y: 30))
        window.delayed = false
        manager.perform(.restore)
        XCTAssertEqual(window.rect, original)
    }

    func testSmallerTerminalGridWithinToleranceIsAccepted() async {
        window.delayed = true
        manager.perform(.leftHalf)
        window.rect = CGRect(x: 0, y: 30, width: 588, height: 878)
        await waitForReport()
        XCTAssertEqual(reports, [.done])
    }

    func testMinimumSizeHonorsOuterEdges() async {
        window.minimum = CGSize(width: 750, height: 600)
        manager.perform(.bottomRight)
        await waitForReport()
        XCTAssertEqual(window.rect, CGRect(x: 450, y: 330, width: 750, height: 600))
        XCTAssertEqual(reports, [.limited])
    }

    func testDragRestoresSizeUnderPointer() async {
        let original = window.rect
        manager.perform(.rightHalf)
        let start = window.rect
        window.rect.origin.x -= 100
        let saved = manager.beginDrag(window, start: start, down: CGPoint(x: 1050, y: 42), cursor: CGPoint(x: 950, y: 80))
        XCTAssertEqual(saved, original)
        XCTAssertEqual(window.rect, CGRect(x: 320, y: 68, width: 840, height: 540))
    }

    func testLateFrameDoesNotTriggerAMinimumSizeWarning() async {
        window.delayed = true
        manager.perform(.rightHalf)
        // Deliver the late frame only after the first asynchronous check saw the old one.
        window.afterNextRead = { [unowned self] in
            XCTAssertTrue(reports.isEmpty)
            window.rect = CGRect(x: 600, y: 30, width: 600, height: 900)
        }
        await waitForReport()
        XCTAssertEqual(reports, [.done])
    }

    func testUnchangedSnapCyclesThenRestoresOriginal() async {
        let original = window.rect
        for width: CGFloat in [600, 800, 400] {
            manager.perform(.leftHalf)
            XCTAssertEqual(window.rect.width, width)
        }
        manager.perform(.restore)
        XCTAssertEqual(window.rect, original)
    }

    func testDragLeavesManualResizeAlone() async {
        manager.perform(.leftHalf)
        window.rect.size.width += 20
        let start = window.rect
        window.rect.origin.x += 90
        XCTAssertEqual(manager.beginDrag(window, start: start, down: .zero, cursor: CGPoint(x: 90, y: 0)), start)
        XCTAssertEqual(window.writes, 1)
    }

    func testDragIntoAnotherZoneAndRestore() async {
        let original = window.rect
        manager.perform(.leftHalf)
        let start = window.rect
        window.rect.origin.x += 30
        let saved = manager.beginDrag(window, start: start, down: CGPoint(x: 30, y: 42), cursor: CGPoint(x: 60, y: 42))
        let other = CGRect(x: -1200, y: -300, width: 1200, height: 800)
        manager.drop(window, action: .rightHalf, screen: ScreenRect(frame: other, visible: other), original: saved)
        XCTAssertEqual(window.rect, CGRect(x: -600, y: -300, width: 600, height: 800))
        manager.perform(.restore)
        XCTAssertEqual(window.rect, original)
    }

    func testDragCanBeDisabledAndOldSettingsDefaultOn() async throws {
        let old = Data(#"{"shortcutsEnabled":true,"custom":{},"disabled":[],"gap":0,"cycleHalves":true,"snapByDrag":true}"#.utf8)
        var settings = try JSONDecoder().decode(WindowSettings.self, from: old)
        XCTAssertTrue(settings.restoreOnDrag)
        settings.restoreOnDrag = false
        manager.settings = try JSONDecoder().decode(WindowSettings.self, from: JSONEncoder().encode(settings))
        manager.perform(.leftHalf)
        let start = window.rect
        window.rect.origin.x += 40
        _ = manager.beginDrag(window, start: start, down: .zero, cursor: CGPoint(x: 40, y: 0))
        XCTAssertEqual(window.writes, 1)
    }

    func testOversizeDragDropKeepsTitleBarOnTargetDisplay() async {
        let other = CGRect(x: -1200, y: -300, width: 1200, height: 800)
        window.minimum = CGSize(width: 1500, height: 1200)
        manager.drop(window, action: .bottomRight, screen: ScreenRect(frame: other, visible: other), original: window.rect)
        await waitForReport()
        XCTAssertEqual(window.rect.origin, other.origin)
        XCTAssertEqual(reports, [.limited])
    }

    func testTerminalRoundingStillCyclesAndNewActionCancelsCheck() async {
        window.minimum = CGSize(width: 610, height: 0)
        manager.perform(.leftHalf)
        await waitForReport()
        XCTAssertEqual(reports, [.done])
        manager.perform(.leftHalf)
        XCTAssertEqual(window.rect.width, 800)
        manager.perform(.rightHalf)
        manager.perform(.maximize)
        await waitForReport(count: 3)
        // The cancelled right-half check must stay silent past its settling interval.
        let extra = expectation(description: "No superseded window outcome")
        extra.isInverted = true
        nextReport = extra
        await fulfillment(of: [extra], timeout: 0.55)
        nextReport = nil
        XCTAssertEqual(window.rect, visible)
        XCTAssertEqual(reports, [.done, .done, .done])
    }
}
