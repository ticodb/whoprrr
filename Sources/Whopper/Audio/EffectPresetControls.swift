import AudioCore
import SwiftUI
import WhopperKit

/// The output effects library is independent of the active recipe's whole audio section.
struct EffectPresetControls: View {
    @EnvironmentObject private var recipes: RecipeStore
    @EnvironmentObject private var library: PresetLibrary
    @EnvironmentObject private var bar: SaveBarController
    @State private var page: Page?
    @State private var name = ""
    @State private var error: String?
    @State private var unavailable: [String]?
    @State private var result: ResultMessage?
    @FocusState private var nameFocused: Bool
    @AccessibilityFocusState private var headingFocused: Bool
    @AccessibilityFocusState private var triggerFocused: Bool
    private let reuse = SectionReuse("audio.outputfx")
    private let supportingText = Color.primary.opacity(0.88)

    private enum Page {
        case library, save, recipes, detail(Selection), update(Selection)
    }

    private struct Selection {
        let source: SectionReuse.Source
        let effects: OutputFXPayload
        let destination: UUID?

        var isRecipe: Bool { source.kind == .recipe }
    }

    private struct ResultMessage {
        let title: String
        var undoID: UUID? = nil
    }

    init(showLibrary: Bool = false) {
        _page = State(initialValue: showLibrary ? .library : nil)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                if let recipe = recipes.active, recipe.sections[reuse.section.recipePart] != nil {
                    Text("Recipe \(recipe.name)")
                        .font(Brand.caption.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(recipe.name)
                } else {
                    Text("Current settings").font(Brand.caption).foregroundStyle(supportingText)
                }
                Spacer(minLength: 4)
                Button {
                    show(page == nil ? .library : nil)
                } label: {
                    HStack(spacing: 6) {
                        Text("Effect presets")
                        Image(systemName: page == nil ? "chevron.down" : "chevron.up")
                            .font(.caption2)
                            .accessibilityHidden(true)
                    }
                }
                .buttonStyle(.brandPlain)
                .fixedSize()
                .accessibilityValue(page == nil ? "Collapsed" : "Expanded")
                .accessibilityFocused($triggerFocused)
            }
            if let page {
                BrandCard {
                    switch page {
                    case .library: libraryPage
                    case .save: savePage
                    case .recipes: recipePage
                    case .detail(let selection): detailPage(selection)
                    case .update(let selection): updatePage(selection)
                    }
                    if let error {
                        Text(error).font(Brand.caption).foregroundStyle(StatusChip.Tone.bad.text)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if let result {
                HStack {
                    Text(result.title).font(Brand.caption).foregroundStyle(supportingText)
                    Spacer(minLength: 0)
                    if let undoID = result.undoID, bar.confirmation?.id == undoID {
                        Button("Undo") {
                            finish(bar.undoSave() ? "Undid the preset change." : "Could not undo the preset change.")
                        }
                        .buttonStyle(.brandPlain)
                    }
                }
            }
        }
        .onChange(of: recipes.activeID) { _, _ in
            if page != nil { show(.library) }
        }
    }

    private var libraryPage: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Effect presets", backTo: nil)
            Text("Presets save Audio Units, compressor and limiter settings.")
                .font(Brand.caption).foregroundStyle(supportingText)
                .fixedSize(horizontal: false, vertical: true)
            Button("Save current effects") {
                name = ""
                show(.save)
            }
            .buttonStyle(.brand)
            sourceList(reuse.savedCopies(in: library), empty: "No saved presets yet.")
            HStack {
                Button("Copy from a recipe") { show(.recipes) }
                Button("Browse Picklsss") {
                    show(nil)
                    PicklsssController.shared.browse(section: .audio)
                }
            }
            .font(Brand.caption.weight(.semibold))
            .buttonStyle(.plain)
        }
    }

