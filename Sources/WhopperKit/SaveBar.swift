import Foundation
import Combine

/// Runs something later and can take it back. The app uses the main queue; tests use one they advance by hand.
@MainActor
public protocol RecipeScheduler: AnyObject {
    /// Runs `work` after `seconds` unless the returned closure is called first.
    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> () -> Void
}

@MainActor
public final class MainQueueScheduler: RecipeScheduler {
    public init() {}
    public func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> () -> Void {
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        return { item.cancel() }
    }
}

/// Maps a change row to a whole recipe surface. Audio, for instance, holds several independently saved sections.
public struct SaveBarSection: Identifiable {
    public let id: String
    public let title: String
    public let recipePart: String
    let fingerprint: (Data) -> Data?
    let copy: (Data, Data) -> Data?
    let isRecipeValue: (Data) -> Bool
    let hasCheckpointValue: (Data) -> Bool

    public init(id: String, title: String, recipePart: String? = nil,
                fingerprint: @escaping (Data) -> Data? = { $0 },
                copy: @escaping (Data, Data) -> Data? = { source, _ in source },
                isRecipeValue: @escaping (Data) -> Bool = { _ in true },
                hasCheckpointValue: @escaping (Data) -> Bool = { _ in true }) {
        self.id = id
        self.title = title
        self.recipePart = recipePart ?? id
        self.fingerprint = fingerprint
        self.copy = copy
        self.isRecipeValue = isRecipeValue
        self.hasCheckpointValue = hasCheckpointValue
    }
    /// Make a value that changes this section while preserving its siblings on the same surface.
    public func copying(from source: Data, into target: Data) -> Data? { copy(source, target) }

}

struct SaveBarDraft: Codable, Sendable {
    var recipeID: UUID?
    var baseline: [String: Data]
    var landOnEdit = false
}

@MainActor
public final class SaveBarController: ObservableObject {
    public struct Confirmation: Equatable, Sendable {
        public let id: UUID
        public let message: String
        public let canUndo: Bool
        public let undoTitle: String
    }

    public let store: RecipeStore
    @Published public private(set) var changedSections: [String] = []
    @Published public private(set) var confirmation: Confirmation?
    @Published public private(set) var pending = false
    @Published public private(set) var saveFailed = false
    @Published public private(set) var startupParts: Set<String> = []
    @Published public var problem: String?

    private let scheduler: RecipeScheduler
    private let drafts: JSONStore<SaveBarDraft?>
    private var definitions: [SaveBarSection] = []
    private var lastLive: [String: Data] = [:]
    private var checkpoint: [String: Data] = [:]
    private var checkpointRecipe: Recipe?
    private var versionTaken = false
    private var edits: Set<String> = []
    private var explicitParts: Set<String> = []
    private var hasStarted = false
    private var cancelSave: (() -> Void)?
    private var cancelConfirmation: (() -> Void)?
    private var undo: (() -> Bool)?

    public init(store: RecipeStore, scheduler: RecipeScheduler? = nil, draftURL: URL? = nil) {
        self.store = store
        self.scheduler = scheduler ?? MainQueueScheduler()
        drafts = draftURL.map(JSONStore.init(url:)) ?? JSONStore(name: "save-draft")
        store.beforeReplacingSettings = { [weak self] in self?.flush() ?? true }
        store.afterReplacingSettings = { [weak self] in self?.resetCheckpoint() }
        store.unaddedParts = { [weak self] in
            self?.settingsDidChange()
            return Set(self?.unaddedSections.map(\.recipePart) ?? [])
        }
        store.addParts = { [weak self] in self?.keepParts($0) ?? false }
        store.protectedStartupParts = { [weak self] in self?.startupParts ?? [] }
    }

    public var editedSections: [SaveBarSection] { sections.filter { changedSections.contains($0.id) } }
    public var changedTitles: [String] { editedSections.map(\.title) }
    public var unaddedSections: [SaveBarSection] { editedSections.filter { store.active?.sections[$0.recipePart] == nil } }

    public var hasSavedChanges: Bool {
        !pending && !saveFailed && !savedEditedSections.isEmpty
    }

    private var savedEditedSections: [SaveBarSection] {
        editedSections.filter { store.active?.sections[$0.recipePart] != nil && !startupParts.contains($0.recipePart) }
    }

    /// Advance the checkpoint for saved settings while leaving unresolved changes available for review.
    public func keepChanges() -> Bool {
        guard flush(), !savedEditedSections.isEmpty else { return false }
        var next = checkpoint
        for section in savedEditedSections {
            let key = section.recipePart
            guard let live = lastLive[key], let before = next[key], let accepted = section.copy(live, before) else {
                return false
            }
            next[key] = accepted
        }
        checkpoint = next
        checkpointRecipe = store.active
        dismissConfirmation()
        refreshRows()
        return true
    }

