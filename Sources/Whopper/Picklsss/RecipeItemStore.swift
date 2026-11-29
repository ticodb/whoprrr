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
        guard let recipe = recipes.recipe(id), let defaults = item.defaultSection else { return nil }
        let key = item.sectionKey
        let active = recipes.activeID == id
        let live = active ? recipes.snapshot([key], sync: false)[key] : nil
        let stored = recipe.sections[key]
        let base = live ?? stored ?? defaults
        let occupied = (live ?? stored).map(item.occupied) ?? []
        let otherOccupied = active && stored != live ? stored.map(item.occupied) ?? [] : []
        let conflicts = occupied + otherOccupied.filter { !occupied.contains($0) }
        let problem = item.block(in: base, fromShelf: fromShelf)
            ?? item.block(in: stored ?? defaults, fromShelf: fromShelf)
        return Target(id: id, name: recipe.name, active: active, live: live, stored: stored, occupied: conflicts, problem: problem)
    }

    func save(_ item: RecipeItem, in target: Target, fromShelf: Bool) -> Saved? {
        guard target.problem == nil, saveBar.flush(), self.target(for: item, in: target.id, fromShelf: fromShelf) == target,
              let defaults = item.defaultSection, let changed = item.inserting(in: target.live ?? target.stored ?? defaults),
              let location = item.location(in: changed, recipeID: target.id) else { return nil }
        let key = item.sectionKey
        if target.active {
            let oldConfirmation = saveBar.confirmation?.id
            let section = SaveBarSection(id: key, title: item.kind.title, recipePart: key, fingerprint: item.fingerprint, copy: item.copy)
            guard saveBar.copySection(section, expectedRecipe: target.id, newPartBase: defaults, replacing: { _ in changed }) else { return nil }
            let confirmation = saveBar.confirmation?.id
            return Saved(name: target.name, location: location, undo: {
                if confirmation == oldConfirmation { return true }
                return saveBar.confirmation?.id == confirmation && saveBar.undoSave()
            })
        }
        guard recipes.saveInactiveSection(changed, key: key, recipeID: target.id, replacing: target.stored) else { return nil }
        return Saved(name: target.name, location: location, undo: {
            guard let current = recipes.recipe(target.id)?.sections[key],
                  item.fingerprint(current) == item.fingerprint(changed),
                  let withoutItem = item.copy(from: target.stored ?? defaults, into: current) else { return false }
            let restored = target.stored == nil && withoutItem == defaults ? nil : withoutItem
            return recipes.saveInactiveSection(restored, key: key, recipeID: target.id, replacing: current)
        })
    }
}
