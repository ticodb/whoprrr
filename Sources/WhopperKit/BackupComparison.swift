import Foundation

/// Each option describes and updates one independent part of the saved data.
public struct BackupComparison {
    public struct Line: Identifiable, Equatable {
        public let id: Int
        public let title: String
        public let now: String
        public let after: String
        public let device: String?
    }

    private enum Step: Hashable {
        case key(String)
        case item(String, match: [String])
    }

    private struct Patch {
        let component: WhopperBackup.Component
        let path: [Step]
        let value: JSONValue?
        let lineID: Int
    }

    private var documents: [WhopperBackup.Component: JSONValue] = [:]
    private var patches: [Patch] = []
    public private(set) var lines: [Line] = []
    private let current: WhopperBackup
    private let target: WhopperBackup
    private var deviceNames: [String: String] = [:]
    private var activeRecipeLine: Int?
    private var recipeMembershipLines: [String: Int] = [:]

    public init(current: WhopperBackup, target: WhopperBackup, defaults: [WhopperBackup.Component: Data] = [:]) throws {
        self.current = current
        self.target = target
        for backup in [current, target] {
            for recipe in try backup.recipeContents() {
                for device in recipe.devices where device.kind == .audioInput || device.kind == .audioOutput {
                    deviceNames[device.key] = Self.name(.string(device.name)) ?? deviceNames[device.key]
                }
                rememberAudioNames(recipe.sections["audio"].flatMap(JSONValue.parse))
            }
        }
        for backup in [current, target] {
            rememberAudioNames(backup[.audio].flatMap(JSONValue.parse))
        }
        let decoder = JSONDecoder()
        for component in WhopperBackup.Component.allCases {
            guard !target.matches(component, in: current) else { continue }
            let a = current[component], b = target[component]
            if component == .recipes {
                let left = try a.map { try decoder.decode(RecipeFile.self, from: $0) } ?? RecipeFile()
                let right = try b.map { try decoder.decode(RecipeFile.self, from: $0) } ?? RecipeFile()
                compare(component, .of(left), .of(right))
            } else if component == .presets {
                let left = try a.map { try decoder.decode(PresetFile.self, from: $0) } ?? PresetFile()
                let right = try b.map { try decoder.decode(PresetFile.self, from: $0) } ?? PresetFile()
                compare(component, .of(left), .of(right))
            } else {
                let left = try (a ?? defaults[component]).map { try decoder.decode(JSONValue.self, from: $0) }
                let right = try (b ?? defaults[component]).map { try decoder.decode(JSONValue.self, from: $0) }
                compare(component, left, right)
            }
        }
    }

    public func restoring(_ picked: Set<Line.ID>) -> WhopperBackup {
        // A full restore also recovers file presence, ordering and bookkeeping.
        if !lines.isEmpty && lines.allSatisfy({ picked.contains($0.id) }) {
            return WhopperBackup(madeWithKeyID: WhopperBackup.localKeyID, appVersion: current.appVersion,
                                 files: Dictionary(uniqueKeysWithValues: WhopperBackup.Component.allCases.compactMap { component in
                                     target[component].map { (component, $0) }
                                 }))
        }
        var edited = documents
        var changed = Set<WhopperBackup.Component>()
        for patch in patches where picked.contains(patch.lineID) {
            edited[patch.component] = Self.replacing(edited[patch.component], at: ArraySlice(patch.path), with: patch.value)
            changed.insert(patch.component)
        }
        var files = Dictionary(uniqueKeysWithValues: WhopperBackup.Component.allCases.compactMap { component in
            current[component].map { (component, $0) }
        })
        for component in changed {
            if component == .presets {
                let path = ArraySlice<Step>([.key("catalog"), .key("selections")])
                let entries = edited[component]?["catalog"]?["selections"]?.array ?? []
                edited[component] = Self.replacing(edited[component], at: path, with:
                    .array(entries.flatMap { [$0["location"] ?? .null, $0["selection"] ?? .null] }))
            }
            files[component] = edited[component]?.encoded()
        }
        return WhopperBackup(madeWithKeyID: WhopperBackup.localKeyID, appVersion: current.appVersion, files: files)
    }