    private var sections: [SaveBarSection] {
        definitions.isEmpty ? store.surfaceList.map { SaveBarSection(id: $0.key, title: $0.title) } : definitions
    }

    public func start(sections: [SaveBarSection] = []) {
        if !sections.isEmpty { definitions = sections }
        guard !hasStarted else { return }
        resetCheckpoint()
        guard let id = store.activeID else { return }
        var baseline = store.activeBaseline
        if let old = drafts.load(default: nil) {
            if old.recipeID == id { baseline.merge(old.baseline) { current, _ in current } }
            _ = drafts.save(nil)
        }
        startupParts = Set(differences(baseline, lastLive).filter { section in
            lastLive[section.recipePart].map(section.isRecipeValue) == true
        }.map(\.recipePart))
        for key in startupParts { checkpoint[key] = baseline[key] }
        refreshRows()
    }

    private func snapshot() -> [String: Data] {
        store.snapshot(store.surfaceKeys, sync: false)
    }

    private func differences(_ before: [String: Data], _ after: [String: Data]) -> [SaveBarSection] {
        let before = store.canonicalSnapshot(before)
        let after = store.canonicalSnapshot(after)
        return sections.filter {
            guard let a = before[$0.recipePart].flatMap($0.fingerprint),
                  let b = after[$0.recipePart].flatMap($0.fingerprint) else { return false }
            return a != b
        }
    }

    public func settingsDidChange() {
        guard !store.isReplacingSettings else { return }
        guard hasStarted else { start(); return }
        let live = snapshot()
        let changed = differences(lastLive, live)
        lastLive = live
        checkpoint.merge(live) { existing, _ in existing }
        for section in sections {
            let key = section.recipePart
            if let before = checkpoint[key], let latest = live[key],
               !section.hasCheckpointValue(before), !section.isRecipeValue(latest) {
                checkpoint[key] = latest
            }
        }
        guard let active = store.active else { return }

        refreshRows()
        guard !changed.isEmpty else { return }
        let changedParts = Set(changed.map(\.recipePart))
        let differingParts = Set(editedSections.map(\.recipePart))
        startupParts.subtract(changedParts.subtracting(differingParts))
        dismissConfirmation()
        let baseline = store.activeBaseline.merging(active.sections) { applied, _ in applied }
        let outstanding = Set(differences(baseline, live).map(\.id))
        edits.formUnion(changed.filter { active.sections[$0.recipePart] != nil && !startupParts.contains($0.recipePart) }.map(\.id))
        // Keep edits to temporarily unavailable surfaces until they can be saved.
        edits = edits.filter { id in
            outstanding.contains(id) || sections.contains { $0.id == id && live[$0.recipePart] == nil }
        }
        cancelSave?()
        pending = !edits.isEmpty || !explicitParts.isEmpty
        if pending {
            cancelSave = scheduler.schedule(after: 2) { [weak self] in _ = self?.save() }
        } else {
            saveFailed = false
        }
    }

    private func refreshRows() {
        changedSections = store.activeID == nil ? [] : differences(checkpoint, lastLive).map(\.id)
    }

    public func noteLeaving() {
        guard flush() else { return }
        let held = startupParts
        let before = checkpoint
        resetCheckpoint()
        startupParts = held
        for key in held { checkpoint[key] = before[key] }
        refreshRows()
    }

    public func resetCheckpoint() {
        cancelSave?()
        cancelSave = nil
        dismissConfirmation()
        hasStarted = true
        lastLive = snapshot()
        checkpoint = lastLive
        checkpointRecipe = store.active
        versionTaken = false
        edits = []
        explicitParts = []
        pending = false
        saveFailed = false
        startupParts = []
        changedSections = []
    }

    public func flush() -> Bool {
        settingsDidChange()
        return edits.isEmpty && explicitParts.isEmpty ? !saveFailed : save()
    }

    @discardableResult
    public func save() -> Bool {
        settingsDidChange()
        guard !edits.isEmpty || !explicitParts.isEmpty else { return false }
        return write(adding: explicitParts)
    }

    @discardableResult
    public func keepPart(_ key: String) -> Bool {
        keepParts([key])
    }

