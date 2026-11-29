import SwiftUI
import WhopperKit

struct SectionControls: View {
    @EnvironmentObject private var recipes: RecipeStore
    @EnvironmentObject private var library: PresetLibrary
    @EnvironmentObject private var bar: SaveBarController
    @EnvironmentObject private var audio: AudioModel
    @EnvironmentObject private var display: AppModel
    @State private var request: CopyRequest?
    @State private var replacement: SectionReuse.Source?
    @State private var saving = false
    @State private var name = ""
    @State private var notes = ""
    private let reuse: SectionReuse
    private let sharedSection: SharedSection?

    init(_ section: String, share: SharedSection? = nil) {
        reuse = SectionReuse(section)
        sharedSection = share
    }

    private struct CopyRequest: Identifiable {
        var id: String { source.id }
        let source: SectionReuse.Source
        let recipeID: UUID?
        let title: String
        let message: String
        let device: String?
    }

    var body: some View {
        let recipe = recipes.active.flatMap { $0.sections[reuse.section.recipePart] == nil ? nil : $0 }
        HStack(spacing: 8) {
            Text(recipe.map { "Saved in \($0.name)" } ?? "Not in a recipe")
                .font(Brand.caption).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 0)
            Menu("Copy from") {
                choices("Other recipes", reuse.otherRecipes(in: recipes))
                choices("Saved by you", reuse.savedCopies(in: library))
                let builtIns = reuse.builtIns(in: library)
                if !builtIns.isEmpty { choices(reuse.key == "input" ? "Built-in rules" : "Built-in curves", builtIns) }
                Section("From the shelf") {
                    Button("Browse Picklsss") { PicklsssController.shared.browse(section: shelfSection) }
                }
            }
            .fixedSize()
            if let sharedSection { ShareSectionButton(section: sharedSection) }
            Menu {
                Button("Save a copy to reuse") { name = ""; notes = ""; saving = true }.disabled(!canSaveCopy)
                let copies = reuse.savedCopies(in: library)
                if let recent = copies.first(where: { reuse.canUpdate($0, in: library) }) {
                    Button("Update “\(recent.name)”") { replacement = recent }.disabled(!canSaveCopy)
                }
                Menu("Replace a saved copy") {
                    ForEach(copies) { copy in
                        Button(copy.name) { replacement = copy }
                    }
                }.disabled(copies.isEmpty || !canSaveCopy)
                if recipes.active == nil {
                    Button("Make a recipe") {
                        Shared.nav.newRecipeRequested = true
                        Shared.openSection(.recipes)
                    }
                }
            } label: { Image(systemName: "ellipsis.circle") }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel("More actions for \(reuse.section.title)")
        }
        .sheet(item: $request) { selection in
            VStack(alignment: .leading, spacing: 12) {
                Text(selection.title).font(Brand.display(20, .semibold)).accessibilityAddTraits(.isHeader)
                Text(selection.message).font(Brand.subheadline).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    Button("Cancel") { request = nil }.buttonStyle(.brandQuiet).keyboardShortcut(.cancelAction)
                    Button("Use it") { apply(selection) }.buttonStyle(.brand).keyboardShortcut(.defaultAction)
                }
            }.padding(24).frame(width: 440)
        }
        .alert("Replace saved copy?", isPresented: Binding(get: { replacement != nil }, set: {
            if !$0 { replacement = nil }
        }), presenting: replacement) { copy in
            Button("Cancel", role: .cancel) {}
            Button("Replace") { reuse.replaceCopy(copy, in: library, bar: bar) }
        } message: { copy in
            Text("Replace “\(copy.name)” with your current \(reuse.section.title.lowercased()) settings?")
        }
        .alert("Save a copy to reuse", isPresented: $saving) {
            TextField("Name", text: $name)
            if reuse.key == "display" { TextField("Notes (optional)", text: $notes) }
            Button("Cancel", role: .cancel) {}
            Button("Save", action: save).disabled(cleanName.isEmpty || nameTaken)
        } message: {
            if nameTaken { Text("A saved copy already has that name. Choose another name.") }
        }
    }

    @ViewBuilder private func choices(_ title: String, _ sources: [SectionReuse.Source]) -> some View {
        Section(title) {
            if sources.isEmpty { Text("None yet") }
            ForEach(sources) { source in
                Button(source.name) { prepare(source) }.disabled(reuse.key == "display" && (!display.controlsEnabled || display.busy))
            }
        }
    }

    private var shelfSection: SharedSection? {
        if let sharedSection { return sharedSection }
        return reuse.section.recipePart == "audio" ? .audio : nil
    }

    private var canSaveCopy: Bool { reuse.key != "display" || display.controlsEnabled && !display.busy }
    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameTaken: Bool {
        (reuse.savedCopies(in: library) + reuse.builtIns(in: library)).contains {
            $0.name.localizedCaseInsensitiveCompare(cleanName) == .orderedSame
        }
    }

    private func prepare(_ source: SectionReuse.Source) {
        let device = audio.eqDeviceUID
        let part = reuse.section.recipePart
        let current = recipes.snapshot([part], sync: false)[part]
        let candidate = current.flatMap { reuse.replacing($0, with: source, equalizerDevice: device) }
        guard candidate != nil else { bar.problem = "Could not read “\(source.name)”."; return }
        let destination = recipes.active?.name
        let message = reuse.confirmation(source, recipeName: destination, alreadySaved: recipes.active?.sections[part] != nil,
                                         current: current, candidate: candidate)
        request = CopyRequest(source: source, recipeID: recipes.activeID,
                              title: "Use “\(source.name)” in \(destination ?? "your settings")?",
                              message: message, device: device)
    }

    private func apply(_ selection: CopyRequest) {
        request = nil
        if bar.copySection(reuse.key, expectedRecipe: selection.recipeID, replacing: {
            reuse.replacing($0, with: selection.source, equalizerDevice: selection.device)
        }) {
            reuse.remember(selection.source, in: library)
        } else {
            bar.problem = "Could not copy \(reuse.section.title.lowercased()). Open Copy from and try again."
        }
    }

    private func save() {
        guard !nameTaken, reuse.saveCopy(named: cleanName, notes: notes, in: library) else {
            bar.problem = library.preservesUnreadableFile && reuse.key != "display"
                ? "Whoprrr couldn’t read your saved copies. The original file was kept."
                : "Could not save the copy."
            return
        }
    }
}

struct ShareSectionButton: View {
    let section: SharedSection

    var body: some View {
        Button("Share") { ShareSession.startSharing(section, controller: PicklsssController.shared) }
            .buttonStyle(.brandQuiet)
            .accessibilityLabel("Share \(section.title)")
    }
}
