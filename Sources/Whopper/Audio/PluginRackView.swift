import SwiftUI
import AudioCore

/// The effect-plugin chain for the mic or the system output: add Audio Unit plugins, reorder, bypass, open their editors.
struct PluginRackView: View {
    @EnvironmentObject var m: AudioModel
    var target: PluginTarget
    @State private var catalog: [PluginInfo] = []
    @State private var loading = false
    @State private var choosing = false
    @State private var search = ""
    @State private var expanded: UUID?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SectionLabel("Audio Unit effects")
                Spacer()
                addMenu
            }
            let slots = m.plugins(target)
            if slots.isEmpty {
                Text("Add an effect installed on this Mac. Apple’s built-in Audio Units are available here too.")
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
        loading = false
    }

    private var addMenu: some View {
        Button { search = ""; choosing = true } label: { Label("Add Audio Unit", systemImage: "plus") }
            .buttonStyle(.brand).fixedSize()
            .popover(isPresented: $choosing, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Add an Audio Unit").font(Brand.headline)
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
                                        m.addPlugin(info, to: target)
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
                                    .accessibilityLabel("Add \(info.name) by \(info.manufacturer)")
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
        return BrandCard {
            HStack(spacing: 10) {
                Toggle("Enable \(slot.name)", isOn: Binding(get: { slot.enabled }, set: { v in m.updatePlugin(slot.id, in: target) { $0.enabled = v } }))
                    .toggleStyle(.switch).labelsHidden().controlSize(.small)
                VStack(alignment: .leading, spacing: 1) {
                    Text(slot.name).font(Brand.display(15, .semibold)).lineLimit(1)
                    HStack(spacing: 6) {
                        Text(slot.manufacturer).font(Brand.caption).foregroundStyle(.secondary).lineLimit(1)
                        switch status {
                        case .loading?: ProgressView().controlSize(.mini)
                        case .ready?: if slot.enabled { StatusChip(text: "Running", tone: .good) }
                        case .failed?: StatusChip(text: "Not running", tone: .bad)
                        case nil: EmptyView()
                        }
                    }
                }
                Spacer(minLength: 4)
                Button(expanded == slot.id ? "Hide controls" : "Controls") {
                    expanded = expanded == slot.id ? nil : slot.id
                }
                .buttonStyle(.brandQuiet)
                .accessibilityLabel(expanded == slot.id ? "Hide \(slot.name) controls" : "Show \(slot.name) controls")
                .disabled(status != .ready && expanded != slot.id)
                Button { m.movePlugin(slot.id, in: target, by: -1) } label: { Image(systemName: "chevron.up") }.buttonStyle(.plain).accessibilityLabel("Move \(slot.name) up").disabled(index == 0)
                Button { m.movePlugin(slot.id, in: target, by: 1) } label: { Image(systemName: "chevron.down") }.buttonStyle(.plain).accessibilityLabel("Move \(slot.name) down").disabled(index == count - 1)
                Menu {
                    Toggle("Run inside Whoprrr", isOn: Binding(get: { slot.inProcess }, set: { v in m.updatePlugin(slot.id, in: target) { $0.inProcess = v } }))
                    Divider()
                    Button("Remove", role: .destructive) { m.removePlugin(slot.id, from: target) }
                } label: { Image(systemName: "ellipsis.circle") }.menuStyle(.borderlessButton).fixedSize().accessibilityLabel("\(slot.name) options")
            }
            if case .failed(let why)? = status {
                Text(why).font(Brand.caption).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
            }
            if expanded == slot.id {
                Divider()
                AudioUnitControls(slot: slot, target: target).id(slot.id)
            }
        }
    }
}

private struct AudioUnitControls: View {
    @EnvironmentObject private var model: AudioModel
    @State private var controls: PluginControls?
    @State private var edits: [UInt64: Float] = [:]
    let slot: PluginSlot
    let target: PluginTarget

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Effect controls").font(Brand.subheadline.weight(.semibold))
                Spacer()
                Button("Plugin window") { model.openPluginEditor(slot.id, in: target) }
                    .buttonStyle(.brandPlain)
                    .disabled(model.pluginStatus[slot.id] != .ready)
            }
            if let controls {
                if !controls.presets.isEmpty {
                    Picker("Factory preset", selection: Binding(get: { controls.selectedPreset }, set: { number in
                        guard let number else { return }
                        model.setPluginPreset(number, slot: slot.id, in: target)
                    })) {
                        Text("Custom").tag(nil as Int?).disabled(true)
                        ForEach(controls.presets) { preset in Text(preset.name).tag(Optional(preset.id)) }
                    }
                }
                if controls.parameters.isEmpty {
                    Text("This effect exposes its controls in the plugin window.")
                        .font(Brand.caption).foregroundStyle(.secondary)
                }
                ForEach(controls.parameters) { parameter in parameterRow(parameter) }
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
                controls = updated
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
        .onDisappear { model.syncPluginStates() }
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
        case .slider(let log):
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(p.name).font(Brand.caption.weight(.semibold))
                    Spacer()
                    Text(p.valueText).font(Brand.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
                let position = log ? logf(max(value, p.range.lowerBound)) : value
                let bounds = log ? logf(p.range.lowerBound)...logf(p.range.upperBound) : p.range
                Slider(value: Binding(get: { min(max(position, bounds.lowerBound), bounds.upperBound) }, set: {
                    let next = log ? expf($0) : $0
                    edits[p.id] = next
                    set(p, next)
                }), in: bounds, onEditingChanged: { if !$0 { edits[p.id] = nil } })
                    .accessibilityLabel(p.name)
                    .accessibilityValue(p.valueText)
            }
        }
    }

    private func set(_ parameter: PluginParameter, _ value: Float) {
        model.setPluginParameter(parameter.id, value: value, slot: slot.id, in: target)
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
            Slider(value: v, in: range)
            Text(String(format: v.wrappedValue.rounded() == v.wrappedValue ? "%.0f" : "%.1f", v.wrappedValue) + " " + unit)
                .font(Brand.caption.monospacedDigit()).frame(width: 64, alignment: .trailing)
        }
    }
}
