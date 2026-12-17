import WindowCore
import AppKit
import SwiftUI
import XCTest
@testable import Whopper

@MainActor
final class WindowNoticeTests: XCTestCase {
    func testManagerAlreadyRunning() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let center = NotificationCenter()
        var ids = ["com.knollsoft.Rectangle", "com.crowdcafe.windowmagnet"]
        var reads = 0
        func make() -> WindowManagerNotice {
            WindowManagerNotice(defaults: defaults, center: { center }, runningIDs: { reads += 1; return ids })
        }
        let notice = make()
        notice.update(enabled: false)
        XCTAssertEqual(reads, 0)
        notice.update(enabled: true)
        XCTAssertEqual(notice.name, "Rectangle")
        notice.dismiss()
        XCTAssertEqual(notice.name, "Magnet")
        notice.update(enabled: false)
        XCTAssertNil(notice.name)
        let next = make()
        ids = ["com.knollsoft.Rectangle", "org.example.Other"]
        next.update(enabled: true)
        XCTAssertNil(next.name)
        ids.append("com.crowdcafe.windowmagnet")
        center.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        await Task.yield()
        XCTAssertEqual(next.name, "Magnet")
        ids.removeLast()
        center.post(name: NSWorkspace.didTerminateApplicationNotification, object: nil)
        await Task.yield()
        XCTAssertNil(next.name)
        next.update(enabled: false)
        let before = reads
        center.post(name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        await Task.yield()
        XCTAssertEqual(reads, before)
    }

    func testWarningRendersInNarrowAndWidePanels() async throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let notice = WindowManagerNotice(defaults: defaults, center: { NotificationCenter() },
                                         runningIDs: { ["com.knollsoft.Rectangle"] })
        notice.update(enabled: true)
        for width: CGFloat in [320, 680] {
            for scheme in [ColorScheme.light, .dark] {
                let view = WindowShortcutWarning(notice: notice, turnOff: {})
                    .frame(width: width).environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: view)
                let image = try XCTUnwrap(renderer.cgImage)
                XCTAssertEqual(image.width, Int(width))
                XCTAssertLessThan(image.height, 180)
                XCTAssertGreaterThan(image.height, 32)
            }
        }
    }

    func testMessagesNameTheAppAndEmptyShortcutsStaySilent() async {
        XCTAssertNil(WindowModel.message(for: .noWindow, name: nil))
        XCTAssertNil(WindowModel.message(for: .done, name: nil))
        let name = String(repeating: "Very long name ", count: 6)
        for result in [WindowCore.WindowManager.Outcome.fullScreen, .notResizable, .limited, .failed] {
            XCTAssertTrue(WindowModel.message(for: result, name: name)?.contains(name) == true)
        }
    }
}