    private var recipePage: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Copy from a recipe", backTo: .library)
            sourceList(reuse.otherRecipes(in: recipes), empty: "No other recipes with saved audio settings.")
        }
    }

    private func sourceList(_ sources: [SectionReuse.Source], empty: String) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if sources.isEmpty {
                Text(empty).font(Brand.caption).foregroundStyle(supportingText)
            }
            ForEach(sources) { source in
                let effects = effects(from: source)
                Divider()
                Button {
                    guard let effects else {
                        error = "Could not read “\(source.name)”."
                        return
                    }
                    unavailable = effects.plugins.isEmpty ? [] : nil
                    show(.detail(Selection(source: source, effects: effects, destination: recipes.activeID)))
                } label: {
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(source.name).font(Brand.subheadline.weight(.semibold))
                            Text(effects?.summary ?? "Preset could not be read")
                                .font(Brand.caption).foregroundStyle(supportingText)
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Image(systemName: "chevron.right").font(.caption2).foregroundStyle(supportingText)
                            .accessibilityHidden(true)
                    }
                    .padding(.vertical, 8)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var savePage: some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Save current effects", backTo: .library)
            Text(currentEffects?.summary ?? "Current effects could not be read.")
                .font(Brand.caption).foregroundStyle(supportingText)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Preset name", text: $name, prompt: Text("Preset name"))
                .textFieldStyle(.roundedBorder)
                .focused($nameFocused)
                .onAppear { nameFocused = true }
                .onSubmit(save)
            if nameTaken {
                Text("A preset already uses this name. Choose a different name.")
                    .font(Brand.caption).foregroundStyle(StatusChip.Tone.bad.text)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("Save preset", action: save)
                .buttonStyle(.brand)
                .disabled(cleanName.isEmpty || nameTaken)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func detailPage(_ selection: Selection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            heading(selection.source.name, backTo: selection.isRecipe ? .recipes : .library)
            Text(selection.effects.summary).font(Brand.caption).foregroundStyle(supportingText)
                .fixedSize(horizontal: false, vertical: true)
            Text(applyDescription).font(Brand.subheadline).fixedSize(horizontal: false, vertical: true)
            if let unavailable, !unavailable.isEmpty {
                Text("\(unavailable.joined(separator: ", ")) unavailable. Playback skips these Audio Units and keeps their saved slots.")
                    .font(Brand.caption).foregroundStyle(StatusChip.Tone.warn.text)
                    .fixedSize(horizontal: false, vertical: true)
            } else if unavailable == nil {
                Text("Checking Audio Units").font(Brand.caption).foregroundStyle(supportingText)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { detailActions(selection) }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .trailing, spacing: 8) { detailActions(selection) }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .task(id: selection.source.id) {
            let missing = await SectionReuse.unavailableAudioUnits(in: selection.effects.plugins)
            guard !Task.isCancelled else { return }
            unavailable = missing
        }
    }

    @ViewBuilder private func detailActions(_ selection: Selection) -> some View {
        if !selection.isRecipe, selection.source.entry != nil {
            Button("Update with current effects") { show(.update(selection)) }.buttonStyle(.brandPlain)
        }
        let label = unavailable?.isEmpty == false ? "Apply with unavailable effects" : selection.isRecipe ? "Apply effects" : "Apply preset"
        Button(label) { apply(selection) }
            .buttonStyle(.brand)
            .disabled(unavailable == nil)
    }

    private func updatePage(_ selection: Selection) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            heading("Update preset", backTo: .detail(selection))
            Text("Replace the effects saved in “\(selection.source.name)”?").font(Brand.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 7) {
                comparison("Saved preset", summary: selection.effects.summary)
                comparison("Current effects", summary: currentEffects?.summary ?? "Current effects could not be read.")
            }
            Button("Update preset") { update(selection) }
                .buttonStyle(.brand)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
    }

    private func heading(_ title: String, backTo: Page?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(Brand.headline).accessibilityAddTraits(.isHeader)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityFocused($headingFocused)
            Spacer()
            Button(backTo == nil ? "Done" : "Back") { show(backTo) }
                .font(Brand.caption.weight(.semibold))
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .fixedSize()
        }
        .onAppear { headingFocused = true }
    }

    private func comparison(_ label: String, summary: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(label).foregroundStyle(supportingText).frame(width: 91, alignment: .leading)
            Text(summary).fixedSize(horizontal: false, vertical: true)
        }
        .font(Brand.caption)
        .accessibilityElement(children: .combine)
    }

    private var applyDescription: String {
        guard let recipe = recipes.active else { return "Apply these effects on this Mac." }
        return recipe.sections[reuse.section.recipePart] == nil
            ? "Apply these effects on this Mac and save them to “\(recipe.name)”."
            : "Apply these effects to “\(recipe.name)”."
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var nameTaken: Bool {
        reuse.savedCopies(in: library).contains { $0.name.localizedCaseInsensitiveCompare(cleanName) == .orderedSame }
    }

    private var currentEffects: OutputFXPayload? {
        let part = reuse.section.recipePart
        guard let live = recipes.snapshot([part], sync: false)[part], let data = reuse.personalData(live) else { return nil }
        return RecipeJSON.decode(OutputFXPayload.self, from: data)
    }

    private func effects(from source: SectionReuse.Source) -> OutputFXPayload? {
        let data = source.kind == .recipe ? reuse.personalData(source.data) : source.data
        return data.flatMap { RecipeJSON.decode(OutputFXPayload.self, from: $0) }
    }

    private func show(_ destination: Page?) {
        error = nil
        page = destination
        if destination == nil { triggerFocused = true }
    }

    private func save() {
        let name = cleanName
        guard !name.isEmpty, !nameTaken else { return }
        guard reuse.saveCopy(named: name, notes: "", in: library, recipes: recipes) else {
            error = library.preservesUnreadableFile
                ? "Whoprrr couldn’t read the saved presets. The original file was kept."
                : "Could not save the effect preset."
            return
        }
        finish("Saved “\(name)” as an effect preset.")
    }

    private func apply(_ selection: Selection) {
        guard unavailable != nil else { return }
        let before = bar.confirmation?.id
        guard bar.copySection(reuse.section, expectedRecipe: selection.destination, replacing: {
            reuse.replacing($0, with: selection.source)
        }) else {
            error = "Could not apply “\(selection.source.name)”."
            return
        }
        reuse.remember(selection.source, in: library)
        let target = recipes.active.map { " to “\($0.name)”" } ?? ""
        finish("Applied “\(selection.source.name)”\(target).", undo: confirmation(since: before))
    }

    private func update(_ selection: Selection) {
        guard recipes.activeID == selection.destination else {
            error = "The active recipe changed. Open the preset again to review the current effects."
            return
        }
        let before = bar.confirmation?.id
        reuse.replaceCopy(selection.source, in: library, bar: bar)
        guard let undo = confirmation(since: before) else {
            error = "Could not update “\(selection.source.name)”. Open the preset and try again."
            return
        }
        finish("Updated “\(selection.source.name)”.", undo: undo)
    }

    private func confirmation(since before: UUID?) -> SaveBarController.Confirmation? {
        guard let confirmation = bar.confirmation, confirmation.id != before, confirmation.canUndo else { return nil }
        return confirmation
    }

    private func finish(_ title: String, undo: SaveBarController.Confirmation? = nil) {
        result = ResultMessage(title: title, undoID: undo?.id)
        show(nil)
        if undo == nil { AccessibilityNotification.Announcement(title).post() }
    }
}
