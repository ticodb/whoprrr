import SwiftUI
import WhopperKit

/// Opening one shared setup, in the prototype's order: see how it fits, match the gear, review before and after, Cookin', applied.
struct TakeFlowView: View {
    @ObservedObject var s: TakeSession
    @Environment(\.isMainWindow) private var isMainWindow
    @ObservedObject private var c = PicklsssController.shared
    @EnvironmentObject var nav: WindowNav

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            switch s.stage {
            case .loading: loading
            case .failed(let m): failed(m)
            case .detail:
                if let kind = s.singleItemKind { ItemDetailStep(s: s, kind: kind) }
                else { DetailStep(s: s) }
            case .match: MatchStep(s: s)
            case .review: ReviewStep(s: s)
            case .destination:
                if let item = s.incomingItem { ShelfItemDestination(s: s, item: item) }
                else { SectionDestinationStep(s: s) }
            case .cookin: CookinStep(s: s)
            case .done:
                if let name = s.savedSection { SectionTakenStep(s: s, recipeName: name) }
                else { DoneStep(s: s) }
            case .partPicker: PartStep(s: s)
            }
        }
        .sheet(isPresented: Binding(get: { isMainWindow && s.askCount },
                                    set: { if isMainWindow { s.askCount = $0 } })) { CountSheet(s: s) }
    }

    private var loading: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { c.close() } label: { Label("The shelf", systemImage: "chevron.left") }.buttonStyle(.plain).foregroundStyle(Brand.accentText)
            BrandCard { HStack(spacing: 8) { ProgressView().controlSize(.small); Text("Opening it…").font(Brand.subheadline).foregroundStyle(.secondary) } }
        }
    }

    private func failed(_ m: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { c.close() } label: { Label("The shelf", systemImage: "chevron.left") }.buttonStyle(.plain).foregroundStyle(Brand.accentText)
            BrandCard {
                Text("This could not be opened").font(Brand.display(15, .semibold))
                Text(m).font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                HStack { Button("Try again") { Task { await s.load() } }.buttonStyle(.brand); Button("Back to the shelf") { c.close() }.buttonStyle(.brandPlain) }
            }
        }
    }
}