    private mutating func compare(_ component: WhopperBackup.Component, _ left: JSONValue?, _ right: JSONValue?) {
        documents[component] = left
        switch component {
        case .recipes:
            compareRecipes(left, right)
        case .recipeItems:
            let a = left?["byRecipe"], b = right?["byRecipe"]
            for id in keys(a, b) where a?[id] != b?[id] {
                let path: [Step] = [.key("byRecipe"), .key(id)]
                if let owner = recipeMembershipLines[id] {
                    patches.append(Patch(component: component, path: path, value: b?[id], lineID: owner))
                } else {
                    let recipes = target[.recipes].flatMap(JSONValue.parse)?["recipes"]?.array
                    let name = Self.name(recipes?.first { $0["id"]?.string == id }?["name"])
                    let title = name.map { "\($0) · Standalone items" } ?? component.restoreTitle
                    add(component, path, title, a?[id], b?[id],
                        names: (a?[id] == nil ? "None" : "Current items", b?[id] == nil ? "None" : "Saved items"))
                }
            }
        case .presets:
            let first = lines.count
            let a = left?["catalog"], b = right?["catalog"]
            for control in keys(a?["yours"], b?["yours"]) {
                let path: [Step] = [.key("catalog"), .key("yours"), .key(control)]
                Self.compareItems(a?["yours"]?[control], b?["yours"]?[control], match: ["id"]) { id, old, new in
                    let name = Self.name(new?["name"]) ?? Self.name(old?["name"]) ?? "Preset"
                    add(component, path + [.item(id, match: ["id"])], "Preset “\(name)” · \(Self.title(control))", old, new, kind: control, preset: true)
                }
            }
            for control in keys(a?["overrides"], b?["overrides"]) {
                for id in keys(a?["overrides"]?[control], b?["overrides"]?[control]) {
                    add(component, [.key("catalog"), .key("overrides"), .key(control), .key(id)],
                        "Built-in preset · \(Self.factoryName(id) ?? Self.title(control))",
                        a?["overrides"]?[control]?[id], b?["overrides"]?[control]?[id], kind: control, preset: true)
                }
            }
            compareSelections(a, b)
            let presetLine = lines.dropFirst(first).first?.id
            if let owner = presetLine ?? activeRecipeLine, left?["pending"] != right?["pending"] {
                patches.append(Patch(component: component, path: [.key("pending")], value: right?["pending"], lineID: owner))
            }
        case .audio:
            compareAudio(left, right)
        case .windows:
            if let left, let right {
                for key in keys(left, right) {
                    add(component, [.key(key)], "Windows · \(Self.title(key))",
                        Self.windowValue(left[key], key), Self.windowValue(right[key], key),
                        kind: key, replacement: .some(right[key]))
                }
            } else {
                add(component, [], "Windows", left, right)
            }
        case .input:
            for key in keys(left, right) {
                if key == "defaultsVersion" { continue }
                if key == "rules", Self.sameOrder(left?[key], right?[key]) {
                    Self.compareItems(left?[key], right?[key], match: ["id"]) { id, old, new in
                        let rule = new ?? old
                        add(component, [.key(key), .item(id, match: ["id"])],
                            "Remapping · \(Self.name(rule?["name"]) ?? "Rule")", old, new, kind: "rule")
                    }
                } else {
                    add(component, [.key(key)], "Remapping · \(Self.title(key))", left?[key], right?[key], kind: key)
                }
            }
        case .displayPresets:
            if left == nil { documents[component] = .object(["version": .int(1), "presets": .array([])]) }
            compareDisplays(component, path: [.key("presets")], left?["presets"], right?["presets"], match: ["id"])
        case .displayLearned:
            if left == nil { documents[component] = .object(["version": .int(1), "settings": .array([])]) }
            compareDisplays(component, path: [.key("settings")], left?["settings"], right?["settings"],
                            match: ["identity", "code"])
        case .clipboard:
            add(component, [], component.restoreTitle, left, right, kind: "clipboard")
        case .saveDraft:
            if let owner = activeRecipeLine { patches.append(Patch(component: component, path: [], value: right, lineID: owner)) }
        }
    }