    @discardableResult
    public func keepParts(_ keys: Set<String>) -> Bool {
        settingsDidChange()
        let explicit = keys.filter { key in
            guard let data = lastLive[key] else { return false }
            return sections.filter { $0.recipePart == key }.allSatisfy { $0.isRecipeValue(data) }
        }
        guard explicit == keys, !explicit.isEmpty else { return false }
        explicitParts.formUnion(explicit)
        return write(adding: explicitParts)
    }

    private func write(adding keys: Set<String>) -> Bool {
        guard let active = store.active else { return false }
        cancelSave?()
        cancelSave = nil
        pending = false
        var stored = active.sections
        var applied = store.activeBaseline
        for key in keys {
            guard let live = lastLive[key] else { saveFailed = true; return false }
            stored[key] = live
            applied[key] = live
        }
        for section in sections where edits.contains(section.id) && !keys.contains(section.recipePart) {
            let key = section.recipePart
            if let live = lastLive[key], !section.isRecipeValue(live) {
                stored[key] = nil
                applied[key] = nil
                continue
            }
            guard let live = lastLive[key], let old = stored[key], let updated = section.copy(live, old), let nextBaseline = section.copy(live, applied[key] ?? old) else {
                saveFailed = true
                return false
            }
            stored[key] = updated
            applied[key] = nextBaseline
        }
        guard store.saveSections(stored, applied: applied, keepingPrevious: versionTaken) else {
            saveFailed = true
            return false
        }
        versionTaken = versionTaken || stored != active.sections
        edits = []
        explicitParts = []
        startupParts.subtract(keys)
        saveFailed = false
        confirm("Saved to \(active.name)")
        return true
    }

    public func putBack(_ id: String) {
        settingsDidChange()
        guard let section = editedSections.first(where: { $0.id == id }) else { return }
        let key = section.recipePart
        guard let before = checkpoint[key], let live = lastLive[key] else { return }
        let wasHeldAtLaunch = startupParts.contains(key)
        guard setSection(section, from: before) else { return }
        if !editedSections.contains(where: { $0.recipePart == key }) { startupParts.remove(key) }
        if !edits.isEmpty, !save() { return }
        confirm("\(section.title) put back", undo: { [weak self] in
            guard let self else { return false }
            if wasHeldAtLaunch { self.startupParts.insert(key) }
            guard self.setSection(section, from: live) else { return false }
            if !self.edits.isEmpty { _ = self.save() }
            return true
        }, expires: false)
    }

    private func setSection(_ section: SaveBarSection, from source: Data) -> Bool {
        let key = section.recipePart
        guard let current = snapshot()[key], let restored = section.copy(source, current),
              store.restore([key: restored]).isEmpty else {
            problem = "Could not put back \(section.title)."
            return false
        }
        settingsDidChange()
        return true
    }

    /// An explicit copy has its own undo, even when there is no active recipe.
    @discardableResult
    public func copySection(_ id: String, expectedRecipe: UUID?, replacing: (Data) -> Data?) -> Bool {
        guard let section = sections.first(where: { $0.id == id }) else { return false }
        return copySection(section, expectedRecipe: expectedRecipe, replacing: replacing)
    }

    @discardableResult
    public func copySection(_ section: SaveBarSection, expectedRecipe: UUID?, replacing: (Data) -> Data?) -> Bool {
        copySectionWithUndo(section, expectedRecipe: expectedRecipe, replacing: replacing) != nil
    }

    /// The take screen can keep this undo after the save bar starts showing another edit.
    public func copySectionWithUndo(_ section: SaveBarSection, expectedRecipe: UUID?, replacing: (Data) -> Data?) -> (() -> Bool)? {
        guard store.activeID == expectedRecipe, flush() else { return nil }
        let key = section.recipePart
        let previousRecipe = store.active
        let previousBaseline = store.activeBaseline[key]
        guard let before = store.snapshot([key])[key], let candidate = replacing(before) else { return nil }
        if fingerprint(section, before) == fingerprint(section, candidate),
           previousRecipe == nil || previousRecipe?.sections[key] != nil { return { true } }
        guard store.restore([key: candidate]).isEmpty else { return nil }
        let afterSnapshot = snapshot()
        guard let after = afterSnapshot[key], saveCopy(section, live: after, recipe: previousRecipe, baseline: store.activeBaseline) else {
            _ = store.restore([key: before])
            return nil
        }
        lastLive = afterSnapshot
        startupParts.remove(key)
        refreshRows()
        var confirmationID: UUID?
        let undo = { [weak self] in
            guard let self else { return false }
            if self.confirmation?.id == confirmationID { self.dismissConfirmation() }
            return self.undoSectionCopy(section, recipeID: expectedRecipe, before: before, storedBefore: previousRecipe?.sections[key],
                                        baselineBefore: previousBaseline, copied: after)
        }
        confirm(previousRecipe.map { "Saved to \($0.name)" } ?? "Copied \(section.title)", undoTitle: "Put back", undo: undo, expires: false)
        confirmationID = confirmation?.id
        return undo
    }

