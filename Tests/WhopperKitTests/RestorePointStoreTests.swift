import Foundation
import XCTest
@testable import WhopperKit

final class RestorePointStoreTests: XCTestCase {
    func testDeduplicationRetentionAndUnreadablePoints() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = RestorePointStore(directory: folder)
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let calendar = Calendar(identifier: .gregorian)
        for day in 0..<40 {
            for visit in 0..<2 {
                let backup = WhopperBackup(madeWithKeyID: "local", appVersion: "1",
                                           files: [.audio: Data("{\"value\":\(2 * day + visit)}".utf8)])
                let date = start.addingTimeInterval(Double(day * 86_400 + visit))
                XCTAssertTrue(try store.keep(backup, reason: .editing, now: date, calendar: calendar))
                XCTAssertFalse(try store.keep(backup, reason: .restore, now: date, calendar: calendar))
            }
        }
        let points = try store.list()
        XCTAssertEqual(points.count, 40)
        let newest = try XCTUnwrap(points.first)
        let oldest = try XCTUnwrap(points.last)
        let file = oldest.id.appendingPathComponent("settings.whoprrr-backup")
        try Data("broken".utf8).write(to: file)
        let newerFile = newest.id.appendingPathComponent("settings.whoprrr-backup")
        try Data("{\"formatVersion\":999}".utf8).write(to: newerFile)
        let later = start.addingTimeInterval(90 * 86_400)
        try store.keep(WhopperBackup(madeWithKeyID: "local", appVersion: "1", files: [:]),
                       reason: .editing, now: later, calendar: calendar)
        XCTAssertEqual(try Data(contentsOf: file), Data("broken".utf8))
        let remaining = try store.list()
        XCTAssertEqual(remaining.count, 22)
        XCTAssertTrue(remaining.contains { if case .newer = $0.contents { return $0.id == newest.id }; return false })
    }
}
