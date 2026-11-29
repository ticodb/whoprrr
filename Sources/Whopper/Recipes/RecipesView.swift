import Combine
import SwiftUI
import WhopperKit

private let recipeIcons = ["house", "briefcase", "airplane", "laptopcomputer", "headphones", "music.mic", "cup.and.saucer", "building.2", "car", "gamecontroller", "tv", "fork.knife"]

/// All recipes: one click to put the whole Mac into the setup for the gear you have with you.
struct RecipesView: View {
    @EnvironmentObject var recipes: RecipeStore
    @EnvironmentObject var nav: WindowNav
    @State private var selected: UUID?
    @State private var othersExpanded = false
    @State private var connected: [DeviceSignature] = []
    @State private var creating = false
    @State private var renaming: Recipe?
    @State private var deleting: Recipe?
    @State private var flagging: Recipe?
    @State private var backUndo: Recipe?
    @ObservedObject private var picklsss = PicklsssController.shared
    private let timer = Timer.publish(every: 3, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let recipe = selected.flatMap(recipes.recipe) {
                Button { selected = nil } label: { Label("Recipes", systemImage: "chevron.left") }
                    .buttonStyle(.brandQuiet)
                PanelHeader(recipe.name, symbol: recipe.symbol) {
                    Button("Edit") { renaming = recipe }.buttonStyle(.brandQuiet)
                    Button("Delete", role: .destructive) { deleting = recipe }.buttonStyle(.brandQuiet)
                }
            } else {
                PanelHeader("Recipes", symbol: "fork.knife") {
                    Menu("New recipe") {
                        Button("Save this setup as a recipe") { creating = true }
                        Button("Scan my gear") { nav.page = .welcome }
                    }.fixedSize()
                }
            }
            if let n = recipes.notice {
                HStack(spacing: 8) { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green); Text(n).font(Brand.subheadline); Spacer()
                    if let expected = backUndo, recipes.recipe(expected.id) == expected {
                        Button("Undo") {
                            recipes.goBack(expected.id)
                            backUndo = nil
                            recipes.notice = nil
                        }.buttonStyle(.brandQuiet)
                    }
                    Button { recipes.notice = nil; backUndo = nil } label: { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("Dismiss recipe message") }
                    .padding(10).background(Color.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if let recipe = selected.flatMap(recipes.recipe) {
                details(recipe)
            } else {
                recipeList
            }
        }
        .onAppear { connected = Gear.current(); openNewRecipeIfRequested() }
        .onDisappear { selected = nil; othersExpanded = false }
        .onChange(of: nav.newRecipeRequested) { _, _ in openNewRecipeIfRequested() }
        .onReceive(timer) { _ in connected = Gear.current() }
        .sheet(isPresented: $creating) { NewRecipeSheet(connected: connected) }
        .sheet(item: $renaming) { r in RenameRecipeSheet(recipe: r) }
        .confirmationDialog("Delete “\(deleting?.name ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { r in
            Button("Delete recipe", role: .destructive) { recipes.delete(r.id); selected = nil }
        } message: { _ in Text("Your current settings are not changed.") }
        .confirmationDialog("Tell the shelf something is off with “\(flagging?.name ?? "")”?", isPresented: Binding(get: { flagging != nil }, set: { if !$0 { flagging = nil } }), presenting: flagging) { r in
            Button("Something is off") { flag(r) }
        } message: { _ in Text("It carries no text and no way to say who you are. Three different people saying so take it off the shelf. Your copy is not touched.") }
    }

    private func openNewRecipeIfRequested() {
        guard nav.newRecipeRequested else { return }
        nav.newRecipeRequested = false
        selected = nil
        creating = true
    }

    @ViewBuilder private var recipeList: some View {
        if recipes.recipes.isEmpty { emptyState }
        if let active = recipes.active { row(active, active: true) }
        let others = RecipeWording.otherRecipes(recipes.recipes, activeID: recipes.activeID)
        if !others.isEmpty {
            DisclosureGroup(RecipeWording.otherRecipesTitle(others.count), isExpanded: $othersExpanded) {
                VStack(spacing: 8) {
                    ForEach(others) { row($0, active: false) }
                }.padding(.top, 8)
            }
        }
    }

    private var emptyState: some View {
        BrandCard {
            Text("No recipes yet").font(Brand.display(15, .semibold))
            Text("Set things up the way you like them for the gear on your desk, then press “New recipe” to save it. Make another when you travel and switch between them here, or from the menu-bar panel.")
                .font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Button("Save this setup as a recipe") { creating = true }.buttonStyle(.brand)
        }
    }

    private func row(_ recipe: Recipe, active: Bool) -> some View {
        BrandCard {
            HStack(spacing: 12) {
                Button {
                    selected = recipe.id
                    othersExpanded = false
                } label: {
                    HStack(spacing: 10) {
                        Image(systemName: recipe.symbol).foregroundStyle(Brand.accentText).frame(width: 22)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(recipe.name).font(Brand.display(17, .semibold))
                            Text(RecipeWording.gearStatus(recipe, connected: connected))
                                .font(Brand.caption).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer(minLength: 0)
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain)
                    .accessibilityHint("Open recipe details")
                if active { StatusChip(text: "Active", tone: .good) }
                Button(active ? "Reapply" : "Apply") {
                    recipes.apply(recipe.id)
                    othersExpanded = false
                }.buttonStyle(.brand)
            }
        }
    }

    private func details(_ recipe: Recipe) -> some View {
        let gear = recipe.gear(connected: connected)
        let newGear = recipe.newGear(connected: connected)
        return VStack(alignment: .leading, spacing: 10) {
            BrandCard {
                HStack {
                    VStack(alignment: .leading, spacing: 5) {
                        SectionLabel("Gear")
                        if recipe.devices.isEmpty { Text("Not tied to any gear").font(Brand.caption) }
                        FlowChips(items: recipe.devices.map { ($0.symbol, $0.name, gear.present.contains($0)) })
                    }
                }
                if !newGear.isEmpty {
                    HStack {
                        Text("New gear: \(RecipeWording.list(newGear.map(\.name)))")
                            .font(Brand.caption).foregroundStyle(.secondary).lineLimit(1)
                        Spacer()
                        Button("Update gear") { recipes.setDevices(recipe.id, connected) }.buttonStyle(.brandQuiet)
                            .help("Use the gear connected now")
                    }
                }
                Toggle("Switch automatically", isOn: Binding(get: { recipe.autoApply }, set: { recipes.setAutoApply(recipe.id, $0) }))
                    .toggleStyle(.switch).controlSize(.small).disabled(recipe.devices.isEmpty)
                    .help(recipe.devices.isEmpty ? "Tie the recipe to gear first" : "Apply when all of this gear is connected")
            }
            BrandCard { RecipeTypingLanguageRow(recipe: recipe) }
            BrandCard {
                SectionLabel("Sharing")
                provenance(recipe)
                HStack {
                    Button("Share") { picklsss.sharing = ShareSession(controller: picklsss, recipe: recipe, mode: .share) }.buttonStyle(.brandQuiet)
                    Button("Send as a file") { picklsss.sharing = ShareSession(controller: picklsss, recipe: recipe, mode: .file) }.buttonStyle(.brandQuiet)
                    if picklsss.takeRecord(forRecipe: recipe.id) != nil {
                        Button("Something is off with this shared setup") { flagging = recipe }.buttonStyle(.brandQuiet)
                    }
                }
            }
            BrandCard {
                SectionLabel("Earlier version")
                if let previous = recipe.previous {
                    Button(RecipeWording.goBackTitle(previous, now: Date())) { goBack(recipe) }.buttonStyle(.brandQuiet)
                } else {
                    Text("No earlier version saved").font(Brand.caption).foregroundStyle(.secondary)
                }
                if recipes.canGoToAuthorsOriginal(recipe.id), let original = recipe.authorsOriginal {
                    let author = original.madeBy.flatMap { $0.isEmpty ? nil : "\($0)’s" } ?? "the author’s"
                    Button("Go back to \(author) original, as fitted to my gear") { goToOriginal(recipe) }.buttonStyle(.brandQuiet)
                }
            }
            if !recipe.skipped.isEmpty {
                BrandCard {
                    SectionLabel("Waiting lines")
                    ForEach(recipe.skipped) { line in
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(line.title).font(Brand.subheadline)
                                Text(line.reason).font(Brand.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("Switch on") { switchOn(line, in: recipe) }.buttonStyle(.brandQuiet)
                        }
                    }
                }
            }
        }
    }

    private func goBack(_ r: Recipe) {
        guard let failed = recipes.goBack(r.id) else { return }
        if failed.isEmpty {
            backUndo = recipes.recipe(r.id)
            recipes.notice = "Restored the earlier version of “\(r.name)”."
        } else {
            backUndo = nil
            recipes.notice = "Could not fully restore \(r.name). \(failed.joined(separator: ", "))"
        }
    }

    /// Where a recipe came from, and what is waiting on it: "from lucia.r in Picklsss", skipped lines, shared and newer than shared.
    @ViewBuilder private func provenance(_ r: Recipe) -> some View {
        if let t = picklsss.takeRecord(forRecipe: r.id) {
            Text("from \(t.handle) in Picklsss" + (recipes.hasChangedTakenCopy(r.id) ? " · changed by you" : "")).font(Brand.caption).foregroundStyle(.secondary).lineLimit(2)
        } else if r.authorsOriginal != nil {
            Text("from a shared setup file").font(Brand.caption).foregroundStyle(.secondary)
        }
        if let rec = picklsss.sharedRecord(forRecipe: r.id) {
            HStack(spacing: 8) {
                StatusChip(text: rec.isPublic ? "Shared" : PicklsssWords.state(ShelfState(rawValue: rec.state) ?? .held), tone: rec.isPublic ? .good : .warn)
                if picklsss.isNewerThanShared(rec) {
                    Text("Your copy is newer than the shared one").font(Brand.caption).foregroundStyle(.secondary)
                    Button("Share the update") { picklsss.sharing = ShareSession(controller: picklsss, recipe: r, mode: .update(rec)) }.buttonStyle(.brandQuiet)
                }
            }
        }
    }

    private func goToOriginal(_ r: Recipe) {
        if let failed = recipes.goToAuthorsOriginal(r.id), !failed.isEmpty { recipes.notice = "Went back, except \(failed.joined(separator: ", "))" }
    }

    /// A line that was switched off for this Mac (a plugin was missing, a permission denied) switched on later.
    private func switchOn(_ l: SkippedLine, in selected: Recipe) {
        guard Shared.saveBar.flush(), let r = recipes.recipe(selected.id) else { return }
        let changed = recipes.hasChangedTakenCopy(r.id)
        let env = picklsss.receiverEnvironment()
        guard let out = SharedSetupFit.switchOn(l.id, in: r, for: env) else {
            recipes.notice = "“\(l.title)” cannot be switched on yet: \(l.reason)"; return
        }
        guard recipes.replaceTaken(out.recipe) else {
            recipes.notice = "Could not save the recipe."
            return
        }
        if recipes.activeID == r.id, !changed { recipes.apply(r.id) }
        recipes.notice = "Switched on: \(l.title)."
    }

    private func flag(_ r: Recipe) {
        guard let t = picklsss.takeRecord(forRecipe: r.id) else { return }
        Task {
            do { try await picklsss.withPass { c, p in try await c.flag(pass: p, id: t.picklsssId) }; recipes.notice = "Thank you. The shelf knows something is off with “\(r.name)”." }
            catch let e as ShelfFailure { recipes.notice = e.message } catch { recipes.notice = ShelfFailure.offline.message }
        }
    }


}

/// Chips that wrap onto several lines: (symbol, text, highlighted).
struct FlowChips: View {
    var items: [(String, String, Bool)]
    var body: some View {
        WrapLayout(spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { _, it in
                HStack(spacing: 5) {
                    Image(systemName: it.2 ? it.0 : "circle.dashed").font(.system(size: 12))
                    Text(it.1).font(.system(size: 13, weight: .medium, design: .rounded)).lineLimit(1)
                }
                .padding(.horizontal, 9).padding(.vertical, 4)
                .background(it.2 ? Brand.violet.opacity(0.15) : Color.primary.opacity(0.06), in: Capsule())
                .foregroundStyle(it.2 ? Brand.accentText : Color.secondary)
            }
        }
    }
}

struct WrapLayout: Layout {
    var spacing: CGFloat = 6
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let width = proposal.width ?? .infinity
        var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, maxW: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > width, x > 0 { x = 0; y += rowH + spacing; rowH = 0 }
            x += sz.width + spacing; rowH = max(rowH, sz.height); maxW = max(maxW, x - spacing)
        }
        return CGSize(width: proposal.width ?? maxW, height: y + rowH)
    }
    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX, y = bounds.minY, rowH: CGFloat = 0
        for s in subviews {
            let sz = s.sizeThatFits(.unspecified)
            if x + sz.width > bounds.maxX, x > bounds.minX { x = bounds.minX; y += rowH + spacing; rowH = 0 }
            s.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(sz))
            x += sz.width + spacing; rowH = max(rowH, sz.height)
        }
    }
}

