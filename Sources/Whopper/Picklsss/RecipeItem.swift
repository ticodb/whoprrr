import AppKit
import AudioCore
import Foundation
import InputCore
import LogitechCore
import WhopperKit
import WindowCore

struct LayoutItem: Codable, Equatable {
    let action: WindowAction
    let inDrawer: Bool
    let shortcut: Shortcut?

    init(_ action: WindowAction, in settings: WindowSettings) {
        self.action = action
        inDrawer = settings.drawer.contains(action)
        shortcut = settings.disabled.contains(action.rawValue) ? nil : settings.custom[action.rawValue] ?? action.defaultShortcut
    }

    init(action: WindowAction, inDrawer: Bool, shortcut: Shortcut?) {
        self.action = action
        self.inDrawer = inDrawer
        self.shortcut = shortcut
    }

    var summary: String {
        let drawer = inDrawer ? "In the menu-bar drawer" : "Hidden from the menu-bar drawer"
        return "\(shortcut.map(ItemWords.shortcut) ?? "No shortcut") · \(drawer)"
    }

    func setDrawer(in settings: inout WindowSettings) {
        var drawer = settings.drawerActions ?? WindowSettings.drawerDefault
        if inDrawer { drawer.insert(action.rawValue) } else { drawer.remove(action.rawValue) }
        settings.drawerActions = drawer == WindowSettings.drawerDefault ? nil : drawer
    }

    func set(in settings: inout WindowSettings) {
        let key = action.rawValue
        if let shortcut {
            settings.custom[key] = shortcut == action.defaultShortcut ? nil : shortcut
            settings.disabled.remove(key)
        } else {
            settings.custom[key] = nil
            settings.disabled.insert(key)
        }
        setDrawer(in: &settings)
    }
}

enum RecipeItem {
    case rule(Rule)
    case layout(LayoutItem)
    case chain(SharedItemKind, [PluginSlot])

    var kind: SharedItemKind {
        switch self {
        case .rule(let rule):
            if case .key = rule.trigger { return .keyRule }
            return .mouseRule
        case .layout: return .windowLayout
        case .chain(let kind, _): return kind
        }
    }

    var sectionKey: String {
        switch self {
        case .rule: "input"
        case .layout: "windows"
        case .chain: "audio"
        }
    }

    @MainActor var title: String {
        switch self {
        case .rule(let rule): ItemWords.rule(rule)
        case .layout(let layout): layout.action.title
        case .chain: kind.title
        }
    }

    @MainActor var details: [String] {
        switch self {
        case .rule(let rule):
            var lines = [rule.enabled ? "Rule is on" : "Rule is off"]
            if rule.hold != nil { lines.append("Hold for \(rule.holdMs) ms") }
            if rule.allowExtraModifiers { lines.append("Allows extra modifiers") }
            if !rule.scope.bundleIDs.isEmpty {
                let apps = rule.scope.bundleIDs.map(ItemWords.app).joined(separator: ", ")
                switch rule.scope.mode {
                case .only: lines.append("Only in \(apps)")
                case .except: lines.append("Except in \(apps)")
                case .everywhere: lines.append("Saved app list: \(apps)")
                }
            } else if rule.scope.mode == .only {
                lines.append("Only runs in selected apps")
            }
            if !rule.layouts.isEmpty { lines.append(rule.layouts.map { $0.rawValue.uppercased() }.joined(separator: ", ") + " keyboards") }
            if !rule.keyboardTypes.isEmpty { lines.append("Limited to specific keyboard types") }
            if let layer = rule.layer { lines.append("Runs in layer “\(layer)”") }
            return lines
        case .layout(let layout): return [layout.summary]
        case .chain(_, let slots):
            return slots.map { slot in
                let name = slot.manufacturer.isEmpty ? slot.name : "\(slot.name) by \(slot.manufacturer)"
                return slot.enabled ? name : "\(name) · Bypassed"
            }
        }
    }

