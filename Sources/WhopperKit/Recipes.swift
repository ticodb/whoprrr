import Foundation
import Combine

// MARK: Gear

/// What a piece of gear is for, in words that mean the same on any Mac: "microphone", "speaker", "display"…
/// An open set, so a file from a newer Whoprrr with a role this one does not know still reads and writes back unchanged.
public struct DeviceRole: RawRepresentable, Codable, Hashable, Sendable {
    public var rawValue: String
    public init(rawValue: String) { self.rawValue = rawValue }

    public static let microphone = DeviceRole(rawValue: "microphone")
    public static let speaker = DeviceRole(rawValue: "speaker")
    public static let display = DeviceRole(rawValue: "display")
    public static let keyboard = DeviceRole(rawValue: "keyboard")
    public static let mouse = DeviceRole(rawValue: "mouse")
    public static let other = DeviceRole(rawValue: "other")

    public init(from decoder: Decoder) throws { rawValue = try decoder.singleValueContainer().decode(String.self) }
    public func encode(to encoder: Encoder) throws { var c = encoder.singleValueContainer(); try c.encode(rawValue) }

    /// The role of a device from what the Mac reports about it. For audio and displays the kind already says it (the gear scan
    /// separates inputs from outputs the same way); for Logitech devices the name does.
    public static func of(kind: DeviceSignature.Kind, name: String) -> DeviceRole {
        switch kind {
        case .audioInput: return .microphone
        case .audioOutput: return .speaker
        case .display: return .display
        case .logitech:
            let n = name.lowercased()
            if n.contains("keys") || n.contains("keyboard") || n.contains("craft") { return .keyboard }
            if n.contains("mx master") || n.contains("mx ergo") || n.contains("mx anywhere") || n.contains("mx vertical")
                || n.contains("mouse") || n.contains("trackball") || n.contains("lift") { return .mouse }
            return .other
        }
    }
}

/// A peripheral a recipe was made for: a display, a microphone, speakers, a Logitech device.
///
/// `kind` + `key` is what this Mac uses to recognise the device (an audio UID, a display EDID); `role` + `model` say what it
/// is in words, so a recipe file still makes sense on another Mac. Only `kind` + `key` decide whether gear is connected.
public struct DeviceSignature: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case audioOutput, audioInput, display, logitech }
    public var kind: Kind
    /// Stable identifier on this Mac (audio device UID, display EDID, Logitech name).
    public var key: String
    public var name: String
    /// What it is for: "microphone", "speaker", "display"…
    public var role: DeviceRole
    /// The model, without a person's name in it ("AirPods Pro", not "Ana’s AirPods Pro").
    public var model: String
    public var id: String { "\(kind.rawValue):\(key)" }

    public init(kind: Kind, key: String, name: String, role: DeviceRole? = nil, model: String? = nil) {
        self.kind = kind; self.key = key; self.name = name
        self.role = role ?? DeviceRole.of(kind: kind, name: name)
        self.model = model ?? KnownGear.publicName(name)
    }

    private enum CodingKeys: String, CodingKey { case kind, key, name, role, model }

    /// Files from before roles and models existed have neither; they are worked out from the name, so nothing is lost.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decode(Kind.self, forKey: .kind), key = try c.decode(String.self, forKey: .key), name = try c.decode(String.self, forKey: .name)
        self.init(kind: kind, key: key, name: name,
                  role: try c.decodeIfPresent(DeviceRole.self, forKey: .role), model: try c.decodeIfPresent(String.self, forKey: .model))
    }

    public var symbol: String {
        switch kind {
        case .audioOutput: "speaker.wave.2"
        case .audioInput: "mic"
        case .display: "display"
        case .logitech: "computermouse"
        }
    }
}

// MARK: Recipe

/// One setting saved independently of the rest of its section.
public struct StoredRecipeItem: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let part: String
    public let kind: SharedItemKind
    public let value: Data
    public let fromShelf: Bool

    public init(id: UUID = UUID(), part: String, kind: SharedItemKind, value: Data, fromShelf: Bool) {
        self.id = id; self.part = part; self.kind = kind; self.value = value; self.fromShelf = fromShelf
    }
}

/// Only the slot an item took over, so removing it can leave the surrounding settings alone.
public struct RecipeItemApplication: Codable, Equatable, Sendable {
    public let before: Data
    public let installed: Data
    /// A full section applied by a different recipe can contain this exact live slot.
    var sectionOwner: UUID?

    public init(before: Data, installed: Data) {
        self.before = before; self.installed = installed
    }
}

/// One earlier state of a recipe's settings, kept so the last save can be undone, and the undo undone.
public struct RecipeVersion: Codable, Equatable, Sendable {
    public var sections: [String: Data]
    public var items: [StoredRecipeItem]?
    /// When this content was saved.
    public var savedAt: Date
    /// When it stopped being the recipe's content (the save that replaced it, or the swap that put it aside).
    public var replacedAt: Date
    /// True when this content is newer than what the recipe holds now: it is what going back just put aside.
    public var isNewer: Bool

    public init(sections: [String: Data], items: [StoredRecipeItem]? = nil, savedAt: Date, replacedAt: Date, isNewer: Bool = false) {
        self.sections = sections; self.items = items; self.savedAt = savedAt; self.replacedAt = replacedAt; self.isNewer = isNewer
    }
}

/// A line of a taken shared setup that was switched off when it was fitted to this Mac, and why, so it can be switched on later.
public struct SkippedLine: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    /// The part it belongs to ("audio", "keys"…).
    public var part: String
    public var title: String
    /// In plain words: "Plugin “Pro-Q 3” is not installed".
    public var reason: String
    public init(id: String, part: String, title: String, reason: String) { self.id = id; self.part = part; self.title = title; self.reason = reason }
}

