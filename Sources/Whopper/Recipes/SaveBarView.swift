import SwiftUI
import WhopperKit

// MARK: Cookin'

/// The progress label used while preparing a shared setup.
struct CookinLabel: View {
    var detail: String?
    var body: some View {
        HStack(spacing: 8) {
            CookinIndicator()
            Text("Cookin'…").font(Brand.display(14, .semibold)).foregroundStyle(Brand.accentText)
            if let detail { Text(detail).font(Brand.caption).foregroundStyle(.secondary).lineLimit(1) }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(detail.map { "Cookin'. \($0)" } ?? "Cookin'")
    }
}

/// A small pulse (still, when the Mac is set to reduce motion).
struct CookinIndicator: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var on = false
    var body: some View {
        Circle().fill(Brand.violetBright).frame(width: 9, height: 9)
            .opacity(on ? 1 : 0.4).scaleEffect(on ? 1 : 0.75)
            .onAppear {
                if reduceMotion { on = true } else { withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) { on = true } }
            }
    }
}

/// An automatic switch that would leave unsaved changes behind asks first. Escape, or closing the sheet, stays where you are.
struct AutoSwitchSheet: View {
    let pending: PendingSwitch
    @EnvironmentObject var recipes: RecipeStore

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(RecipeWording.switchQuestionTitle(candidate: pending.candidateName)).font(Brand.display(20, .semibold))
            Text(RecipeWording.switchQuestionDetail(candidate: pending.candidateName, current: pending.currentName, parts: pending.parts))
                .font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { choices }
                VStack(alignment: .leading, spacing: 8) { choices }
            }
        }
        .padding(24).frame(width: 560)
        .interactiveDismissDisabled()
    }

    @ViewBuilder private var choices: some View {
        Button(RecipeWording.stay(current: pending.currentName)) { recipes.resolveSwitch(.stay) }.buttonStyle(.brandQuiet).keyboardShortcut(.cancelAction)
        Button(RecipeWording.switchWithoutSaving) { recipes.resolveSwitch(.switchWithoutSaving) }.buttonStyle(.brandQuiet)
        Button(RecipeWording.saveThenSwitch(current: pending.currentName)) { recipes.resolveSwitch(.saveThenSwitch) }
            .buttonStyle(.brand).keyboardShortcut(.defaultAction)
    }
}

struct RecipeSaveMark: View {
    @EnvironmentObject private var bar: SaveBarController
    @EnvironmentObject private var recipes: RecipeStore
    @State private var showing = false
    #if DEBUG
    @State private var debugRecipeName: String?
    #endif
    var arrowEdge: Edge = .top

    private var name: String { recipes.active?.name ?? "No recipe" }
    private var hasDetails: Bool {
        bar.saveFailed || !bar.changedSections.isEmpty || bar.confirmation?.canUndo == true
    }
    private var label: String {
        if bar.saveFailed { return "Not saved" }
        if bar.pending { return "Cookin'…" }
        if let confirmation = bar.confirmation { return confirmation.message }
        if !bar.startupParts.isEmpty { return "\(name) · Review changes" }
        if let section = bar.unaddedSections.first { return "\(recipes.title(forPart: section.recipePart)) isn't in \(name)" }
        let count = bar.changedSections.count
        if count > 0 { return "\(name) · \(count) \(count == 1 ? "change" : "changes")" }
        return name
    }
    private var color: Color {
        if bar.saveFailed { return StatusChip.Tone.bad.text }
        if bar.pending { return Brand.accentText }
        if bar.confirmation != nil { return StatusChip.Tone.good.text }
        if !bar.unaddedSections.isEmpty || !bar.startupParts.isEmpty { return StatusChip.Tone.warn.text }
        return .secondary
    }

    var body: some View {
        Group {
            if hasDetails {
                Button { showing.toggle() } label: { contents }
                    .buttonStyle(.plain)
                    .accessibilityHint("Show recipe changes")
            } else {
                contents
            }
        }
        .popover(isPresented: $showing, arrowEdge: arrowEdge) {
            #if DEBUG
            RecipeChangesPopover(name: debugRecipeName)
            #else
            RecipeChangesPopover()
            #endif
        }
        #if DEBUG
        .onReceive(NotificationCenter.default.publisher(for: .debugShowRecipeChanges)) { notice in
            guard arrowEdge == .trailing else { return }
            debugRecipeName = notice.userInfo?["name"] as? String
            showing = notice.object as? Bool ?? false
        }
        #endif
        .onChange(of: bar.confirmation) { _, value in
            if let value { AccessibilityNotification.Announcement(value.message).post() }
        }
        .onChange(of: bar.saveFailed) { _, value in
            if value { AccessibilityNotification.Announcement("Not saved").post() }
        }
    }

    private var contents: some View {
        HStack(spacing: 5) {
            if bar.pending && !bar.saveFailed { CookinIndicator() }
            else { Circle().fill(color).frame(width: 6, height: 6) }
            Text(label).font(Brand.caption.weight(.semibold)).lineLimit(1).truncationMode(.tail)
            if hasDetails { Image(systemName: "chevron.down").font(Brand.caption2) }
        }
        .foregroundStyle(color)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(color.opacity(0.1), in: Capsule())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .help(label)
    }
}

