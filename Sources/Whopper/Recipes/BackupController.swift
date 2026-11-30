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
    }

    enum Problem: Equatable {
        case newer
        case picklsssNeeded
        case message(String)
    }

    @Published var review: Review?
    @Published var problem: Problem?
    @Published var status: String?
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
        guard LicenseController.shared.isLicensed else {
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
            let own = PicklsssLock.isOwnFile(madeBy: backup.madeWithKeyID, pass: LicenseController.shared.currentPass)
            let current = own ? try? BackupContents(Self.files.capture(keyID: backup.madeWithKeyID, appVersion: AppInfo.version)).summary : nil
            review = Review(action: own ? .restore : .take, fileName: url.lastPathComponent,
                            contents: contents, current: current)
        } catch { show(error) }
    }

    func openAfterActivation() {
        guard let url = waitingForActivation else { return }
        waitingForActivation = nil
        open(url)
    }

    func restore(_ item: Review) {
        review = nil
        guard let keyID, keyID == item.contents.backup.madeWithKeyID else {
            problem = .message("Your activation changed. Open the backup again to check its key.")
            return
        }
        if applyRestore({ _ in item.contents.backup }) {
            Shared.nav.page = .backups
            status = "Restored \(item.contents.summary.description)."
        }
    }

    struct PointReview {
        let point: RestorePointStore.Point
        let current: WhopperBackup
        let comparison: BackupComparison
    }

    @Published private(set) var undoBackup: WhopperBackup?

    func listPoints() async throws -> [RestorePointStore.Point] {
        let store = Self.points
        return try await withCheckedThrowingContinuation { continuation in
            Self.pointQueue.async { continuation.resume(with: Result { try store.list() }) }
        }
    }

    func compare(_ point: RestorePointStore.Point) throws -> PointReview? {
        guard case .backup(let target) = point.contents else { return nil }
        Shared.audio.syncPluginStates()
        guard Shared.saveBar.flush() else { throw RestoreFailure.pendingEdits }
        let current = try localBackup()
        _ = try BackupContents(current)
        let encoder = JSONEncoder()
        let comparison = try BackupComparison(current: current, target: target, defaults: [
            .audio: encoder.encode(AudioSettings()), .input: encoder.encode(InputSettings()),
            .windows: encoder.encode(WindowSettings()), .clipboard: encoder.encode(ClipboardSettings())
        ])
        return PointReview(point: point, current: current, comparison: comparison)
    }

    func restore(_ review: PointReview, picked: Set<BackupComparison.Line.ID>) -> Bool {
        guard !picked.isEmpty else { return false }
        guard applyRestore({ current in
            guard current.hasSameSettings(as: review.current) else { throw RestoreFailure.changed }
            return review.comparison.restoring(picked)
        }) else { return false }
        status = "Restored \(picked.count) of \(review.comparison.lines.count) changes from \(RecipeWording.restorePointDate(review.point.date))."
        return true
    }

    func undoRestore() {
        guard let undoBackup, applyRestore({ _ in undoBackup }) else { return }
        self.undoBackup = nil
        status = "Put back the settings from before the restore."
    }

    private enum RestoreFailure: LocalizedError {
        case pendingEdits, changed
        var errorDescription: String? {
            switch self {
            case .pendingEdits: "Could not save your current edits. Try saving them again before restoring."
            case .changed: "Your settings changed. Open this restore point again to see the latest comparison."
            }
        }
    }

    private func applyRestore(_ target: (WhopperBackup) throws -> WhopperBackup) -> Bool {
        do {
            Shared.audio.syncPluginStates()
            var before: WhopperBackup?
            guard try Shared.recipes.replaceLiveSettings({
                guard Shared.audio.flushMixerSettings() else { throw RestoreFailure.pendingEdits }
                try Self.recoverInterruptedRestore()
                let current = try Self.files.capture(keyID: WhopperBackup.localKeyID, appVersion: AppInfo.version)
                let backup = try target(current)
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
                before = current
            }) else { throw RestoreFailure.pendingEdits }
            undoBackup = before
            PicklsssController.shared.recomputeNotices()
            return true
        } catch {
            show(error)
            return false
        }
    }

    func take(_ item: Review, recipe: Recipe) {
        review = nil
        let action = PicklsssLock.Action.takeFromFile(madeBy: item.contents.backup.madeWithKeyID)
        guard PicklsssLock.decision(action, pass: LicenseController.shared.currentPass) == .free else {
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
