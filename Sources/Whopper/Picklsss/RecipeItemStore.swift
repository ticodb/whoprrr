import Foundation
import InputCore
import WhopperKit

@MainActor
struct RecipeItemStore {
    let recipes: RecipeStore
    let saveBar: SaveBarController

    let availableLogitechControls: () -> Set<Int>
    let actionAvailable: RemapEngine.ActionAvailability

    init(recipes: RecipeStore, saveBar: SaveBarController, availableLogitechControls: @escaping () -> Set<Int> = { [] },
         actionAvailable: @escaping RemapEngine.ActionAvailability = { _, _ in true }) {
        self.recipes = recipes
        self.saveBar = saveBar
        self.availableLogitechControls = availableLogitechControls
        self.actionAvailable = actionAvailable
        if recipes.installItem == nil {
            RecipeItem.registerStorage(in: recipes, availableLogitechControls: availableLogitechControls, actionAvailable: actionAvailable)
        }
    }

    struct Target: Equatable {
        let id: UUID
        let name: String
        let active: Bool
        let liveItem: Data?
        let storedItem: Data?
        let occupied: [String]
        let problem: String?
        let storedItemID: UUID?
    }

    struct Saved {
        let name: String
        let location: TakenItemLocation
        let undo: () -> Bool
    }

    private func savedItem(matching item: RecipeItem, in recipe: Recipe) -> StoredRecipeItem? {
        recipe.items?.first { stored in RecipeItem(stored).map(item.matchesSlot) == true }
    }

    func target(for item: RecipeItem, in id: UUID, fromShelf: Bool) -> Target? {
        guard let recipe = recipes.recipe(id) else { return nil }
        let key = item.sectionKey
        let active = recipes.activeID == id
        let stored = recipe.sections[key]
        let live = active || stored == nil ? recipes.snapshot([key], sync: false)[key] : nil
        let separate = savedItem(matching: item, in: recipe)
        let projection = live.map { current in
            guard !active, stored == nil else { return current }
            return (recipe.items ?? []).filter { $0.part == key }.reduce(current) { base, entry in
                RecipeItem(entry)?.inserting(in: base, freshIDs: false) ?? base
            }
        }
        let occupied = (projection ?? stored).map(item.occupied) ?? []
        let otherOccupied = active && stored != live ? stored.map(item.occupied) ?? [] : []
        let conflicts = occupied + otherOccupied.filter { !occupied.contains($0) }
        let controls = availableLogitechControls()
        let problem: String?
        if let unavailable = item.logitechProblem(controls, fromShelf: fromShelf) {
            problem = unavailable
        } else if let base = projection ?? stored {
            problem = item.block(in: base, fromShelf: fromShelf, logitech: controls, actionAvailable: actionAvailable)
                ?? stored.flatMap { item.block(in: $0, fromShelf: fromShelf, logitech: controls, actionAvailable: actionAvailable) }
        } else {
            problem = "Could not read the current settings on this Mac."
        }
        return Target(id: id, name: recipe.name, active: active, liveItem: projection.flatMap(item.fingerprint),
                      storedItem: stored.flatMap(item.fingerprint), occupied: conflicts, problem: problem, storedItemID: separate?.id)
    }

    func save(_ item: RecipeItem, in target: Target, fromShelf: Bool) -> Saved? {
        guard target.problem == nil, saveBar.flush(), self.target(for: item, in: target.id, fromShelf: fromShelf) == target,
              let recipe = recipes.recipe(target.id) else { return nil }
        let item = fromShelf ? item.markingSharedRule() : item
        let key = item.sectionKey
        let controls = availableLogitechControls()
        guard let stored = recipe.sections[key] else {
            let previous = savedItem(matching: item, in: recipe)
            guard let stored = item.stored(fromShelf: fromShelf),
                  recipes.changeStoredItem(in: target.id, replacing: previous, with: stored) else { return nil }
            let location = TakenItemLocation(recipeID: target.id, kind: item.kind, marker: stored.id.uuidString)
            return Saved(name: target.name, location: location, undo: {
                saveBar.flush() && recipes.putBackStoredItem(in: target.id, removing: stored, restoring: previous, recipeBefore: recipe)
            })
        }
        let section = SaveBarSection(id: key, title: item.kind.title, recipePart: key, fingerprint: item.fingerprint, copy: item.copy)
        if target.active {
            var location: TakenItemLocation?
            let undo = saveBar.copySectionWithUndo(section, expectedRecipe: target.id) { current in
                // A recipe snapshot synchronizes plugin editors before this closure runs.
                guard item.block(in: current, fromShelf: fromShelf, logitech: controls, actionAvailable: actionAvailable) == nil, let changed = item.inserting(in: current) else { return nil }
                location = item.location(in: changed, recipeID: target.id)
                return location == nil ? nil : changed
            }
            guard let undo, let location else { return nil }
            return Saved(name: target.name, location: location, undo: undo)
        }
        guard item.block(in: stored, fromShelf: fromShelf, logitech: controls, actionAvailable: actionAvailable) == nil,
              let changed = item.inserting(in: stored),
              let location = item.location(in: changed, recipeID: target.id),
              recipes.saveInactiveSection(changed, key: key, recipeID: target.id, replacing: stored) else { return nil }
        return Saved(name: target.name, location: location, undo: {
            saveBar.undoSectionCopy(section, recipeID: target.id, before: stored, storedBefore: stored, copied: changed)
        })
    }
}