    @MainActor func export(title: String, line: String, gear: SharedGear?) -> SharedSetupExportResult? {
        let value: JSONValue?
        switch self {
        case .rule(let rule): value = .of(rule)
        case .layout(let layout):
            value = .object(["action": .string(layout.action.rawValue), "inDrawer": .bool(layout.inDrawer),
                             "shortcut": layout.shortcut.flatMap { JSONValue.of($0) } ?? .null])
        case .chain(_, let plugins): value = .of(plugins)
        }
        return value.map { SharedSetupExport.item(kind, settings: $0, title: title, line: line, gear: gear) }
    }

    static func incoming(_ setup: SharedSetup, env: ReceiverEnvironment) -> RecipeItem? {
        guard let kind = setup.itemKind, let value = setup.settings[kind.rawValue] else { return nil }
        switch kind {
        case .mouseRule, .keyRule: return SharedSetupFit.itemRule(value).decode(Rule.self).map(Self.rule)
        case .windowLayout:
            guard let action = value["action"]?.string.flatMap(WindowAction.init(rawValue:)), let drawer = value["inDrawer"]?.bool else { return nil }
            let shortcut = value["shortcut"].flatMap(SharedSetupFit.itemShortcut)
            return .layout(LayoutItem(action: action, inDrawer: drawer, shortcut: shortcut))
        case .outputChain, .microphoneChain:
            guard let values = SharedSetupFit.itemPlugins(value, for: env) else { return nil }
            let plugins = values.compactMap { $0.decode(PluginSlot.self) }
            return plugins.count == values.count ? .chain(kind, plugins) : nil
        }
    }

    func markingSharedRule() -> Self {
        guard case .rule(var rule) = self else { return self }
        rule.shared = true
        return .rule(rule)
    }

    private static func sameRuleSlot(_ lhs: Rule, _ rhs: Rule) -> Bool {
        lhs.trigger == rhs.trigger
            && lhs.requiredMods == rhs.requiredMods
            && lhs.allowExtraModifiers == rhs.allowExtraModifiers
            && lhs.scope.mode == rhs.scope.mode
            && (lhs.scope.mode == .everywhere || Set(lhs.scope.bundleIDs) == Set(rhs.scope.bundleIDs))
            && lhs.layer == rhs.layer
            && Set(lhs.layouts) == Set(rhs.layouts)
            && Set(lhs.keyboardTypes) == Set(rhs.keyboardTypes)
    }

    private static func insert(_ rule: Rule, into rules: inout [Rule]) {
        let index = rules.firstIndex { sameRuleSlot($0, rule) } ?? rules.count
        rules.removeAll { sameRuleSlot($0, rule) }
        rules.insert(rule, at: index)
    }

    private func rules(in data: Data) -> [Rule]? {
        guard case .rule(let rule) = self,
              let settings = RecipeJSON.decode(InputSettings.self, from: data) else { return nil }
        return settings.rules.filter { Self.sameRuleSlot($0, rule) }
    }

    static func plugins(_ kind: SharedItemKind, in audio: AudioSettings) -> [PluginSlot] {
        kind == .microphoneChain ? audio.mic.plugins : audio.eq.plugins
    }

    func fingerprint(_ data: Data) -> Data? {
        switch self {
        case .rule: return rules(in: data).flatMap { RecipeJSON.encode($0) }
        case .layout(let layout):
            guard let settings = RecipeJSON.decode(WindowSettings.self, from: data) else { return nil }
            let key = layout.action.rawValue
            return JSONValue.object([
                "drawer": .bool(settings.drawer.contains(layout.action)),
                "disabled": .bool(settings.disabled.contains(key)),
                "custom": settings.custom[key].flatMap { JSONValue.of($0) } ?? .null,
            ]).encoded()
        case .chain(let kind, _):
            return RecipeJSON.decode(AudioSettings.self, from: data).flatMap { RecipeJSON.encode(Self.plugins(kind, in: $0)) }
        }
    }