/// The setup as its author made it and as it first fitted this Mac. Kept only on recipes taken from a shared setup, and apart
/// from `previous`: saving, going back and going forward never touch it.
public struct AuthorsOriginal: Codable, Equatable, Sendable {
    public var title: String
    /// Opaque: who made it, as the shelf or the file said.
    public var madeBy: String?
    /// The shared setup document, as taken (`SharedSetup` JSON).
    public var setup: Data
    /// The recipe's settings as they first fitted this Mac.
    public var fittedSections: [String: Data]
    public var takenAt: Date
    public init(title: String, madeBy: String?, setup: Data, fittedSections: [String: Data], takenAt: Date) {
        self.title = title; self.madeBy = madeBy; self.setup = setup; self.fittedSections = fittedSections; self.takenAt = takenAt
    }
}

/// A named setup for a set of gear: a snapshot of settings per surface (audio, windows, clipboard, keys…) that can be
/// applied in one click. Each section is that surface's own settings as JSON, so recipes survive new fields.
/// It behaves like a document: the settings are saved into it, and it keeps one previous version.
public struct Recipe: Codable, Identifiable, Equatable, Sendable {
    public var id = UUID()
    public var name: String
    public var symbol: String = "fork.knife"
    public var createdAt = Date()
    /// When the settings in `sections` were saved.
    public var updatedAt = Date()
    public var devices: [DeviceSignature] = []
    public var sections: [String: Data] = [:]
    public var items: [StoredRecipeItem]?
    /// Apply by itself when exactly this gear shows up.
    public var autoApply = false
    public var inputSourceID: String?
    public var inputSourceName: String?
    /// The version before the last save (or the one a "go back" put aside). One only, swapped with the current one.
    public var previous: RecipeVersion?
    /// Only for recipes taken from a shared setup: the author's version, as first fitted. A second slot, apart from `previous`.
    public var authorsOriginal: AuthorsOriginal?
    /// Only for recipes taken from a shared setup: the lines that were switched off for this Mac.
    public var skippedLines: [SkippedLine]?

    public init(name: String, symbol: String = "fork.knife", devices: [DeviceSignature] = [], sections: [String: Data] = [:], autoApply: Bool = false) {
        self.name = name; self.symbol = symbol; self.devices = devices; self.sections = sections; self.autoApply = autoApply
    }

    /// The lines of the taken setup that are still switched off.
    public var skipped: [SkippedLine] { skippedLines ?? [] }

    /// How the recipe's gear compares with what is connected right now.
    public func gear(connected: [DeviceSignature]) -> (present: [DeviceSignature], missing: [DeviceSignature]) {
        let have = Set(connected.map(\.id))
        return (devices.filter { have.contains($0.id) }, devices.filter { !have.contains($0.id) })
    }

    public func newGear(connected: [DeviceSignature]) -> [DeviceSignature] {
        let saved = Set(devices.map(\.id))
        return connected.filter { !saved.contains($0.id) }
    }

    public func isComplete(connected: [DeviceSignature]) -> Bool { !devices.isEmpty && gear(connected: connected).missing.isEmpty }
}

// MARK: Surfaces

/// A part of the app that can be captured into a recipe and restored from one.
@MainActor
public protocol RecipeSurface: AnyObject {
    /// Stable key stored in recipes ("audio", "windows"…).
    var recipeKey: String { get }
    var recipeTitle: String { get }
    /// Settings as JSON (sorted keys, so equal settings give equal bytes), or nil when there is nothing to capture.
    func captureRecipeData() -> Data?
    /// The settings currently held by the app, without asking external engines to refresh them.
    func captureLiveRecipeData() -> Data?
    /// Replaces this surface's settings. False if the data could not be read.
    @discardableResult func applyRecipeData(_ data: Data) -> Bool
    /// The same settings in the one form this surface writes today, for comparing. A recipe saved by an earlier version, or in
    /// another launch, may hold equal settings in different bytes (a set in another order); this brings both to the same bytes.
    func canonicalRecipeData(_ data: Data) -> Data
}
public extension RecipeSurface {
    func captureLiveRecipeData() -> Data? { captureRecipeData() }
    func canonicalRecipeData(_ data: Data) -> Data { data }
}

public enum RecipeJSON {
    public static func encode<T: Encodable>(_ v: T) -> Data? {
        let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]
        return try? e.encode(v)
    }
    public static func decode<T: Decodable>(_ type: T.Type, from d: Data) -> T? { try? JSONDecoder().decode(type, from: d) }
}

// MARK: Auto-switch

/// What to do about an auto-apply recipe whose gear has just shown up.
public enum AutoSwitchDecision: Equatable, Sendable {
    /// Nothing qualifies, or the recipe is already active.
    case none
    /// Switch now: there is nothing unsaved to lose.
    case switchNow(UUID)
    /// The active recipe has unsaved changes; ask first.
    case ask(PendingSwitch)
}

/// The question put to the person when an automatic switch would leave unsaved changes behind.
public struct PendingSwitch: Equatable, Identifiable, Sendable {
    public var candidateID: UUID
    public var candidateName: String
    public var currentID: UUID
    public var currentName: String
    /// Titles of the parts with unsaved changes ("Audio").
    public var parts: [String]
    public var id: String { "\(currentID)>\(candidateID)" }
}

public enum AutoSwitchChoice: Sendable {
    /// Keep the work in the current recipe, then switch.
    case saveThenSwitch
    /// Switch and leave the unsaved changes behind.
    case switchWithoutSaving
    /// Do not switch.
    case stay
}