private struct ItemDetailStep: View {
    @ObservedObject var s: TakeSession
    let kind: SharedItemKind

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { s.controller.close() } label: { Label("The shelf", systemImage: "chevron.left") }
                .buttonStyle(.plain).foregroundStyle(Brand.accentText)
            Text(s.title).font(Brand.display(22, .semibold)).fixedSize(horizontal: false, vertical: true)
            if let card = s.card {
                Text("\(kind.title) · \(card.cook.handle) · \(PicklsssWords.keeps(card.keeps))")
                    .font(Brand.caption).foregroundStyle(.secondary)
            }
            if let line = s.setup?.line { Text(line).font(Brand.body).foregroundStyle(.secondary) }
            if let item = s.incomingItem {
                BrandCard {
                    if case .rule = item, item.title != s.title { Text(item.title).font(Brand.headline) }
                    ForEach(Array(item.details.enumerated()), id: \.offset) { _, detail in
                        Text(detail).font(Brand.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(s.setup?.gear.map(\.model) ?? [], id: \.self) { model in
                        Text("Made for \(model)").font(Brand.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if !s.missingItemPlugins.isEmpty {
                Text("Install these plugins to take the chain: \(s.missingItemPlugins.joined(separator: ", ")).")
                    .font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if s.isOwn && !s.canTake {
                Text("Only you can see this item while it’s being checked. You can take it when it’s public.")
                    .font(Brand.subheadline).foregroundStyle(.secondary)
            }
            Button("Take") { s.requestApply() }.buttonStyle(.brand)
                .disabled(!s.canTake || s.incomingItem == nil)
        }
    }
}

private struct ShelfItemDestination: View {
    @ObservedObject var s: TakeSession
    let item: RecipeItem

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ItemDestination(item: item, recipes: s.controller.recipes, fromShelf: true, busy: s.busy,
                            message: s.message, back: { s.backToDetail(); s.message = nil }) { target in
                s.requestItem(in: target)
            }
            if s.showLock {
                LockCard(headline: "Taking a shared item", detail: "Picklsss lets you add shared items to your recipes.", onUnlocked: { s.unlocked() })
            }
        }
    }
}

// MARK: 1. Detail

private struct DetailStep: View {
    @ObservedObject var s: TakeSession
    @ObservedObject private var c = PicklsssController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Button { c.close() } label: { Label(s.isFile ? "Back" : "The shelf", systemImage: "chevron.left") }.buttonStyle(.plain).foregroundStyle(Brand.accentText)
            VStack(alignment: .leading, spacing: 3) {
                Text(s.title).font(Brand.display(22, .semibold)).lineLimit(3)
                if let parts = s.setup?.parts ?? s.card?.parts {
                    Text(SharedSection.kindLabel(for: parts)).font(Brand.caption).foregroundStyle(.secondary)
                }
                Text(byline).font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if let line = s.setup?.line, !line.isEmpty { Text("“\(line)”").font(Brand.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
            if s.isOwn && !s.canTake { ownNote }
            if s.isFile { fileNote }
            if let setup = s.setup {
                if !setup.relevantGear.isEmpty {
                    SectionLabel("Made for")
                    GearTags(gear: setup.relevantGear, fits: fits(setup))
                }
            }
            if let plan = s.plan { GroupedLines(s: s, plan: plan, editable: false) }
            HStack(spacing: 8) {
                Button("Fit to my gear") { s.toMatch() }.buttonStyle(.brand).disabled(!s.canTake)
                if s.singleSection == nil {
                    Button("Take one part") { s.openPartPicker() }.buttonStyle(.brandQuiet).disabled(!s.canTake)
                }
            }
        }
    }

    private var byline: String {
        if let k = s.card {
            var t = PicklsssWords.cookLine(k.cook)
            if let d = k.updated { t += " · updated \(d.formatted(.relative(presentation: .named)))" }
            return t + " · " + PicklsssWords.keeps(k.keeps)
        }
        if let n = s.fileName { return "\(n) · from a file on this Mac" }
        return ""
    }

    private func fits(_ setup: SharedSetup) -> [ShelfRanking.GearFit] {
        setup.relevantGear.map { g in
            if s.env.gear.contains(where: { ShelfRanking.same($0.model, g.model) }) { return .have }
            if s.env.gear.contains(where: { ShelfRanking.normalizedRole($0.role.rawValue) == ShelfRanking.normalizedRole(g.role) }) { return .sameKind }
            return .missing
        }
    }

    private var ownNote: some View {
        BrandCard { Text("This is your own picklsss. Only you can see it until it has been checked, so it cannot be taken yet.").font(Brand.subheadline).fixedSize(horizontal: false, vertical: true) }
    }

    private var fileNote: some View {
        BrandCard {
            let own = PicklsssLock.isOwnFile(madeBy: s.fileMadeBy, pass: c.license.currentPass)
            Text(own ? "You made this file with your own key. It opens free." : "Looking at how this fits your gear is free. Putting it on your Mac needs Picklsss (setups other people shared).")
                .font(Brand.subheadline).fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: 2. Match the gear

private struct MatchStep: View {
    @ObservedObject var s: TakeSession

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader("Match the gear", symbol: "arrow.left.arrow.right", subtitle: "Theirs on the left, yours on the right")
            if let plan = s.plan, let setup = s.setup {
                let relevant = Set(setup.relevantGearIndices)
                let matches = plan.matches.filter { relevant.contains($0.authorIndex) }
                if matches.isEmpty { BrandCard { Text("This setup is not tied to any gear, so there is nothing to match.").font(Brand.subheadline) } }
                else {
                    BrandCard {
                        ForEach(Array(matches.enumerated()), id: \.offset) { i, m in
                            HStack(alignment: .center, spacing: 10) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(m.author.model).font(Brand.headline).lineLimit(2)
                                    Text(m.author.role).font(Brand.caption).foregroundStyle(.secondary)
                                }.frame(maxWidth: .infinity, alignment: .leading)
                                Image(systemName: "arrow.right").foregroundStyle(.secondary)
                                Picker("", selection: Binding(get: { m.receiver?.id ?? "none" }, set: { id in s.choose(authorIndex: m.authorIndex, device: s.env.gear.first { $0.id == id }) })) {
                                    ForEach(s.candidates(for: m.author), id: \.id) { Text($0.model).tag($0.id) }
                                    Text("Nothing like it connected").tag("none")
                                }.labelsHidden().frame(maxWidth: .infinity)
                                .accessibilityLabel("Your device for \(m.author.model)")
                            }
                            if i < matches.count - 1 { Divider() }
                        }
                    }
                    let notes = plan.lines.map(ReviewLine.init).compactMap { $0.offReason ?? $0.note }.prefix(4)
                    if !notes.isEmpty {
                        BrandCard {
                            ForEach(Array(notes.enumerated()), id: \.offset) { _, note in Text(note).font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                        }
                    }
                }
            }
            HStack(spacing: 8) { Button("Review the changes") { s.toReview() }.buttonStyle(.brand); Button("Back") { s.backToDetail() }.buttonStyle(.brandPlain) }
        }
    }
}

// MARK: 3. Review

private struct ReviewStep: View {
    @ObservedObject var s: TakeSession
    @ObservedObject private var c = PicklsssController.shared

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if s.isUpdate {
                PanelHeader("Take the update?", symbol: "arrow.triangle.2.circlepath", subtitle: "A new version of “\(s.title)” by \(s.handle)")
                if let n = s.updateNote { Text("“\(n)”").font(Brand.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                Text(s.replacesYourChanges ? "It replaces your copy, including your changes. Yours is kept as the earlier version." : "It replaces your copy. Yours is kept as the earlier version.")
                    .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            } else {
                PanelHeader("What will change", symbol: "list.bullet.rectangle", subtitle: "Switch off anything you do not want. Nothing changes yet")
            }
            if let plan = s.plan { GroupedLines(s: s, plan: plan, editable: true) }
            if s.showLock { LockCard(headline: s.isFile ? "Taking a setup from someone else" : "Taking a picklsss", detail: s.isFile ? "Shared setups, fitted to your gear." : "Each one is fitted to your gear before it touches your Mac.", onUnlocked: { s.unlocked() }) }
            if let m = s.message { Text(m).font(Brand.subheadline).foregroundStyle(Brand.accentText).fixedSize(horizontal: false, vertical: true).textSelection(.enabled) }
            ViewThatFits(in: .horizontal) { HStack(spacing: 8) { buttons }; VStack(alignment: .leading, spacing: 8) { buttons } }
        }
    }

    @ViewBuilder private var buttons: some View {
        if s.isUpdate {
            Button("Take the update") { s.requestApply() }.buttonStyle(.brand).keyboardShortcut(.defaultAction)
            Button("Keep mine") { if case .update(_, let n) = s.source { c.dismissNotice(n.id) }; c.close() }.buttonStyle(.brandQuiet)
        } else {
            if s.singleSection != nil {
                Button("Choose a recipe") { s.requestApply() }.buttonStyle(.brand).disabled(!s.canSaveSection || !s.canTake)
            } else {
                Button(s.savesForLater ? "Save it for later" : "Apply as “\(s.title)”") { s.requestApply() }
                    .buttonStyle(.brand).disabled(!s.canTake)
            }
            Button("Back") { s.stage = .match }.buttonStyle(.brandPlain)
            Button("Not now") { c.close() }.buttonStyle(.brandPlain)
        }
    }

}

private struct SectionDestinationStep: View {
    @ObservedObject var s: TakeSession
    @EnvironmentObject private var recipes: RecipeStore
    @EnvironmentObject private var nav: WindowNav
    @State private var selected: UUID?

    private var choices: [Recipe] {
        [recipes.active].compactMap { $0 } + RecipeWording.otherRecipes(recipes.recipes, activeID: recipes.activeID)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader("Add to which recipe?", symbol: "square.and.arrow.down", subtitle: s.title)
            if choices.isEmpty {
                Text("Make a recipe, then return here to add this section.").font(Brand.subheadline)
                Button("Make a recipe") { Shared.newRecipe() }.buttonStyle(.brand)
            } else {
                Picker("Recipe", selection: $selected) {
                    ForEach(choices) { recipe in Text(recipe.name).tag(Optional(recipe.id)) }
                }.disabled(s.busy)
                if let recipe = selected.flatMap(recipes.recipe) {
                    Text(s.destinationDescription(for: recipe)).font(Brand.subheadline)
                    Button("Add to \(recipe.name)") { s.requestSection(in: recipe.id) }
                        .buttonStyle(.brand).disabled(s.busy).keyboardShortcut(.defaultAction)
                }
            }
            if s.showLock {
                LockCard(headline: "Taking a shared section", detail: "Picklsss fits shared settings to your gear.", onUnlocked: { s.unlocked() })
            }
            if let requirements = s.reviewRequirements { ReviewNeeds(requirements: requirements) }
            if let message = s.message { Text(message).font(Brand.caption).foregroundStyle(.secondary) }
            Button("Back") { s.stage = .review; s.message = nil }.buttonStyle(.brandPlain).disabled(s.busy)
        }
        .onAppear { selected = recipes.activeID ?? choices.first?.id }
        .onChange(of: choices.map(\.id)) { _, available in
            if !available.contains(where: { $0 == selected }) { selected = available.first }
        }
    }
}

private struct SectionTakenStep: View {
    @ObservedObject var s: TakeSession
    @ObservedObject private var shelf = PicklsssController.shared

    let recipeName: String

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader("Saved to \(recipeName)", symbol: "checkmark.circle", subtitle: s.incomingItem?.title ?? s.singleSection?.title)
            HStack(spacing: 8) {
                if s.canPutSectionBack { Button("Put back") { s.putSectionBack() }.buttonStyle(.brandQuiet) }
                Button("See recipes") { shelf.close(); Shared.openSection(.recipes) }.buttonStyle(.brand)
                Button("Back to the shelf") { shelf.close() }.buttonStyle(.brandPlain)
            }
            if let message = s.message { Text(message).font(Brand.caption).foregroundStyle(.secondary) }
            if s.flag == .flagged {
                Text("Thanks. The shelf has your report.").font(Brand.caption).foregroundStyle(.secondary)
            } else {
                Button("Something is off") { s.markSomethingOff() }.buttonStyle(.brandQuiet).disabled(s.flag == .asking)
                if case .failed(let message) = s.flag { Text(message).font(Brand.caption).foregroundStyle(.secondary) }
            }
        }
    }
}

// MARK: 4. Cookin'

private struct CookinStep: View {
    @ObservedObject var s: TakeSession
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader("Cookin’ \(s.title)", symbol: "flame", subtitle: "Fitting it to your gear")
            BrandCard {
                ForEach(Array(s.cookinParts.enumerated()), id: \.offset) { i, p in
                    HStack {
                        Text(PicklsssWords.partTitle(p)).font(Brand.headline)
                        Spacer()
                        if i < s.cookinDone { StatusChip(text: "Done", tone: .good) } else if i == s.cookinDone { StatusChip(text: "Cookin’…", tone: .warn) } else { StatusChip(text: "Waiting", tone: .neutral) }
                    }
                    if i < s.cookinParts.count - 1 { Divider() }
                }
            }
            HStack(spacing: 8) { CookinLabel(detail: "\(min(s.cookinDone + 1, max(s.cookinParts.count, 1))) of \(max(s.cookinParts.count, 1))") ; Spacer() }
        }
    }
}

