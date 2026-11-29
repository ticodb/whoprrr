import Foundation
import WhopperKit

public struct InputEvent: Equatable, Sendable {
    public enum Kind: Equatable, Sendable { case down, up }
    public var kind: Kind
    public var trigger: Trigger
    /// Modifiers physically down, excluding the trigger key itself when it is a modifier.
    public var mods: Mods
    public var bundle: String?
    public var time: TimeInterval
    public var isRepeat: Bool
    /// Raw keyboard type of the keyboard that produced a key event (nil for mouse and Logitech events).
    public var keyboardType: Int?
    public var rawFlags: UInt64?
    public var layout: KeyboardLayout? { keyboardType.flatMap(KeyboardLayout.init(keyboardType:)) }
    public init(_ kind: Kind, _ trigger: Trigger, mods: Mods = [], bundle: String? = nil, time: TimeInterval = 0, isRepeat: Bool = false, keyboardType: Int? = nil, rawFlags: UInt64? = nil) {
        self.kind = kind; self.trigger = trigger; self.mods = mods; self.bundle = bundle; self.time = time; self.isRepeat = isRepeat
        self.keyboardType = keyboardType; self.rawFlags = rawFlags
    }
}

public enum Emit: Equatable, Sendable {
    case key(code: Int, down: Bool, flags: Mods, autorepeat: Bool)
    case modifier(Mods, down: Bool)
    case mouse(button: Int, down: Bool)
    case media(MediaKey, down: Bool)
    case command(String)
    case protectedCommand(String, original: InputEvent)
    case replayKey(InputEvent)
    case openApp(String)
    case openURL(String)
    case shell(String)
    case text(String)
}

/// What to do with the original event. `emits` are posted first, in order.
public struct Decision: Equatable, Sendable {
    public var emits: [Emit] = []
    public var swallow = false
    /// For events passed through: modifiers to add to their flags (virtual modifiers from a hold).
    public var addMods: Mods = []
    public static let pass = Decision()
    public var isPlainPass: Bool { emits.isEmpty && !swallow && addMods.isEmpty }
}

/// The remapping brain: pure state machine, no OS calls. Feed it events, post what it says.
/// Handles plain remaps, tap-vs-hold, hold-as-modifier, layers, per-app scopes and an emergency off switch.
public final class RemapEngine: @unchecked Sendable {
    private enum Held: Hashable {
        case key(code: Int, flags: Mods)
        case modifiers(Mods, shared: Bool)
        case layer(String, shared: Bool)
        case mouse(Int)
        case media(MediaKey)
        case text(String)
        case swallowOnly
    }
    private struct Pending {
        let rule: Rule
        let event: InputEvent
        let sharedPath: Bool
    }

    public typealias ActionAvailability = @Sendable (Output, InputEvent) -> Bool
    private static let essential = Set(SharedSetupTable.protectedKeys)
    private let actionAvailable: ActionAvailability

    private let lock = NSLock()
    private var rules: [Rule] = []
    private var held: [Trigger: Held] = [:]
    private var pending: [Trigger: Pending] = [:]
    private var protectedPass: Set<Trigger> = []
    public private(set) var panicked = false
    public var onPanicChange: (@Sendable (Bool) -> Void)?

    public init(rules: [Rule] = [], actionAvailable: @escaping ActionAvailability = { _, _ in true }) {
        self.actionAvailable = actionAvailable
        setRules(rules)
    }

    public func setRules(_ r: [Rule]) {
        lock.lock(); defer { lock.unlock() }
        rules = Self.rulesInMatchOrder(r)
    }

    private static func rulesInMatchOrder(_ rules: [Rule]) -> [Rule] {
        // More specific rules first: layer rules, then app-scoped ones, then global, each keeping the user's order.
        func rank(_ rule: Rule) -> Int { (rule.layer != nil ? 0 : 2) + (rule.scope.mode == .everywhere ? 1 : 0) }
        return rules.filter(\.enabled).enumerated().sorted {
            (rank($0.element), $0.offset) < (rank($1.element), $1.offset)
        }.map(\.element)
    }

    public var layers: Set<String> { lock.lock(); defer { lock.unlock() }; return activeLayers() }