    /// Transplant only the selected rule slot, layout or rack. Rules that share a trigger stay in their original order on undo.
    func copy(from source: Data, into target: Data) -> Data? {
        switch self {
        case .rule(let incoming):
            guard let source = RecipeJSON.decode(InputSettings.self, from: source),
                  var target = RecipeJSON.decode(InputSettings.self, from: target) else { return nil }
            let matches = source.rules.enumerated().filter { Self.sameRuleSlot($0.element, incoming) }
            target.rules.removeAll { Self.sameRuleSlot($0, incoming) }
            for (index, rule) in matches { target.rules.insert(rule, at: min(index, target.rules.count)) }
            return RecipeJSON.encode(target)
        case .layout(let layout):
            guard let source = RecipeJSON.decode(WindowSettings.self, from: source),
                  var target = RecipeJSON.decode(WindowSettings.self, from: target) else { return nil }
            let key = layout.action.rawValue
            target.custom[key] = source.custom[key]
            if source.disabled.contains(key) { target.disabled.insert(key) } else { target.disabled.remove(key) }
            LayoutItem(layout.action, in: source).setDrawer(in: &target)
            return RecipeJSON.encode(target)
        case .chain(let kind, _):
            guard let source = RecipeJSON.decode(AudioSettings.self, from: source),
                  var target = RecipeJSON.decode(AudioSettings.self, from: target) else { return nil }
            if kind == .microphoneChain { target.mic.plugins = source.mic.plugins }
            else { target.eq.plugins = source.eq.plugins }
            return RecipeJSON.encode(target)
        }
    }

    func inserting(in data: Data, freshIDs: Bool = true) -> Data? {
        switch self {
        case .rule(var rule):
            guard var settings = RecipeJSON.decode(InputSettings.self, from: data) else { return nil }
            if freshIDs { rule.id = rule.shared == true ? SharedRuleIdentity.mark() : UUID() }
            let before = settings.rules
            rule.shared = true
            Self.insert(rule, into: &settings.rules)
            return RecipeJSON.encode(settings)
        case .layout(let layout):
            guard var settings = RecipeJSON.decode(WindowSettings.self, from: data) else { return nil }
            layout.set(in: &settings)
            return RecipeJSON.encode(settings)
        case .chain(let kind, let plugins):
            guard var audio = RecipeJSON.decode(AudioSettings.self, from: data) else { return nil }
            let copy = freshIDs ? plugins.map { plugin in var p = plugin; p.id = UUID(); return p } : plugins
            if kind == .microphoneChain { audio.mic.plugins = copy } else { audio.eq.plugins = copy }
            return RecipeJSON.encode(audio)
        }
    }

    @MainActor func occupied(_ data: Data) -> [String] {
        switch self {
        case .rule: return (rules(in: data) ?? []).map { ItemWords.rule($0) + ($0.enabled ? "" : " · Off") }
        case .layout(let layout):
            guard let settings = RecipeJSON.decode(WindowSettings.self, from: data) else { return [] }
            let old = LayoutItem(layout.action, in: settings)
            let key = layout.action.rawValue
            return old.inDrawer || old.shortcut != nil || settings.disabled.contains(key) ? [old.summary] : []
        case .chain(let kind, _):
            guard let audio = RecipeJSON.decode(AudioSettings.self, from: data) else { return [] }
            return Self.chain(kind, Self.plugins(kind, in: audio)).details
        }
    }

    @MainActor func block(in data: Data, fromShelf: Bool, logitech: Set<Int>? = nil,
                          actionAvailable: @escaping RemapEngine.ActionAvailability = { _, _ in true }) -> String? {
        switch self {
        case .rule(var rule) where fromShelf:
            if kind == .mouseRule, !rule.layouts.isEmpty || !rule.keyboardTypes.isEmpty {
                return "This button cannot send the keyboard information the rule needs."
            }
            guard var settings = RecipeJSON.decode(InputSettings.self, from: data) else {
                return "These key and mouse settings could not be read."
            }
            guard rule.enabled, settings.enabled else {
                return "This rule can’t run while it or key and mouse rules are switched off."
            }
            let before = settings.rules
            rule.shared = true
            Self.insert(rule, into: &settings.rules)
            if !RemapEngine.canMatch(rule, among: settings.rules, availableLogitechControls: logitech) {
                return "This rule won’t run with the recipe’s current rules. Check which rules use the same key or button and whether its layer can be turned on."
            }
            return Self.keySafetyProblem(before: before, after: settings.rules, logitech: logitech, actionAvailable: actionAvailable)
        case .layout(let layout):
            guard let settings = RecipeJSON.decode(WindowSettings.self, from: data) else { return "These window settings could not be read." }
            if layout.inDrawer, !settings.drawer.contains(layout.action), settings.drawer.count >= WindowSettings.drawerLimit {
                return "This recipe’s menu-bar drawer is full. Remove a layout from the drawer before adding this one."
            }
            if let shortcut = layout.shortcut, let other = WindowAction.allCases.first(where: {
                $0 != layout.action && LayoutItem($0, in: settings).shortcut == shortcut
            }) {
                return "\(ItemWords.shortcut(shortcut)) is already used by \(other.title). Change that shortcut in the recipe before adding this layout."
            }
        case .chain(.outputChain, _) where fromShelf:
            let dynamics = RecipeJSON.decode(AudioSettings.self, from: data)?.eq.dynamics
            if dynamics?.limiterEnabled != true || (dynamics?.ceilingDB ?? 0) > SharedSetupTable.limiterCeilingMaxDB {
                return "Choose a recipe with the system output limiter on and its ceiling set to −1 dB or lower."
            }
        default: break
        }
        return nil
    }

