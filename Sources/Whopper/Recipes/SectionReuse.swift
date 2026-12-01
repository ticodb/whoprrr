import AudioCore
import DisplayCore
import Foundation
import InputCore
import WhopperKit

/// Adapts saved copies to the recipe's section boundaries while keeping the existing preset file format.
@MainActor
struct SectionReuse {
    struct Source: Identifiable {
        let id: String
        let name: String
        let data: Data
        let kind: Kind
        var entry: PresetEntry? = nil
        var legacyMix = false
        var legacyRouting = false
        var displayPreset: Preset? = nil

        enum Kind { case recipe, savedCopy, curve, example }
    }

    let section: SaveBarSection
    var key: String { section.id }

    init(_ key: String) {
        section = SaveBarSurfaces.sections.first { $0.id == key }!
    }

    func otherRecipes(in store: RecipeStore) -> [Source] {
        RecipeWording.otherRecipes(store.recipes, activeID: store.activeID).compactMap { recipe in
            recipe.sections[section.recipePart].map { Source(id: recipe.id.uuidString, name: recipe.name, data: $0, kind: .recipe) }
        }
    }

    func savedCopies(in library: PresetLibrary) -> [Source] {
        if key == "display" {
            return Shared.model.presetsForSelected().compactMap { preset in
                RecipeJSON.encode(["preset": preset.name]).map { Source(id: preset.id.uuidString, name: preset.name, data: $0, kind: .recipe, displayPreset: preset) }
            }
        }
        let groups = entries(in: library)
        let entries = groups.yours + (groups.builtIn + groups.hidden).filter(\.changed)
        var choices = entries.map { Source(id: String(describing: $0.id), name: $0.name, data: $0.data, kind: .savedCopy, entry: $0) }
        if key == "audio.mix" {
            for old in library.groups(at: PresetLocation("audio.eq"), factory: [], live: nil, matches: { _, _ in false }).yours {
                guard let sound = RecipeJSON.decode(SystemSoundPreset.self, from: old.data),
                      let data = RecipeJSON.encode(sound.mix) else { continue }
                choices.append(Source(id: String(describing: old.id), name: old.name, data: data, kind: .savedCopy, entry: old, legacyMix: true))
            }
        }
        if usesLegacyRouting {
            for old in library.groups(at: PresetLocation("audio.routing"), factory: [], live: nil, matches: { _, _ in false }).yours {
                guard RecipeJSON.decode(RoutingPayload.self, from: old.data) != nil else { continue }
                choices.append(Source(id: String(describing: old.id), name: old.name, data: old.data,
                                      kind: .savedCopy, entry: old, legacyRouting: true))
            }
        }
        return choices.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func builtIns(in library: PresetLibrary) -> [Source] {
        if key == "input" {
            return InputPresets.all.compactMap { example in
                var settings = InputSettings()
                settings.rules = example.rules
                settings.hidMappings = example.hid
                return RecipeJSON.encode(settings).map { Source(id: example.id, name: example.title, data: $0, kind: .example) }
            }
        }
        return entries(in: library).builtIn.filter { !$0.changed }.map {
            Source(id: String(describing: $0.id), name: $0.name, data: $0.data, kind: .curve)
        }
    }

    private var usesLegacyRouting: Bool { key == "audio.inputPin" || key == "audio.keepAlive" }

    private func entries(in library: PresetLibrary) -> PresetGroups {
        let factory = key == "audio.eq" || key == "audio.mic" ? PresetSurfaces.factoryEQ : []
        return library.groups(at: PresetLocation(key), factory: factory, live: nil) { _, _ in false }
    }

    func saveCopy(named name: String, notes: String, in library: PresetLibrary, recipes: RecipeStore? = nil) -> Bool {
        if key == "display" {
            guard Shared.model.controlsEnabled, !Shared.model.busy else { return false }
            Shared.model.savePreset(name: name, notes: notes)
            return true
        }
        let snapshot = (recipes ?? Shared.recipes).snapshot([section.recipePart])
        guard let live = snapshot[section.recipePart], let data = personalData(live) else { return false }
        return library.saveNew(name, data: data, at: PresetLocation(key))
    }

    func remember(_ source: Source, in library: PresetLibrary) {
        if key != "display" {
            library.select(source.entry?.id, at: PresetLocation(key))
        }
    }

    func canUpdate(_ source: Source, in library: PresetLibrary) -> Bool {
        if let preset = source.displayPreset {
            let live = Shared.model.displayCheckpoint.values
            return preset.id == Shared.model.lastSavedCopyID && !live.isEmpty && preset.values != live
        }
        guard let entry = source.entry, library.selectedID(at: PresetLocation(key)) == entry.id,
              let live = Shared.recipes.snapshot([section.recipePart], sync: false)[section.recipePart],
              let candidate = replacing(live, with: source, equalizerDevice: Shared.audio.eqDeviceUID),
              let before = personalData(live), let after = personalData(candidate) else { return false }
        return before != after
    }

    func replaceCopy(_ source: Source, in library: PresetLibrary, bar: SaveBarController) {
        if let preset = source.displayPreset {
            Shared.model.replaceSavedCopy(preset, bar: bar)
            return
        }
        guard var entry = source.entry,
              let live = bar.store.snapshot([section.recipePart])[section.recipePart],
              var data = personalData(live) else { bar.problem = "Could not update the saved copy."; return }
        var location = PresetLocation(key)
        if source.legacyMix {
            guard var old = JSONValue.parse(entry.data)?.object, let mix = JSONValue.parse(data) else {
                bar.problem = "Could not update the saved copy."
                return
            }
            old["mix"] = mix
            data = JSONValue.object(old).encoded()
            location = PresetLocation("audio.eq")
        } else if source.legacyRouting {
            // Both pages can update a legacy copy. Read its latest value so an earlier update to the other setting survives.
            location = PresetLocation("audio.routing")
            let copies = library.groups(at: location, factory: [], live: nil, matches: { _, _ in false }).yours
            guard let latest = copies.first(where: { $0.id == entry.id }),
                  let updated = updatingLegacyRouting(latest.data, from: live) else {
                bar.problem = "Could not update the saved copy."
                return
            }
            entry = latest
            data = updated
        }
        if !bar.savePreset(source.name, expires: false, write: {
            guard let update = library.update(entry, with: data, at: location, allowEditedFactory: true) else { return nil }
            return { library.undo(update) }
        }) {
            bar.problem = "Could not update the saved copy."
        }
    }

    func updatingLegacyRouting(_ old: Data, from live: Data) -> Data? {
        guard usesLegacyRouting, var routing = RecipeJSON.decode(RoutingPayload.self, from: old),
              let audio = RecipeJSON.decode(AudioSettings.self, from: live) else { return nil }
        if key == "audio.inputPin" { routing.inputPin = audio.inputPin }
        else { routing.keepAlive = audio.keepAlive }
        return RecipeJSON.encode(routing)
    }

    func personalData(_ live: Data) -> Data? {
        if section.recipePart != "audio" { return live }
        guard let audio = RecipeJSON.decode(AudioSettings.self, from: live) else { return nil }
        switch key {
        case "audio.eq":
            let curve = audio.eq.profile(for: audio.eq.targetUID ?? Shared.audio.eqDeviceUID ?? "")
            guard let curveData = RecipeJSON.encode(curve), var fields = JSONValue.parse(curveData)?.object else { return nil }
            var eq = audio.eq
            eq.permissionVerified = false
            eq.dynamics = OutputDynamicsSettings()
            eq.plugins = []
            guard let eqData = RecipeJSON.encode(eq), let settings = JSONValue.parse(eqData) else { return nil }
            fields["outputSettings"] = settings
            return JSONValue.object(fields).encoded()
        case "audio.mic":
            let mic = audio.mic
            return RecipeJSON.encode(MicPresetPayload(gainDB: mic.gainDB, highPassEnabled: mic.highPassEnabled,
                highPassHz: mic.highPassHz, eq: mic.eq, gate: mic.gate, compressor: mic.compressor, plugins: mic.plugins))
        case "audio.mix": return RecipeJSON.encode(audio.mix)
        case "audio.outputfx": return RecipeJSON.encode(OutputFXPayload(dynamics: audio.eq.dynamics, plugins: audio.eq.plugins))
        case "audio.inputPin": return RecipeJSON.encode(audio.inputPin)
        case "audio.keepAlive": return RecipeJSON.encode(audio.keepAlive)
        default: return nil
        }
    }

    func replacing(_ current: Data, with source: Source, equalizerDevice: String? = nil) -> Data? {
        if source.kind == .recipe { return section.copying(from: source.data, into: current) }
        if source.kind == .example {
            guard var to = RecipeJSON.decode(InputSettings.self, from: current),
                  let from = RecipeJSON.decode(InputSettings.self, from: source.data) else { return nil }
            to.rules = from.rules
            to.hidMappings = from.hidMappings
            return RecipeJSON.encode(to)
        }
        if section.recipePart != "audio" { return source.data }
        guard var audio = RecipeJSON.decode(AudioSettings.self, from: current) else { return nil }
        switch key {
        case "audio.eq":
            if let settings = JSONValue.parse(source.data)?["outputSettings"]?.encoded(),
               let eq = RecipeJSON.decode(OutputEQSettings.self, from: settings) {
                var from = audio
                from.eq = eq
                return RecipeJSON.encode(from).flatMap { section.copying(from: $0, into: current) }
            }
            guard let curve = RecipeJSON.decode(SystemSoundPreset.self, from: source.data)?.profile
                    ?? RecipeJSON.decode(EQProfile.self, from: source.data) else { return nil }
            if let equalizerDevice, audio.eq.profiles[equalizerDevice] != nil { audio.eq.profiles[equalizerDevice] = curve }
            else { audio.eq.defaultProfile = curve }
        case "audio.mic":
            if var curve = RecipeJSON.decode(EQProfile.self, from: source.data) {
                curve.enabled = audio.mic.eq.enabled
                audio.mic.eq = curve
            } else {
                guard var mic = RecipeJSON.decode(MicSettings.self, from: source.data) else { return nil }
                mic.enabled = audio.mic.enabled
                mic.sourceUID = audio.mic.sourceUID
                audio.mic = mic
            }
        case "audio.mix":
            guard let mix = RecipeJSON.decode(MixSettings.self, from: source.data) else { return nil }
            audio.mix = mix
        case "audio.outputfx":
            guard let effects = RecipeJSON.decode(OutputFXPayload.self, from: source.data) else { return nil }
            audio.eq.dynamics = effects.dynamics
            audio.eq.plugins = effects.plugins
        case "audio.inputPin":
            let pin = source.legacyRouting
                ? RecipeJSON.decode(RoutingPayload.self, from: source.data)?.inputPin
                : RecipeJSON.decode(InputPinPolicy.self, from: source.data)
            guard let pin else { return nil }
            audio.inputPin = pin
        case "audio.keepAlive":
            let keep = source.legacyRouting
                ? RecipeJSON.decode(RoutingPayload.self, from: source.data)?.keepAlive
                : RecipeJSON.decode([String: KeepAliveSettings].self, from: source.data)
            guard let keep else { return nil }
            audio.keepAlive = keep
        default: return nil
        }
        return RecipeJSON.encode(audio)
    }

    func confirmation(_ source: Source, recipeName: String?, alreadySaved: Bool = true, current: Data?, candidate: Data?) -> String {
        let setting: String
        switch key {
        case "input": setting = source.kind == .example ? "key and mouse rules and key mappings" : "keys and mouse settings"
        case "audio.eq" where source.kind != .recipe && JSONValue.parse(source.data)?["outputSettings"] == nil:
            setting = "equalizer curve"
        case "audio.mic" where source.kind == .curve: setting = "microphone equalizer curve"
        case "audio.mix": setting = "app volumes and mute settings"
        case "audio.outputfx": setting = "output effects"
        case "audio.keepAlive": setting = "speaker keep-awake settings"
        default: setting = section.title.lowercased() + " settings"
        }
        var message: String
        if let recipeName {
            message = alreadySaved ? "Replaces the \(setting) in “\(recipeName)”."
                : "Replaces the \(setting) on this Mac. Saves the result in “\(recipeName)”."
        } else {
            message = "Replaces the \(setting) on this Mac."
        }
        if isAudioPreset, let current, let candidate {
            message += "\n\nCurrent: \(summary(current))\n\nSaved: \(summary(candidate))"
            if key == "audio.mic" { message += "\n\nKeeps the microphone source and processing switch." }
            if key == "audio.outputfx" { message += "\n\nKeeps the equalizer, app levels and listening device." }
        }
        if key == "input", let old = current.flatMap({ RecipeJSON.decode(InputSettings.self, from: $0) }),
           let new = candidate.flatMap({ RecipeJSON.decode(InputSettings.self, from: $0) }) {
            let diff = Self.describeRules(before: old.rules, after: new.rules)
            if !diff.isEmpty { message += " " + diff }
        }
        return message
    }

    var isAudioPreset: Bool { key == "audio.mic" || key == "audio.outputfx" }
    var presetName: String { key == "audio.mic" ? "mic preset" : "effect preset" }

    static func unavailableAudioUnits(in slots: [PluginSlot]) async -> [String] {
        guard !slots.isEmpty else { return [] }
        let available = await Task.detached { PluginCatalog.effects() }.value
        let missing = slots.filter { slot in
            !available.contains { $0.type == slot.type && $0.subtype == slot.subtype && $0.manufacturerCode == slot.manufacturerCode }
        }.map(\.name)
        return Array(Set(missing)).sorted()
    }

    func summary(_ data: Data) -> String {
        guard let audio = RecipeJSON.decode(AudioSettings.self, from: data) else { return "Unavailable" }
        func effects(_ slots: [PluginSlot]) -> String {
            slots.isEmpty ? "No Audio Units" : slots.map {
                $0.name + ($0.enabled ? "" : " (bypassed)")
            }.joined(separator: ", ")
        }
        if key == "audio.outputfx" {
            return OutputFXPayload(dynamics: audio.eq.dynamics, plugins: audio.eq.plugins).summary
        }
        let mic = audio.mic
        let cutoff = mic.highPassEnabled ? "\(Int(mic.highPassHz)) Hz" : "off"
        return "Gain \(mic.gainDB.formatted()) dB, rumble cut \(cutoff), EQ \(mic.eq.enabled ? "on" : "off"), gate \(mic.gate.enabled ? "on" : "off"), compressor \(mic.compressor.enabled ? "on" : "off"). " + effects(mic.plugins)
    }

    static func describeRules(before: [Rule], after: [Rule]) -> String {
        var remaining = before
        var changed = 0
        var added = 0
        for rule in after {
            if let i = remaining.firstIndex(where: { $0.id == rule.id || sameTrigger($0, rule) }) {
                var old = remaining.remove(at: i)
                old.id = rule.id
                if old != rule { changed += 1 }
            } else { added += 1 }
        }
        let removed = remaining.count
        let updates = [
            changed == 0 ? nil : "\(changed) \(changed == 1 ? "rule changes" : "rules change")",
            added == 0 ? nil : "\(added) \(added == 1 ? "rule is added" : "rules are added")",
            removed == 0 ? nil : "\(removed) \(removed == 1 ? "rule is removed" : "rules are removed")",
        ].compactMap { $0 }
        return updates.isEmpty ? "" : RecipeWording.list(updates) + "."
    }

    private static func sameTrigger(_ lhs: Rule, _ rhs: Rule) -> Bool {
        lhs.trigger == rhs.trigger && lhs.requiredMods == rhs.requiredMods && lhs.layer == rhs.layer && lhs.scope == rhs.scope
            && lhs.layouts == rhs.layouts && lhs.keyboardTypes == rhs.keyboardTypes
    }
}
