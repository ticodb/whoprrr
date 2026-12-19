import SwiftUI
import AudioCore
import WhopperKit

/// The effect-plugin chain for the mic or the system output: add Audio Unit plugins, reorder, bypass, open their editors.
struct PluginRackView: View {
    @EnvironmentObject var m: AudioModel
    var target: PluginTarget
    @State private var catalog: [PluginInfo] = []
    @State private var loading = false
    @State private var choosing = false
    @State private var search = ""
    @State private var expanded: UUID?
    @State private var replacing: PluginSlot?
    @State private var hasScanned = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel("Audio Unit effects")
                Spacer()
                addMenu
            }
            let slots = m.plugins(target)
            if slots.isEmpty {
                Text("This rack is empty. Add an installed Audio Unit to start.")
                    .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ForEach(Array(slots.enumerated()), id: \.element.id) { i, slot in row(slot, index: i, count: slots.count) }
            if !slots.isEmpty {
                Text("Effects run from top to bottom. Their settings are saved with this chain and any saved copies or recipes that include it.")
                    .font(Brand.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await load() }
    }

    private func load() async {
        guard catalog.isEmpty, !loading else { return }
        loading = true
        catalog = await Task.detached { PluginCatalog.effects() }.value
        hasScanned = true
        loading = false
    }

    private var addMenu: some View {
        Button { replacing = nil; search = ""; choosing = true } label: { Label("Add Audio Unit", systemImage: "plus") }
            .buttonStyle(target == .mic ? .brandOutlined : .brand).fixedSize()
            .popover(isPresented: $choosing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(replacing.map { "Replace \($0.name)" } ?? "Add an Audio Unit").font(Brand.headline)
                        Spacer()
                        Button("Done") { choosing = false }.buttonStyle(.brandPlain).keyboardShortcut(.cancelAction)
                    }
                    TextField("Search effects or makers", text: $search).textFieldStyle(.roundedBorder)
                    if loading {
                        ProgressView("Looking for plugins…").font(Brand.caption)
                    } else if filteredPlugins.isEmpty {
                        Text(catalog.isEmpty ? "No effect plugins found." : "No matching effects.")
                            .font(Brand.caption).foregroundStyle(.secondary)
                    } else {
                        ScrollView {
                            LazyVStack(alignment: .leading, spacing: 2) {
                                ForEach(filteredPlugins) { info in
                                    Button {
                                        choosing = false
                                        if let replacing {
                                            m.replacePlugin(replacing.id, with: info, in: target)
                                            expanded = replacing.id
                                        } else { m.addPlugin(info, to: target) }
                                    } label: {
                                        HStack {
                                            VStack(alignment: .leading, spacing: 2) {
                                                Text(info.name).font(Brand.subheadline)
                                                Text(info.manufacturer).font(Brand.caption2).foregroundStyle(.secondary)
                                            }
                                            Spacer()
                                            Image(systemName: "plus").foregroundStyle(Brand.accentText)
                                        }
                                        .padding(.vertical, 6).padding(.horizontal, 8)
                                        .contentShape(Rectangle())
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel(replacing == nil ? "Add \(info.name) by \(info.manufacturer)" : "Replace with \(info.name) by \(info.manufacturer)")
                                }
                            }
                        }
                        .frame(height: 300)
                    }
                    Divider()
                    Button("Rescan plugins") { catalog = []; Task { await load() } }
                        .buttonStyle(.brandPlain).disabled(loading)
                }
                .padding(14).frame(width: 340)
                .tint(Brand.violetBright)
            }
    }

    private var filteredPlugins: [PluginInfo] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return catalog.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) || $0.manufacturer.localizedCaseInsensitiveContains(query)
        }
    }

    private func row(_ slot: PluginSlot, index: Int, count: Int) -> some View {
        let status = m.pluginStatus[slot.id]
        let missing = hasScanned && !catalog.contains { $0.type == slot.type && $0.subtype == slot.subtype && $0.manufacturerCode == slot.manufacturerCode }
        let name = "\(slot.name), slot \(index + 1)"
        return BrandCard {
            HStack(spacing: 10) {
                Toggle("Enable \(name)", isOn: Binding(get: { slot.enabled }, set: { v in m.updatePlugin(slot.id, in: target) { $0.enabled = v } }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small).disabled(missing)
                VStack(alignment: .leading, spacing: 1) {
                    Text(slot.name).font(Brand.display(15, .semibold)).lineLimit(2).help(slot.name)
                    HStack(spacing: 6) {
                        Text(slot.manufacturer).font(Brand.caption).foregroundStyle(.secondary).lineLimit(1)
                        if missing { StatusChip(text: "Unavailable", tone: .warn) }
                        else if !slot.enabled { StatusChip(text: "Bypassed", tone: .neutral) }
                        else {
                            switch status {
                            case .loading?: ProgressView().controlSize(.mini).accessibilityLabel("Loading effect")
                            case .ready?: StatusChip(text: "Ready", tone: .good)
                            case .failed?: StatusChip(text: "Not running", tone: .bad)
                            case nil: EmptyView()
                            }
                        }
                    }
                }
                Spacer(minLength: 4)
                if missing {
                    Button("Replace") { search = ""; replacing = slot; choosing = true }
                        .buttonStyle(.brandQuiet).accessibilityLabel("Replace \(name)")
                } else {
                    Button(expanded == slot.id ? "Hide controls" : "Controls") {
                        expanded = expanded == slot.id ? nil : slot.id
                    }
                    .buttonStyle(.brandQuiet)
                    .accessibilityLabel(expanded == slot.id ? "Hide controls for \(name)" : "Show controls for \(name)")
                    .accessibilityValue(expanded == slot.id ? "Expanded" : "Collapsed")
                }
                Button { m.movePlugin(slot.id, in: target, by: -1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain).accessibilityLabel("Move \(name) up").disabled(index == 0)
                Button { m.movePlugin(slot.id, in: target, by: 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.plain).accessibilityLabel("Move \(name) down").disabled(index == count - 1)
                Menu {
                    Toggle("Run inside Whoprrr", isOn: Binding(get: { slot.inProcess }, set: { v in m.updatePlugin(slot.id, in: target) { $0.inProcess = v } }))
                    Divider()
                    Button("Remove effect", role: .destructive) { m.removePlugin(slot.id, from: target) }
                } label: { Image(systemName: "gearshape") }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("Actions for \(name)")
            }
            if missing {
                Text("This Audio Unit stays in its slot and is skipped during processing.")
                    .font(Brand.caption).foregroundStyle(.secondary)
            } else if case .failed(let why)? = status {
                Text(why).font(Brand.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if expanded == slot.id && !missing {
                Divider()
                AudioUnitControls(slot: slot, target: target).id("\(slot.id)-\(slot.subtype)-\(slot.manufacturerCode)")
            }
        }
    }
}

private struct AudioUnitControls: View {
    @EnvironmentObject private var model: AudioModel
    @State private var controls: PluginControls?
    @State private var edits: [UInt64: Float] = [:]
    @State private var edited = false
    let slot: PluginSlot
    let target: PluginTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Effect controls").font(Brand.subheadline.weight(.semibold))
                Spacer()
                Button("Open original editor") { model.openPluginEditor(slot.id, in: target) }
                    .buttonStyle(.brandPlain)
                    .disabled(model.pluginStatus[slot.id] != .ready)
            }
            AudioUnitPresetControls(slot: slot, target: target)
            if let controls {
                if !controls.presets.isEmpty {
                    Picker("Factory preset", selection: Binding(get: { controls.selectedFactoryPreset }, set: { number in
                        guard let number else { return }
                        edited = true
                        model.setPluginPreset(number, slot: slot.id, in: target)
                    })) {
                        Text("Custom").tag(nil as Int?).disabled(true)
                        ForEach(controls.presets) { preset in Text(preset.name).tag(Optional(preset.id)) }
                    }
                }
                if controls.parameters.isEmpty {
                    Text("Open the original editor to check for controls supplied by this effect.")
                        .font(Brand.caption).foregroundStyle(.secondary)
                }
                ForEach(Array(controls.parameters.enumerated()), id: \.element.id) { index, parameter in
                    if !parameter.groups.isEmpty,
                       index == 0 || controls.parameters[index - 1].groups != parameter.groups {
                        Text(parameter.groups.joined(separator: " › "))
                            .font(Brand.caption.weight(.semibold)).foregroundStyle(.secondary)
                            .accessibilityAddTraits(.isHeader).padding(.top, 6)
                    }
                    parameterRow(parameter)
                }
            } else if model.pluginStatus[slot.id] == .ready {
                ProgressView("Loading effect controls…").font(Brand.caption)
            } else {
                Text("The effect is unavailable. Turn on its audio chain and try again.")
                    .font(Brand.caption).foregroundStyle(.secondary)
            }
        }
        .task {
            while !Task.isCancelled {
                let updated = await model.pluginControls(slot.id, in: target)
                guard !Task.isCancelled else { return }
                if controls != updated { controls = updated }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .onDisappear {
            if edited { model.syncPluginStates() }
        }
    }

    @ViewBuilder private func parameterRow(_ p: PluginParameter) -> some View {
        let value = edits[p.id] ?? p.value
        switch p.kind {
        case .toggle:
            Toggle(p.name, isOn: Binding(get: { value > p.range.lowerBound },
                                         set: { set(p, $0 ? p.range.upperBound : p.range.lowerBound) }))
                .font(Brand.caption)
        case .choices(let choices):
            let index = Int((min(max(value, p.range.lowerBound), p.range.upperBound) - p.range.lowerBound).rounded())
            Picker(p.name, selection: Binding(get: { index },
                                               set: { set(p, Float($0) + p.range.lowerBound) })) {
                ForEach(choices.indices, id: \.self) { Text(choices[$0]).tag($0) }
            }.font(Brand.caption)
        case .slider(let log, let indexed):
            VStack(alignment: .leading, spacing: 4) {
                let position = log ? logf(max(value, p.range.lowerBound)) : value
                let bounds = log ? logf(p.range.lowerBound)...logf(p.range.upperBound) : p.range
                HStack(spacing: 8) {
                    Text(p.name).font(Brand.caption.weight(.semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 2)
                    PreciseAudioUnitValue(parameter: p, value: value) { set(p, $0) }
                }
                Slider(value: Binding(get: { min(max(position, bounds.lowerBound), bounds.upperBound) }, set: {
                    let next = log ? expf($0) : indexed ? $0.rounded() : $0
                    edits[p.id] = next
                    set(p, next)
                }), in: bounds, onEditingChanged: { if !$0 { edits[p.id] = nil } })
                    .accessibilityLabel(p.name)
                    .accessibilityValue(edits[p.id] == nil ? p.valueText : p.numericText(value) + " " + (p.unitName ?? ""))
            }
        case .readOnly:
            LabeledContent(p.name, value: p.valueText).font(Brand.caption)
        }
    }

    private func set(_ parameter: PluginParameter, _ value: Float) {
        edited = true
        model.setPluginParameter(parameter.id, value: value, slot: slot.id, in: target)
    }
}

/// Keep typing local until Return so polling or incoming automation cannot overwrite an in-progress edit.
private struct PreciseAudioUnitValue: View {
    let parameter: PluginParameter
    let value: Float
    var commit: (Float) -> Void

    @FocusState private var focused: Bool
    @State private var draft = ""
    @State private var editing = false
    @State private var invalid = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 2) {
            HStack(spacing: 4) {
                TextField(parameter.name, text: Binding(get: { draft }, set: {
                    draft = $0
                    editing = true
                    invalid = false
                }))
                    .labelsHidden()
                    .font(Brand.caption.monospacedDigit())
                    .multilineTextAlignment(.trailing)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 86)
                    .focused($focused)
                    .accessibilityLabel("Exact value for \(parameter.name)")
                    .accessibilityHint("Return applies the value. Range: \(rangeText).")
                    .onSubmit(apply)
                    .onExitCommand { reset(); focused = false }
                if let unit = parameter.unitName {
                    Text(unit).font(Brand.caption).foregroundStyle(.secondary)
                }
            }
            if invalid {
                Text("Enter a value from \(rangeText).").font(Brand.caption)
                    .foregroundStyle(StatusChip.Tone.warn.text)
            } else if !parameter.vendorValueText.isEmpty,
                      parameter.vendorValueText != parameter.numericText(value),
                      parameter.vendorValueText != parameter.numericText(value) + " " + (parameter.unitName ?? "") {
                Text(parameter.vendorValueText).font(Brand.caption2).foregroundStyle(.secondary)
            }
        }
        .onAppear(perform: reset)
        .onChange(of: value) { if !focused || !editing { reset() } }
        .onChange(of: focused) { if !focused { reset() } }
    }

    private var rangeText: String {
        parameter.numericText(parameter.range.lowerBound) + " to " + parameter.numericText(parameter.range.upperBound)
    }

    private func apply() {
        guard let number = parameter.numericValue(draft) else { invalid = true; return }
        draft = parameter.numericText(number)
        editing = false
        invalid = false
        commit(number)
    }

    private func reset() {
        draft = parameter.numericText(value)
        editing = false
        invalid = false
    }
}

/// Compressor and limiter on the system output.
struct OutputDynamicsView: View {
    @EnvironmentObject var m: AudioModel

    private var d: Binding<OutputDynamicsSettings> { Binding(get: { m.settings.eq.dynamics }, set: { m.settings.eq.dynamics = $0 }) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionLabel("Dynamics")
            Toggle("Compressor: even out loud and quiet parts", isOn: d.compressor.enabled)
            if d.wrappedValue.compressor.enabled {
                row("Threshold", d.compressor.thresholdDB, -50...0, "dB")
                row("Ratio", d.compressor.ratio, 1...12, ": 1")
                row("Attack", d.compressor.attackMs, 1...100, "ms")
                row("Release", d.compressor.releaseMs, 20...1000, "ms")
                row("Make-up gain", d.compressor.makeupDB, 0...18, "dB")
            }
            Toggle("Limiter: never louder than a ceiling", isOn: d.limiterEnabled)
            if d.wrappedValue.limiterEnabled {
                row("Ceiling", d.ceilingDB, -12...0, "dB")
                row("Release", d.limiterReleaseMs, 10...500, "ms")
            }
            Text("Applied to everything you play, after the equalizer and plugins. Stereo-linked, so the picture does not shift.")
                .font(Brand.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func row(_ label: String, _ v: Binding<Double>, _ range: ClosedRange<Double>, _ unit: String) -> some View {
        HStack {
            Text(label).font(Brand.caption).frame(width: 90, alignment: .leading)
            Slider(value: v, in: range).accessibilityLabel(label)
                .accessibilityValue(String(format: "%.1f %@", v.wrappedValue, unit))
            Text(String(format: v.wrappedValue.rounded() == v.wrappedValue ? "%.0f" : "%.1f", v.wrappedValue) + " " + unit)
                .font(Brand.caption.monospacedDigit()).frame(width: 64, alignment: .trailing)
        }
    }
}