struct RecipeChangesPopover: View {
    @EnvironmentObject private var bar: SaveBarController
    @EnvironmentObject private var recipes: RecipeStore
    @Environment(\.dismiss) private var dismiss
    @State private var name: String?
    @State private var problem: String?

    init(name: String? = nil) {
        _name = State(initialValue: name)
    }

    var body: some View {
        let limit = min(430, (NSApp.keyWindow?.screen?.visibleFrame.height ?? 550) - 60)
        return PopoverHeightLimit(height: limit) {
            ViewThatFits(in: .vertical) {
                content.fixedSize(horizontal: false, vertical: true)
                ScrollView { content }.frame(height: limit)
            }
        }
        .frame(width: 360)
    }

    var content: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let active = recipes.active, bar.saveFailed {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Could not save to \(active.name)").font(Brand.subheadline.weight(.semibold))
                    Text("Your changes are still live. Check that Whoprrr can write to the recipes file.")
                        .font(Brand.caption).foregroundStyle(.secondary)
                    Button("Try again") { bar.save() }.buttonStyle(.brandQuiet)
                }
                .foregroundStyle(StatusChip.Tone.bad.text)
            }
            if let confirmation = bar.confirmation, confirmation.canUndo {
                HStack {
                    Text(confirmation.message).font(Brand.subheadline)
                    Spacer()
                    Button(confirmation.undoTitle) { bar.undoSave() }.buttonStyle(.brandQuiet)
                }
            }
            if let active = recipes.active, !bar.changedSections.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    if bar.hasSavedChanges {
                        Text("Saved to \(active.name)")
                            .font(Brand.subheadline.weight(.semibold)).accessibilityAddTraits(.isHeader)
                    }
                    Text("Changed since you opened the window")
                        .font(Brand.caption).foregroundStyle(.secondary)
                }
                rows(active)
                if let name {
                    TextField("Recipe name", text: Binding(get: { nameValue }, set: { self.name = $0 }))
                        .textFieldStyle(.roundedBorder)
                    if let problem { Text(problem).font(Brand.caption).foregroundStyle(StatusChip.Tone.bad.text) }
                    HStack {
                        Spacer()
                        Button("Cancel") { self.name = nil; problem = nil }.buttonStyle(.brandQuiet).keyboardShortcut(.cancelAction)
                        Button("Save") {
                            if bar.saveAsNew(name: name.trimmingCharacters(in: .whitespacesAndNewlines)) { dismiss() }
                            else { problem = bar.problem; bar.problem = nil }
                        }
                        .buttonStyle(.brand).keyboardShortcut(.defaultAction)
                        .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                } else {
                    if bar.hasSavedChanges {
                        Button("Keep changes") { if bar.keepChanges() { dismiss() } }.buttonStyle(.brand)
                    }
                    Button("Make this a new recipe") { name = recipes.suggestedCopyName(of: active.id) }.buttonStyle(.brandPlain)
                }
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private var nameValue: String { name ?? "" }

    private func rows(_ active: Recipe) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(bar.editedSections) { section in
                let key = section.recipePart
                let unadded = active.sections[key] == nil
                let fromLaunch = bar.startupParts.contains(key)
                let part = recipes.title(forPart: key)
                VStack(alignment: .leading, spacing: 4) {
                    Text(section.title).font(Brand.subheadline.weight(.semibold))
                    if unadded {
                        Text("Not part of \(active.name). Live, not saved in a recipe.").font(Brand.caption)
                    } else if fromLaunch {
                        Text("This setting already differed from \(active.name) when Whoprrr opened.").font(Brand.caption)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 8) { rowActions(section, add: unadded, review: fromLaunch, part: part, recipe: active.name) }
                        VStack(alignment: .leading, spacing: 4) { rowActions(section, add: unadded, review: fromLaunch, part: part, recipe: active.name) }
                    }
                }
                .foregroundStyle(unadded || fromLaunch ? StatusChip.Tone.warn.text : .primary)
                Divider()
            }
        }
    }

    @ViewBuilder private func rowActions(_ section: SaveBarSection, add: Bool, review: Bool, part: String, recipe: String) -> some View {
        if add || review {
            Button(add ? "Add \(part) to \(recipe)" : "Keep in recipe") { bar.keepPart(section.recipePart) }.buttonStyle(.brandPlain)
        }
        Button("Put back") { bar.putBack(section.id) }.buttonStyle(.brandPlain)
            .accessibilityLabel("Put back \(section.title)")
    }
}


/// Give ViewThatFits a finite proposal while reporting the chosen content's height to AppKit.
private struct PopoverHeightLimit: Layout {
    let height: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews[0].sizeThatFits(ProposedViewSize(width: proposal.width, height: height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(at: bounds.origin, anchor: .topLeading,
                          proposal: ProposedViewSize(width: bounds.width, height: height))
    }
}


#if DEBUG
extension Notification.Name {
    static let debugShowRecipeChanges = Self("debugShowRecipeChanges")
}
#endif