    static func keySafetyProblem(before: Data?, after: Data?, logitech: Set<Int>,
                                 actionAvailable: @escaping RemapEngine.ActionAvailability) -> String? {
        guard let after = after.flatMap({ RecipeJSON.decode(InputSettings.self, from: $0) }) else { return nil }
        let before = before.flatMap { RecipeJSON.decode(InputSettings.self, from: $0) } ?? InputSettings()
        return keySafetyProblem(before: before.enabled ? before.rules : [], after: after.enabled ? after.rules : [],
                                logitech: logitech, actionAvailable: actionAvailable)
    }

    private static func keySafetyProblem(before: [Rule], after: [Rule], logitech: Set<Int>?,
                                         actionAvailable: @escaping RemapEngine.ActionAvailability) -> String? {
        switch RemapEngine.compareEssentialKeys(before: before, after: after, logitech: logitech, actionAvailable: actionAvailable) {
        case .safe: return nil
        case .lost(let key): return "Using this setup would make \(ItemWords.essentialKey(key)) stop working in some situations."
        case .unchecked(let key): return "Whoprrr couldn’t check every way to use \(ItemWords.essentialKey(key)) with these rules."
        }
    }

    func matchesSlot(of other: RecipeItem) -> Bool {
        switch (self, other) {
        case (.rule(let a), .rule(let b)): return Self.sameRuleSlot(a, b)
        case (.layout(let a), .layout(let b)): return a.action == b.action
        case (.chain(let a, _), .chain(let b, _)): return a == b
        default: return false
        }
    }

    func stored(fromShelf: Bool) -> StoredRecipeItem? {
        let value: Data?
        switch self {
        case .rule(var rule):
            if fromShelf { rule.shared = true }
            rule.id = rule.shared == true ? SharedRuleIdentity.mark() : UUID()
            value = RecipeJSON.encode(rule)
        case .layout(let layout): value = RecipeJSON.encode(layout)
        case .chain(_, let plugins):
            value = RecipeJSON.encode(plugins.map { plugin in var p = plugin; p.id = UUID(); return p })
        }
        return value.map { StoredRecipeItem(part: sectionKey, kind: kind, value: $0, fromShelf: fromShelf) }
    }

    init?(_ stored: StoredRecipeItem) {
        switch stored.kind {
        case .keyRule, .mouseRule:
            guard let rule = RecipeJSON.decode(Rule.self, from: stored.value) else { return nil }
            self = .rule(rule)
        case .windowLayout:
            guard let layout = RecipeJSON.decode(LayoutItem.self, from: stored.value) else { return nil }
            self = .layout(layout)
        case .outputChain, .microphoneChain:
            guard let plugins = RecipeJSON.decode([PluginSlot].self, from: stored.value) else { return nil }
            self = .chain(stored.kind, plugins)
        }
        guard sectionKey == stored.part, kind == stored.kind else { return nil }
    }

    private struct IndexedRule: Codable {
        let index: Int
        let rule: Rule
    }

    private func originalSlot(in data: Data) -> Data? {
        guard case .rule(let rule) = self else { return fingerprint(data) }
        guard let settings = RecipeJSON.decode(InputSettings.self, from: data) else { return nil }
        let entries = settings.rules.enumerated().compactMap { index, local in
            Self.sameRuleSlot(rule, local) ? IndexedRule(index: index, rule: local) : nil
        }
        return RecipeJSON.encode(entries)
    }