struct PresetRecipeEdit: Codable, Sendable {
    let before: Recipe
    let after: Recipe
}

// MARK: Store

/// All recipes, which one is active, and the logic to capture, apply, save and auto-apply them.
@MainActor
public final class RecipeStore: ObservableObject {
    private let fileStore: RecipeFileStore
    private let now: () -> Date
    private var surfaces: [String: RecipeSurface] = [:]
    @Published public private(set) var recipes: [Recipe]
    @Published public private(set) var activeID: UUID?
    @Published public private(set) var displacedRecipeID: UUID?
    /// A short note about the last automatic or manual change ("Applied Home"), for the UI to show.
    @Published public var notice: String?
    /// Set when an automatic switch is waiting for an answer.
    @Published public private(set) var pendingSwitch: PendingSwitch?
    private var applied: [String: Data]
    private var itemApplications: [String: RecipeItemApplication]
    public var installItem: ((StoredRecipeItem, Data) -> (Data, RecipeItemApplication, alreadyInstalled: Bool)?)?
    public var itemFingerprint: ((StoredRecipeItem, Data) -> Data?)?
    public var uninstallItem: ((StoredRecipeItem, Data, RecipeItemApplication) -> Data?)?
    /// How the file was found at launch.
    @Published public private(set) var loadOutcome: RecipeLoadOutcome
    private var canWrite: Bool {
        switch loadOutcome {
        case .migrationBlocked, .newerFormat, .unreadable: false
        default: true
        }
    }
    private var capturing = 0
    /// Called after anything that changes which recipe is active or what it holds, so a controller can re-check.
    public var onChange: (() -> Void)?
    var beforeReplacingSettings: (() -> Bool)?
    var afterReplacingSettings: (() -> Void)?
    public private(set) var isReplacingSettings = false

    @discardableResult
    public func replaceLiveSettings(_ replace: () throws -> Void) rethrows -> Bool {
        if isReplacingSettings { try replace(); return true }
        guard beforeReplacingSettings?() != false else { return false }
        isReplacingSettings = true
        defer {
            isReplacingSettings = false
            afterReplacingSettings?()
        }
        try replace()
        return true
    }

    public var onApplyRecipe: ((Recipe, Bool, Bool) -> Void)?
    var unaddedParts: (() -> Set<String>)?
    var addParts: ((Set<String>) -> Bool)?
    var protectedStartupParts: (() -> Set<String>)?
    public var activeBaseline: [String: Data] { applied }

    public init(url: URL? = nil, now: @escaping () -> Date = { Date() }) {
        self.now = now
        fileStore = RecipeFileStore(url: url ?? JSONStore<RecipeFile>(name: "recipes").url)
        let (f, outcome) = fileStore.load()
        recipes = f.recipes; activeID = f.activeID; applied = f.appliedSections
        itemApplications = f.itemApplications ?? [:]
        loadOutcome = outcome
    }

    public func reloadAfterBackup() {
        let (file, outcome) = fileStore.load()
        recipes = file.recipes; activeID = file.activeID; applied = file.appliedSections
        itemApplications = file.itemApplications ?? [:]
        loadOutcome = outcome
        pendingSwitch = nil
        displacedRecipeID = nil
        notice = nil
    }

    public func register(_ s: RecipeSurface) { surfaces[s.recipeKey] = s }
    public var surfaceList: [(key: String, title: String)] {
        surfaces.values.map { ($0.recipeKey, $0.recipeTitle) }.sorted { $0.title < $1.title }
    }
    public var active: Recipe? { recipes.first { $0.id == activeID } }
    public func recipe(_ id: UUID) -> Recipe? { recipes.first { $0.id == id } }
    public func title(forPart key: String) -> String { surfaces[key]?.recipeTitle ?? "Other settings" }

    private func makeFile(recipes: [Recipe], activeID: UUID?, appliedSections: [String: Data],
                          itemApplications: [String: RecipeItemApplication]? = nil) -> RecipeFile {
        let records = itemApplications ?? self.itemApplications
        let ids = Set(recipes.flatMap { (($0.items ?? []) + ($0.previous?.items ?? [])).map { $0.id.uuidString } })
        return RecipeFile(recipes: recipes, activeID: activeID, appliedSections: appliedSections,
                          itemApplications: records.filter { ids.contains($0.key) })
    }

    private func save() {
        guard canWrite else { return }
        let file = makeFile(recipes: recipes, activeID: activeID, appliedSections: applied)
        if fileStore.save(file) { itemApplications = file.itemApplications ?? [:] }
    }

    // MARK: Capture and apply

    /// True while a surface is being read. Reading some surfaces can touch their own state, so change notifications that
    /// arrive during it are not the person's doing and should be ignored.
    public var isCapturing: Bool { capturing > 0 }

    /// Snapshot of the current settings for the given surfaces.
    public func snapshot(_ keys: Set<String>, sync: Bool = true) -> [String: Data] {
        capturing += 1; defer { capturing -= 1 }
        var out: [String: Data] = [:]
        for key in keys {
            guard let surface = surfaces[key] else { continue }
            out[key] = sync ? surface.captureRecipeData() : surface.captureLiveRecipeData()
        }
        return out
    }

    @discardableResult
    public func create(name: String, symbol: String, includes: Set<String>, devices: [DeviceSignature], autoApply: Bool) -> Recipe {
        if !isReplacingSettings { _ = beforeReplacingSettings?() }
        var r = Recipe(name: name, symbol: symbol, devices: devices, sections: snapshot(includes), autoApply: autoApply)
        r.createdAt = now(); r.updatedAt = r.createdAt
        recipes.append(r); activeID = r.id; applied = r.sections; save()
        onChange?()
        if !isReplacingSettings { afterReplacingSettings?() }
        return r
    }