// MARK: 5. Done

private struct DoneStep: View {
    @ObservedObject var s: TakeSession
    @ObservedObject private var c = PicklsssController.shared
    @EnvironmentObject var nav: WindowNav

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let a = s.applied {
                PanelHeader("\(a.name) is \(a.updated ? "updated" : a.savedOnly ? "saved for later" : "on")", symbol: "checkmark.circle", subtitle: s.isFile ? "Saved in your recipes, from a file" : "Saved in your recipes, from \(s.handle)")
                BrandCard {
                    Text(a.savedOnly ? "Nothing went on this Mac. Every line is waiting for gear or a plugin it does not have yet." : PicklsssWords.partList(a.parts)).font(Brand.subheadline)
                    Text("It is an ordinary recipe of yours now, so your changes to it save by themselves. Its menu under Recipes has two ways back: the version before your own last save, and the author’s original as fitted to your gear.")
                        .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if !a.failed.isEmpty { Text("Not applied: \(a.failed.joined(separator: ", ")).").font(Brand.caption).foregroundStyle(Brand.accentText) }
                    ForEach(a.notes, id: \.self) { Text($0).font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
                }
                WaitingCards(s: s)
                if let requirements = s.reviewRequirements { ReviewNeeds(requirements: requirements) }
                if !s.isFile && !a.updated && !a.savedOnly { didItWork }
                HStack(spacing: 8) {
                    Button("See it in Recipes") { c.close(); nav.page = .recipes }.buttonStyle(.brand)
                    if !a.updated { Button("Put everything back") { s.putEverythingBack() }.buttonStyle(.brandQuiet) }
                    Button("Back to the shelf") { c.close() }.buttonStyle(.brandPlain)
                }
            }
        }
    }

    @ViewBuilder private var didItWork: some View {
        BrandCard {
            Text("Did it work on your gear?").font(Brand.headline)
            Text("One press helps the next person with the same gear. It sends the same models-and-results report as the gear scan, and you see it first.")
                .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            switch s.sending {
            case .none:
                HStack(spacing: 8) {
                    Button("It works") { s.previewReport(.works) }.buttonStyle(.brand)
                    Button("Something is off") { s.markSomethingOff() }.buttonStyle(.brandQuiet).disabled(s.flag == .asking || s.flag == .flagged)
                }
            case .preview:
                Text(s.reportText ?? "").font(.system(size: 12, design: .monospaced)).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                Text("Models and results only: no serial numbers, no device nicknames, nothing about your clipboard, rules or files. It is sent once, when you press Send.")
                    .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) { Button("Send report") { s.sendReport() }.buttonStyle(.brand); Button("No thanks") { s.declineReport() }.buttonStyle(.brandQuiet) }
            case .sending: Text("Sending…").font(Brand.subheadline).foregroundStyle(.secondary)
            case .sent: StatusChip(text: "Sent. Thank you", tone: .good)
            case .failed: StatusChip(text: "Could not send. Nothing was sent", tone: .warn)
            }
            switch s.flag {
            case .flagged: Text("Thank you. The shelf knows something is off with this one. It carries no text and no way to say who you are.").font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            case .failed(let m): Text(m).font(Brand.caption).foregroundStyle(Brand.accentText)
            default: EmptyView()
            }
        }
    }
}

