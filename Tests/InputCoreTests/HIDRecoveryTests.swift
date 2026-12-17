import XCTest
@testable import InputCore

final class HIDRecoveryTests: XCTestCase {
    private let caps = HIDMapping(src: HIDMapping.capsLock, dst: HIDMapping.f18)
    private let old = HIDMapping(src: HIDMapping.capsLock, dst: 42)
    private let other = HIDMapping(src: 11, dst: 12)
    private let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var current: [HIDMapping] = []
    private var failRead = false, failWrite = false
    private var writes = 0

    override func tearDown() { try? FileManager.default.removeItem(at: directory) }

    private func launch() -> HIDUtil {
        HIDUtil(directory: directory) { [unowned self] args in
            if args == ["property", "--get", "UserKeyMapping"] {
                let body = current.map {
                    "{\nHIDKeyboardModifierMappingSrc = \($0.src);\nHIDKeyboardModifierMappingDst = \($0.dst);\n}"
                }.joined(separator: ",\n")
                return (!failRead, "1 UserKeyMapping (\n\(body)\n)")
            }
            XCTAssertEqual(args.prefix(2), ["property", "--set"])
            writes += 1
            guard !failWrite, let obj = try? JSONDecoder().decode([String: [[String: UInt64]]].self, from: Data(args[2].utf8)),
                  let mappings = obj["UserKeyMapping"] else { return (false, "") }
            current = mappings.map { HIDMapping(src: $0["HIDKeyboardModifierMappingSrc"]!, dst: $0["HIDKeyboardModifierMappingDst"]!) }
            return (true, "")
        }
    }

    func testCrashThenRelaunchAndQuit() {
        current = [old]
        XCTAssertTrue(launch().apply([caps]))
        let restarted = launch()
        XCTAssertTrue(restarted.apply([caps]))
        XCTAssertTrue(restarted.restore())
        XCTAssertEqual(current, [old])
    }

    func testCrashWithRuleRemovedKeepsOtherToolsChanges() {
        current = [old, other]
        XCTAssertTrue(launch().apply([caps]))
        XCTAssertEqual(Set(current), [caps, other])
        current = [caps, HIDMapping(src: 11, dst: 15)]
        XCTAssertTrue(launch().restore())
        XCTAssertEqual(Set(current), [old, HIDMapping(src: 11, dst: 15)])
    }

    func testSecondInstanceCannotUndoLiveOwner() {
        let first = launch(), second = launch()
        XCTAssertTrue(first.apply([caps]))
        XCTAssertFalse(second.restore())
        XCTAssertFalse(second.apply([other]))
        XCTAssertEqual(current, [caps])
        XCTAssertTrue(first.restore())
        XCTAssertTrue(second.apply([other]))
        XCTAssertTrue(second.restore())
        XCTAssertEqual(current, [])
    }

    func testRebootDoesNotResurrectDisplacedMapping() {
        current = [old]
        XCTAssertTrue(launch().apply([caps]))
        current = []
        XCTAssertTrue(launch().restore())
        XCTAssertEqual(writes, 1)
        XCTAssertEqual(current, [])
    }

    func testSameSourceEditedAfterCrashWins() {
        current = [old]
        XCTAssertTrue(launch().apply([caps]))
        current = [HIDMapping(src: caps.src, dst: 99)]
        XCTAssertTrue(launch().restore())
        XCTAssertEqual(current, [HIDMapping(src: caps.src, dst: 99)])
        XCTAssertEqual(writes, 1)
    }

    func testMissingAndCorruptJournalNeverGuess() throws {
        current = [caps]
        XCTAssertTrue(launch().restore())
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data("bad".utf8).write(to: directory.appendingPathComponent("hid-recovery.json"))
        XCTAssertFalse(launch().restore())
        XCTAssertEqual(writes, 0)
        XCTAssertEqual(current, [caps])
    }

    func testFailedReadNeverClobbersAndFailedRestoreCanRetry() {
        current = [other]
        let owner = launch()
        failRead = true
        XCTAssertFalse(owner.apply([caps]))
        XCTAssertEqual(writes, 0)
        failRead = false
        XCTAssertTrue(owner.apply([caps]))
        failWrite = true
        XCTAssertFalse(owner.restore())
        failWrite = false
        XCTAssertTrue(owner.restore())
        XCTAssertEqual(current, [other])
    }

    func testFailedApplyThenRetryAndChangeRules() {
        let owner = launch()
        current = [old]
        failWrite = true
        XCTAssertFalse(owner.apply([caps]))
        failWrite = false
        XCTAssertTrue(owner.apply([caps]))
        XCTAssertTrue(owner.apply([other]))
        XCTAssertEqual(Set(current), [other, old])
        current.append(HIDMapping(src: 23, dst: 24))
        XCTAssertTrue(owner.restore())
        XCTAssertEqual(Set(current), [old, HIDMapping(src: 23, dst: 24)])
    }

    func testRelaunchDoesNotReapplyOverAReplacement() {
        XCTAssertTrue(launch().apply([caps]))
        current = [old, other]
        let owner = launch()
        XCTAssertTrue(owner.apply([caps]))
        XCTAssertTrue(owner.apply([caps]))
        XCTAssertTrue(owner.restore())
        XCTAssertEqual(current, [old, other])
        XCTAssertEqual(writes, 1)
    }

    func testPartialTableNeverReplacesOtherMappings() {
        let owner = HIDUtil(directory: directory) { args in
            XCTAssertEqual(args, ["property", "--get", "UserKeyMapping"])
            return (true, "1 UserKeyMapping (null)\n2 UserKeyMapping (\n{\nHIDKeyboardModifierMappingSrc = 42;")
        }
        XCTAssertFalse(owner.apply([caps]))
    }

    func testRecordExistsBeforeFirstWriteAndSurvivesFailedCleanup() throws {
        let record = directory.appendingPathComponent("hid-recovery.json")
        var owner: HIDUtil? = HIDUtil(directory: directory) { args in
            if args.contains("--get") { return (true, "1 UserKeyMapping (null)") }
            XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
            return (true, "")
        }
        XCTAssertEqual(owner?.apply([caps]), true)
        owner = nil
        current = [caps]
        failWrite = true
        XCTAssertFalse(launch().restore())
        XCTAssertTrue(FileManager.default.fileExists(atPath: record.path))
        failWrite = false
        XCTAssertTrue(launch().restore())
        XCTAssertEqual(current, [])
        XCTAssertFalse(FileManager.default.fileExists(atPath: record.path))
    }
}