    private func activeLayers(includeShared: Bool = true) -> Set<String> {
        Set(held.values.compactMap { value in
            if case .layer(let name, let shared) = value, includeShared || !shared { return name }
            return nil
        })
    }

    private func virtualMods(includeShared: Bool = true) -> Mods {
        held.values.reduce(into: Mods()) { mods, value in
            if case .modifiers(let added, let shared) = value, includeShared || !shared { mods.formUnion(added) }
        }
    }

    /// Earliest time a pending tap/hold needs a `tick`, so the runner can schedule a timer.
    public var nextDeadline: TimeInterval? {
        lock.lock(); defer { lock.unlock() }
        return pending.values.map { $0.event.time + Double($0.rule.holdMs) / 1000 }.min()
    }

    // MARK: Events

    public func handle(_ e: InputEvent) -> Decision {
        lock.lock(); defer { lock.unlock() }
        if let d = panicCheck(e) { return d }
        if panicked { return .pass }
        return e.kind == .down ? down(e) : up(e)
    }

    /// Resolves tap/hold timeouts. Call when `nextDeadline` passes.
    public func tick(now: TimeInterval, frontmostApp: String? = nil) -> [Emit] {
        lock.lock(); defer { lock.unlock() }
        var out: [Emit] = []
        for (t, p) in pending where now - p.event.time >= Double(p.rule.holdMs) / 1000 {
            out += resolveHold(t, p, frontmostApp: frontmostApp)
        }
        return out
    }

    /// Pauses or resumes every rule (the same as the emergency shortcut). Returns key-ups to post when pausing.
    public func setPaused(_ on: Bool) -> [Emit] {
        lock.lock(); defer { lock.unlock() }
        guard on != panicked else { return [] }
        panicked = on
        let out = on ? releaseAllLocked() : []
        onPanicChange?(on)
        return out
    }

    /// Releases everything held or pending (used when remapping stops) so no key or modifier stays stuck down.
    public func releaseAll() -> [Emit] {
        lock.lock(); defer { lock.unlock() }
        return releaseAllLocked()
    }

    private func panicCheck(_ e: InputEvent) -> Decision? {
        guard e.kind == .down, e.trigger == .key(53), e.mods.isSuperset(of: .main) else { return nil }
        guard !e.isRepeat else { return .pass }
        panicked.toggle()
        var d = Decision.pass
        if panicked { d.emits = releaseAllLocked() }
        onPanicChange?(panicked)
        return d
    }

    private func releaseAllLocked() -> [Emit] {
        var out: [Emit] = []
        for (_, h) in held { out += release(h) }
        for (trigger, press) in pending where press.sharedPath && Self.isEssential(trigger) {
            out += Self.replayDown(press.event)
        }
        held = [:]; pending = [:]; protectedPass = []
        return out
    }

    private func down(_ e: InputEvent) -> Decision {
        if e.isRepeat {
            if protectedPass.contains(e.trigger) { return .pass }
            if pending[e.trigger] != nil { return Decision(swallow: true) }
            if case .key(let code, let flags)? = held[e.trigger] {
                return Decision(emits: [.key(code: code, down: true, flags: flags, autorepeat: true)], swallow: true)
            }
            if case .text(let t)? = held[e.trigger] { return Decision(emits: [.text(t)], swallow: true) }
            if held[e.trigger] != nil { return Decision(swallow: true) }
            return Decision(addMods: virtualMods())
        }
        protectedPass.remove(e.trigger)
        // Any other key going down while a dual-role key is pending means that key was held.
        var pre: [Emit] = []
        for (t, p) in pending where t != e.trigger { pre += resolveHold(t, p, frontmostApp: e.bundle) }
        let virt = virtualMods()
        let eff = e.mods.union(virt)
        let layers = activeLayers()

        guard let rule = match(e, eff, layers: layers) else {
            return Decision(emits: pre, addMods: virt)
        }
        let sharedPath = rule.shared == true || {
            let localMods = e.mods.union(virtualMods(includeShared: false))
            let localLayers = activeLayers(includeShared: false)
            guard localMods != eff || localLayers != layers else { return false }
            return match(e, localMods, layers: localLayers)?.id != rule.id
        }()
        if sharedPath, Self.isEssential(e.trigger),
           !canProtectPress(rule, event: e, virtual: virt, layers: layers) {
            protectedPass.insert(e.trigger)
            return Decision(emits: pre)
        }
        if rule.hold != nil {
            pending[e.trigger] = Pending(rule: rule, event: e, sharedPath: sharedPath)
            return Decision(emits: pre, swallow: true)
        }
        var d = perform(rule.tap, for: e, rule: rule, mods: eff, sharedPath: sharedPath)
        d.emits = pre + d.emits
        return d
    }