// MARK: One part on its own

private struct PartStep: View {
    @ObservedObject var s: TakeSession
    @ObservedObject private var c = PicklsssController.shared
    @State private var chosen: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader("Take one part", symbol: "square.and.arrow.down", subtitle: "Find it under Saved by you when you use Copy from")
            if let plan = s.plan, let setup = s.setup {
                BrandCard {
                    ForEach(Array(setup.parts.enumerated()), id: \.element) { i, p in
                        let lines = plan.lines.filter { $0.part == p }
                        let usable = lines.contains { !$0.state.isOff }
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: chosen == p ? "largecircle.fill.circle" : "circle").foregroundStyle(usable ? Brand.accentText : Color.secondary)
                                .onTapGesture { if usable { chosen = p } }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(PicklsssWords.partTitle(p)).font(Brand.headline)
                                ForEach(lines, id: \.id) { l in
                                    let line = ReviewLine(l)
                                    Text((line.offReason ?? line.note).map { "\(line.title): \($0)" } ?? line.title)
                                        .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 8)
                        }
                        .contentShape(Rectangle()).onTapGesture { if usable { chosen = p } }
                        .opacity(usable ? 1 : 0.6)
                        .accessibilityElement(children: .combine).accessibilityAddTraits(chosen == p ? .isSelected : [])
                        if i < setup.parts.count - 1 { Divider() }
                    }
                }
            }
            if s.showLock { LockCard(headline: "Taking a picklsss", detail: "Each one is fitted to your gear before it touches your Mac.", onUnlocked: { s.unlocked() }) }
            if let m = s.message { Text(m).font(Brand.subheadline).foregroundStyle(Brand.accentText).fixedSize(horizontal: false, vertical: true) }
            if let n = s.presetNote { BrandCard { Text(n).font(Brand.subheadline).fixedSize(horizontal: false, vertical: true) } }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 8) { buttons }
            }
        }
        .onAppear { if chosen == nil, let plan = s.plan { chosen = s.setup?.parts.first { p in plan.lines.contains { $0.part == p && !$0.state.isOff } } } }
    }

    @ViewBuilder private var buttons: some View {
        Button("Save a copy") { if let p = chosen { s.requestPart(p, tryNow: false) } }.buttonStyle(.brand).disabled(chosen == nil)
        Button("Add and try it now") { if let p = chosen { s.requestPart(p, tryNow: true) } }.buttonStyle(.brandQuiet).disabled(chosen == nil)
        Button("Back") { s.backToDetail() }.buttonStyle(.brandPlain)
    }
}

// MARK: The first-take question

struct CountSheet: View {
    @ObservedObject var s: TakeSession
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(PicklsssWords.countQuestionTitle).font(Brand.display(20, .semibold))
            Text(PicklsssWords.countQuestionBody).font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text(PicklsssWords.countQuestionNote).font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("No thanks") { s.answerCount(.no) }.buttonStyle(.brandQuiet)
                Button("Yes, count mine") { s.answerCount(.yes) }.buttonStyle(.brand).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 480)
        .interactiveDismissDisabled()
    }
}