    private mutating func compareAudio(_ left: JSONValue?, _ right: JSONValue?) {
        for (path, label) in [(["eq", "profiles"], "Equalizer"), (["keepAlive"], "Keep audio awake"), (["knownNames"], "Device name")] {
            let a = path.reduce(left) { $0?[$1] }, b = path.reduce(right) { $0?[$1] }
            let kind = path.last == "profiles" ? "eq" : (path.last == "keepAlive" ? "keepAwakeDevice" : "knownNames")
            for uid in keys(a, b) {
                let name = audioName(uid)
                add(.audio, (path + [uid]).map(Step.key), "\(name) · \(label)", a?[uid], b?[uid], device: "audio:" + uid, kind: kind)
            }
        }
        for key in keys(left?["eq"], right?["eq"]) where key != "profiles" {
            let a = left?["eq"]?[key], b = right?["eq"]?[key]
            let uid = key == "targetUID" ? b?.string : nil
            add(.audio, [.key("eq"), .key(key)], key == "dynamics" ? "Equalizer · Dynamics" : "System sound · \(Self.title(key))", a, b,
                device: uid.map { "audio:" + $0 }, kind: key)
        }
        for key in keys(left, right) where !["eq", "keepAlive", "knownNames"].contains(key) {
            let uid = key == "mic" ? right?[key]?["sourceUID"]?.string : nil
            add(.audio, [.key(key)], Self.title(key), left?[key], right?[key], device: uid.map { "audio:" + $0 }, kind: key)
        }
    }

    private mutating func compareDisplays(_ component: WhopperBackup.Component, path: [Step], _ a: JSONValue?, _ b: JSONValue?, match: [String]) {
        Self.compareItems(a, b, match: match) { id, old, new in
            let item = new ?? old
            let name = Self.name(item?["name"]) ?? Self.name(item?["identity"]?["productName"]) ?? "Display settings"
            let identity = item?["identity"]
            let vendor = identity?["vendor"]?.integer ?? 0
            let model = identity?["model"]?.integer ?? 0
            let serial = identity?["alphaSerial"]?.string ?? String(identity?["serial"]?.integer ?? 0)
            add(component, path + [.item(id, match: match)], "\(component.restoreTitle) · \(name)", old, new,
                device: "display:\(vendor):\(model):\(serial)")
        }
    }

    private mutating func compareSelections(_ left: JSONValue?, _ right: JSONValue?) {
        // Codable dictionaries with structured keys are alternating key/value arrays.
        let pair = ["location"]
        func entries(_ value: JSONValue?) -> JSONValue {
            let array = value?.array ?? []
            return .array(stride(from: 0, to: max(0, array.count - 1), by: 2).map {
                .object(["location": array[$0], "selection": array[$0 + 1]])
            })
        }
        let a = entries(left?["selections"]), b = entries(right?["selections"])
        let path: [Step] = [.key("catalog"), .key("selections")]
        documents[.presets] = Self.replacing(documents[.presets], at: ArraySlice(path), with: a)
        Self.compareItems(a, b, match: pair) { id, old, new in
            let location = (new ?? old)?["location"]
            let title = location?["control"]?.string.map(Self.title) ?? "Preset"
            let device = location?["device"]?.string
            let control = location?["control"]?.string ?? ""
            let names = (Self.selectionName(old, catalog: left, control: control),
                         Self.selectionName(new, catalog: right, control: control))
            add(.presets, path + [.item(id, match: pair)], "\(title) · Preset in use", old, new,
                device: device.map { "audio:" + $0 }, kind: "presetSelection", names: names)
        }
    }

    private func keys(_ a: JSONValue?, _ b: JSONValue?) -> [String] {
        Set((a?.object ?? [:]).keys).union((b?.object ?? [:]).keys).sorted()
    }

    private static func compareItems(_ a: JSONValue?, _ b: JSONValue?,
                              match: [String], compare: (String, JSONValue?, JSONValue?) -> Void) {
        func lookup(_ value: JSONValue?) -> [String: JSONValue] {
            (value?.array ?? []).reduce(into: [:]) { $0[Self.identity($1, match: match)] = $1 }
        }
        let left = lookup(a), right = lookup(b)
        let incoming = (b?.array ?? []).map { identity($0, match: match) }
        for id in left.keys.sorted() where right[id] == nil { compare(id, left[id], nil) }
        for id in incoming { compare(id, left[id], right[id]) }
    }

