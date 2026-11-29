import Foundation
import WhopperKit

@MainActor
struct RecipeItemStore {
    let recipes: RecipeStore
    let saveBar: SaveBarController

    let availableLogitechControls: () -> Set<Int>

    init(recipes: RecipeStore, saveBar: SaveBarController, availableLogitechControls: @escaping () -> Set<Int> = { [] }) {
        self.recipes = recipes
        self.saveBar = saveBar
        self.availableLogitechControls = availableLogitechControls
    }

    struct Target: Equatable {
        let id: UUID
        let name: String
        let active: Bool
        let liveItem: Data?
        let storedItem: Data?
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
        let controls = availableLogitechControls()
        let problem: String?
        if fromShelf, case .rule(let rule) = item, case .logi(let control) = rule.trigger,
           !controls.contains(control) {
            problem = "This Mac hasn’t found a Logitech mouse that can send this button. Connect a compatible mouse and try again."
        } else if let base = live ?? stored {
            problem = item.block(in: base, fromShelf: fromShelf, logitech: controls)
                ?? stored.flatMap { item.block(in: $0, fromShelf: fromShelf, logitech: controls) }
        } else {
            problem = "Could not read the current settings on this Mac."
        }
        return Target(id: id, name: recipe.name, active: active, liveItem: live.flatMap(item.fingerprint),
                      storedItem: stored.flatMap(item.fingerprint), occupied: conflicts, problem: problem)
    }

    func save(_ item: RecipeItem, in target: Target, fromShelf: Bool) -> Saved? {
        guard target.problem == nil, saveBar.flush(), self.target(for: item, in: target.id, fromShelf: fromShelf) == target,
              let recipe = recipes.recipe(target.id) else { return nil }
        let key = item.sectionKey
        let controls = availableLogitechControls()
        let section = SaveBarSection(id: key, title: item.kind.title, recipePart: key, fingerprint: item.fingerprint, copy: item.copy)
        if target.active {
            var location: TakenItemLocation?
            let undo = saveBar.copySectionWithUndo(section, expectedRecipe: target.id) { current in
                // A recipe snapshot synchronizes plugin editors before this closure runs.
                guard item.block(in: current, fromShelf: fromShelf, logitech: controls) == nil, let changed = item.inserting(in: current) else { return nil }
                location = item.location(in: changed, recipeID: target.id)
                return location == nil ? nil : changed
            }
            guard let undo, let location else { return nil }
            return Saved(name: target.name, location: location, undo: undo)
        }
        let stored = recipe.sections[key]
        guard let base = stored ?? recipes.snapshot([key])[key],
              item.block(in: base, fromShelf: fromShelf, logitech: controls) == nil, let changed = item.inserting(in: base),
              let location = item.location(in: changed, recipeID: target.id),
              recipes.saveInactiveSection(changed, key: key, recipeID: target.id, replacing: stored) else { return nil }
        return Saved(name: target.name, location: location, undo: {
            saveBar.undoSectionCopy(section, recipeID: target.id, before: base, storedBefore: stored, copied: changed)
        })
    }
}
