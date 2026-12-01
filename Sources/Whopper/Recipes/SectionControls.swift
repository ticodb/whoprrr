import AudioCore
import SwiftUI
import WhopperKit

struct SectionControls: View {
    @EnvironmentObject private var recipes: RecipeStore
    @EnvironmentObject private var library: PresetLibrary
    @EnvironmentObject private var bar: SaveBarController
    @EnvironmentObject private var audio: AudioModel
    @EnvironmentObject private var display: AppModel
    private let reuse: SectionReuse
    private let sharedSection: SharedSection?

    init(_ section: String, share: SharedSection? = nil) {
        reuse = SectionReuse(section)
        sharedSection = share
    }

    private struct CopyRequest {
        let source: SectionReuse.Source
        let recipeID: UUID?
        let title: String
        let message: String
        let device: String?
    }

    var body: some View {
        let recipe = recipes.active.flatMap { $0.sections[reuse.section.recipePart] == nil ? nil : $0 }
        VStack(alignment: .leading, spacing: 6) {
            if reuse.isAudioPreset {
                HStack {
                    Button("Save \(reuse.presetName)") { Shared.presentSheet { SaveSectionCopy(reuse: reuse) } }
                        .buttonStyle(.brandQuiet).disabled(!canSaveCopy)
                    Menu(reuse.key == "audio.mic" ? "Saved mic presets" : "Saved chains") {
                        choices("Saved by you", reuse.savedCopies(in: library))
                    }
                    if let applied = audio.lastAppliedPresets[reuse.key] {
                        Text("Last applied: \(applied)").font(Brand.caption).foregroundStyle(.secondary)
                    }
                }
            }
            HStack(spacing: 8) {
            Text(recipe.map { "Saved in \($0.name)" } ?? "Not in a recipe")
                .font(Brand.caption).foregroundStyle(.secondary).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 0)
            Menu("Copy from") {
                choices("Other recipes", reuse.otherRecipes(in: recipes))
                if !reuse.isAudioPreset { choices("Saved by you", reuse.savedCopies(in: library)) }
                let builtIns = reuse.builtIns(in: library)
                if !builtIns.isEmpty { choices(reuse.key == "input" ? "Built-in rules" : "Built-in curves", builtIns) }
                Section("From the shelf") {
                    Button("Browse Picklsss") { PicklsssController.shared.browse(section: shelfSection) }
                }
            }
            .fixedSize()
            if let sharedSection { ShareSectionButton(section: sharedSection) }
            Menu {
                if !reuse.isAudioPreset {
                    Button("Save a copy to reuse") { Shared.presentSheet { SaveSectionCopy(reuse: reuse) } }.disabled(!canSaveCopy)
                }
                let copies = reuse.savedCopies(in: library)
                if let recent = copies.first(where: { reuse.canUpdate($0, in: library) }) {
                    Button("Update “\(recent.name)”") { confirmReplacement(recent) }.disabled(!canSaveCopy)
                }
                Button(reuse.isAudioPreset ? "Update \(reuse.presetName)" : "Replace a saved copy") {
                    Shared.presentSheet { ReplaceSectionCopy(reuse: reuse) }
                }.disabled(copies.isEmpty || !canSaveCopy)
                if recipes.active == nil {
                    Button("Make a recipe") {
                        Shared.newRecipe()
                    }
                }
            } label: { Label("Preset actions", systemImage: "slider.horizontal.3") }
                .menuStyle(.borderlessButton).fixedSize()
                .accessibilityLabel("Preset actions for \(reuse.section.title)")
            }
        }
    }

    private func confirmReplacement(_ copy: SectionReuse.Source) {
        Shared.confirm("Replace saved copy?",
                       message: "Replace “\(copy.name)” with your current \(reuse.section.title.lowercased()) settings?",
                       action: "Replace") {
            reuse.replaceCopy(copy, in: library, bar: bar)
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
    private func prepare(_ source: SectionReuse.Source) {
        let device = audio.eqDeviceUID
        let part = reuse.section.recipePart
        let current = recipes.snapshot([part], sync: false)[part]
        let candidate = current.flatMap { reuse.replacing($0, with: source, equalizerDevice: device) }
        guard candidate != nil else {
            Shared.confirm("Could not read “\(source.name)”")
            return
        }
        let destination = recipes.active?.name
        let message = reuse.confirmation(source, recipeName: destination, alreadySaved: recipes.active?.sections[part] != nil,
                                         current: current, candidate: candidate)
        let selection = CopyRequest(source: source, recipeID: recipes.activeID,
                                    title: "Use “\(source.name)” in \(destination ?? "your settings")?",
                                    message: message, device: device)
        if reuse.isAudioPreset, let candidate,
           let settings = RecipeJSON.decode(AudioSettings.self, from: candidate) {
            let slots = reuse.key == "audio.mic" ? settings.mic.plugins : settings.eq.plugins
            guard !slots.isEmpty else { confirmRecall(selection); return }
            Task {
                let available = await Task.detached { PluginCatalog.effects() }.value
                let missing = slots.filter { slot in
                    !available.contains { $0.type == slot.type && $0.subtype == slot.subtype && $0.manufacturerCode == slot.manufacturerCode }
                }.map(\.name)
                confirmRecall(selection, missing: Array(Set(missing)).sorted())
            }
        } else { confirmRecall(selection) }
    }

    private func confirmRecall(_ request: CopyRequest, missing: [String] = []) {
        let note = missing.isEmpty ? "" : "\n\nUnavailable Audio Units: \(missing.joined(separator: ", ")). Playback skips them and keeps their slots."
        Shared.confirm(request.title, message: request.message + note,
                       action: missing.isEmpty ? "Apply" : "Apply with unavailable effects") { apply(request) }
    }

    private func apply(_ selection: CopyRequest) {
        if bar.copySection(reuse.key, expectedRecipe: selection.recipeID, replacing: {
            reuse.replacing($0, with: selection.source, equalizerDevice: selection.device)
        }) {
            reuse.remember(selection.source, in: library)
            if reuse.isAudioPreset { audio.lastAppliedPresets[reuse.key] = selection.source.name }
        } else {
            bar.problem = "Could not copy \(reuse.section.title.lowercased()). Open Copy from and try again."
        }
    }
}

struct ReplaceSectionCopy: View {
    @EnvironmentObject private var library: PresetLibrary
    @EnvironmentObject private var bar: SaveBarController
    @Environment(\.dismiss) private var dismiss
    @State private var selectedID: String?
    let reuse: SectionReuse

    var body: some View {
        let copies = reuse.savedCopies(in: library)
        let selected = copies.first { $0.id == selectedID }
        VStack(alignment: .leading, spacing: 12) {
            Text(reuse.isAudioPreset ? "Update \(reuse.presetName)" : "Replace a saved copy").font(Brand.display(20, .semibold))
                .accessibilityAddTraits(.isHeader)
            Text("Choose which saved copy to replace with your current \(reuse.section.title.lowercased()) settings.")
                .font(Brand.subheadline).foregroundStyle(.secondary)
            Picker("Saved copy", selection: $selectedID) {
                Text("Choose a saved copy").tag(nil as String?)
                ForEach(copies) { copy in Text(copy.name).tag(Optional(copy.id)) }
            }
            if reuse.isAudioPreset, let selected,
               let current = Shared.recipes.snapshot([reuse.section.recipePart], sync: false)[reuse.section.recipePart],
               let saved = reuse.replacing(current, with: selected) {
                Text("Currently saved: \(reuse.summary(saved))").font(Brand.caption).foregroundStyle(.secondary)
                Text("Replace with: \(reuse.summary(current))").font(Brand.caption)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.brandQuiet).keyboardShortcut(.cancelAction)
                Button(selected.map { "Update “\($0.name)”" } ?? "Update") {
                    guard let selected else { return }
                    reuse.replaceCopy(selected, in: library, bar: bar)
                    dismiss()
                }
                .buttonStyle(.brand)
                .disabled(selected == nil)
            }
        }
        .padding(24).frame(width: 440)
    }
}