    @discardableResult
    private mutating func add(_ component: WhopperBackup.Component, _ path: [Step], _ title: String,
                              _ a: JSONValue?, _ b: JSONValue?, device: String? = nil, kind: String? = nil,
                              names: (String, String)? = nil, preset: Bool = false,
                              replacement: JSONValue?? = nil) -> Int? {
        let old = preset && a != nil ? Self.presetContents(a) : Self.payload(a, kind)
        let new = preset && b != nil ? Self.presetContents(b) : Self.payload(b, kind)
        guard Self.normalized(old, key: kind) != Self.normalized(new, key: kind) else { return nil }
        let values = names ?? words(old, new, kind: kind)
        let subject = kind.map(Self.title).flatMap { $0 == "Settings" ? nil : $0 }
        let fallback = subject.map { "Different \($0.lowercased()) settings" } ?? "Different settings"
        let summary = values.flatMap { $0.0 == $0.1 ? nil : $0 } ?? (fallback, "As saved at this point")
        let id = patches.count
        lines.append(Line(id: id, title: title, now: summary.0, after: summary.1, device: device))
        patches.append(Patch(component: component, path: path, value: replacement ?? b, lineID: id))
        return id
    }

    private static func identity(_ value: JSONValue, match: [String]) -> String {
        String(decoding: JSONValue.array(match.map { value[$0] ?? .null }).encoded(), as: UTF8.self)
    }

    private static func replacing(_ root: JSONValue?, at path: ArraySlice<Step>, with value: JSONValue?) -> JSONValue? {
        guard let step = path.first else { return value }
        switch step {
        case .key(let key):
            var object = root?.object ?? [:]
            object[key] = replacing(object[key], at: path.dropFirst(), with: value)
            return .object(object)
        case .item(let id, let match):
            var array = root?.array ?? []
            if let index = array.firstIndex(where: { identity($0, match: match) == id }) {
                if let item = replacing(array[index], at: path.dropFirst(), with: value) { array[index] = item }
                else { array.remove(at: index) }
            } else if let item = replacing(nil, at: path.dropFirst(), with: value) {
                array.append(item)
            }
            return .array(array)
        }
    }

    private static func sameOrder(_ left: JSONValue?, _ right: JSONValue?) -> Bool {
        let a = left?.array?.compactMap { $0["id"]?.string } ?? []
        let b = right?.array?.compactMap { $0["id"]?.string } ?? []
        return a.filter(Set(b).contains) == b.filter(Set(a).contains) &&
            Array(b.suffix(from: b.firstIndex(where: { !a.contains($0) }) ?? b.endIndex)).allSatisfy { !a.contains($0) }
    }

}

private extension BackupComparison {
    mutating func compareRecipes(_ left: JSONValue?, _ right: JSONValue?) {
        let component = WhopperBackup.Component.recipes
        let leftActive = left?["activeID"], rightActive = right?["activeID"]
        let activeFields = ["activeID", "appliedSections", "changedAt", "stove"]
        let editFields = ["changedAt", "stove"]
        let history = ["previous", "updatedAt", "createdAt", "authorsOriginal"]
        let details = ["name", "symbol", "devices", "autoApply", "inputSourceID", "inputSourceName", "skippedLines"]
        var addedActive = false
        var removedActive = false

        Self.compareItems(left?["recipes"], right?["recipes"], match: ["id"]) { id, old, new in
            let name = Self.name(new?["name"]) ?? Self.name(old?["name"]) ?? "Recipe"
            let path: [Step] = [.key("recipes"), .item(id, match: ["id"])]
            guard let old, let new else {
                let removing = new == nil && old?["id"] == leftActive && leftActive != nil
                let adding = old == nil && new?["id"] == rightActive && rightActive != nil
                let words = removing ? ("In use", "Removed") : (adding ? ("Missing", "Added and made active") : nil)
                guard let owner = add(component, path, name, old, new, names: words) else { return }
                recipeMembershipLines[id] = owner
                if removing || adding {
                    activeRecipeLine = owner
                    removedActive = removedActive || removing
                    addedActive = addedActive || adding
                    for field in activeFields {
                        let value = adding ? right?[field] : (field == "appliedSections" ? .object([:]) : nil)
                        appendRecipePatch([.key(field)], value, owner: owner)
                    }
                }
                return
            }

            var partOwners: [String: Int] = [:]
            var owner: Int?
            for key in keys(old["sections"], new["sections"]) {
                if let line = add(component, path + [.key("sections"), .key(key)], "\(name) · \(Self.title(key))",
                                  old["sections"]?[key], new["sections"]?[key], kind: key) {
                    partOwners[key] = line
                    owner = owner ?? line
                    for field in history {
                        appendRecipePatch(path + [.key(field)], new[field], owner: line)
                    }
                }
            }
            let a = old.selecting(details), b = new.selecting(details)
            if Self.normalized(a) != Self.normalized(b) {
                let line = patches.count
                let description = words(a, b, kind: "recipeDetails") ?? ("Different recipe settings", "As saved at this point")
                lines.append(Line(id: line, title: "\(name) · Recipe details", now: description.0, after: description.1, device: nil))
                for field in details + history {
                    appendRecipePatch(path + [.key(field)], new[field], owner: line)
                }
                owner = owner ?? line
            }
            if leftActive == rightActive, new["id"] == rightActive, let owner {
                activeRecipeLine = owner
                for field in editFields {
                    appendRecipePatch([.key(field)], right?[field], owner: owner)
                }
                for key in keys(left?["appliedSections"], right?["appliedSections"]) {
                    appendRecipePatch([.key("appliedSections"), .key(key)], right?["appliedSections"]?[key],
                                      owner: partOwners[key] ?? owner)
                }
            }
        }

        if leftActive != rightActive && !addedActive && !(removedActive && rightActive == nil) {
            let names = (Self.activeName(left), Self.activeName(right))
            if let owner = add(component, [.key("activeID")], "Active recipe", leftActive, rightActive, names: names) {
                activeRecipeLine = owner
                for field in activeFields.dropFirst() {
                    appendRecipePatch([.key(field)], right?[field], owner: owner)
                }
            }
        }
    }

