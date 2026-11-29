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

    public init(current: WhopperBackup, target: WhopperBackup, defaults: [WhopperBackup.Component: Data] = [:]) throws {
        self.current = current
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
            let activeFields = ["activeID", "appliedSections", "changedAt", "stove"]
            let leftActive = left?["activeID"], rightActive = right?["activeID"]
            var addedActive = false
            Self.compareItems(left?["recipes"], right?["recipes"], match: ["id"]) { id, a, b in
                let name = b?["name"]?.string ?? a?["name"]?.string ?? "Recipe"
                let path: [Step] = [.key("recipes"), .item(id, match: ["id"])]
                guard let a, let b else {
                    let removingActive = b == nil && leftActive != nil && a?["id"] == leftActive
                    let addingActive = a == nil && rightActive != nil && b?["id"] == rightActive
                    let lineID = patches.count
                    let after = removingActive ? "Removed · No active recipe" : (addingActive ? "Added and made active" : nil)
                    add(component, path, name, a, b, after: after)
                    if removingActive {
                        for field in activeFields {
                            patches.append(Patch(component: component, path: [.key(field)],
                                                 value: field == "appliedSections" ? .object([:]) : nil, lineID: lineID))
                        }
                    }
                    if addingActive {
                        addedActive = true
                        for field in activeFields {
                            patches.append(Patch(component: component, path: [.key(field)], value: right?[field], lineID: lineID))
                        }
                    }
                    return
                }
                for key in keys(a["sections"], b["sections"]) {
                    add(component, path + [.key("sections"), .key(key)],
                        "\(name) · \(Self.title(key))", a["sections"]?[key], b["sections"]?[key])
                }
                let information = ["name", "symbol", "devices", "autoApply", "inputSourceID", "inputSourceName", "authorsOriginal", "skippedLines"]
                let history = ["previous", "updatedAt", "createdAt"]
                addFields(component, path, "\(name) · Recipe details", a, b, information)
                addFields(component, path, "\(name) · Saved versions", a, b, history)
            }
            let removedActive = leftActive != nil && !(right?["recipes"]?.array ?? []).contains { $0["id"] == leftActive }
            if !addedActive && !(removedActive && rightActive == nil) {
                let names = leftActive == rightActive ? nil : (Self.activeName(left), Self.activeName(right))
                addFields(component, [], "Active recipe and saved edit state", left, right, activeFields, names: names)
            }
        case .presets:
            let a = left?["catalog"], b = right?["catalog"]
            for control in keys(a?["yours"], b?["yours"]) {
                let path: [Step] = [.key("catalog"), .key("yours"), .key(control)]
                Self.compareItems(a?["yours"]?[control], b?["yours"]?[control], match: ["id"]) { id, old, new in
                    let name = new?["name"]?.string ?? old?["name"]?.string ?? "Preset"
                    add(component, path + [.item(id, match: ["id"])], "Preset “\(name)” · \(Self.title(control))", old, new)
                }
            }
            for control in keys(a?["overrides"], b?["overrides"]) {
                for id in keys(a?["overrides"]?[control], b?["overrides"]?[control]) {
                    add(component, [.key("catalog"), .key("overrides"), .key(control), .key(id)],
                        "Built-in preset · \(Self.title(id))", a?["overrides"]?[control]?[id], b?["overrides"]?[control]?[id])
                }
            }
            compareSelections(a?["selections"], b?["selections"])
            add(component, [.key("pending")], "Preset edit in progress", left?["pending"], right?["pending"])
        case .audio:
            compareAudio(left, right)
        case .windows:
            for key in keys(left, right) {
                add(component, [.key(key)], "Windows · \(Self.title(key))", left?[key], right?[key])
            }
        case .input:
            for key in keys(left, right) {
                if key == "rules", Self.sameOrder(left?[key], right?[key]) {
                    Self.compareItems(left?[key], right?[key], match: ["id"]) { id, old, new in
                        let rule = new ?? old
                        add(component, [.key(key), .item(id, match: ["id"])],
                            "Remapping · \(rule?["name"]?.string ?? "Rule")", old, new)
                    }
                } else {
                    add(component, [.key(key)], "Remapping · \(Self.title(key))", left?[key], right?[key])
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
            add(component, [], component.restoreTitle, left, right)
        case .saveDraft:
            add(component, [], component.restoreTitle, left, right)
        }
    }

    private mutating func compareAudio(_ left: JSONValue?, _ right: JSONValue?) {
        for (path, label) in [(["eq", "profiles"], "Equalizer"), (["keepAlive"], "Keep audio awake"), (["knownNames"], "Device name")] {
            let a = path.reduce(left) { $0?[$1] }, b = path.reduce(right) { $0?[$1] }
            for uid in keys(a, b) {
                let name = right?["knownNames"]?[uid]?.string ?? left?["knownNames"]?[uid]?.string ?? uid
                add(.audio, (path + [uid]).map(Step.key), "\(name) · \(label)", a?[uid], b?[uid], device: "audio:" + uid)
            }
        }
        for key in keys(left?["eq"], right?["eq"]) where key != "profiles" {
            let a = left?["eq"]?[key], b = right?["eq"]?[key]
            let uid = key == "targetUID" ? b?.string : nil
            add(.audio, [.key("eq"), .key(key)], "Equalizer · \(Self.title(key))", a, b,
                device: uid.map { "audio:" + $0 })
        }
        for key in keys(left, right) where !["eq", "keepAlive", "knownNames"].contains(key) {
            let uid = key == "mic" ? right?[key]?["sourceUID"]?.string : nil
            add(.audio, [.key(key)], Self.title(key), left?[key], right?[key], device: uid.map { "audio:" + $0 })
        }
    }

    private mutating func compareDisplays(_ component: WhopperBackup.Component, path: [Step], _ a: JSONValue?, _ b: JSONValue?, match: [String]) {
        Self.compareItems(a, b, match: match) { id, old, new in
            let item = new ?? old
            let name = item?["name"]?.string ?? "Display settings"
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
        let a = entries(left), b = entries(right)
        let path: [Step] = [.key("catalog"), .key("selections")]
        documents[.presets] = Self.replacing(documents[.presets], at: ArraySlice(path), with: a)
        Self.compareItems(a, b, match: pair) { id, old, new in
            let location = (new ?? old)?["location"]
            let title = location?["control"]?.string.map(Self.title) ?? "Preset"
            let device = location?["device"]?.string
            add(.presets, path + [.item(id, match: pair)], "\(title) · Preset in use", old, new,
                device: device.map { "audio:" + $0 })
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

    private mutating func addFields(_ component: WhopperBackup.Component, _ path: [Step], _ title: String,
                                    _ a: JSONValue?, _ b: JSONValue?, _ fields: [String], names: (String, String)? = nil) {
        let start = patches.count
        let before = JSONValue.object(Dictionary(uniqueKeysWithValues: fields.compactMap { key in a?[key].map { (key, $0) } }))
        let after = JSONValue.object(Dictionary(uniqueKeysWithValues: fields.compactMap { key in b?[key].map { (key, $0) } }))
        guard before != after else { return }
        lines.append(Line(id: start, title: title, now: names?.0 ?? Self.describe(before), after: names?.1 ?? Self.describe(after), device: nil))
        for field in fields {
            patches.append(Patch(component: component, path: path + [.key(field)], value: b?[field], lineID: start))
        }
    }

    private mutating func add(_ component: WhopperBackup.Component, _ path: [Step], _ title: String,
                              _ a: JSONValue?, _ b: JSONValue?, device: String? = nil, after: String? = nil) {
        guard a != b else { return }
        let id = patches.count
        if let a, let b, let values = Self.changedValues(a, b) {
            lines.append(Line(id: id, title: title, now: values.0, after: values.1, device: device))
            patches.append(Patch(component: component, path: path, value: b, lineID: id))
            return
        }
        let now = a == nil ? "Missing" : (b == nil ? "Exists" : Self.describe(a))
        let result = after ?? (b == nil ? "Removed" : (a == nil ? "Added · \(Self.describe(b))" : Self.describe(b)))
        lines.append(Line(id: id, title: title, now: now, after: result, device: device))
        patches.append(Patch(component: component, path: path, value: b, lineID: id))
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

    private static func activeName(_ file: JSONValue?) -> String {
        guard let id = file?["activeID"] else { return "No active recipe" }
        return file?["recipes"]?.array?.first { $0["id"] == id }?["name"]?.string ?? "Active recipe"
    }

    private static func title(_ key: String) -> String {
        let labels = ["audio": "Audio", "eq": "Equalizer", "windows": "Windows", "input": "Remapping",
                      "clipboard": "Clipboard", "display": "Display", "mic": "Microphone", "mix": "App mixer",
                      "inputPin": "Preferred microphones", "gap": "Gap", "targetUID": "Output device",
                      "defaultProfile": "Default profile", "features": "Features", "permissionVerified": "Permission checked"]
        return labels[key] ?? key.replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression)
            .replacingOccurrences(of: ".", with: " · ").capitalized
    }

    private static func changedValues(_ left: JSONValue, _ right: JSONValue) -> (String, String)? {
        func unpack(_ value: JSONValue) -> JSONValue {
            guard let string = value.string, let data = Data(base64Encoded: string) else { return value }
            return JSONValue.parse(data) ?? value
        }
        guard let a = unpack(left).object, let b = unpack(right).object else { return nil }
        if let old = a["bands"]?.array, let new = b["bands"]?.array,
           let pair = zip(old, new).first(where: { $0 != $1 }),
           let frequency = pair.0["freq"]?.number, pair.1["freq"]?.number == frequency,
           let oldGain = pair.0["gainDB"]?.number, let newGain = pair.1["gainDB"]?.number, oldGain != newGain {
            let label = "\(frequency.formatted()) Hz"
            return ("\(label) \(oldGain.formatted()) dB", "\(label) \(newGain.formatted()) dB")
        }
        let keys = Set(a.keys).union(b.keys).filter { a[$0] != b[$0] }.sorted()
        guard !keys.isEmpty else { return nil }
        if keys == ["data"], let old = a["data"], let new = b["data"], let nested = changedValues(old, new) { return nested }
        if keys == ["gap"], let old = a["gap"]?.number, let new = b["gap"]?.number {
            return ("Gap \(old.formatted()) pt", "Gap \(new.formatted()) pt")
        }
        func detail(_ fields: [String: JSONValue]) -> String {
            keys.prefix(3).map { "\(title($0)) \(describe(fields[$0]))" }.joined(separator: ", ") + (keys.count > 3 ? " and more" : "")
        }
        let old = detail(a), new = detail(b)
        return old == new ? ("Current settings", "Earlier settings") : (old, new)
    }

    private static func describe(_ value: JSONValue?) -> String {
        switch value {
        case .none, .some(.null): return "None"
        case .bool(let enabled): return enabled ? "On" : "Off"
        case .string(let text):
            if let data = Data(base64Encoded: text), let decoded = JSONValue.parse(data) { return describe(decoded) }
            return text
        case .number(let number): return number.formatted()
        case .array(let values): return values.isEmpty ? "None" : values.prefix(3).map { describe($0) }.joined(separator: ", ") + (values.count > 3 ? " and more" : "")
        case .object(let values):
            if let gap = values["gap"]?.number { return "Gap \(gap.formatted()) pt" }
            if let name = values["name"]?.string { return name }
            let keys = values.keys.sorted()
            return keys.isEmpty ? "Default settings" : keys.prefix(3).map { "\(title($0)) \(describe(values[$0]))" }.joined(separator: ", ") + (keys.count > 3 ? " and more" : "")
        }
    }
}
