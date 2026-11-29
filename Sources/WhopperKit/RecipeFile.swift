import Foundation

/// A recipe left unsaved while nobody was looking: the window was closed, or the app quit, with changes still live.
public struct LeftOnStove: Codable, Equatable, Sendable {
    public var recipeID: UUID
    /// Surface keys that differ from what the recipe holds ("audio", "windows"…), in display order.
    public var parts: [String]
    /// When the last of those changes was made.
    public var changedAt: Date
    /// True once the window has opened on the page that changed, so it does that once per leaving.
    public var landed: Bool

    public init(recipeID: UUID, parts: [String], changedAt: Date, landed: Bool = false) {
        self.recipeID = recipeID; self.parts = parts; self.changedAt = changedAt; self.landed = landed
    }
}

/// What `recipes.json` looks like on disk.
///
/// - Version 1 (no `formatVersion` key): recipes with gear as (kind, key, name), the active recipe, and the baseline.
/// - Version 2: gear also carries a role and a model, a recipe keeps one previous version, and the unsaved state is kept so it
///   survives a quit.
struct RecipeFile: Codable, Sendable {
    static let currentVersion = 2

    /// Nil only in files written before the field existed (version 1).
    var formatVersion: Int?
    var recipes: [Recipe]
    var activeID: UUID?
    /// Fingerprint of what each section looked like when the active recipe was applied, to tell "applied" from "modified".
    var appliedSections: [String: Data]
    /// When the unsaved change was last touched, while the active recipe differs from its saved settings.
    var changedAt: Date?
    var stove: LeftOnStove?
    var itemApplications: [String: RecipeItemApplication]?