private struct SaveSectionCopy: View {
    @EnvironmentObject private var library: PresetLibrary
    @EnvironmentObject private var bar: SaveBarController
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var notes = ""
    let reuse: SectionReuse

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(reuse.isAudioPreset ? "Save \(reuse.presetName)" : "Save a copy to reuse").font(Brand.display(20, .semibold))
            TextField("Name", text: $name).textFieldStyle(.roundedBorder)
            if reuse.key == "display" { TextField("Notes (optional)", text: $notes).textFieldStyle(.roundedBorder) }
            if nameTaken { Text("A saved copy already has that name. Choose another name.").font(Brand.caption) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.buttonStyle(.brandQuiet).keyboardShortcut(.cancelAction)
                Button("Save", action: save).buttonStyle(.brand).keyboardShortcut(.defaultAction)
                    .disabled(cleanName.isEmpty || nameTaken)
            }
        }.padding(24).frame(width: 440)
    }

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameTaken: Bool {
        (reuse.savedCopies(in: library) + reuse.builtIns(in: library)).contains {
            $0.name.localizedCaseInsensitiveCompare(cleanName) == .orderedSame
        }
    }

    private func save() {
        guard !nameTaken, reuse.saveCopy(named: cleanName, notes: notes, in: library) else {
            bar.problem = library.preservesUnreadableFile && reuse.key != "display"
                ? "Whoprrr couldn’t read your saved copies. The original file was kept."
                : "Could not save the copy."
            dismiss()
            return
        }
        dismiss()
    }
}

struct ShareSectionButton: View {
    let section: SharedSection

    var body: some View {
        ShareChoices { ShareSession.startSharing(section, controller: PicklsssController.shared, mode: $0) }
            .accessibilityLabel("Share \(section.title)")
    }
}