    private mutating func appendRecipePatch(_ path: [Step], _ value: JSONValue?, owner: Int) {
        patches.append(Patch(component: .recipes, path: path, value: value, lineID: owner))
    }

    mutating func rememberAudioNames(_ value: JSONValue?) {
        for (id, value) in value?["knownNames"]?.object ?? [:] {
            deviceNames[id] = Self.name(value) ?? deviceNames[id]
        }
    }

    func audioName(_ id: String) -> String {
        deviceNames[id] ?? "an audio device"
    }

    static func activeName(_ file: JSONValue?) -> String {
        guard let id = file?["activeID"] else { return "No active recipe" }
        return name(file?["recipes"]?.array?.first { $0["id"] == id }?["name"]) ?? "Active recipe"
    }

    static func name(_ value: JSONValue?) -> String? {
        guard let value = value?.string, !value.isEmpty,
              value.range(of: #"(?i)[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}|(?:[a-f0-9]{2}[:-]){5}[a-f0-9]{2}|AppleUSBAudioEngine|[a-z0-9+/_-]{32,}={0,2}|\d{4}-\d\d-\d\dT\d\d:\d\d"#,
                          options: .regularExpression) == nil else { return nil }
        return value
    }

    static func title(_ key: String) -> String {
        let labels = [
            "audio": "Audio", "audio.eq": "System sound", "audio.outputfx": "System effects",
            "audio.mic": "Microphone", "audio.mix": "App mixer", "audio.routing": "Input and keep-awake",
            "eq": "Equalizer", "profiles": "Equalizer", "windows": "Windows", "input": "Remapping",
            "clipboard": "Clipboard", "display": "Display", "mic": "Microphone", "mix": "App mixer",
            "inputPin": "Preferred microphones", "gap": "Gap", "targetUID": "Output device",
            "defaultProfile": "Default equalizer", "features": "Installed features", "permissionVerified": "Permission checked",
            "keepAlive": "Keep audio awake", "enabled": "Enabled", "dynamics": "Dynamics", "plugins": "Effect plug-ins",
            "drawerActions": "Drawer buttons", "disabled": "Disabled shortcuts", "custom": "Shortcuts",
            "shortcutsEnabled": "Keyboard shortcuts", "snapByDrag": "Snap by dragging", "cycleHalves": "Cycle window sizes",
            "rules": "Rules", "rule": "Rule", "hidMappings": "Key mappings", "invertMouseWheel": "Reverse mouse scrolling",
            "recipeDetails": "Recipe", "presetSelection": "Preset selection", "keepAwakeDevice": "Keep audio awake"
        ]
        return labels[key] ?? "Settings"
    }

    static func factoryName(_ id: String) -> String? {
        // The built-in EQ presets use their display name as their identifier.
        ["Flat", "Bass boost", "Treble boost", "Vocal", "Loudness", "Small speakers"].first { $0 == id }
    }

