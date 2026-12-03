import AppKit
import AudioCore
import ClipboardCore
import DisplayCore
import InputCore
import UniformTypeIdentifiers
import WhopperKit
import WindowCore

struct BackupSummary: Equatable {
    let recipes: Int
    let presets: Int
    let devices: Int

    var description: String {
        "\(count(recipes, "recipe")), \(count(presets, "saved copy", plural: "saved copies")) and settings for \(count(devices, "device"))"
    }

    private func count(_ number: Int, _ singular: String, plural: String? = nil) -> String {
        "\(number) \(number == 1 ? singular : plural ?? singular + "s")"
    }
}

struct BackupContents {
    let backup: WhopperBackup
    let recipes: [Recipe]
    let displayPresets: [Preset]
    let summary: BackupSummary
    let liveSections: [String: Data]

    init(_ backup: WhopperBackup) throws {
        self.backup = backup
        recipes = try backup.recipeContents()
        displayPresets = try backup[.displayPresets].map(PresetStore.decode) ?? []
        let learned = try backup[.displayLearned].map(LearnedStore.decode) ?? []
        try backup.validateDraft()
        let decoder = JSONDecoder()
        let audio = try backup[.audio].map { try decoder.decode(AudioSettings.self, from: $0) }
        let input = try backup[.input].map { try decoder.decode(InputSettings.self, from: $0) }
        if let data = backup[.windows] { _ = try decoder.decode(WindowSettings.self, from: data) }
        if let data = backup[.clipboard] { _ = try decoder.decode(ClipboardSettings.self, from: data) }

        var devices = Set<String>()
        if let audio {
            devices.formUnion(audio.eq.profiles.keys.map { "audio:\($0)" })
            devices.formUnion(audio.keepAlive.keys.map { "audio:\($0)" })
            devices.formUnion(audio.inputPin.preferredUIDs.map { "audio:\($0)" })
            if let uid = audio.eq.targetUID { devices.insert("audio:\(uid)") }
            if let uid = audio.mic.sourceUID { devices.insert("audio:\(uid)") }
        }
        if let input {
            devices.formUnion(input.rules.flatMap(\.keyboardTypes).map { "keyboard:\($0)" })
        }
        for display in displayPresets.map(\.identity) + learned.map(\.identity) {
            devices.insert("display:\(display.vendor):\(display.model):\(display.alphaSerial ?? String(display.serial))")
        }
        summary = BackupSummary(recipes: recipes.count, presets: try backup.presetCount() + displayPresets.count,
                                devices: devices.count)
        liveSections = ["audio": backup[.audio], "input": backup[.input],
                        "windows": backup[.windows], "clipboard": backup[.clipboard]].compactMapValues { $0 }
    }
}

@MainActor
final class BackupController: ObservableObject {
    enum Action { case export, restore, take }

    struct Review: Identifiable {
        let id = UUID()
        let action: Action
        let fileName: String
        let contents: BackupContents
        var current: BackupSummary?
        var comparison: BackupComparison?
        var baseline: WhopperBackup?
    }

    enum Problem: Equatable {
        case newer
        case picklsssNeeded
        case message(String)
    }

    @Published var review: Review? {
        didSet { if oldValue?.id != review?.id { reviewFailure = nil; reviewNeedsRefresh = false } }
    }
    @Published private(set) var reviewFailure: String?
    @Published private(set) var reviewNeedsRefresh = false
    @Published private(set) var undoHistory: [RestoreEntry] = []
    @Published private(set) var redoHistory: [RestoreEntry] = []
    struct RestoreEntry: Identifiable {
        let id = UUID()
        let title: String
        let date = Date()
        let change: BackupRestoreHistory
    }

    var canUndoRestore: Bool { !undoHistory.isEmpty }
    var canRedoRestore: Bool { !redoHistory.isEmpty }
    @Published var problem: Problem?
    @Published var status: String? {
        didSet { pointRestoreToast = nil }
    }
    @Published private(set) var pointRestoreToast: UUID?