    public func undoSectionCopy(_ section: SaveBarSection, recipeID: UUID, before: Data, storedBefore: Data?, copied: Data) -> Bool {
        undoSectionCopy(section, recipeID: recipeID, before: before, storedBefore: storedBefore, baselineBefore: nil, copied: copied)
    }

    private func undoSectionCopy(_ section: SaveBarSection, recipeID: UUID?, before: Data, storedBefore: Data?,
                                 baselineBefore: Data?, copied: Data) -> Bool {
        guard flush() else { return false }
        let key = section.recipePart
        let copiedItem = fingerprint(section, copied)
        var stored: [String: Data] = [:]
        var baseline = store.activeBaseline
        if let recipeID {
            guard let recipe = store.recipe(recipeID), let saved = recipe.sections[key],
                  fingerprint(section, saved) == copiedItem, let withoutItem = section.copy(storedBefore ?? before, saved) else { return false }
            stored = recipe.sections
            stored[key] = storedBefore == nil && withoutItem == before ? nil : withoutItem
            if store.activeID != recipeID {
                return store.saveInactiveSection(stored[key], key: key, recipeID: recipeID, replacing: saved)
            }
            if stored[key] != nil {
                guard let restored = section.copy(baselineBefore ?? storedBefore ?? before, baseline[key] ?? saved) else { return false }
                baseline[key] = restored
            } else {
                baseline[key] = nil
            }
        }
        guard store.activeID == recipeID, let current = store.snapshot([key])[key],
              fingerprint(section, current) == copiedItem, let restored = section.copy(before, current),
              store.restore([key: restored]).isEmpty else { return false }
        if recipeID != nil, !store.saveSections(stored, applied: baseline, keepingPrevious: true) {
            _ = store.restore([key: current])
            return false
        }
        lastLive = snapshot()
        refreshRows()
        return true
    }

    private func fingerprint(_ section: SaveBarSection, _ value: Data) -> Data? {
        store.canonicalSnapshot([section.recipePart: value])[section.recipePart].flatMap(section.fingerprint)
    }

    private func saveCopy(_ section: SaveBarSection, live: Data, recipe: Recipe?, baseline: [String: Data]) -> Bool {
        guard let recipe else { return true }
        let key = section.recipePart
        var stored = recipe.sections
        var applied = baseline
        if let old = stored[key] {
            guard let new = section.copy(live, old), let newBaseline = section.copy(live, applied[key] ?? old) else { return false }
            stored[key] = new
            applied[key] = newBaseline
        } else {
            guard section.isRecipeValue(live) else { return false }
            stored[key] = live
            applied[key] = live
        }
        guard store.saveSections(stored, applied: applied, keepingPrevious: versionTaken) else { return false }
        versionTaken = versionTaken || stored != recipe.sections
        return true
    }

    @discardableResult
    public func saveAsNew(name: String, devices: [DeviceSignature] = []) -> Bool {
        settingsDidChange()
        guard store.saveAsNew(from: store.activeID, name: name, including: store.surfaceKeys,
                              devices: devices, restoringOriginal: checkpointRecipe) != nil else {
            problem = "Could not save the recipe."
            return false
        }
        resetCheckpoint()
        confirm("Saved to \(name)")
        return true
    }

    @discardableResult
    public func savePreset(_ name: String, expires: Bool = true,
                           write: () -> (() -> Bool)?) -> Bool {
        settingsDidChange()
        guard let undo = write() else { return false }
        confirm("Saved to preset \(name)", undo: undo, expires: expires)
        return true
    }

    @discardableResult
    public func undoSave() -> Bool {
        guard let undo else { return false }
        dismissConfirmation()
        if undo() { return true }
        problem = "Could not undo the changes."
        return false
    }

    private func confirm(_ message: String, undoTitle: String = "Undo", undo: (() -> Bool)? = nil, expires: Bool = true) {
        dismissConfirmation()
        self.undo = undo
        confirmation = Confirmation(id: UUID(), message: message, canUndo: undo != nil, undoTitle: undoTitle)
        if expires {
            cancelConfirmation = scheduler.schedule(after: 4) { [weak self] in self?.dismissConfirmation() }
        }
    }

    private func dismissConfirmation() {
        cancelConfirmation?()
        cancelConfirmation = nil
        undo = nil
        confirmation = nil
    }
}