    init(recipes: [Recipe] = [], activeID: UUID? = nil, appliedSections: [String: Data] = [:], changedAt: Date? = nil, stove: LeftOnStove? = nil,
         itemApplications: [String: RecipeItemApplication]? = nil) {
        formatVersion = Self.currentVersion
        self.recipes = recipes; self.activeID = activeID; self.appliedSections = appliedSections
        self.changedAt = changedAt; self.stove = stove
        self.itemApplications = itemApplications.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// Standalone settings are stored separately so older versions can still save recipes.
struct RecipeItemsFile: Codable, Equatable {
    struct Entry: Codable, Equatable {
        var items: [StoredRecipeItem]?
        var previousItems: [StoredRecipeItem]?
        var previousSavedAt: Date?
        var applications: [String: RecipeItemApplication]
    }

    var byRecipe: [String: Entry] = [:]

    static func url(beside recipes: URL) -> URL {
        let stem = recipes.deletingPathExtension().lastPathComponent
        return recipes.deletingLastPathComponent().appendingPathComponent("\(stem == "recipes" ? "recipe" : stem)-items.json")
    }

    init() {}

    init(_ file: RecipeFile) {
        for recipe in file.recipes {
            let items = recipe.items ?? []
            let previous = recipe.previous?.items ?? []
            guard !items.isEmpty || !previous.isEmpty else { continue }
            let ids = Set((items + previous).map { $0.id.uuidString })
            byRecipe[recipe.id.uuidString] = Entry(
                items: recipe.items, previousItems: recipe.previous?.items, previousSavedAt: recipe.previous?.savedAt,
                applications: (file.itemApplications ?? [:]).filter { ids.contains($0.key) })
        }
    }

    func attach(to file: inout RecipeFile) {
        file.itemApplications = [:]
        for i in file.recipes.indices {
            let entry = byRecipe[file.recipes[i].id.uuidString]
            file.recipes[i].items = entry?.items
            let samePrevious = file.recipes[i].previous?.savedAt == entry?.previousSavedAt
            file.recipes[i].previous?.items = samePrevious ? entry?.previousItems : nil
            file.itemApplications?.merge(entry?.applications ?? [:]) { existing, _ in existing }
        }
    }
}

/// How the recipes file was found at launch.
public enum RecipeLoadOutcome: Equatable, Sendable {
    /// No file yet.
    case fresh
    /// Read as is.
    case current
    /// An older format was converted; the original is kept at `backup`.
    case migrated(from: Int, backup: URL)
    /// The original could not be copied aside, so nothing was converted or written. Recipes work in memory only.
    case migrationBlocked
    /// The file could not be read as recipes. It was moved to `kept`, untouched, and recipes start empty.
    case recovered(kept: URL)
    /// Written by a newer Whoprrr. It is left exactly as it is and not written to.
    case newerFormat(Int)
    /// The file exists but could not be read (permissions). It is left alone and not written to.
    case unreadable
}

/// Reads and writes the recipes file: converts old formats once (keeping the original), never overwrites a backup,
/// and keeps anything it cannot read where it was found.
struct RecipeFileStore {
    let store: JSONStore<RecipeFile>
    var url: URL { store.url }
    private var itemsURL: URL { RecipeItemsFile.url(beside: url) }
    private var pendingURL: URL { itemsURL.appendingPathExtension("pending") }

    private struct PendingWrite: Codable {
        let previousRecipes: Data?
        let previousItems: Data?
    }

    init(url: URL) { store = JSONStore<RecipeFile>(url: url) }

    /// False when writing could overwrite something that was not read (see `RecipeLoadOutcome`).
    func load() -> (file: RecipeFile, outcome: RecipeLoadOutcome) {
        let fm = FileManager.default
        do { try recoverPendingWrite() }
        catch { return (RecipeFile(), .unreadable) }
        guard fm.fileExists(atPath: url.path) else { return (RecipeFile(), .fresh) }
        guard let data = try? Data(contentsOf: url) else { return (RecipeFile(), .unreadable) }

        guard let object = try? JSONSerialization.jsonObject(with: data), let dict = object as? [String: Any] else {
            return (RecipeFile(), recover())
        }
        let version = dict["formatVersion"] as? Int
        if let v = version, v > RecipeFile.currentVersion { return (RecipeFile(), .newerFormat(v)) }
        guard var file = try? JSONDecoder().decode(RecipeFile.self, from: data) else { return (RecipeFile(), recover()) }

        let items: RecipeItemsFile
        do {
            items = try Self.read(itemsURL).map { try JSONDecoder().decode(RecipeItemsFile.self, from: $0) } ?? RecipeItemsFile()
        } catch { return (file, .unreadable) }

        guard (version ?? 1) < RecipeFile.currentVersion else {
            items.attach(to: &file)
            return (file, .current)
        }

        // An older file: keep the original beside the new one, then write the converted file.
        let from = version ?? 1
        let backup = JSONStore<RecipeFile>.uniqueSibling(of: url, naming: { n in
            let stem = url.deletingPathExtension().lastPathComponent
            return url.deletingLastPathComponent().appendingPathComponent("\(stem).backup-v\(from)\(n == 1 ? "" : "-\(n)").json")
        })
        do {
            try data.write(to: backup, options: .withoutOverwriting)
            guard (try? Data(contentsOf: backup)) == data else { return (convert(file), .migrationBlocked) }
        } catch { return (convert(file), .migrationBlocked) }
        file = convert(file)
        if !store.save(file) { return (file, .migrationBlocked) }
        items.attach(to: &file)
        return (file, .migrated(from: from, backup: backup))
    }

    func save(_ file: RecipeFile) -> Bool {
        var main = file
        RecipeItemsFile().attach(to: &main)
        main.itemApplications = nil
        let sidecar = RecipeItemsFile(file)
        do {
            try recoverPendingWrite()
            let previousItems = try Self.read(itemsURL)
            if let previousItems, try JSONDecoder().decode(RecipeItemsFile.self, from: previousItems) == sidecar {
                return store.save(main)
            }
            if previousItems == nil, sidecar.byRecipe.isEmpty { return store.save(main) }
            guard let next = RecipeJSON.encode(sidecar) else { return false }
            let previousRecipes = try Self.read(url)
            try FileManager.default.createDirectory(at: itemsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            if previousRecipes.flatMap(JSONValue.parse) == JSONValue.of(main) {
                try next.write(to: itemsURL, options: .atomic)
                return true
            }
            let pending = PendingWrite(previousRecipes: previousRecipes, previousItems: previousItems)
            try JSONEncoder().encode(pending).write(to: pendingURL, options: .atomic)
            try next.write(to: itemsURL, options: .atomic)
            if store.save(main) {
                try? recoverPendingWrite()
                return true
            }
            try recoverPendingWrite()
            return false
        } catch {
            try? recoverPendingWrite()
            return false
        }
    }

    /// Both files are written atomically. Until the main file changes, the sidecar write can still be rolled back.
    private func recoverPendingWrite() throws {
        guard let data = try Self.read(pendingURL) else { return }
        let pending = try JSONDecoder().decode(PendingWrite.self, from: data)
        if try Self.read(url) == pending.previousRecipes {
            if let previous = pending.previousItems {
                try previous.write(to: itemsURL, options: .atomic)
            } else if FileManager.default.fileExists(atPath: itemsURL.path) {
                try FileManager.default.removeItem(at: itemsURL)
            }
        }
        try FileManager.default.removeItem(at: pendingURL)
    }

    private static func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return nil }
    }

    /// Version 1 to version 2. Everything the old file held is kept; the new fields start empty.
    private func convert(_ f: RecipeFile) -> RecipeFile {
        var out = f
        out.formatVersion = RecipeFile.currentVersion
        return out
    }

    private func recover() -> RecipeLoadOutcome {
        let kept = JSONStore<RecipeFile>.uniqueSibling(of: url, naming: { n in url.appendingPathExtension(n == 1 ? "bad" : "bad-\(n)") })
        do { try FileManager.default.moveItem(at: url, to: kept); return .recovered(kept: kept) } catch { return .unreadable }
    }
}