    private func restoring(_ original: Data, in current: Data) -> Data? {
        switch self {
        case .rule(let rule):
            guard var target = RecipeJSON.decode(InputSettings.self, from: current),
                  let entries = RecipeJSON.decode([IndexedRule].self, from: original),
                  entries.allSatisfy({ $0.index >= 0 }) else { return nil }
            target.rules.removeAll { Self.sameRuleSlot($0, rule) }
            for entry in entries { target.rules.insert(entry.rule, at: min(entry.index, target.rules.count)) }
            return RecipeJSON.encode(target)
        case .layout(let layout):
            guard var target = RecipeJSON.decode(WindowSettings.self, from: current),
                  let original = JSONValue.parse(original), let disabled = original["disabled"]?.bool,
                  let inDrawer = original["drawer"]?.bool else { return nil }
            let key = layout.action.rawValue
            target.custom[key] = original["custom"]?.decode(Shortcut.self)
            if disabled { target.disabled.insert(key) } else { target.disabled.remove(key) }
            LayoutItem(action: layout.action, inDrawer: inDrawer, shortcut: nil).setDrawer(in: &target)
            return RecipeJSON.encode(target)
        case .chain(let kind, _):
            guard let plugins = RecipeJSON.decode([PluginSlot].self, from: original) else { return nil }
            return Self.chain(kind, plugins).inserting(in: current, freshIDs: false)
        }
    }

    @MainActor
    static func registerStorage(in recipes: RecipeStore, availableLogitechControls: @escaping () -> Set<Int>,
                                actionAvailable: @escaping RemapEngine.ActionAvailability = { _, _ in true }) {
        recipes.installItem = { stored, current in
            let controls = availableLogitechControls()
            guard let item = Self(stored), item.logitechProblem(controls, fromShelf: stored.fromShelf) == nil,
                  item.block(in: current, fromShelf: stored.fromShelf, logitech: controls, actionAvailable: actionAvailable) == nil, let original = item.originalSlot(in: current),
                  let changed = item.inserting(in: current, freshIDs: false),
                  let installed = item.fingerprint(changed), let fingerprint = item.fingerprint(current) else { return nil }
            return (changed, RecipeItemApplication(before: original, installed: installed), fingerprint == installed)
        }
        recipes.itemFingerprint = { Self($0)?.fingerprint($1) }
        recipes.uninstallItem = { stored, current, record in
            guard let item = Self(stored), let fingerprint = item.fingerprint(current) else { return nil }
            guard fingerprint == record.installed else { return current }
            return item.restoring(record.before, in: current)
        }
    }

    func logitechProblem(_ available: Set<Int>, fromShelf: Bool) -> String? {
        if fromShelf, case .rule(let rule) = self, case .logi(let control) = rule.trigger, !available.contains(control) {
            return "This Mac hasn’t found a Logitech mouse that can send this button. Connect a compatible mouse and try again."
        }
        return nil
    }

    func location(in data: Data, recipeID: UUID) -> TakenItemLocation? {
        switch self {
        case .rule:
            guard let rule = rules(in: data)?.first else { return nil }
            return TakenItemLocation(recipeID: recipeID, kind: kind, marker: rule.id.uuidString)
        case .layout(let layout):
            guard let settings = RecipeJSON.decode(WindowSettings.self, from: data),
                  let value = JSONValue.of(LayoutItem(layout.action, in: settings)) else { return nil }
            return TakenItemLocation(recipeID: recipeID, kind: kind, marker: ShareDigest.of(value), slot: layout.action.rawValue)
        case .chain(let kind, _):
            guard let audio = RecipeJSON.decode(AudioSettings.self, from: data) else { return nil }
            return TakenItemLocation(recipeID: recipeID, kind: kind, marker: Self.chainMarker(Self.plugins(kind, in: audio)))
        }
    }

