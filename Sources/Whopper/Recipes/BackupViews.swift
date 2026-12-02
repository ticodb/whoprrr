import SwiftUI
import WhopperKit

struct BackupReviewSheet: View {
    @ObservedObject var controller: BackupController
    let item: BackupController.Review
    @State private var selected: UUID?
    @State private var picked: Set<BackupComparison.Line.ID> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(title).font(Brand.display(20, .semibold)).accessibilityAddTraits(.isHeader)
            Label(item.fileName, systemImage: "archivebox").font(Brand.subheadline).lineLimit(2)
            Text("Made with Whoprrr \(item.contents.backup.appVersion) · \(item.contents.backup.createdAt.formatted(date: .abbreviated, time: .omitted))")
                .font(Brand.caption).foregroundStyle(.secondary)
            if item.action == .take {
                Text("This backup was made with a different key. Pick a recipe to fit to your Mac with Picklsss.")
                    .font(Brand.subheadline)
                if !item.contents.recipes.isEmpty {
                    Picker("Recipe", selection: $selected) {
                        ForEach(item.contents.recipes) { recipe in Text(recipe.name).tag(Optional(recipe.id)) }
                    }
                }
                Text("Saved copies and settings for unrelated gear stay out of the shared setup.")
                    .font(Brand.caption).foregroundStyle(.secondary)
            } else {
                summary(item.contents.summary)
                if item.action == .restore {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Destination: This Mac · \(Shared.recipes.active?.name ?? "Current settings")")
                            .font(Brand.subheadline.weight(.semibold))
                        if let comparison = item.comparison { changes(comparison) }
                        if let current = item.current {
                            Text("Currently on this Mac: \(current.description).")
                        } else {
                            Text("The current recipes, saved copies and app settings on this Mac.")
                        }
                        Text("Clipboard history, your license, and macOS permissions are left as they are.")
                        Text("Whoprrr keeps your current settings under Restore Points so you can put them back.")
                    }
                    .font(Brand.caption).foregroundStyle(.secondary)
                } else {
                    Text("Includes all recipes, saved copies and device settings. Opens on any Mac with your key.")
                        .font(Brand.caption).foregroundStyle(.secondary)
                }
            }
            if let failure = controller.reviewFailure {
                Label(failure, systemImage: "exclamationmark.circle")
                    .font(Brand.caption).foregroundStyle(StatusChip.Tone.warn.text)
                    .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.updatesFrequently)
                if controller.reviewNeedsRefresh {
                    Button("Review latest settings") { controller.refreshReview(item) }.buttonStyle(.brandQuiet)
                }
            }
            HStack {
                Spacer()
                Button("Cancel") { controller.review = nil }.buttonStyle(.brandPlain).keyboardShortcut(.cancelAction)
                Button(buttonTitle, action: proceed).buttonStyle(.brand)
                    .disabled(item.action == .restore && (picked.isEmpty || controller.reviewNeedsRefresh))
            }
        }
        .padding(24).frame(width: 460)
        .onAppear {
            selected = item.contents.recipes.first?.id
            picked = Set(item.comparison?.lines.filter { !disconnected($0) }.map(\.id) ?? [])
        }
    }

    private var title: String {
        switch item.action {
        case .export: "Export a backup file"
        case .restore: "Restore this backup?"
        case .take: "This backup is from another key"
        }
    }

    private var buttonTitle: String {
        switch item.action {
        case .export: "Save"
        case .restore: controller.reviewFailure == nil ? "Restore \(picked.count) \(picked.count == 1 ? "change" : "changes")" : "Retry restore"
        case .take: "Open as shared setup"
        }
    }

    @ViewBuilder private func changes(_ comparison: BackupComparison) -> some View {
        if comparison.lines.isEmpty {
            Text("This Mac already has these settings.").font(Brand.caption)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(comparison.lines) { line in
                        Toggle(isOn: Binding(get: { picked.contains(line.id) }, set: {
                            if $0 { picked.insert(line.id) } else { picked.remove(line.id) }
                        })) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(line.title).font(Brand.subheadline)
                                Text("\(line.now) → \(line.after)").font(Brand.caption)
                                if disconnected(line) {
                                    Text("Device disconnected. Select to restore its saved settings for later.").font(Brand.caption)
                                }
                            }.fixedSize(horizontal: false, vertical: true)
                        }.toggleStyle(.checkbox)
                    }
                }.padding(.vertical, 4)
            }.frame(maxHeight: 220)
        }
    }

    private func disconnected(_ line: BackupComparison.Line) -> Bool {
        guard let device = line.device, device.hasPrefix("audio:") else { return false }
        return !Shared.audio.devices.contains { "audio:" + $0.uid == device }
    }

    private func summary(_ value: BackupSummary) -> some View {
        Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 6) {
            GridRow { Text("Recipes"); Text(value.recipes.formatted()).gridColumnAlignment(.trailing) }
            GridRow { Text("Saved copies"); Text(value.presets.formatted()) }
            GridRow { Text("Devices with their own settings"); Text(value.devices.formatted()) }
        }
        .font(Brand.subheadline)
    }

    private func proceed() {
        switch item.action {
        case .export: controller.save(item)
        case .restore: controller.restore(item, picked: picked)
        case .take:
            let recipe = item.contents.recipes.first { $0.id == selected }
                ?? Recipe(name: "Current settings", sections: item.contents.liveSections)
            controller.take(item, recipe: recipe)
        }
    }
}