    static func selectionName(_ entry: JSONValue?, catalog: JSONValue?, control: String) -> String {
        guard let selection = entry?["selection"] else { return "No preset selected" }
        if let id = selection["personal"]?["_0"] {
            return name(catalog?["yours"]?[control]?.array?.first { $0["id"] == id }?["name"]) ?? "Personal preset"
        }
        if let id = selection["factory"]?["_0"]?.string {
            return name(catalog?["overrides"]?[control]?[id]?["name"]) ?? factoryName(id) ?? "Built-in preset"
        }
        return "Selected preset"
    }

    static func payload(_ value: JSONValue?, _ kind: String?) -> JSONValue? {
        guard let kind, ["audio", "windows", "input", "clipboard", "display", "features"].contains(kind) else { return value }
        return unpack(value)
    }

    static func unpack(_ value: JSONValue?) -> JSONValue? {
        guard let string = value?.string, let data = Data(base64Encoded: string) else { return value }
        return JSONValue.parse(data) ?? value
    }

    static func presetContents(_ value: JSONValue?) -> JSONValue {
        var fields = value?.object ?? [:]
        fields["date"] = nil
        fields["data"] = unpack(fields["data"])
        return .object(fields)
    }

    static let unordered: Set<String> = ["drawerActions", "disabled", "devices", "layouts", "keyboardTypes",
                                         "hidMappings", "bundleIDs", "excludedBundleIDs", "bands"]

    static func normalized(_ value: JSONValue?, key: String? = nil) -> JSONValue? {
        switch value {
        case .number(let number):
            let scale: Double = key == "volume" ? 1_000 : 10
            return .number((number * scale).rounded() / scale)
        case .array(let values):
            let items = values.compactMap { normalized($0) }
            guard let key, unordered.contains(key) else { return .array(items) }
            let sorted = items.map { ($0, $0.encoded()) }.sorted { $0.1.lexicographicallyPrecedes($1.1) }
            return .array(sorted.map(\.0))
        case .object(let fields):
            var result = fields.reduce(into: [String: JSONValue]()) { $0[$1.key] = normalized($1.value, key: $1.key) }
            if key == "windows", result["drawerActions"] == nil {
                result["drawerActions"] = normalized(windowValue(nil, "drawerActions"), key: "drawerActions")
            }
            return .object(result)
        default: return value
        }
    }

    static func windowValue(_ value: JSONValue?, _ key: String) -> JSONValue? {
        if key == "drawerActions", value == nil || value == .null {
            return .strings(["leftHalf", "rightHalf", "firstThird", "centerThird", "lastThird", "center", "nextDisplay", "restore"])
        }
        return value
    }
}

private extension JSONValue {
    func selecting(_ fields: [String]) -> JSONValue {
        .object(Dictionary(uniqueKeysWithValues: fields.compactMap { key in self[key].map { (key, $0) } }))
    }
}

private extension BackupComparison {
    func words(_ a: JSONValue?, _ b: JSONValue?, kind: String?) -> (String, String)? {
        let details = settingChanges(a, b, key: kind)
        if !details.isEmpty {
            return (details.map(\.0).joined(separator: ", "), details.map(\.1).joined(separator: ", "))
        }
        if a == nil { return ("Missing", "Added") }
        if b == nil { return ("Exists", "Removed") }
        return nil
    }