    /// Adds a recipe made from a shared setup (see `SharedSetupFit`). It does not become active and does not switch by itself.
    @discardableResult
    public func addTaken(_ recipe: Recipe) -> Recipe {
        var r = recipe
        r.autoApply = false; r.createdAt = now(); r.updatedAt = r.createdAt
        recipes.append(r)
        save()
        onChange?()
        return r
    }

    /// Replaces a recipe's stored copy (for example after a skipped line was switched on). Keeps its previous version and the author's original.
    @discardableResult
    public func replaceTaken(_ recipe: Recipe) -> Bool {
        guard canWrite, let i = recipes.firstIndex(where: { $0.id == recipe.id }) else { return false }
        var next = recipes
        next[i] = recipe
        guard fileStore.save(makeFile(recipes: next, activeID: activeID, appliedSections: applied)) else { return false }
        recipes = next
        onChange?()
        return true
    }

    /// Save just one section in a recipe that is not currently applied. The expected
    /// value also lets Put back leave newer changes to that section in place.
    public func saveInactiveSection(_ data: Data?, key: String, recipeID: UUID, replacing expected: Data?) -> Bool {
        guard activeID != recipeID, let current = recipe(recipeID), current.sections[key] == expected else { return false }
        var sections = current.sections
        sections[key] = data
        return replaceTaken(capturedVersion(of: current, sections: sections))
    }

    /// A section the recipe leaves alone can own individual items. An active item is also put into the current settings.
    public func changeStoredItem(in id: UUID, replacing old: StoredRecipeItem?, with item: StoredRecipeItem?) -> Bool {
        editStoredItem(in: id, replacing: old, with: item, restoring: nil)
    }

    /// Put back the previous item in the recipe and undo the live change only while it still owns the slot.
    public func putBackStoredItem(in id: UUID, removing item: StoredRecipeItem, restoring previous: StoredRecipeItem?,
                                  recipeBefore: Recipe) -> Bool {
        editStoredItem(in: id, replacing: item, with: previous, restoring: recipeBefore)
    }

    private func editStoredItem(in id: UUID, replacing old: StoredRecipeItem?, with item: StoredRecipeItem?,
                                restoring checkpoint: Recipe?) -> Bool {
        guard canWrite, let index = recipes.firstIndex(where: { $0.id == id }), let part = item?.part ?? old?.part,
              item == nil || recipes[index].sections[part] == nil else { return false }
        let recipe = recipes[index]
        var items = recipe.items ?? []
        if let old {
            guard let i = items.firstIndex(of: old) else { return false }
            items.remove(at: i)
            if let item { items.insert(item, at: i) }
        } else if let item {
            items.append(item)
        }
        var updated = capturedVersion(of: recipe, sections: recipe.sections, items: items)
        if let checkpoint, recipe.previous?.savedAt == checkpoint.updatedAt, recipe.previous?.items == checkpoint.items {
            updated.previous = checkpoint.previous
        }
        let removing = item == nil || checkpoint != nil
        let oldApplication = old.flatMap { itemApplications[$0.id.uuidString] }
        let changeLive = removing ? oldApplication != nil : id == activeID

        func commit() -> Bool {
            guard recipes.indices.contains(index), recipes[index] == recipe else { return false }
            var next = recipes
            next[index] = updated
            var records = itemApplications
            var before: Data?
            if changeLive {
                guard let current = snapshot([part])[part] else { return false }
                var candidate = current
                if removing, let old, let oldApplication {
                    guard let restored = restoringSlot(of: old, owner: id, in: current, record: oldApplication) else { return false }
                    candidate = restored
                } else if let item {
                    guard let (installed, record, _) = installItem?(item, current) else { return false }
                    candidate = installed
                    records[item.id.uuidString] = record
                }
                if current != candidate {
                    guard restore([part: candidate]).isEmpty else { return false }
                    before = current
                }
            }
            let file = makeFile(recipes: next, activeID: activeID, appliedSections: applied, itemApplications: records)
            guard fileStore.save(file) else {
                if let before { _ = restore([part: before]) }
                return false
            }
            recipes = next
            itemApplications = file.itemApplications ?? [:]
            onChange?()
            return true
        }
        guard changeLive else { return commit() }
        var committed = false
        return replaceLiveSettings({ committed = commit() }) && committed
    }

    private func restoringSlot(of item: StoredRecipeItem, owner: UUID, in current: Data,
                               record: RecipeItemApplication) -> Data? {
        guard let live = itemFingerprint?(item, current) else { return nil }
        guard live == record.installed else { return current }
        if let sectionOwner = record.sectionOwner, sectionOwner != owner, recipe(sectionOwner) != nil { return current }
        if let active, active.id != owner, let section = applied[item.part], itemFingerprint?(item, section) == live {
            return current
        }
        for recipe in recipes where recipe.id != owner {
            if (recipe.items ?? []).contains(where: { other in
                other.part == item.part && itemApplications[other.id.uuidString]?.installed == live
                    && itemFingerprint?(other, current) == live
            }) { return current }
        }
        return uninstallItem?(item, current, record)
    }

    public func hasChangedTakenCopy(_ id: UUID) -> Bool {
        guard let recipe = recipe(id), let original = recipe.authorsOriginal else { return false }
        if recipe.items?.isEmpty == false { return true }
        if canonicalSnapshot(recipe.sections) != canonicalSnapshot(original.fittedSections) { return true }
        guard id == activeID else { return false }
        let live = snapshot(Set(recipe.sections.keys), sync: false)
        return !changedParts(live: live).isEmpty
    }