struct BackupsView: View {
    @Environment(\.isMainWindow) private var isMainWindow
    @ObservedObject var controller: BackupController
    @EnvironmentObject private var recipes: RecipeStore
    @EnvironmentObject private var presets: PresetLibrary
    @EnvironmentObject private var display: AppModel

    private var hasSavedSettings: Bool {
        !recipes.recipes.isEmpty || presets.hasPersonalPresets || !display.presets.isEmpty
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader("Restore and import", symbol: "archivebox", subtitle: "Saved automatically on this Mac")
            HStack(spacing: 8) {
                if hasSavedSettings {
                    Button("Export a backup file") { controller.prepareExport() }.buttonStyle(.brandOutlined)
                }
                Button("Open a backup file") { controller.chooseFile() }.buttonStyle(.brandOutlined)
            }
            if let failure = controller.pointFailure {
                BrandCard {
                    HStack {
                        Label(failure, systemImage: "exclamationmark.circle").font(Brand.caption)
                        Spacer()
                        if controller.canRetryPoint {
                            Button("Try again") { controller.retryPoint() }.buttonStyle(.brandQuiet)
                        }
                    }
                }
            }
            if (!isMainWindow || controller.pointRestoreToast == nil), let status = controller.status {
                HStack {
                    Label(status, systemImage: "checkmark.circle").font(Brand.caption)
                    Spacer()
                    if controller.canUndoRestore {
                        Button("Undo restore") { controller.undoRestore() }.buttonStyle(.brandOutlined)
                    }
                    if controller.canRedoRestore {
                        Button("Redo restore") { controller.redoRestore() }.buttonStyle(.brandQuiet)
                    }
                    Button { controller.status = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain).accessibilityLabel("Dismiss backup message")
                }
                .padding(10)
                .background(StatusChip.Tone.good.color.opacity(0.12), in: RoundedRectangle(cornerRadius: 9))
                .foregroundStyle(StatusChip.Tone.good.text)
            }
            RestorePointsView(controller: controller)
        }
    }
}

struct RestoreToast: View {
    let status: String
    @ObservedObject var controller: BackupController

    var body: some View {
        BrandCard {
            HStack(spacing: 10) {
                Label(status, systemImage: "checkmark.circle.fill")
                    .font(Brand.caption)
                    .foregroundStyle(StatusChip.Tone.good.text)
                Spacer()
                Button("Undo") { controller.undoRestore() }.buttonStyle(.brandText)
                Button { controller.dismissPointRestoreToast() } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).accessibilityLabel("Dismiss backup message")
            }
        }
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
        .shadow(color: .black.opacity(0.2), radius: 8, y: 3)
    }
}

