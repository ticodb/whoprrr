import AudioCore
import SwiftUI
import WhopperKit

/// Personal presets are shared by instances of the same Audio Unit component.
/// Recall changes only this slot's state and keeps its bypass and host options.
struct AudioUnitPresetControls: View {
    @EnvironmentObject private var audio: AudioModel
    @EnvironmentObject private var library: PresetLibrary
    @EnvironmentObject private var bar: SaveBarController
    @State private var editing = false
    @State private var replacement: PresetEntry?
    @State private var name = ""
    let slot: PluginSlot
    let target: PluginTarget

    private var location: PresetLocation {
        PresetLocation("audio.au.\(slot.type).\(slot.subtype).\(slot.manufacturerCode)")
    }
    private var entries: [PresetEntry] {
        library.groups(at: location, factory: [], live: nil, matches: { _, _ in false }).yours
    }
    private var ready: Bool { audio.pluginStatus[slot.id] == .ready }
    private var key: String { location.control + "." + slot.id.uuidString }
    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var nameTaken: Bool { entries.contains { $0.name.localizedCaseInsensitiveCompare(cleanName) == .orderedSame } }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Button("Save effect preset") { edit(nil) }.buttonStyle(.brandQuiet).disabled(!ready)
                Menu("Effect presets") {
                    if entries.isEmpty { Text("No saved presets") }
                    ForEach(entries) { entry in
                        Menu(entry.name) {
                            Button("Apply preset") { confirmRecall(entry) }
                            Button("Update from current settings") { edit(entry) }
                        }
                    }
                }.disabled(!ready)
            }
            if let applied = audio.lastAppliedPresets[key] {
                Text("Last applied: \(applied)").font(Brand.caption).foregroundStyle(.secondary)
            }
        }
        .sheet(isPresented: $editing) {
            VStack(alignment: .leading, spacing: 12) {
                Text(replacement.map { "Update “\($0.name)”?" } ?? "Save effect preset")
                    .font(Brand.display(20, .semibold)).accessibilityAddTraits(.isHeader)
                Text("Saves the current parameters for \(slot.name).").font(Brand.caption)
                if replacement == nil {
                    TextField("Name", text: $name).textFieldStyle(.roundedBorder)
                    if nameTaken { Text("A preset already has that name.").font(Brand.caption) }
                }
                HStack {
                    Spacer()
                    Button("Cancel") { editing = false }.buttonStyle(.brandQuiet).keyboardShortcut(.cancelAction)
                    Button(replacement == nil ? "Save effect preset" : "Update effect preset", action: save)
                        .buttonStyle(.brand)
                        .disabled(replacement == nil && (cleanName.isEmpty || nameTaken))
                }
            }.padding(24).frame(width: 370)
        }
    }

    private func edit(_ entry: PresetEntry?) {
        replacement = entry
        editing = true
    }

    private func save() {
        audio.syncPluginStates()
        guard let state = audio.plugins(target).first(where: { $0.id == slot.id && $0.sameComponent(as: slot) })?.state else {
            bar.problem = "Whoprrr couldn’t read the Audio Unit’s current settings."
            editing = false
            return
        }
        let savedName = replacement?.name ?? cleanName
        let success = bar.savePreset(savedName, expires: false) {
            if let replacement {
                guard let change = library.update(replacement, with: state, at: location) else { return nil }
                return { library.undo(change) }
            }
            guard !nameTaken, let creation = library.create(savedName, data: state, at: location) else { return nil }
            return { library.undoCreation(creation) }
        }
        if !success { bar.problem = "Couldn’t save “\(savedName)”." }
        else if replacement == nil { name = "" }
        editing = false
    }

    private func confirmRecall(_ entry: PresetEntry) {
        Shared.confirm("Apply “\(entry.name)” to \(slot.name)?",
                       message: "Replaces this effect’s parameters. The rack order and bypass state stay as set.",
                       action: "Apply preset") {
            audio.syncPluginStates()
            guard let live = audio.plugins(target).first(where: { $0.id == slot.id && $0.sameComponent(as: slot) }),
                  let previous = live.state else {
                bar.problem = "Whoprrr couldn’t read the Audio Unit’s current settings."
                return
            }
            let before = audio.lastAppliedPresets[key]
            if !bar.savePreset(entry.name, expires: false, write: {
                guard audio.restorePluginState(entry.data, slot: slot.id, in: target) else { return nil }
                audio.lastAppliedPresets[key] = entry.name
                return {
                    audio.syncPluginStates()
                    guard audio.plugins(target).contains(where: { $0.id == slot.id && $0.sameComponent(as: slot) && $0.state == entry.data }),
                          audio.restorePluginState(previous, slot: slot.id, in: target) else { return false }
                    audio.lastAppliedPresets[key] = before
                    return true
                }
            }) {
                bar.problem = "Couldn’t apply “\(entry.name)”."
            }
        }
    }
}