    /// Restores pre-take settings without treating them as edits to the recipe in use.
    @discardableResult
    public func restoreBeforeTake(_ sections: [String: Data], removing id: UUID?, beforeRestore: () -> Void = {}) -> Bool {
        replaceLiveSettings {
            beforeRestore()
            let failures = restore(sections)
            if let id { delete(id) }
            if let active, !sections.isEmpty {
                let live = canonicalSnapshot(snapshot(Set(active.sections.keys), sync: false))
                if live != canonicalSnapshot(active.sections) && live != canonicalSnapshot(applied) {
                    displacedRecipeID = active.id
                    activeID = nil
                    applied = [:]
                            save()
                    onChange?()
                }
            }
            if !failures.isEmpty { notice = "Could not put back \(failures.joined(separator: ", "))." }
        }
    }

    private func recordFullSection(_ data: Data, part: String, owner: UUID, in records: inout [String: RecipeItemApplication]) {
        for recipe in recipes {
            for item in (recipe.items ?? []) + (recipe.previous?.items ?? []) where item.part == part {
                let key = item.id.uuidString
                guard let application = records[key] else { continue }
                records[key]?.sectionOwner = itemFingerprint?(item, data) == application.installed ? owner : nil
            }
        }
    }

    /// Applies each section of the recipe to its surface. Returns the surfaces that could not be applied.
    private func applySections(_ r: Recipe) -> [String] {
        var failed: [String] = []
        for (key, data) in r.sections {
            if let surface = surfaces[key] {
                if surface.applyRecipeData(data) {
                    recordFullSection(data, part: key, owner: r.id, in: &itemApplications)
                } else {
                    failed.append(surface.recipeTitle)
                }
            } else if !failed.contains("an unavailable section") {
                failed.append("an unavailable section")
            }
        }
        for item in r.items ?? [] where r.sections[item.part] == nil {
            guard let current = snapshot([item.part])[item.part],
                  let (installed, record, alreadyInstalled) = installItem?(item, current),
                  current == installed || restore([item.part: installed]).isEmpty else {
                let title = title(forPart: item.part)
                if !failed.contains(title) { failed.append(title) }
                continue
            }
            let key = item.id.uuidString
            if !alreadyInstalled || itemApplications[key] == nil { itemApplications[key] = record }
        }
        return failed
    }

    /// Applies every section of the recipe. Returns the surfaces that could not be applied.
    @discardableResult
    public func apply(_ id: UUID, automatic: Bool = false) -> [String] {
        guard recipe(id) != nil else { return [] }
        var failed: [String] = []
        guard replaceLiveSettings({
            guard let r = recipe(id) else { return }
            let hadActiveRecipe = activeID != nil
            failed = applySections(r)
            activeID = id
            pendingSwitch = nil
            displacedRecipeID = nil
            applied = snapshot(Set(r.sections.keys))
            notice = failed.isEmpty ? (automatic ? nil : "Applied “\(r.name)”") : "Applied “\(r.name)”, except \(failed.joined(separator: ", "))"
            onApplyRecipe?(r, automatic, hadActiveRecipe)
            save()
            onChange?()
        }) else { return ["Could not save the current recipe."] }
        return failed
    }

    /// Puts back settings captured earlier with `snapshot`, without changing which recipe is active. Returns the surfaces that failed.
    @discardableResult
    public func restore(_ sections: [String: Data]) -> [String] {
        var failed: [String] = []
        for (key, data) in sections { if let s = surfaces[key] { if !s.applyRecipeData(data) { failed.append(s.recipeTitle) } } else if !failed.contains("an unavailable section") { failed.append("an unavailable section") } }
        return failed
    }

    /// Keys of every registered surface.
    public var surfaceKeys: Set<String> { Set(surfaces.keys) }

    // MARK: Unsaved changes

    /// The parts (surface keys, in display order) where the live settings differ from what the active recipe applied.
    /// Pass `live` when the snapshot is already in hand.
    public func changedParts(live: [String: Data]? = nil) -> [String] {
        guard let r = active else { return [] }
        let now = live ?? snapshot(Set(r.sections.keys))
        let same = { (k: String) -> Bool in
            guard let a = now[k], let b = self.applied[k] else { return now[k] == self.applied[k] }
            if a == b { return true }
            guard let s = self.surfaces[k] else { return false }
            return s.canonicalRecipeData(a) == s.canonicalRecipeData(b)
        }
        return Set(now.keys).union(applied.keys).filter { !same($0) }
            .sorted { (title(forPart: $0), $0) < (title(forPart: $1), $1) }
    }

    func canonicalSnapshot(_ sections: [String: Data]) -> [String: Data] {
        sections.reduce(into: [:]) { result, entry in
            result[entry.key] = surfaces[entry.key]?.canonicalRecipeData(entry.value) ?? entry.value
        }
    }

    /// Titles of `changedParts`.
    public func changedPartTitles(live: [String: Data]? = nil) -> [String] { changedParts(live: live).map(title(forPart:)) }

    /// True when the current settings differ from what the active recipe applied (the recipe has drifted).
    public func isModified(_ id: UUID) -> Bool {
        guard id == activeID, active != nil else { return false }
        return !changedParts().isEmpty
    }

    /// The live settings of the parts the active recipe holds, for telling one change from the next.
    public func liveSnapshot() -> [String: Data]? { active.map { snapshot(Set($0.sections.keys)) } }

    // MARK: Saving, going back

