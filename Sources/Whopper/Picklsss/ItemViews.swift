import SwiftUI
import WhopperKit

struct RecipeItemMenu: View {
    let item: RecipeItem
    @EnvironmentObject private var recipes: RecipeStore
    @State private var copying = false
    @State private var saved: RecipeItemStore.Saved?
    @State private var problem: String?

    private var noun: String {
        switch item {
        case .rule: "rule"
        case .layout: "layout"
        case .chain: "chain"
        }
    }

    var body: some View {
        Menu {
            Button("Share this \(noun)") {
                ShareSession.startSharing(item, controller: .shared)
            }
            Button("Copy to another recipe") {
                saved = nil
                problem = nil
                copying = true
            }.disabled(!recipes.recipes.contains { $0.id != recipes.activeID })
        } label: {
            Image(systemName: "ellipsis.circle")
        }
        .menuStyle(.borderlessButton).fixedSize()
        .accessibilityLabel("Options for this \(noun)")
        .popover(isPresented: $copying, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                if let saved {
                    Text("Saved to \(saved.name)").font(Brand.headline)
                    if let problem { Text(problem).font(Brand.caption) }
                    HStack {
                        Button("Put back") {
                            if saved.undo() { copying = false }
                            else { problem = "Could not put it back. The recipe may have changed." }
                        }.buttonStyle(.brandQuiet)
                        Button("Done") { copying = false }.buttonStyle(.brand)
                    }
                } else {
                    ItemDestination(item: item, recipes: recipes, fromShelf: false, busy: false, message: problem,
                                    back: { copying = false }) { target in
                        saved = RecipeItemStore(recipes: recipes, saveBar: Shared.saveBar).save(item, in: target, fromShelf: false)
                        if saved == nil { problem = "The recipe could not be saved. Check it and try again." }
                    }
                }
            }.padding(16).frame(width: 410)
        }
    }
}

struct ItemDestination: View {
    let item: RecipeItem
    @ObservedObject var recipes: RecipeStore
    let fromShelf: Bool
    let busy: Bool
    let message: String?
    let back: () -> Void
    let add: (RecipeItemStore.Target) -> Void
    @ObservedObject private var input = Shared.input
    @State private var selected: UUID?

    private var choices: [Recipe] {
        let rest = RecipeWording.otherRecipes(recipes.recipes, activeID: recipes.activeID)
        return fromShelf ? [recipes.active].compactMap { $0 } + rest : rest
    }

    private var destination: Binding<UUID?> {
        Binding(get: {
            choices.first(where: { $0.id == selected })?.id ?? choices.first?.id
        }, set: { selected = $0 })
    }

    private var target: RecipeItemStore.Target? {
        destination.wrappedValue.flatMap {
            RecipeItemStore(recipes: recipes, saveBar: Shared.saveBar, availableLogitechControls: { input.availableLogitechControls }, actionAvailable: input.actionAvailability)
                .target(for: item, in: $0, fromShelf: fromShelf)
        }
    }

    var body: some View {
        let target = target
        return VStack(alignment: .leading, spacing: 12) {
            PanelHeader(fromShelf ? "Add to which recipe?" : "Copy to which recipe?", symbol: "square.and.arrow.down",
                        subtitle: target?.occupied.isEmpty != false || target?.problem != nil ? item.title : nil)
            if choices.isEmpty {
                Text("Make a recipe to save this item.").font(Brand.subheadline)
                Button("Make a recipe") { Shared.newRecipe() }.buttonStyle(.brand)
            } else {
                Picker("Recipe", selection: destination) {
                    ForEach(choices) { recipe in
                        Text(recipe.name).tag(Optional(recipe.id))
                    }
                }.disabled(busy)
                if let target { targetContent(target) }
            }
            if let message { note(message) }
            Button(fromShelf ? "Back" : "Cancel") { back() }.buttonStyle(.brandPlain).disabled(busy)
        }
    }

    @ViewBuilder private func targetContent(_ target: RecipeItemStore.Target) -> some View {
        if let problem = target.problem {
            note(problem)
        } else if !target.occupied.isEmpty {
            BrandCard {
                Text(conflictTitle).font(Brand.headline)
                value("Yours", lines: target.occupied)
                value(fromShelf ? "Theirs" : "Copy", lines: conflictIncoming)
                HStack(spacing: 8) {
                    Button("Keep mine", action: back).buttonStyle(.brandPlain)
                    Button(fromShelf ? "Use theirs" : "Replace with copy") { add(target) }.buttonStyle(.brand)
                }.disabled(busy)
            }
        } else {
            if !target.active { note("It takes effect when you apply this recipe.") }
            Button(fromShelf ? "Add to \(target.name)" : "Copy to \(target.name)") { add(target) }
                .buttonStyle(.brand).disabled(busy).keyboardShortcut(.defaultAction)
        }
    }

    private var conflictTitle: String {
        switch item {
        case .rule(let rule): return "\(ItemWords.trigger(rule.trigger)) is already used"
        case .layout(let layout): return "\(layout.action.title) already has settings"
        case .chain: return "This recipe already has a \(item.kind.title.lowercased())"
        }
    }

    private var conflictIncoming: [String] {
        if case .rule = item { return [item.title] + item.details }
        return item.details
    }

    private func value(_ label: String, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label).font(Brand.caption.weight(.semibold))
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in note(line) }
        }
    }

    private func note(_ message: String) -> some View {
        Text(message).font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
    }
}
