import Foundation
import WhopperKit

@MainActor
struct RecipeItemStore {
    let recipes: RecipeStore
    let saveBar: SaveBarController

    struct Target: Equatable {
        let id: UUID
        let name: String
        let active: Bool
        let live: Data?
        let stored: Data?
        let occupied: [String]
        let problem: String?
    }

    struct Saved {
        let name: String
        let location: TakenItemLocation
        let undo: () -> Bool
    }

    func target(for item: RecipeItem, in id: UUID, fromShelf: Bool) -> Target? {
        guard let recipe = recipes.recipe(id) else { return nil }
        let key = item.sectionKey
        let active = recipes.activeID == id
        let stored = recipe.sections[key]
        let live = active || stored == nil ? recipes.snapshot([key], sync: false)[key] : nil
        let occupied = (live ?? stored).map(item.occupied) ?? []
        let otherOccupied = active && stored != live ? stored.map(item.occupied) ?? [] : []
        let conflicts = occupied + otherOccupied.filter { !occupied.contains($0) }
        let problem: String?
        if let base = live ?? stored {
            problem = item.block(in: base, fromShelf: fromShelf)
                ?? stored.flatMap { item.block(in: $0, fromShelf: fromShelf) }
        } else {
            problem = "Could not read the current settings on this Mac."
        }
        return Target(id: id, name: recipe.name, active: active, live: live, stored: stored, occupied: conflicts, problem: problem)
    }

    func save(_ item: RecipeItem, in target: Target, fromShelf: Bool) -> Saved? {
        guard target.problem == nil, saveBar.flush(), self.target(for: item, in: target.id, fromShelf: fromShelf) == target,
              let base = target.live ?? target.stored, let changed = item.inserting(in: base),
              let location = item.location(in: changed, recipeID: target.id) else { return nil }
        let key = item.sectionKey
        let section = SaveBarSection(id: key, title: item.kind.title, recipePart: key, fingerprint: item.fingerprint, copy: item.copy)
        if target.active {
            guard let undo = saveBar.copySectionWithUndo(section, expectedRecipe: target.id, replacing: { _ in changed }) else { return nil }
            return Saved(name: target.name, location: location, undo: undo)
        }
        guard recipes.saveInactiveSection(changed, key: key, recipeID: target.id, replacing: target.stored) else { return nil }
        return Saved(name: target.name, location: location, undo: {
            saveBar.undoSectionCopy(section, recipeID: target.id, before: base, storedBefore: target.stored, copied: changed)
        })
    }
}