    /// Saves the live settings into the recipe's own sections, keeping the content they replace as its previous version.
    /// Returns whether anything changed; saving settings that match what the recipe holds keeps the earlier version as it was.
    @discardableResult
    public func save(_ id: UUID, devices: [DeviceSignature]? = nil, including extra: Set<String> = []) -> Bool {
        guard canWrite, let i = recipes.firstIndex(where: { $0.id == id }) else { return false }
        var updated = capturedVersion(of: recipes[i], including: extra)
        let changed = updated.sections != recipes[i].sections
        if let devices { updated.devices = devices }
        var next = recipes
        next[i] = updated
        let active = activeID == id
        let baseline = active ? updated.sections : applied
        guard fileStore.save(makeFile(recipes: next, activeID: activeID, appliedSections: baseline)) else { return false }
        recipes = next
        if active { applied = baseline }
        onChange?()
        return changed
    }

    func saveSections(_ sections: [String: Data], applied baseline: [String: Data], keepingPrevious: Bool) -> Bool {
        guard canWrite, let i = recipes.firstIndex(where: { $0.id == activeID }) else { return false }
        let current = recipes[i]
        var next = recipes
        next[i] = capturedVersion(of: current, sections: sections)
        if keepingPrevious { next[i].previous = current.previous }
        guard fileStore.save(makeFile(recipes: next, activeID: activeID, appliedSections: baseline)) else { return false }
        recipes = next
        applied = baseline
        onChange?()
        return true
    }

    /// Re-captures the recipe's own sections (and optionally its gear) from the current setup.
    public func updateFromCurrent(_ id: UUID, devices: [DeviceSignature]? = nil) { save(id, devices: devices) }

    /// A name for a copy of a recipe: "Desk 2", "Desk 3"…
    public func suggestedCopyName(of id: UUID) -> String {
        StarterRecipes.uniqueName(recipe(id)?.name ?? "Recipe", existing: recipes.map(\.name))
    }

    /// "Save as new": the live settings of the recipe's parts become a recipe of their own, which becomes the active one.
    /// The original keeps what it held. The new recipe has the same icon and gear, and does not switch automatically.
    @discardableResult
    public func saveAsNew(from id: UUID?, name: String, including extra: Set<String> = [],
                          devices: [DeviceSignature] = [], restoringOriginal checkpoint: Recipe? = nil) -> Recipe? {
        guard canWrite else { return nil }
        let i = recipes.firstIndex { $0.id == id }
        guard id == nil || i != nil else { return nil }
        let src = i.map { recipes[$0] }
        let keys = Set(src?.sections.keys.map { $0 } ?? []).union(extra)
        var r = Recipe(name: name, symbol: src?.symbol ?? "fork.knife", devices: src?.devices ?? devices,
                       sections: snapshot(keys), autoApply: false)
        var nextApplications = itemApplications
        for (part, data) in r.sections {
            recordFullSection(data, part: part, owner: r.id, in: &nextApplications)
        }
        r.items = src?.items?.filter { r.sections[$0.part] == nil }.map { item in
            let copy = StoredRecipeItem(part: item.part, kind: item.kind, value: item.value, fromShelf: item.fromShelf)
            if let record = itemApplications[item.id.uuidString],
               let live = snapshot([item.part], sync: false)[item.part], itemFingerprint?(item, live) == record.installed {
                nextApplications[copy.id.uuidString] = record
            }
            return copy
        }
        r.inputSourceID = src?.inputSourceID
        r.inputSourceName = src?.inputSourceName
        r.createdAt = now(); r.updatedAt = r.createdAt
        var next = recipes
        if let i, let checkpoint, checkpoint.id == id {
            next[i].sections = checkpoint.sections
            next[i].items = checkpoint.items
            next[i].previous = checkpoint.previous
            next[i].updatedAt = checkpoint.updatedAt
        }
        next.insert(r, at: i.map { $0 + 1 } ?? next.endIndex)
        let file = makeFile(recipes: next, activeID: r.id, appliedSections: r.sections, itemApplications: nextApplications)
        guard fileStore.save(file) else { return nil }
        itemApplications = file.itemApplications ?? [:]
        recipes = next
        activeID = r.id; applied = r.sections
        onChange?()
        return r
    }

    /// Discards unsaved changes: applies again what the recipe holds. Returns the surfaces that could not be applied.
    @discardableResult
    public func putBack(_ id: UUID) -> [String] {
        guard recipe(id) != nil else { return [] }
        var failed: [String] = []
        guard replaceLiveSettings({
            guard let latest = recipe(id) else { return }
            failed = applySections(latest)
            if activeID == id { applied = snapshot(Set(latest.sections.keys)) }
            save()
            onChange?()
        }) else { return ["Could not save the current recipe."] }
        return failed
    }

    public func canGoBack(_ id: UUID) -> Bool { recipe(id)?.previous != nil }

    /// Swaps the recipe's content with its previous version. When the recipe is active, the settings change to match, so the
    /// person hears and sees the version they asked for. Doing it twice returns to where it started. Nil if there is no previous version.
    @discardableResult
    public func goBack(_ id: UUID) -> [String]? {
        guard let i = recipes.firstIndex(where: { $0.id == id }), let swapped = swappedVersion(of: recipes[i]) else { return nil }
        let removed = (recipes[i].items ?? []).filter { item in swapped.items?.contains(item) != true }
        if !isReplacingSettings, activeID == id || removed.contains(where: { itemApplications[$0.id.uuidString] != nil }) {
            var result: [String]?
            guard replaceLiveSettings({ result = goBack(id) }) else { return ["Could not save the current recipe."] }
            return result
        }
        recipes[i] = swapped
        var failed: [String] = []
        for item in removed {
            guard let record = itemApplications[item.id.uuidString] else { continue }
            if let current = snapshot([item.part])[item.part], let restored = restoringSlot(of: item, owner: id, in: current, record: record),
               current == restored || restore([item.part: restored]).isEmpty {
                continue
            }
            failed.append(title(forPart: item.part))
        }
        if activeID == id {
            failed += applySections(recipes[i])
            applied = snapshot(Set(recipes[i].sections.keys))
        }
        save()
        onChange?()
        return failed
    }