    func settingChanges(_ a: JSONValue?, _ b: JSONValue?, key: String?, context: String? = nil) -> [(String, String)] {
        guard a != b, Self.normalized(a, key: key) != Self.normalized(b, key: key) else { return [] }
        let key = key ?? ""
        let label = Self.title(key)
        let booleans = [
            "enabled": context ?? "Enabled", "hidden": "Hidden", "limiterEnabled": "Limiter",
            "highPassEnabled": "High-pass filter", "autoApply": "Apply automatically", "muted": "Muted",
            "permissionVerified": label, "cycleHalves": label, "snapByDrag": label,
            "shortcutsEnabled": label, "invertMouseWheel": label, "allowExtraModifiers": "Allow extra modifiers"
        ]
        if let name = booleans[key], a?.bool != nil || b?.bool != nil {
            func state(_ value: JSONValue?) -> String { value?.bool.map { $0 ? "On" : "Off" } ?? "None" }
            // Standalone toggles already have a label in their row title.
            if context == nil, ["enabled", "shortcutsEnabled", "snapByDrag", "cycleHalves", "invertMouseWheel"].contains(key) {
                return [(state(a), state(b))]
            }
            return [( "\(name) \(state(a))", "\(name) \(state(b))" )]
        }

        let numbers: [String: (String, String)] = [
            "gap": ("Gap", "pt"), "makeupDB": ("Compressor make-up", "dB"),
            "preampDB": ("Preamp", "dB"), "gainDB": ("Gain", "dB"),
            "thresholdDB": ("\(context ?? "Level") threshold", "dB"),
            "attackMs": ("\(context ?? "Effect") attack", "ms"), "releaseMs": ("\(context ?? "Effect") release", "ms"),
            "ratio": ("Compressor ratio", ":1"), "ceilingDB": ("Limiter ceiling", "dB"),
            "limiterReleaseMs": ("Limiter release", "ms"), "highPassHz": ("High-pass filter", "Hz"),
            "levelDB": ("Tone level", "dB"), "frequencyHz": ("Tone frequency", "Hz"),
            "pulseEverySeconds": ("Pulse interval", "s"), "burstSeconds": ("Burst duration", "s"),
            "holdMs": ("Hold duration", "ms")
        ]
        if let (name, unit) = numbers[key], a?.number != nil || b?.number != nil {
            func display(_ value: JSONValue?) -> String {
                value?.number.map { "\(Self.number($0, signed: key == "makeupDB" || key == "gainDB" || key == "preampDB")) \(unit)" } ?? "None"
            }
            return [("\(name) \(display(a))", "\(name) \(display(b))")]
        }

        switch key {
        case "sourceUID", "targetUID":
            let automatic = key == "targetUID" ? "System output" : "No microphone selected"
            let old = a?.string.map(audioName) ?? automatic, new = b?.string.map(audioName) ?? automatic
            return old == new ? [] : [(old, new)]
        case "preferredUIDs":
            return Self.changedNames(a?.array?.compactMap { $0.string.map(audioName) } ?? [],
                                     b?.array?.compactMap { $0.string.map(audioName) } ?? [])
        case "knownNames", "name", "inputSourceName":
            return Self.changedNames(Self.name(a).map { [$0] } ?? [], Self.name(b).map { [$0] } ?? [])
        case "devices":
            let old = a?.array?.compactMap { Self.name($0["name"]) }.sorted() ?? []
            let new = b?.array?.compactMap { Self.name($0["name"]) }.sorted() ?? []
            // The same names can stand for a different connection of the same gear; two identical lists say nothing.
            if old == new { return [("Gear connections as they are now", "As saved at this point")] }
            return Self.changedNames(old, new)
        case "drawerActions", "disabled":
            let old = Set(a?.array?.compactMap(\.string) ?? []), new = Set(b?.array?.compactMap(\.string) ?? [])
            return Self.changedNames(old.subtracting(new).sorted().compactMap(Self.windowActionName),
                                     new.subtracting(old).sorted().compactMap(Self.windowActionName))
        case "rules":
            return ruleChanges(a, b)
        case "bands":
            return Self.bandChanges(a, b)
        case "profiles", "keepAlive":
            let changes = keys(a, b).flatMap { id -> [(String, String)] in
                let name = audioName(id)
                return (words(a?[id], b?[id], kind: key == "profiles" ? "eq" : "keepAwakeDevice")).map {
                    [("\(name) · \($0.0)", "\(name) · \($0.1)")]
                } ?? []
            }
            return changes
        case "mix", "audio.mix":
            return keys(a, b).flatMap { id -> [(String, String)] in
                let name = Self.name(b?[id]?["name"]) ?? Self.name(a?[id]?["name"]) ?? "An app"
                func level(_ value: JSONValue?) -> String {
                    if value?["muted"]?.bool == true { return "Muted" }
                    return "\(Self.number((value?["volume"]?.number ?? 1) * 100))%"
                }
                let old = level(a?[id]), new = level(b?[id])
                return old == new ? [] : [("\(name) \(old)", "\(name) \(new)")]
            }
        default: break
        }

        guard a?.object != nil, b?.object != nil else { return [] }
        let containers = [
            "eq": "Equalizer", "dynamics": "Dynamics", "compressor": "Compressor", "gate": "Noise gate",
            "profile": "Equalizer", "defaultProfile": "Equalizer", "mic": "Microphone",
            "inputPin": "Preferred microphones", "keepAwakeDevice": "Keep audio awake"
        ]
        let prefix = containers[key] ?? context
        return keys(a, b).flatMap { field -> [(String, String)] in
            // Only named fields contribute text. Unknown fields remain eligible for the fallback.
            settingChanges(a?[field], b?[field], key: field, context: prefix)
        }
    }