    private func up(_ e: InputEvent) -> Decision {
        if protectedPass.remove(e.trigger) != nil { return .pass }
        if let p = pending.removeValue(forKey: e.trigger) {
            let eff = p.event.mods.union(virtualMods())
            if p.sharedPath, Self.isEssential(e.trigger), !canEmit(p.rule.tap, for: p.event) {
                return Decision(emits: Self.replayDown(p.event))
            }
            var out = perform(p.rule.tap, for: p.event, rule: p.rule, mods: eff, sharedPath: p.sharedPath).emits
            if let h = held.removeValue(forKey: e.trigger) { out += release(h) }
            return Decision(emits: out, swallow: true)
        }
        if let h = held.removeValue(forKey: e.trigger) {
            return Decision(emits: release(h), swallow: true)
        }
        return Decision(addMods: virtualMods())
    }

    // MARK: Matching

    private func match(_ e: InputEvent, _ eff: Mods, layers: Set<String>) -> Rule? {
        rules.first { Self.matches($0, e, eff, layers: layers) }
    }

    private static func matches(_ rule: Rule, _ event: InputEvent, _ mods: Mods, layers: Set<String>) -> Bool {
        guard rule.trigger == event.trigger, rule.scope.allows(event.bundle) else { return false }
        if let layer = rule.layer, !layers.contains(layer) { return false }
        if !rule.layouts.isEmpty { guard let layout = event.layout, rule.layouts.contains(layout) else { return false } }
        if !rule.keyboardTypes.isEmpty { guard let type = event.keyboardType, rule.keyboardTypes.contains(type) else { return false } }
        let have = mods.intersection(.main)
        return rule.allowExtraModifiers ? have.isSuperset(of: rule.requiredMods) : have == rule.requiredMods
    }

    /// Can the rule win matching in any app, modifier combination and keyboard layout it accepts?
    public static func canMatch(_ candidate: Rule, among rules: [Rule], availableLogitechControls: Set<Int>? = nil) -> Bool {
        let ordered = rulesInMatchOrder(rules)
        let byTrigger = Dictionary(grouping: ordered, by: \.trigger)
        let contenders = candidate.layer == nil ? byTrigger[candidate.trigger] ?? [] : ordered
        let apps = [nil] + Set(contenders.flatMap(\.scope.bundleIDs)).map(Optional.some)

        func canWin(_ rule: Rule, app: String?, layers: Set<String>) -> Bool {
            guard rule.scope.allows(app), let contenders = byTrigger[rule.trigger] else { return false }
            let types: [Int?]
            switch rule.trigger {
            case .logi(let control):
                if availableLogitechControls?.contains(control) == false { return false }
                types = [nil]
            case .mouse(let button):
                guard button >= 2 else { return false }  // The event tap receives only other mouse buttons.
                types = [nil]
            case .key(let code):
                guard code != ModifierKey.capsLock else { return false }
                types = contenders.contains(where: { !$0.layouts.isEmpty || !$0.keyboardTypes.isEmpty })
                    ? (0...255).map(Optional.some) : [nil]
            }
            for type in types {
                let event = InputEvent(.down, rule.trigger, bundle: app, keyboardType: type)
                for bits in 0...Mods.main.rawValue {
                    let mods = Self.physicalMods(bits, for: rule.trigger)
                    guard matches(rule, event, mods, layers: layers) else { continue }
                    if contenders.first(where: { matches($0, event, mods, layers: layers) })?.id == rule.id { return true }
                }
            }
            return false
        }

        // Keep the actual layers and app of each possible path. An opener and the rule it opens
        // must be usable together, with different buttons held and the engine's usual ordering.
        func withLayer(_ layer: String, app: String?, held: Set<Trigger>, visiting: Set<String>,
                       matchesCandidate: (Set<String>) -> Bool) -> Bool {
            guard !visiting.contains(layer) else { return false }
            return ordered.contains { opener in
                guard !held.contains(opener.trigger), (opener.hold ?? opener.tap) == .layer(layer) else { return false }
                func opened(_ active: Set<String>) -> Bool {
                    canWin(opener, app: app, layers: active) && matchesCandidate(active.union([layer]))
                }
                guard let parent = opener.layer else { return opened([]) }
                return withLayer(parent, app: app, held: held.union([opener.trigger]), visiting: visiting.union([layer]),
                                 matchesCandidate: opened)
            }
        }
        return apps.contains { app in
            guard let layer = candidate.layer else { return canWin(candidate, app: app, layers: []) }
            guard canWin(candidate, app: app, layers: [layer]) else { return false }
            return withLayer(layer, app: app, held: [candidate.trigger], visiting: []) {
                canWin(candidate, app: app, layers: $0)
            }
        }
    }

