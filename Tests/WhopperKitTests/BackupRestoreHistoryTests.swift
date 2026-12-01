import XCTest
@testable import WhopperKit

final class BackupRestoreHistoryTests: XCTestCase {
    func testUndoRestoresUntouchedFieldsAndPreservesLaterAudioEdits() throws {
        let before = backup(audio: #"{"mix":{"Music":12,"Browser":100},"mic":{"gain":0}}"#)
        let applied = backup(audio: #"{"mix":{"Music":35,"Browser":70},"mic":{"gain":3}}"#)
        let live = backup(audio: #"{"mix":{"Music":45,"Browser":70},"mic":{"gain":3,"enabled":true}}"#)

        let undo = BackupRestoreHistory(from: applied, to: before).applying(to: live)
        XCTAssertTrue(undo.preservedEdits)
        XCTAssertTrue(undo.backup.hasSameSettings(as:
            backup(audio: #"{"mix":{"Music":45,"Browser":100},"mic":{"gain":0,"enabled":true}}"#)))

        let redo = BackupRestoreHistory(from: undo.backup, to: live).applying(to: undo.backup)
        XCTAssertFalse(redo.preservedEdits)
        XCTAssertTrue(redo.backup.hasSameSettings(as: live))
    }

    func testConflictingRecipeAndPresetFilesStayTogether() {
        let before = backup(audio: nil, recipes: #"{"active":"desk"}"#, presets: #"{"desk":0}"#)
        let applied = backup(audio: nil, recipes: #"{"active":"travel"}"#, presets: #"{"travel":1}"#)
        let live = backup(audio: nil, recipes: #"{"active":"travel"}"#, presets: #"{"travel":2}"#)
        let undo = BackupRestoreHistory(from: applied, to: before).applying(to: live)
        XCTAssertTrue(undo.preservedEdits)
        XCTAssertTrue(undo.backup.hasSameSettings(as: live))
    }

    private func backup(audio: String?, recipes: String? = nil, presets: String? = nil) -> WhopperBackup {
        var files: [WhopperBackup.Component: Data] = [:]
        files[.audio] = audio.map { Data($0.utf8) }
        files[.recipes] = recipes.map { Data($0.utf8) }
        files[.presets] = presets.map { Data($0.utf8) }
        return WhopperBackup(madeWithKeyID: WhopperBackup.localKeyID, appVersion: "test", files: files)
    }
}