    func ruleChanges(_ a: JSONValue?, _ b: JSONValue?) -> [(String, String)] {
        var changes: [(String, String)] = []
        Self.compareItems(a, b, match: ["id"]) { _, old, new in
            let name = Self.name((new ?? old)?["name"]) ?? "Unnamed rule"
            let details = settingChanges(old, new, key: "rule")
            if !details.isEmpty {
                changes += details.map { ("\(name) · \($0.0)", "\(name) · \($0.1)") }
            } else if old == nil { changes.append(("Missing", "\(name) added")) }
            else if new == nil { changes.append(("\(name) in use", "Removed")) }
            else if Self.normalized(old) != Self.normalized(new) {
                changes.append(("\(name) · Different settings", "\(name) · As saved at this point"))
            }
        }
        if !changes.isEmpty { return changes }
        return Self.changedNames(a?.array?.map { Self.name($0["name"]) ?? "Unnamed rule" } ?? [],
                                 b?.array?.map { Self.name($0["name"]) ?? "Unnamed rule" } ?? [])
    }

    static func changedNames(_ a: [String], _ b: [String]) -> [(String, String)] {
        guard a != b else { return [] }
        return [(a.isEmpty ? "None" : a.joined(separator: ", "), b.isEmpty ? "None" : b.joined(separator: ", "))]
    }

    static func windowActionName(_ value: String) -> String? {
        let keys = ["leftHalf", "rightHalf", "topHalf", "bottomHalf", "topLeft", "topRight", "bottomLeft", "bottomRight",
                    "firstThird", "centerThird", "lastThird", "firstTwoThirds", "lastTwoThirds", "maximize", "maximizeHeight",
                    "center", "larger", "smaller", "nextDisplay", "previousDisplay", "restore"]
        guard keys.contains(value) else { return nil }
        let words = value.replacingOccurrences(of: "([A-Z])", with: " $1", options: .regularExpression).lowercased()
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    static func number(_ value: Double, signed: Bool = false) -> String {
        let rounded = (value * 10).rounded() / 10
        let text = (rounded == 0 ? 0 : rounded).formatted(.number.grouping(.never).precision(.fractionLength(0...1)))
        return signed && rounded > 0 ? "+" + text : text
    }

    static func bandChanges(_ a: JSONValue?, _ b: JSONValue?) -> [(String, String)] {
        let old = a?.array ?? [], new = b?.array ?? []
        let frequencies = Set((old + new).compactMap { normalized($0["freq"])?.number }).sorted()
        var changes: [(String, String)] = []
        for frequency in frequencies {
            let lhs = old.filter { normalized($0["freq"])?.number == frequency }
            let rhs = new.filter { normalized($0["freq"])?.number == frequency }
            for index in 0..<max(lhs.count, rhs.count) {
                let left = index < lhs.count ? lhs[index] : nil
                let right = index < rhs.count ? rhs[index] : nil
                guard normalized(left) != normalized(right) else { continue }
                let label = "\(number(frequency)) Hz"
                func gain(_ value: JSONValue?) -> String {
                    value?["gainDB"]?.number.map { "\(number($0, signed: true)) dB" } ?? "None"
                }
                let oldGain = gain(left), newGain = gain(right)
                if oldGain != newGain {
                    changes.append(("\(label) \(oldGain)", "\(label) \(newGain)"))
                } else {
                    let filters = ["peak": "Peak", "lowShelf": "Low shelf", "highShelf": "High shelf",
                                   "lowPass": "Low-pass", "highPass": "High-pass"]
                    func shape(_ value: JSONValue?) -> String {
                        let name = value?["kind"]?.string.flatMap { filters[$0] } ?? "Filter"
                        let width = value?["q"]?.number.map { " · Q \(number($0))" } ?? ""
                        return "\(label) · \(name)\(width)"
                    }
                    let oldShape = shape(left), newShape = shape(right)
                    changes.append(oldShape == newShape
                        ? ("\(label) · Different filter", "\(label) · Saved filter")
                        : (oldShape, newShape))
                }
            }
        }
        guard changes.count > 3 else { return changes }
        let more = "and \(changes.count - 3) more " + (changes.count == 4 ? "band" : "bands")
        let first = Array(changes.prefix(3))
        return [ (first.map(\.0).joined(separator: ", ") + " " + more,
                  first.map(\.1).joined(separator: ", ") + " " + more) ]
    }
}