    private static func isEssential(_ trigger: Trigger) -> Bool {
        if case .key(let code) = trigger { return essential.contains(code) }
        return false
    }

    private static func physicalMods(_ bits: Int, for trigger: Trigger) -> Mods {
        let mods = Mods(rawValue: bits)
        if case .key(let code) = trigger, let own = ModifierKey.mods(for: code) { return mods.subtracting(own) }
        return mods
    }

    private func canEmit(_ output: Output, for event: InputEvent) -> Bool {
        switch output {
        case .layer, .nothing: return false
        case .modifiers(let mods) where mods.intersection([.main, .fn]).isEmpty: return false
        case .sequence(let chords) where chords.isEmpty: return false
        case .text(let text) where text.isEmpty: return false
        case .shell(let command) where command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty: return false
        case .openApp(let app) where app.isEmpty: return false
        case .openURL(let url) where url.isEmpty: return false
        case .command(let id) where id.isEmpty: return false
        default: return actionAvailable(output, event)
        }
    }

    private func canProtectPress(_ rule: Rule, event: InputEvent, virtual: Mods, layers: Set<String>) -> Bool {
        guard canEmit(rule.tap, for: event) else { return false }
        return rule.hold.map { usableHold($0, event: event, virtual: virtual, layers: layers) } ?? true
    }

    private func usableHold(_ output: Output, event: InputEvent, virtual: Mods, layers: Set<String>) -> Bool {
        guard case .layer(let name) = output else { return canEmit(output, for: event) }
        let opened = layers.union([name])
        return rules.contains { binding in
            guard binding.layer == name, binding.trigger != event.trigger, held[binding.trigger] == nil else { return false }
            switch binding.trigger {
            case .key(ModifierKey.capsLock), .mouse(0), .mouse(1): return false
            default: break
            }
            let types = Self.keyboardSamples(for: rules.filter { $0.trigger == binding.trigger })
            return types.contains { type in
                let press = InputEvent(.down, binding.trigger, bundle: event.bundle, keyboardType: type)
                return canEmit(binding.tap, for: press) && (0...Mods.main.rawValue).contains { bits in
                    let mods = Self.physicalMods(bits, for: binding.trigger).union(virtual)
                    return match(press, mods, layers: opened)?.id == binding.id
                }
            }
        }
    }

    private static func replayDown(_ event: InputEvent) -> [Emit] {
        [.replayKey(event)]
    }

    // MARK: Performing outputs