    func dismissPointRestoreToast() {
        status = nil
    }
    @Published private(set) var pointFailure: String?
    private var failedPoint: (WhopperBackup, RestorePointStore.Reason)?
    private var visitStart: WhopperBackup?
    private static let pointQueue = DispatchQueue(label: "gg.tico.whoprrr.restore-points", qos: .utility)
    private static let points = RestorePointStore(directory: directory.appendingPathComponent("Restore Points")) {
        do { _ = try BackupContents($0) }
        catch PresetStoreError.unsupportedVersion(let version) { throw WhopperBackup.Problem.newerVersion(version) }
    }

    func beginEditingVisit() {
        guard visitStart == nil else { return }
        visitStart = try? Self.files.capture(keyID: WhopperBackup.localKeyID, appVersion: AppInfo.version)
    }

    func endEditingVisit() {
        guard let start = visitStart else { return }
        visitStart = nil
        Shared.audio.syncPluginStates()
        guard Shared.saveBar.flush() else { return }
        do {
            let current = try localBackup()
            guard !current.hasSameSettings(as: start) else { return }
            let store = Self.points
            Self.pointQueue.async { [weak self] in
                do { try store.keep(current, reason: .editing, now: current.createdAt) }
                catch {
                    Task { @MainActor in self?.reportPointFailure(error, backup: current, reason: .editing) }
                }
            }
        } catch { reportPointFailure(error) }
    }

    func before(_ reason: RestorePointStore.Reason) {
        do {
            Shared.audio.syncPluginStates()
            guard Shared.saveBar.flush() else { throw RestoreFailure.pendingEdits }
            try keepPoint(localBackup(), reason: reason)
        } catch {
            if pointFailure == nil { reportPointFailure(error) }
        }
    }

    var canRetryPoint: Bool { failedPoint != nil }

    func retryPoint() {
        guard let (backup, reason) = failedPoint else { return }
        try? keepPoint(backup, reason: reason)
    }

    private func keepPoint(_ backup: WhopperBackup, reason: RestorePointStore.Reason) throws {
        let store = Self.points
        do {
            _ = try Self.pointQueue.sync { try store.keep(backup, reason: reason, now: backup.createdAt) }
            pointFailure = nil
            failedPoint = nil
        } catch {
            reportPointFailure(error, backup: backup, reason: reason)
            throw error
        }
    }

    private func reportPointFailure(_ error: Error, backup: WhopperBackup? = nil,
                                    reason: RestorePointStore.Reason = .editing) {
        let diskFull = (error as? CocoaError)?.code == .fileWriteOutOfSpace
        pointFailure = diskFull ? "Could not keep a restore point. The disk is full." : "Could not keep a restore point."
        failedPoint = backup.map { ($0, reason) }
    }

    private func localBackup() throws -> WhopperBackup {
        guard Shared.audio.flushMixerSettings() else { throw RestoreFailure.pendingEdits }
        return try Self.files.capture(keyID: WhopperBackup.localKeyID, appVersion: AppInfo.version)
    }

    static func finishPendingPoints() { pointQueue.sync {} }

    private var waitingForActivation: URL?

    private static let directory = JSONStore<WhopperBackup>.directory()
    private static let fileType = UTType(filenameExtension: WhopperBackup.fileExtension)
        ?? UTType(importedAs: "gg.tico.whoprrr.backup", conformingTo: .json)
    private static let files = WhopperBackupFiles(urls: [
        .recipes: directory.appendingPathComponent("recipes.json"),
        .presets: directory.appendingPathComponent("presets.json"),
        .audio: directory.appendingPathComponent("audio.json"),
        .input: directory.appendingPathComponent("input.json"),
        .windows: directory.appendingPathComponent("windows.json"),
        .clipboard: directory.appendingPathComponent("clipboard.json"),
        .saveDraft: directory.appendingPathComponent("save-draft.json"),
        .displayPresets: PresetStore.defaultURL(),
        .displayLearned: LearnedStore.defaultURL(),
    ], journal: directory.appendingPathComponent("backup-restore-in-progress.json"))

    static func recoverInterruptedRestore() throws { try files.recoverInterruptedRestore() }

    private var keyID: String? { LicenseController.shared.currentPass?.kid }