struct RestorePointsView: View {
    @ObservedObject var controller: BackupController
    @ObservedObject private var updates = UpdateController.shared
    @EnvironmentObject private var audio: AudioModel
    @EnvironmentObject private var display: AppModel

    @State private var counts: [URL: Int] = [:]
    @State private var selected: URL?
    @State private var confirmation: BackupController.PointReview?

    @State private var points: [RestorePointStore.Point]?
    @State private var review: BackupController.PointReview?
    @State private var picked = Set<BackupComparison.Line.ID>()
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let review {
                comparison(review)
            } else {
                SectionLabel("Restore points")
                if let failure {
                    Text(failure).font(Brand.body)
                } else if let points {
                    if points.isEmpty {
                        Text("No restore points yet. Whoprrr saves one when you finish an editing visit.").font(Brand.body)
                    } else {
                        GroupedCard(items: points, id: \.id) { pointRow($0) }
                    }
                } else {
                    ProgressView()
                }
            }
        }
        .task(id: controller.status) {
            do {
                let listed = try await controller.listPoints()
                points = listed
                counts = (try? controller.differenceCounts(for: listed)) ?? [:]
                failure = nil
            } catch { failure = "Could not open restore points." }
        }
        .alert(confirmationTitle,
               isPresented: Binding(get: { confirmation != nil }, set: { if !$0 { confirmation = nil } }),
               presenting: confirmation) { item in
            Button("Cancel", role: .cancel) {}
            Button("Restore") {
                let ids = review == nil ? Set(item.comparison.lines.map(\.id)) : picked
                if controller.restore(item, picked: ids) { review = nil }
            }
        } message: { _ in
            Text("Today's state is kept as a restore point, so you can undo this.")
        }
    }

    private var confirmationTitle: String {
        guard let point = confirmation?.point, case .backup(let backup) = point.contents else { return "Restore" }
        let recipeName = (try? backup.activeRecipeName()) ?? "settings"
        return "Restore \(recipeName) to \(RecipeWording.restorePointDate(point.date))?"
    }

    private func pointRow(_ point: RestorePointStore.Point) -> some View {
        GroupedRow(title: RecipeWording.restorePointDate(point.date), detail: restorePointDetail(point)) {
            switch point.contents {
            case .backup:
                if let count = counts[point.id] {
                    Text(count == 0 ? "No differences from now" : count == 1 ? "1 line differs" : "\(count) lines differ")
                        .font(Brand.caption).foregroundStyle(.secondary)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Color.primary.opacity(0.07), in: Capsule())
                } else {
                    Text("Could not compare this restore point with your current settings.")
                        .font(Brand.caption).foregroundStyle(.secondary)
                }
                Button("Restore") {
                    select(point, showDetails: false)
                }
                .buttonStyle(selected == point.id ? .brand : .brandOutlined)
                .accessibilityLabel("Restore \(RecipeWording.restorePointDate(point.date))")
                .disabled(counts[point.id] == 0)
            case .newer:
                Button("Update Whoprrr") { updates.checkForUpdates() }
                    .buttonStyle(.brandOutlined).disabled(!updates.canCheck)
            case .damaged:
                EmptyView()
            }
        }
        .contextMenu {
            if case .backup = point.contents {
                Button("See changes") { select(point, showDetails: true) }
            }
        }
        .accessibilityActions {
            if case .backup = point.contents {
                Button("See changes") { select(point, showDetails: true) }
            }
        }
    }

    private func select(_ point: RestorePointStore.Point, showDetails: Bool) {
        selected = point.id
        do {
            guard let item = try controller.compare(point) else { return }
            counts[point.id] = item.comparison.lines.count
            if showDetails {
                review = item
                picked = Set(item.comparison.lines.map(\.id))
            } else if !item.comparison.lines.isEmpty {
                confirmation = item
            }
        } catch {
            controller.problem = .message("Could not compare this restore point with your current settings.")
        }
    }

    private func comparison(_ review: BackupController.PointReview) -> some View {
        let lines = review.comparison.lines
        return VStack(alignment: .leading, spacing: 12) {
            PanelHeader(RecipeWording.restorePointDate(review.point.date), symbol: "clock.arrow.circlepath",
                        subtitle: "Choose which changes to restore.") {
                Button("Back") { self.review = nil }.buttonStyle(.brandPlain)
            }
            ForEach(lines) { line in
                BrandCard {
                    Toggle(isOn: Binding(get: { picked.contains(line.id) }, set: {
                        if $0 { picked.insert(line.id) } else { picked.remove(line.id) }
                    })) {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(line.title).font(Brand.subheadline.weight(.semibold))
                            Text("\(line.now) → \(line.after)").font(Brand.body)
                            if let device = line.device, !connected(device) {
                                Text("This gear is disconnected. Its settings will be available when it reconnects.")
                                    .font(Brand.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            Text(lines.isEmpty ? "Everything is already the same." : "Everything else is already the same.")
                .font(Brand.caption).foregroundStyle(.secondary)
            if !lines.isEmpty {
                Button("Restore \(picked.count) of \(lines.count)") {
                    confirmation = review
                }.buttonStyle(.brand).disabled(picked.isEmpty)
            }
        }
    }

    private func connected(_ device: String) -> Bool {
        if device.hasPrefix("audio:") { return audio.devices.contains { "audio:" + $0.uid == device } }
        return display.displays.contains {
            let identity = $0.identity
            return "display:\(identity.vendor):\(identity.model):\(identity.alphaSerial ?? String(identity.serial))" == device
        }
    }
}

private func restorePointDetail(_ point: RestorePointStore.Point) -> String {
    switch point.contents {
    case .backup: RestorePointStore.Reason(rawValue: point.reason)?.rawValue ?? ""
    case .newer: "Made by a newer Whoprrr"
    case .damaged: "Whoprrr could not read this point."
    }
}

struct RecentRestorePanel: View {
    @ObservedObject var controller: BackupController
    @EnvironmentObject private var nav: WindowNav
    let close: () -> Void
    @State private var points: [RestorePointStore.Point] = []
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            PanelHeader("Recent restores", symbol: "clock.arrow.circlepath",
                        subtitle: "Saved automatically on this Mac") {
                Button("Close", action: close).buttonStyle(.brandText).keyboardShortcut(.cancelAction)
            }
            if failed {
                Text("Could not open restore points.").font(Brand.body)
            } else if points.isEmpty {
                Text("No restore points yet. Whoprrr saves one when you finish an editing visit.").font(Brand.body)
            } else {
                GroupedCard(items: points, id: \.id) { point in
                    Button {
                        nav.page = .backups
                        close()
                    } label: {
                        GroupedRow(title: RecipeWording.restorePointDate(point.date), detail: restorePointDetail(point)) {
                            Image(systemName: "chevron.right").foregroundStyle(.secondary).accessibilityHidden(true)
                        }
                    }.buttonStyle(.plain)
                }
            }
            if let status = controller.status {
                Text(status).font(Brand.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Undo last restore") { controller.undoRestore() }.buttonStyle(.brandOutlined)
                    .disabled(!controller.canUndoRestore)
                Button("Redo last restore") { controller.redoRestore() }.buttonStyle(.brandOutlined)
                    .disabled(!controller.canRedoRestore)
            }
            Spacer(minLength: 0)
        }
        .padding(18)
        .frame(width: 360)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: controller.status) {
            do {
                points = Array(try await controller.listPoints().prefix(4))
                failed = false
            } catch { failed = true }
        }
        .onExitCommand(perform: close)
    }
}