    /// Starts `out` for a pressed trigger. Held outputs are recorded so the release undoes them.
    private func perform(_ out: Output, for e: InputEvent, rule: Rule, mods: Mods, sharedPath: Bool) -> Decision {
        var d = Decision(swallow: true)
        switch out {
        case .chord(let c):
            // Keep physical modifiers the rule did not consume, add the chord's own.
            let flags = mods.subtracting(rule.requiredMods).union(c.mods)
            held[e.trigger] = .key(code: c.key, flags: flags)
            d.emits = [.key(code: c.key, down: true, flags: flags, autorepeat: false)]
        case .modifiers(let m):
            held[e.trigger] = .modifiers(m, shared: sharedPath)
            d.emits = [.modifier(m, down: true)]
        case .layer(let n):
            held[e.trigger] = .layer(n, shared: sharedPath)
        case .media(let k):
            held[e.trigger] = .media(k); d.emits = [.media(k, down: true)]
        case .mouseButton(let b):
            held[e.trigger] = .mouse(b); d.emits = [.mouse(button: b, down: true)]
        case .command(let c):
            held[e.trigger] = .swallowOnly
            d.emits = [sharedPath && Self.isEssential(e.trigger) ? .protectedCommand(c, original: e) : .command(c)]
        case .openApp(let a): held[e.trigger] = .swallowOnly; d.emits = [.openApp(a)]
        case .openURL(let u): held[e.trigger] = .swallowOnly; d.emits = [.openURL(u)]
        case .shell(let s): held[e.trigger] = .swallowOnly; d.emits = [.shell(s)]
        case .text(let t): held[e.trigger] = .text(t); d.emits = [.text(t)]
        case .sequence(let chords):
            held[e.trigger] = .swallowOnly
            let base = mods.subtracting(rule.requiredMods)
            d.emits = chords.flatMap { c -> [Emit] in
                let f = base.union(c.mods)
                return [.key(code: c.key, down: true, flags: f, autorepeat: false), .key(code: c.key, down: false, flags: f, autorepeat: false)]
            }
        case .nothing: held[e.trigger] = .swallowOnly
        }
        return d
    }

    private func release(_ h: Held) -> [Emit] {
        switch h {
        case .key(let code, let flags): return [.key(code: code, down: false, flags: flags, autorepeat: false)]
        case .modifiers(let m, _): return [.modifier(m, down: false)]
        case .layer: return []
        case .mouse(let b): return [.mouse(button: b, down: false)]
        case .media(let k): return [.media(k, down: false)]
        case .text, .swallowOnly: return []
        }
    }

    private func resolveHold(_ t: Trigger, _ p: Pending, frontmostApp: String?) -> [Emit] {
        pending[t] = nil
        guard let hold = p.rule.hold else { return [] }
        var event = p.event
        event.bundle = frontmostApp ?? event.bundle
        let virtual = virtualMods()
        if p.sharedPath, Self.isEssential(t), !usableHold(hold, event: event, virtual: virtual, layers: activeLayers()) {
            protectedPass.insert(t)
            return Self.replayDown(p.event)
        }
        return perform(hold, for: event, rule: p.rule, mods: event.mods.union(virtual), sharedPath: p.sharedPath).emits
    }
}

extension RemapEngine {
    public enum EssentialKeyCheck: Equatable {
        case safe
        case lost(Int)
        case unchecked(Int)
    }

    private struct HeldPair: Hashable {
        var before: [Trigger: Held] = [:]
        var after: [Trigger: Held] = [:]
        var triggers: Set<Trigger> { Set(before.keys).union(after.keys) }
    }

    private static let layoutSamples = (0...255).map { ($0, KeyboardLayout(keyboardType: $0)) }

    private static func keyboardSamples(for rules: [Rule]) -> [Int?] {
        let exact = Set(rules.flatMap(\.keyboardTypes))
        guard !exact.isEmpty || rules.contains(where: { !$0.layouts.isEmpty }) else { return [nil] }
        var layouts: Set<KeyboardLayout?> = []
        let representatives = layoutSamples.compactMap { type, layout in
            !exact.contains(type) && layouts.insert(layout).inserted ? type : nil
        }
        return exact.sorted().map(Optional.some) + representatives.map(Optional.some)
    }