    func prepareExport() {
        Shared.showWindow(page: .backups)
        guard let keyID else { problem = .message("Activate Whoprrr to make a backup with your key."); return }
        do {
            let backup = try capture(keyID)
            let name = "Whoprrr backup \(backup.createdAt.ISO8601Format().prefix(10)).\(WhopperBackup.fileExtension)"
            review = Review(action: .export, fileName: name, contents: try BackupContents(backup))
        } catch { show(error) }
    }

    func save(_ item: Review) {
        Shared.showWindow(page: .backups)
        let panel = NSSavePanel()
        panel.allowedContentTypes = [Self.fileType]
        panel.nameFieldStringValue = item.fileName
        panel.directoryURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try item.contents.backup.encoded().write(to: url, options: .atomic)
            review = nil
            status = "Backup saved. It opens on Macs with your key."
        } catch {
            review = nil
            show(error)
        }
    }

    func chooseFile() {
        Shared.showWindow(page: .backups)
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [Self.fileType]
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        open(url)
    }

    func open(_ url: URL) {
        guard LicenseController.shared.canRun else {
            waitingForActivation = url
            Shared.showWindow(page: .backups)
            return
        }
        Shared.showWindow(page: .backups)
        review = nil
        before(.opening)
        do {
            let backup = try WhopperBackup.decode(Data(contentsOf: url, options: .mappedIfSafe))
            let contents = try BackupContents(backup)
            let own = PicklsssLock.isOwnFile(madeBy: backup.madeWithKeyID, pass: LicenseController.shared.currentPass, ownKeyIDs: LicenseController.shared.ownKeyIDs)
            let baseline = own ? try localBackup() : nil
            let current = try baseline.map { try BackupContents($0).summary }
            let comparison = try baseline.map { try compare(current: $0, target: backup) }
            review = Review(action: own ? .restore : .take, fileName: url.lastPathComponent, contents: contents,
                            current: current, comparison: comparison, baseline: baseline)
        } catch { show(error) }
    }

    func openAfterActivation() {
        guard let url = waitingForActivation else { return }
        waitingForActivation = nil
        open(url)
    }

    func restore(_ item: Review, picked: Set<BackupComparison.Line.ID>) {
        reviewFailure = nil
        reviewNeedsRefresh = false
        let license = LicenseController.shared
        guard license.canRun, let keyID, PicklsssLock.isOwnFile(madeBy: item.contents.backup.madeWithKeyID, pass: license.currentPass,
                                                     ownKeyIDs: license.ownKeyIDs) else {
            reviewFailure = "Your activation changed. Close this review, then reopen the backup."
            return
        }
        guard let comparison = item.comparison, !picked.isEmpty else { return }
        if let change = applyRestore({ current in
            guard let baseline = item.baseline, current.hasSameSettings(as: baseline) else { throw RestoreFailure.changed }
            if comparison.lines.allSatisfy({ picked.contains($0.id) }) { return item.contents.backup }
            let partial = comparison.restoring(picked)
            let files = Dictionary(uniqueKeysWithValues: WhopperBackup.Component.allCases.compactMap { part in
                partial[part].map { (part, $0) }
            })
            return WhopperBackup(madeWithKeyID: keyID, appVersion: partial.appVersion, files: files)
        }, reviewingFile: true) {
            record(change, title: item.fileName)
            review = nil
            Shared.nav.page = .backups
            status = "Restored \(picked.count) of \(comparison.lines.count) changes from \(item.fileName)."
        }
    }

    func refreshReview(_ item: Review) {
        guard item.action == .restore else { return }
        do {
            Shared.audio.syncPluginStates()
            guard Shared.saveBar.flush() else { throw RestoreFailure.pendingEdits }
            let current = try localBackup()
            let comparison = try compare(current: current, target: item.contents.backup)
            review = Review(action: .restore, fileName: item.fileName, contents: item.contents,
                            current: try BackupContents(current).summary, comparison: comparison, baseline: current)
        } catch {
            reviewFailure = "Couldn’t review the latest settings. Check that the data folder is available and try again."
        }
    }

    struct PointReview {
        let point: RestorePointStore.Point
        let current: WhopperBackup
        let comparison: BackupComparison
    }

    func listPoints() async throws -> [RestorePointStore.Point] {
        let store = Self.points
        return try await withCheckedThrowingContinuation { continuation in
            Self.pointQueue.async { continuation.resume(with: Result { try store.list() }) }
        }
    }

    func differenceCounts(for points: [RestorePointStore.Point]) throws -> [URL: Int] {
        let current = try Self.files.capture(keyID: WhopperBackup.localKeyID, appVersion: AppInfo.version)
        var counts: [URL: Int] = [:]
        for point in points {
            guard case .backup(let target) = point.contents else { continue }
            counts[point.id] = try? compare(current: current, target: target).lines.count
        }
        return counts
    }

    func compare(_ point: RestorePointStore.Point) throws -> PointReview? {
        guard case .backup(let target) = point.contents else { return nil }
        Shared.audio.syncPluginStates()
        guard Shared.saveBar.flush() else { throw RestoreFailure.pendingEdits }
        let current = try localBackup()
        _ = try BackupContents(current)
        return PointReview(point: point, current: current, comparison: try compare(current: current, target: target))
    }

    private func compare(current: WhopperBackup, target: WhopperBackup) throws -> BackupComparison {
        let encoder = JSONEncoder()
        return try BackupComparison(current: current, target: target, defaults: [
            .audio: encoder.encode(AudioSettings()), .input: encoder.encode(InputSettings()),
            .windows: encoder.encode(WindowSettings()), .clipboard: encoder.encode(ClipboardSettings())
        ])
    }

    func restore(_ review: PointReview, picked: Set<BackupComparison.Line.ID>) -> Bool {
        guard !picked.isEmpty else { return false }
        guard let change = applyRestore({ current in
            guard current.hasSameSettings(as: review.current) else { throw RestoreFailure.changed }
            return review.comparison.restoring(picked)
        }) else { return false }
        let title = RecipeWording.restorePointDate(review.point.date)
        record(change, title: title)
        status = "Restored \(picked.count) of \(review.comparison.lines.count) changes from \(title)."
        pointRestoreToast = UUID()
        return true
    }

    private func record(_ change: BackupRestoreHistory, title: String) {
        guard !change.from.hasSameSettings(as: change.to) else { return }
        undoHistory.append(RestoreEntry(title: title, change: change))
        if undoHistory.count > 10 { undoHistory.removeFirst() }
        redoHistory.removeAll()
    }

    func undoRestore() { moveRestore(redo: false) }
    func redoRestore() { moveRestore(redo: true) }

    private func moveRestore(redo: Bool) {
        guard let entry = (redo ? redoHistory : undoHistory).last else { return }
        var kept = false
        guard let applied = applyRestore({ current in
            let inverse = BackupRestoreHistory(from: entry.change.to, to: entry.change.from)
            let result = inverse.applying(to: current)
            kept = result.preservedEdits
            return result.backup
        }) else { return }
        let changed = !applied.from.hasSameSettings(as: applied.to)
        if redo {
            redoHistory.removeLast()
            if changed { undoHistory.append(RestoreEntry(title: entry.title, change: applied)) }
        } else {
            undoHistory.removeLast()
            if changed { redoHistory.append(RestoreEntry(title: entry.title, change: applied)) }
        }
        let action = redo ? "Redid restore from " : "Undid restore from "
        status = changed ? action + entry.title + (kept ? ". Later edits were kept." : ".")
            : "There were no remaining changes to \(redo ? "redo" : "undo")."
    }

    private enum RestoreFailure: LocalizedError, Equatable {
        case pendingEdits, changed
        var errorDescription: String? {
            switch self {
            case .pendingEdits: "Could not save your current edits. Try saving them again before restoring."
            case .changed: "Your settings changed. Open the backup or restore point again to see the latest changes."
            }
        }
    }

    private func applyRestore(_ target: (WhopperBackup) throws -> WhopperBackup,
                              reviewingFile: Bool = false) -> BackupRestoreHistory? {
        do {
            Shared.audio.syncPluginStates()
            var change: BackupRestoreHistory?
            guard try Shared.recipes.replaceLiveSettings({
                guard Shared.audio.flushMixerSettings() else { throw RestoreFailure.pendingEdits }
                try Self.recoverInterruptedRestore()
                let current = try Self.files.capture(keyID: WhopperBackup.localKeyID, appVersion: AppInfo.version)
                let backup = try target(current)
                change = BackupRestoreHistory(from: current, to: backup)
                guard !backup.hasSameSettings(as: current) else { return }
                _ = try BackupContents(backup)
                try keepPoint(current, reason: .restore)
                let stamp = Date.now.ISO8601Format().replacingOccurrences(of: ":", with: "-")
                let recovery = Self.directory.appendingPathComponent("Backup Recovery", isDirectory: true)
                    .appendingPathComponent("Before restore \(stamp) \(UUID().uuidString).\(WhopperBackup.fileExtension)")
                try Self.files.restore(backup, keeping: current, at: recovery, recoveryKeyID: keyID)
                if backup[.audio] != current[.audio] { Shared.audio.reloadAfterBackup(preservePermission: backup.madeWithKeyID != WhopperBackup.localKeyID) }
                if backup[.input] != current[.input] { Shared.input.reloadAfterBackup() }
                if backup[.windows] != current[.windows] { Shared.windows.reloadAfterBackup() }
                if backup[.clipboard] != current[.clipboard] { Shared.clipboard.reloadAfterBackup() }
                if backup[.displayPresets] != current[.displayPresets] || backup[.displayLearned] != current[.displayLearned] {
                    Shared.model.reloadAfterBackup()
                }
                if backup[.recipes] != current[.recipes] { Shared.recipes.reloadAfterBackup() }
                if backup[.presets] != current[.presets] { Shared.presets.reloadAfterBackup(recipes: Shared.recipes) }
            }) else { throw RestoreFailure.pendingEdits }
            PicklsssController.shared.recomputeNotices()
            return change
        } catch {
            if reviewingFile {
                if let failure = error as? RestoreFailure {
                    reviewFailure = failure.errorDescription
                    reviewNeedsRefresh = failure == .changed
                } else {
                    reviewFailure = "Couldn’t restore these settings. Check that the data folder is writable, then try again with your selections."
                }
            } else { show(error) }
            return nil
        }
    }

    func take(_ item: Review, recipe: Recipe) {
        review = nil
        let action = PicklsssLock.Action.takeFromFile(madeBy: item.contents.backup.madeWithKeyID)
        guard PicklsssLock.decision(action, pass: LicenseController.shared.currentPass, ownKeyIDs: LicenseController.shared.ownKeyIDs) == .free else {
            problem = .picklsssNeeded
            return
        }
        var displays: [String: SharedDisplaySource] = [:]
        for preset in item.contents.displayPresets where displays[preset.name] == nil {
            displays[preset.name] = SharedDisplaySource(model: preset.identity.productName, values: preset.values)
        }
        let result = SharedSetupExport.export(title: recipe.name, line: "From a Whoprrr backup.", recipe: recipe, display: displays)
        guard let setup = result.setup else {
            problem = .message(result.violations.first?.message ?? "This recipe could not be opened as a shared setup.")
            return
        }
        PicklsssController.shared.openFileSetup(setup, madeBy: item.contents.backup.madeWithKeyID, name: item.fileName)
    }

    func getPicklsss() {
        Shared.nav.page = .extras
        Task { await PicklsssController.shared.openBuyPage(.picklsss) }
    }

    var problemTitle: String {
        switch problem {
        case .newer: "Update Whoprrr to open this file"
        case .picklsssNeeded: "Picklsss is needed"
        default: "Whoprrr backup"
        }
    }

    private func capture(_ keyID: String) throws -> WhopperBackup {
        Shared.audio.syncPluginStates()
        guard Shared.audio.flushMixerSettings() else { throw RestoreFailure.pendingEdits }
        Shared.saveBar.settingsDidChange()
        return try Self.files.capture(keyID: keyID, appVersion: AppInfo.version)
    }

    private func show(_ error: Error) {
        if case .newerVersion = error as? WhopperBackup.Problem { problem = .newer; return }
        if case .unsupportedVersion = error as? PresetStoreError { problem = .newer; return }
        if let failure = error as? RestoreFailure, let message = failure.errorDescription {
            problem = .message(message)
        } else if let failure = error as? WhopperBackup.Problem, let message = failure.errorDescription {
            problem = .message(message)
        } else {
            problem = .message("Whoprrr couldn’t finish working with this backup. Check that the file and its folder are available.")
        }
    }
}