struct NewRecipeSheet: View {
    @EnvironmentObject var recipes: RecipeStore
    @Environment(\.dismiss) private var dismiss
    var connected: [DeviceSignature]
    @State private var name = ""
    @State private var symbol = "house"
    @State private var includes: Set<String> = []
    @State private var gear: Set<String> = []
    @State private var auto = true

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("New recipe").font(Brand.display(20, .semibold))
            TextField("Name, e.g. Home desk or On the road", text: $name).textFieldStyle(.roundedBorder).font(Brand.body)
            VStack(alignment: .leading, spacing: 6) {
                SectionLabel("Icon")
                HStack(spacing: 6) {
                    ForEach(recipeIcons, id: \.self) { s in
                        Button { symbol = s } label: {
                            Image(systemName: s).font(.system(size: 15)).frame(width: 34, height: 34)
                                .background(symbol == s ? AnyShapeStyle(Brand.violet) : AnyShapeStyle(Color.primary.opacity(0.07)), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                                .foregroundStyle(symbol == s ? Color.white : Color.primary)
                        }.buttonStyle(.plain)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionLabel("What to save")
                ForEach(recipes.surfaceList, id: \.key) { s in
                    Toggle(s.title, isOn: Binding(get: { includes.contains(s.key) }, set: { if $0 { includes.insert(s.key) } else { includes.remove(s.key) } })).font(Brand.body)
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                SectionLabel("Gear this recipe is for")
                if connected.isEmpty { Text("Nothing external is connected, so this recipe will not be tied to gear. You can add it later with “Update gear”.").font(Brand.caption).foregroundStyle(.secondary) }
                ForEach(connected) { d in
                    Toggle(isOn: Binding(get: { gear.contains(d.id) }, set: { if $0 { gear.insert(d.id) } else { gear.remove(d.id) } })) {
                        Label(d.name, systemImage: d.symbol).font(Brand.body)
                    }
                }
                Toggle("Switch to it automatically when all of this gear is connected", isOn: $auto).font(Brand.caption).disabled(gear.isEmpty)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.brandQuiet)
                Button("Save recipe") {
                    guard Shared.saveBar.flush() else { return }
                    recipes.create(name: name.trimmingCharacters(in: .whitespaces), symbol: symbol, includes: includes,
                                   devices: connected.filter { gear.contains($0.id) }, autoApply: auto && !gear.isEmpty)
                    dismiss()
                }.buttonStyle(.brand).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || includes.isEmpty).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 520)
        .onAppear {
            includes = Set(recipes.surfaceList.map(\.key)).subtracting(["display"])
            if recipes.surfaceList.contains(where: { $0.key == "display" }), Shared.model.lastPresetName != nil { includes.insert("display") }
            gear = Set(connected.map(\.id))
        }
    }
}

struct RenameRecipeSheet: View {
    @EnvironmentObject var recipes: RecipeStore
    @Environment(\.dismiss) private var dismiss
    let recipe: Recipe
    @State private var name = ""
    @State private var symbol = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Edit recipe").font(Brand.display(20, .semibold))
            TextField("Name", text: $name).textFieldStyle(.roundedBorder).font(Brand.body)
            HStack(spacing: 6) {
                ForEach(recipeIcons, id: \.self) { s in
                    Button { symbol = s } label: {
                        Image(systemName: s).font(.system(size: 15)).frame(width: 34, height: 34)
                            .background(symbol == s ? AnyShapeStyle(Brand.violet) : AnyShapeStyle(Color.primary.opacity(0.07)), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .foregroundStyle(symbol == s ? Color.white : Color.primary)
                    }.buttonStyle(.plain)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.brandQuiet)
                Button("Save") { recipes.rename(recipe.id, to: name.trimmingCharacters(in: .whitespaces), symbol: symbol); dismiss() }
                    .buttonStyle(.brand).disabled(name.trimmingCharacters(in: .whitespaces).isEmpty).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 500)
        .onAppear { name = recipe.name; symbol = recipe.symbol }
    }
}