    /// Compare the same physical input in both engines, keeping only held state that can affect another key.
    public static func compareEssentialKeys(before: [Rule], after: [Rule], logitech: Set<Int>? = nil,
                                            actionAvailable: @escaping ActionAvailability = { _, _ in true }) -> EssentialKeyCheck {
        let all = (before + after).filter(\.enabled)
        let byTrigger = Dictionary(grouping: all, by: \.trigger)
        let essential = SharedSetupTable.protectedKeys.filter { byTrigger[.key($0)] != nil }
        guard let first = essential.first, before != after else { return .safe }
        let apps = [nil] + Set(all.flatMap(\.scope.bundleIDs)).sorted().map(Optional.some)
        let keyboardTypes = byTrigger.mapValues { keyboardSamples(for: $0) }
        let activators = byTrigger.keys.filter { trigger in
            switch trigger {
            case .key(ModifierKey.capsLock), .mouse(0), .mouse(1): return false
            case .logi(let control) where logitech?.contains(control) == false: return false
            default: break
            }
            return byTrigger[trigger]?.contains { rule in
                switch rule.hold ?? rule.tap {
                case .layer, .modifiers: return true
                default: return false
                }
            } == true
        }.sorted { $0.label < $1.label }
        let left = RemapEngine(rules: before, actionAvailable: actionAvailable)
        let right = RemapEngine(rules: after, actionAvailable: actionAvailable)
        var remainingProbes = 200_000

        func inputs(for trigger: Trigger, in app: String?) -> [InputEvent] {
            let types: [Int?]
            if case .key = trigger { types = keyboardTypes[trigger] ?? [nil] } else { types = [nil] }
            let mods = Set((0...Mods.main.rawValue).map { physicalMods($0, for: trigger) })
            return types.flatMap { type in
                mods.map { InputEvent(.down, trigger, mods: $0, bundle: app, time: 1, keyboardType: type) }
            }
        }

        var visited: Set<HeldPair> = [HeldPair()]
        var queue = [HeldPair()]
        var cursor = 0
        func enqueue(_ pair: HeldPair) {
            if visited.insert(pair).inserted { queue.append(pair) }
        }
        while cursor < queue.count {
            let pair = queue[cursor]
            cursor += 1
            let pressed = pair.triggers
            for app in apps {
                for key in essential where !pressed.contains(.key(key)) {
                    for event in inputs(for: .key(key), in: app) {
                        guard remainingProbes > 0 else { return .unchecked(key) }
                        remainingProbes -= 1
                        for heldLongEnough in [false, true] {
                            let previouslyWorked = left.probe(event, held: pair.before, hold: heldLongEnough)
                            if previouslyWorked, !right.probe(event, held: pair.after, hold: heldLongEnough) { return .lost(key) }
                        }
                    }
                }
                for trigger in activators where !pressed.contains(trigger) {
                    for event in inputs(for: trigger, in: app) {
                        guard remainingProbes > 0 else { return .unchecked(first) }
                        remainingProbes -= 1
                        let a = left.activate(event, held: pair.before)
                        let b = right.activate(event, held: pair.after)
                        if a != pair.before || b != pair.after { enqueue(HeldPair(before: a, after: b)) }
                    }
                }
            }
            for trigger in pressed {
                var next = pair
                next.before[trigger] = nil
                next.after[trigger] = nil
                enqueue(next)
            }
        }
        return .safe
    }

    private func prepareProbe(held: [Trigger: Held]) {
        self.held = held
        pending = [:]
        protectedPass = []
        panicked = false
    }

    private func activate(_ input: InputEvent, held: [Trigger: Held]) -> [Trigger: Held] {
        prepareProbe(held: held)
        _ = handle(input)
        if let deadline = nextDeadline { _ = tick(now: deadline + 0.001) }
        return self.held.filter { _, output in
            switch output {
            case .layer, .modifiers: true
            default: false
            }
        }
    }

    private func probe(_ input: InputEvent, held: [Trigger: Held], hold: Bool) -> Bool {
        prepareProbe(held: held)
        let down = handle(input)
        var output = down.emits
        if hold, let deadline = nextDeadline { output += tick(now: deadline + 0.001) }
        if case .layer(let name, _)? = self.held[input.trigger],
           usableHold(.layer(name), event: input, virtual: virtualMods(), layers: activeLayers()) { return true }
        var up = input
        up.kind = .up
        output += handle(up).emits
        if !down.swallow { return true }
        return output.contains { emit in
            switch emit {
            case .key(let code, _, let mods, _): canEmit(.chord(Chord(code, mods)), for: input)
            case .modifier(let mods, _): canEmit(.modifiers(mods), for: input)
            case .mouse(let button, _): canEmit(.mouseButton(button), for: input)
            case .media(let key, _): canEmit(.media(key), for: input)
            case .command(let id), .protectedCommand(let id, _): canEmit(.command(id), for: input)
            case .replayKey: true
            case .openApp(let id): canEmit(.openApp(id), for: input)
            case .openURL(let url): canEmit(.openURL(url), for: input)
            case .shell(let command): canEmit(.shell(command), for: input)
            case .text(let text): canEmit(.text(text), for: input)
            }
        }
    }
}