    func presetSave(for before: Recipe, part: String? = nil,
                    merge: ((Data, Data) -> Data?)? = nil) -> PresetRecipeEdit? {
        let after: Recipe
        if let part, let merge, let stored = before.sections[part], let fresh = snapshot([part])[part],
           let merged = merge(fresh, stored) {
            var sections = before.sections
            sections[part] = merged
            after = capturedVersion(of: before, sections: sections)
        } else if merge == nil {
            after = capturedVersion(of: before)
        } else { return nil }
        return after.sections == before.sections ? nil : PresetRecipeEdit(before: before, after: after)
    }

    func presetUndo(_ edit: PresetRecipeEdit) -> PresetRecipeEdit? {
        guard hasPresetVersion(edit.after), let current = recipe(edit.after.id), let previous = swappedVersion(of: current) else { return nil }
        return PresetRecipeEdit(before: current, after: previous)
    }

    func hasPresetVersion(_ version: Recipe) -> Bool {
        guard let current = recipe(version.id) else { return false }
        return current.sections == version.sections && current.items == version.items && current.updatedAt == version.updatedAt && current.previous == version.previous
    }

    /// Writes before publishing so a failed recipe write can roll the preset back without applying anything.
    func commitPresetEdit(_ edit: PresetRecipeEdit, apply: Bool, baseline: [String: Data]? = nil) -> Bool {
        if apply, activeID == edit.before.id, !isReplacingSettings {
            var committed = false
            return replaceLiveSettings({ committed = commitPresetEdit(edit, apply: true, baseline: baseline) }) && committed
        }
        guard canWrite, hasPresetVersion(edit.before), let index = recipes.firstIndex(where: { $0.id == edit.before.id }) else { return false }
        let active = activeID == edit.before.id
        var next = recipes
        next[index] = edit.after
        let file = makeFile(recipes: next, activeID: activeID, appliedSections: active ? (baseline ?? edit.after.sections) : applied)
        guard fileStore.save(file) else { return false }
        recipes = next
        if active {
            if apply { _ = applySections(edit.after) }
            applied = apply ? snapshot(Set(edit.after.sections.keys)) : file.appliedSections
            if applied != file.appliedSections { save() }
        }
        onChange?()
        return true
    }

    private func capturedVersion(of recipe: Recipe, including extra: Set<String> = []) -> Recipe {
        capturedVersion(of: recipe, sections: snapshot(Set(recipe.sections.keys).union(extra)))
    }

    private func capturedVersion(of recipe: Recipe, sections fresh: [String: Data], items: [StoredRecipeItem]? = nil) -> Recipe {
        let remaining = (items ?? recipe.items ?? []).filter { fresh[$0.part] == nil }
        guard fresh != recipe.sections || remaining != (recipe.items ?? []) else { return recipe }
        let t = now()
        var updated = recipe
        updated.previous = RecipeVersion(sections: recipe.sections, items: recipe.items, savedAt: recipe.updatedAt, replacedAt: t)
        updated.sections = fresh
        updated.items = remaining.isEmpty ? nil : remaining
        updated.updatedAt = t
        return updated
    }

    private func swappedVersion(of recipe: Recipe) -> Recipe? {
        guard let previous = recipe.previous else { return nil }
        var updated = recipe
        updated.previous = RecipeVersion(sections: recipe.sections, items: recipe.items, savedAt: recipe.updatedAt, replacedAt: now(), isNewer: !previous.isNewer)
        updated.sections = previous.sections
        updated.items = previous.items
        updated.updatedAt = previous.savedAt
        return updated
    }

    // MARK: The author's original

    /// True for a recipe taken from a shared setup whose original, as first fitted to this Mac, is still held.
    public func canGoToAuthorsOriginal(_ id: UUID) -> Bool { recipe(id)?.authorsOriginal?.fittedSections.isEmpty == false }

    /// Puts the recipe's content aside in its one previous-version slot and takes the author's original as first fitted to this Mac.
    /// Like going back, it swaps: the version just put aside is what "Go forward" returns to. The original itself is never
    /// changed by saving, going back or this. Returns the surfaces that could not be applied, or nil when there is no original.
    @discardableResult
    public func goToAuthorsOriginal(_ id: UUID) -> [String]? {
        if activeID == id, !isReplacingSettings {
            guard canGoToAuthorsOriginal(id) else { return nil }
            var result: [String]?
            guard replaceLiveSettings({ result = goToAuthorsOriginal(id) }) else { return ["Could not save the current recipe."] }
            return result
        }
        guard let i = recipes.firstIndex(where: { $0.id == id }), let orig = recipes[i].authorsOriginal, !orig.fittedSections.isEmpty else { return nil }
        // Only what the original set: parts it never had (a skipped line later switched on elsewhere) stay as they are.
        var sections = recipes[i].sections
        for (k, v) in orig.fittedSections { sections[k] = v }
        let t = now()
        recipes[i].previous = RecipeVersion(sections: recipes[i].sections, items: recipes[i].items, savedAt: recipes[i].updatedAt, replacedAt: t, isNewer: true)
        recipes[i].sections = sections
        recipes[i].items = recipes[i].items?.filter { sections[$0.part] == nil }
        recipes[i].updatedAt = orig.takenAt
        var failed: [String] = []
        if activeID == id {
            failed = applySections(recipes[i])
            applied = snapshot(Set(recipes[i].sections.keys))
        }
        save()
        onChange?()
        return failed
    }