    static func isPresent(_ location: TakenItemLocation, in recipe: Recipe) -> Bool {
        if recipe.items?.contains(where: { $0.kind == location.kind && $0.id.uuidString == location.marker }) == true { return true }
        switch location.kind {
        case .keyRule, .mouseRule:
            return recipe.sections["input"].flatMap { RecipeJSON.decode(InputSettings.self, from: $0) }?
                .rules.contains { $0.id.uuidString == location.marker } == true
        case .windowLayout:
            guard let data = recipe.sections["windows"], let action = location.slot.flatMap(WindowAction.init(rawValue:)),
                  let settings = RecipeJSON.decode(WindowSettings.self, from: data),
                  let value = JSONValue.of(LayoutItem(action, in: settings)) else { return false }
            return ShareDigest.of(value) == location.marker
        case .outputChain, .microphoneChain:
            guard let data = recipe.sections["audio"], let audio = RecipeJSON.decode(AudioSettings.self, from: data) else { return false }
            return chainMarker(plugins(location.kind, in: audio)) == location.marker
        }
    }

    private static func chainMarker(_ plugins: [PluginSlot]) -> String {
        ShareDigest.of(.strings(plugins.map { $0.id.uuidString }))
    }
}

enum ItemWords {
    static func trigger(_ trigger: Trigger) -> String {
        switch trigger {
        case .key(let code): return key(code)
        case .logi(let code):
            guard let value = UInt16(exactly: code) else { return "Logitech button" }
            let name = Reprog.name(of: value)
            if name.hasPrefix("Control ") { return "Logitech button" }
            return name.components(separatedBy: " (0x")[0]
        case .mouse: return trigger.label
        }
    }

    static func essentialKey(_ code: Int) -> String {
        let names = [36: "Return", 76: "keypad Enter", 49: "Space", 53: "Escape", 48: "Tab",
                     51: "Delete", 117: "Forward Delete", 123: "Left Arrow", 124: "Right Arrow",
                     125: "Down Arrow", 126: "Up Arrow", 54: "Right Command", 55: "Left Command",
                     56: "Left Shift", 60: "Right Shift", 58: "Left Option", 61: "Right Option",
                     59: "Left Control", 62: "Right Control", 63: "Fn", 50: "the grave accent key"]
        return names[code] ?? key(code)
    }

    @MainActor static func app(_ identifier: String) -> String {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: identifier) else { return "an app" }
        return FileManager.default.displayName(atPath: url.path)
    }

    static func key(_ code: Int) -> String {
        guard let value = UInt32(exactly: code), value <= 127 else { return "Unlabelled key" }
        let label = KeyNames.name(for: value)
        return label.hasPrefix("Key ") ? "Unlabelled key" : label
    }

    static func shortcut(_ shortcut: Shortcut) -> String {
        Mods(carbon: shortcut.modifiers).symbols + key(Int(shortcut.keyCode))
    }

    @MainActor static func rule(_ rule: Rule) -> String {
        let trigger = mods(rule.requiredMods, empty: "") + trigger(rule.trigger)
        if let hold = rule.hold { return "\(trigger) · Tap: \(output(rule.tap)) · Hold: \(output(hold))" }
        return "\(trigger) → \(output(rule.tap))"
    }

    private static func mods(_ mods: Mods, empty: String) -> String {
        if mods.isEmpty { return empty }
        return (mods.contains(.fn) ? "Fn " : "") + mods.symbols
    }

    @MainActor static func output(_ output: Output) -> String {
        switch output {
        case .command(let id):
            if id == "clipboard.open" { return "Open clipboard history" }
            if id.hasPrefix("window."), let window = WindowAction(rawValue: String(id.dropFirst("window.".count))) { return window.title }
            return CommonActions.all.first { $0.id == id }?.title ?? SystemActions.all.first { $0.id == id }?.title ?? "Whoprrr action"
        case .chord(let chord): return mods(chord.mods, empty: "") + key(chord.key)
        case .modifiers(let modifiers): return mods(modifiers, empty: "No modifiers")
        case .sequence(let chords): return chords.isEmpty ? "Do nothing" : chords.map { Self.output(.chord($0)) }.joined(separator: " then ")
        case .openApp: return "Open an app"
        case .openURL: return "Open a web address"
        case .shell: return "Run a shell command"
        case .text: return "Type text"
        default: return output.summary
        }
    }
}