    // MARK: Editing

    public func rename(_ id: UUID, to name: String, symbol: String? = nil) {
        guard let i = recipes.firstIndex(where: { $0.id == id }) else { return }
        recipes[i].name = name; if let symbol { recipes[i].symbol = symbol }
        save()
    }
    public func setAutoApply(_ id: UUID, _ on: Bool) {
        guard let i = recipes.firstIndex(where: { $0.id == id }) else { return }
        recipes[i].autoApply = on; save()
    }
    public func setDevices(_ id: UUID, _ devices: [DeviceSignature]) {
        guard let i = recipes.firstIndex(where: { $0.id == id }) else { return }
        recipes[i].devices = devices; save()
    }
    public func setInputSource(_ id: UUID, sourceID: String?, name: String? = nil) {
        guard canWrite, let i = recipes.firstIndex(where: { $0.id == id }) else { return }
        recipes[i].inputSourceID = sourceID
        recipes[i].inputSourceName = sourceID == nil ? nil : name
        save()
    }
    public func delete(_ id: UUID) {
        let wasActive = activeID == id
        recipes.removeAll { $0.id == id }
        if wasActive { activeID = nil; applied = [:] }
        if displacedRecipeID == id { displacedRecipeID = nil }
        if pendingSwitch?.currentID == id || pendingSwitch?.candidateID == id { pendingSwitch = nil }
        save()
        onChange?()
        if wasActive && !isReplacingSettings { afterReplacingSettings?() }
    }
    public func move(from: IndexSet, to: Int) {
        var r = recipes
        let moving = from.sorted().map { r[$0] }
        for i in from.sorted().reversed() { r.remove(at: i) }
        r.insert(contentsOf: moving, at: min(max(to - from.filter { $0 < to }.count, 0), r.count))
        recipes = r; save()
    }

    // MARK: Matching

    /// The recipe to switch to when the connected gear changes: an auto-apply recipe whose gear is all present, preferring the
    /// one with the most gear. Nil if the active recipe is already that one, or nothing qualifies.
    public func autoApplyCandidate(connected: [DeviceSignature]) -> Recipe? {
        let best = recipes.filter { $0.autoApply && $0.isComplete(connected: connected) }.max { $0.devices.count < $1.devices.count }
        guard let best, best.id != activeID else { return nil }
        return best
    }

    /// Whether the gear that is connected calls for a switch, and whether it can happen without losing unsaved changes.
    public func autoSwitchDecision(connected: [DeviceSignature]) -> AutoSwitchDecision {
        guard let candidate = autoApplyCandidate(connected: connected) else { return .none }
        guard let current = active else { return .switchNow(candidate.id) }
        let extra = draftSectionsOverwritten(by: candidate, leaving: current)
        let parts = extra.map(title(forPart:)).sorted()
        if parts.isEmpty { return .switchNow(candidate.id) }
        return .ask(PendingSwitch(candidateID: candidate.id, candidateName: candidate.name, currentID: current.id, currentName: current.name, parts: parts))
    }

    /// Acts on the gear change: switches when that loses nothing, otherwise puts the question in `pendingSwitch` and changes nothing
    /// until it is answered. Gear that no longer calls for a switch withdraws the question.
    @discardableResult
    public func considerAutoSwitch(connected: [DeviceSignature]) -> AutoSwitchDecision {
        let d = autoSwitchDecision(connected: connected)
        switch d {
        case .none: pendingSwitch = nil
        case .switchNow(let id): pendingSwitch = nil; apply(id, automatic: true)
        case .ask(let p): pendingSwitch = p
        }
        return d
    }

    /// Answers the pending question. Ignored if the situation has moved on (another recipe became active, or one was deleted).
    public func resolveSwitch(_ choice: AutoSwitchChoice) {
        guard let p = pendingSwitch else { return }
        pendingSwitch = nil
        guard choice != .stay, let current = active, current.id == p.currentID, let candidate = recipe(p.candidateID) else { return }
        if choice == .saveThenSwitch {
            let extra = draftSectionsOverwritten(by: candidate, leaving: current)
            if !extra.isEmpty, addParts?(extra) != true { return }
        }
        apply(p.candidateID, automatic: true)
    }

    /// Live settings that switching would replace and that no recipe holds: parts not added to the current recipe, and
    /// differences found at launch that have not been answered yet.
    private func draftSectionsOverwritten(by candidate: Recipe, leaving current: Recipe) -> Set<String> {
        var parts: Set<String> = unaddedParts?() ?? []
        parts = Set(parts.filter { current.sections[$0] == nil })
        parts.formUnion(protectedStartupParts?() ?? [])
        return Set(parts.filter { candidate.sections[$0] != nil })
    }

    /// Recipes ordered by how well they fit the connected gear (complete matches first).
    public func ranked(connected: [DeviceSignature]) -> [Recipe] {
        func score(_ r: Recipe) -> Double {
            guard !r.devices.isEmpty else { return 0 }
            let g = r.gear(connected: connected)
            return Double(g.present.count) / Double(r.devices.count) + (g.missing.isEmpty ? 1 : 0)
        }
        return recipes.enumerated().sorted { (score($0.element), -$0.offset) > (score($1.element), -$1.offset) }.map(\.element)
    }
}
