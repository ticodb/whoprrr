import Foundation
import AVFoundation
import AudioToolbox
import CoreAudioKit
import AppKit
import CMixerDSP

/// One effect plugin in a chain, as saved in settings: which Audio Unit, whether it is on, and its state (the plugin's
/// own settings and preset, so the chain comes back exactly as it was).
public struct PluginSlot: Codable, Equatable, Sendable, Identifiable {
    public var id = UUID()
    public var name: String
    public var manufacturer: String
    public var type: UInt32
    public var subtype: UInt32
    public var manufacturerCode: UInt32
    public var enabled = true
    /// Load inside Whoprrr instead of in a separate process. Faster to open and needed by a few older plugins, but a crash in
    /// the plugin then takes Whoprrr down with it.
    public var inProcess = false
    /// Property list of the plugin's full state.
    public var state: Data?

    private enum CodingKeys: String, CodingKey { case id, name, manufacturer, type, subtype, manufacturerCode, enabled, inProcess, state }
    public init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        manufacturer = try c.decodeIfPresent(String.self, forKey: .manufacturer) ?? ""
        type = try c.decode(UInt32.self, forKey: .type)
        subtype = try c.decode(UInt32.self, forKey: .subtype)
        manufacturerCode = try c.decode(UInt32.self, forKey: .manufacturerCode)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        inProcess = try c.decodeIfPresent(Bool.self, forKey: .inProcess) ?? false
        state = try c.decodeIfPresent(Data.self, forKey: .state)
    }

    public init(name: String, manufacturer: String, type: UInt32, subtype: UInt32, manufacturerCode: UInt32) {
        self.name = name; self.manufacturer = manufacturer; self.type = type; self.subtype = subtype; self.manufacturerCode = manufacturerCode
    }

    static func sameRenderOrder(_ previous: [PluginSlot], _ next: [PluginSlot]) -> Bool {
        previous.filter(\.enabled).elementsEqual(next.filter(\.enabled), by: { $0.matchesInstance($1) })
    }

    fileprivate func matchesInstance(_ other: PluginSlot) -> Bool {
        id == other.id && sameComponent(as: other) && inProcess == other.inProcess
    }

    var description: AudioComponentDescription {
        AudioComponentDescription(componentType: type, componentSubType: subtype, componentManufacturer: manufacturerCode, componentFlags: 0, componentFlagsMask: 0)
    }

    public func sameComponent(as o: PluginSlot) -> Bool { type == o.type && subtype == o.subtype && manufacturerCode == o.manufacturerCode }
}

/// An effect Audio Unit installed on this Mac.
public struct PluginInfo: Identifiable, Hashable, Sendable {
    public var id: String { "\(type)-\(subtype)-\(manufacturerCode)" }
    public var name: String
    public var manufacturer: String
    public var type: UInt32, subtype: UInt32, manufacturerCode: UInt32
    public var isApple: Bool { manufacturer == "Apple" }

    public func makeSlot() -> PluginSlot { PluginSlot(name: name, manufacturer: manufacturer, type: type, subtype: subtype, manufacturerCode: manufacturerCode) }
}

public enum PluginCatalog {
    /// Every effect Audio Unit (plain effects and music effects), sorted by maker then name. VST/VST3 plugins appear here
    /// only if their maker also installs an Audio Unit version.
    public static func effects() -> [PluginInfo] {
        var out: [PluginInfo] = []
        for type in [kAudioUnitType_Effect, kAudioUnitType_MusicEffect] {
            let desc = AudioComponentDescription(componentType: type, componentSubType: 0, componentManufacturer: 0, componentFlags: 0, componentFlagsMask: 0)
            for c in AVAudioUnitComponentManager.shared().components(matching: desc) {
                let d = c.audioComponentDescription
                out.append(PluginInfo(name: c.name, manufacturer: c.manufacturerName, type: d.componentType, subtype: d.componentSubType, manufacturerCode: d.componentManufacturer))
            }
        }
        var seen = Set<String>()
        return out.filter { seen.insert($0.id).inserted }.sorted { ($0.manufacturer.lowercased(), $0.name.lowercased()) < ($1.manufacturer.lowercased(), $1.name.lowercased()) }
    }
}

public enum PluginStatus: Equatable, Sendable {
    case loading, ready, failed(String)
}

public struct PluginParameter: Identifiable, Equatable, Sendable {
    public let id: UInt64
    public let name: String
    public let range: ClosedRange<Float>
    public let value: Float
    public let unitName: String?
    public let vendorValueText: String
    public let groups: [String]
    public let kind: Kind

    public enum Kind: Equatable, Sendable {
        case toggle, choices([String]), slider(logarithmic: Bool, indexed: Bool), readOnly
    }

    public var valueText: String {
        let exact = numericText(value)
        let withUnit = unitName.map { exact + " " + $0 } ?? exact
        return vendorValueText.isEmpty ? withUnit : vendorValueText
    }

    public func numericText(_ value: Float, locale: Locale = .current) -> String {
        let raw = String(value)
        let shortened = raw.hasSuffix(".0") ? String(raw.dropLast(2)) : raw
        return shortened.replacingOccurrences(of: ".", with: locale.decimalSeparator ?? ".")
    }

    public func numericValue(_ text: String, locale: Locale = .current) -> Float? {
        let raw = text.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: locale.decimalSeparator ?? ".", with: ".")
        guard case .slider(_, let indexed) = kind, let number = Float(raw), number.isFinite,
              range.contains(number), !indexed || number == number.rounded() else { return nil }
        return number
    }
}

public struct PluginControls: Equatable, Sendable {
    public struct Preset: Identifiable, Equatable, Sendable {
        public let id: Int
        public let name: String
    }

    public let parameters: [PluginParameter]
    public let presets: [Preset]
    public let selectedPreset: Int?

    /// An Audio Unit can report a user preset number or a stale number that has no factory row.
    public var selectedFactoryPreset: Int? {
        selectedPreset.flatMap { number in presets.contains { $0.id == number } ? number : nil }
    }
}

/// A live plugin instance: an Audio Unit node, ready to be wired into the rack's engine.
final class HostedPlugin {
    let slot: PluginSlot
    let node: AVAudioUnit
    var appliedState: Data?
    var au: AUAudioUnit { node.auAudioUnit }
    init(slot: PluginSlot, node: AVAudioUnit) { self.slot = slot; self.node = node }

    deinit {
        MixerTrace.logger.notice("audio AU uninstantiate slot=\(self.slot.id, privacy: .public)")
    }
}

/// One running engine wired as input -> plugins -> output, driven by hand from the audio thread.
final class RackSession {
    static let maxFrames = 4096
    let engine = AVAudioEngine()
    private let plugins: [HostedPlugin]
    private let inL: UnsafeMutablePointer<Float>, inR: UnsafeMutablePointer<Float>
    private let inList: UnsafeMutablePointer<AudioBufferList>
    private let outBuf: AVAudioPCMBuffer
    private let render: AVAudioEngineManualRenderingBlock

    init(plugins: [HostedPlugin], rate: Double) throws {
        self.plugins = plugins
        let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false)!
        try engine.enableManualRenderingMode(.realtime, format: fmt, maximumFrameCount: AVAudioFrameCount(Self.maxFrames))
        inL = .allocate(capacity: Self.maxFrames)
        inR = .allocate(capacity: Self.maxFrames)
        inL.initialize(repeating: 0, count: Self.maxFrames)
        inR.initialize(repeating: 0, count: Self.maxFrames)
        let raw = UnsafeMutableRawPointer.allocate(byteCount: MemoryLayout<AudioBufferList>.size + MemoryLayout<AudioBuffer>.size, alignment: 16)
        inList = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        outBuf = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(Self.maxFrames))!
        let l = inL, r = inR, list = inList
        _ = engine.inputNode.setManualRenderingInputPCMFormat(fmt) { frames in
            let abl = UnsafeMutableAudioBufferListPointer(list); abl.count = 2
            abl[0] = AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4, mData: UnsafeMutableRawPointer(l))
            abl[1] = AudioBuffer(mNumberChannels: 1, mDataByteSize: frames * 4, mData: UnsafeMutableRawPointer(r))
            return UnsafePointer(list)
        }
        var prev: AVAudioNode = engine.inputNode
        for p in plugins {
            engine.attach(p.node)
            engine.connect(prev, to: p.node, format: fmt)
            prev = p.node
        }
        engine.connect(prev, to: engine.mainMixerNode, format: fmt)
        render = engine.manualRenderingBlock
        do { try engine.start() }
        catch {
            stop()
            throw error
        }
    }

    /// Real-time: runs `frames` of planar stereo through the plugins, in place.
    func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) -> UInt32 {
        var failures: UInt32 = 0
        var done = 0
        while done < frames {
            let n = min(frames - done, Self.maxFrames)
            inL.update(from: left + done, count: n); inR.update(from: right + done, count: n)
            outBuf.frameLength = AVAudioFrameCount(n)
            var err: OSStatus = 0
            let st = render(AVAudioFrameCount(n), outBuf.mutableAudioBufferList, &err)
            if st == .success, let ch = outBuf.floatChannelData {
                (left + done).update(from: ch[0], count: n); (right + done).update(from: ch[1], count: n)
            } else {
                failures += 1
            }
            done += n
        }
        return failures
    }

    func stop() {
        engine.stop()
        for p in plugins where p.node.engine === engine { engine.detach(p.node) }
    }

    deinit { inL.deallocate(); inR.deallocate(); UnsafeMutableRawPointer(inList).deallocate() }
}

/// An ordered chain of effect plugins. Loads them off the audio thread, runs them on it, and keeps their state.
public final class PluginRack: @unchecked Sendable {
    private var lock = os_unfair_lock()
    private let renderSession = whoprrr_render_session_create()!
    // Owned by queue and kept alive until the C reader has left the render callback.
    private var session: RackSession?
    private var statuses: [UUID: PluginStatus] = [:]
    private let queue = DispatchQueue(label: "gg.tico.whopper.pluginrack")
    // Owned by `queue`.
    private var hosted: [UUID: HostedPlugin] = [:]
    private var desired: [PluginSlot] = []
    private var rate: Double = 48000
    private var loading: [UUID: UUID] = [:]
    private var needsRebuild = false
    private var windows: [UUID: NSWindow] = [:]
    public var onStatus: (@Sendable ([UUID: PluginStatus]) -> Void)?

    public init() {}

    public var status: [UUID: PluginStatus] { os_unfair_lock_lock(&lock); defer { os_unfair_lock_unlock(&lock) }; return statuses }
    public var isEmpty: Bool { !whoprrr_render_session_available(renderSession) }

    deinit {
        install(nil)
        whoprrr_render_session_destroy(renderSession)
    }

    /// Makes the rack match the saved slots. Parameter state alone keeps the running graph.
    public func apply(slots: [PluginSlot], sampleRate: Double) {
        queue.async { [self] in applyOnQueue(slots, sampleRate: sampleRate) }
    }

    private func applyOnQueue(_ slots: [PluginSlot], sampleRate: Double) {
        let previous = desired
        let graphChanged = rate != sampleRate || !PluginSlot.sameRenderOrder(previous, slots)
        needsRebuild = needsRebuild || graphChanged
        desired = slots
        rate = sampleRate

        for old in previous where !slots.contains(where: { $0.matchesInstance(old) }) {
            loading[old.id] = nil
            if hosted.removeValue(forKey: old.id) != nil { closeEditor(old.id) }
            os_unfair_lock_lock(&lock); statuses[old.id] = nil; os_unfair_lock_unlock(&lock)
        }
        for slot in slots {
            if let h = hosted[slot.id] {
                if let state = slot.state, state != h.appliedState,
                   state != previous.first(where: { $0.matchesInstance(slot) })?.state {
                    restore(state, into: h.au)
                    h.appliedState = state
                }
                continue
            }
            guard loading[slot.id] == nil else { continue }
            // A state snapshot should not retry a failed load. A topology edit or explicit reapply can.
            let alreadyRequested = previous.contains { $0.matchesInstance(slot) }
            guard !alreadyRequested || graphChanged || previous == slots else { continue }
            let token = UUID()
            loading[slot.id] = token
            setStatus(slot.id, .loading, publishNow: false)
            instantiate(slot) { [self] result in
                queue.async { [self] in
                    guard loading[slot.id] == token,
                          let latest = desired.first(where: { $0.matchesInstance(slot) }) else { return }
                    loading[slot.id] = nil
                    switch result {
                    case .success(let h):
                        if let state = latest.state, h.appliedState != state {
                            restore(state, into: h.au)
                            h.appliedState = state
                        }
                        hosted[slot.id] = h
                        needsRebuild = needsRebuild || latest.enabled
                        if !latest.enabled { setStatus(slot.id, .ready, publishNow: false) }
                    case .failure(let error):
                        setStatus(slot.id, .failed(Self.explain(error, inProcess: slot.inProcess)), publishNow: false)
                    }
                    finishApply()
                }
            }
        }
        finishApply()
    }

    private func finishApply() {
        if needsRebuild, !desired.contains(where: { $0.enabled && loading[$0.id] != nil }) {
            needsRebuild = false
            rebuild()
        }
        publish()
    }

    public func clear() { queue.async { [self] in applyOnQueue([], sampleRate: rate) } }

    /// Runs only a published engine. The control queue waits for any render to finish before stopping it.
    public func process(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) {
        _ = render(left: left, right: right, frames: frames)
    }

    func render(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>, frames: Int) -> UInt32 {
        guard let value = whoprrr_render_session_begin(renderSession) else { return 0 }
        defer { whoprrr_render_session_end(renderSession) }
        return Unmanaged<RackSession>.fromOpaque(value).takeUnretainedValue().process(left: left, right: right, frames: frames)
    }

    private func install(_ next: RackSession?) {
        whoprrr_render_session_replace(renderSession, next.map { Unmanaged.passUnretained($0).toOpaque() })
        session?.stop()
        session = next
    }

    private func rebuild() {
        MixerTrace.logger.notice("audio rack rebuild slots=\(self.desired.count) rate=\(self.rate)")
        install(nil)
        var chain = desired.filter(\.enabled).compactMap { hosted[$0.id] }
        for s in desired { if hosted[s.id] != nil { setStatus(s.id, .ready, publishNow: false) } }
        // AVAudioEngine raises an uncatchable exception when a node cannot take the format, so check first.
        chain = chain.filter { p in
            if let why = Self.incompatibility(p, rate: rate) { setStatus(p.slot.id, .failed(why), publishNow: false); return false }
            return true
        }
        guard !chain.isEmpty else { return }
        do {
            let new = try RackSession(plugins: chain, rate: rate)
            install(new)
        } catch {
            // Find the plugin that will not run, mark it, and build without it.
            var good: [HostedPlugin] = []
            for p in chain {
                if let probe = try? RackSession(plugins: [p], rate: rate) { probe.stop(); good.append(p) }
                else { setStatus(p.slot.id, .failed("It would not start (\(error.localizedDescription)). Try “Run inside Whoprrr”."), publishNow: false) }
            }
            if !good.isEmpty, let new = try? RackSession(plugins: good, rate: rate) {
                install(new)
            }
        }
    }

    // MARK: State

    /// The current state of every loaded plugin, as saved in slots. Call before saving settings or a recipe.
    public func captureStates() -> [UUID: Data] {
        queue.sync {
            var out: [UUID: Data] = [:]
            for (id, h) in hosted {
                if let full = h.au.fullState, let data = try? PropertyListSerialization.data(fromPropertyList: full, format: .binary, options: 0) {
                    out[id] = data; h.appliedState = data
                }
            }
            return out
        }
    }

    private func restore(_ data: Data, into au: AUAudioUnit) {
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any] { au.fullState = plist }
    }

    public func controls(for id: UUID) async -> PluginControls? {
        await withCheckedContinuation { continuation in
            queue.async { [self] in
                guard let au = hosted[id]?.au else { continuation.resume(returning: nil); return }
                let parameters = Self.parameters(au.parameterTree?.children ?? [])
                continuation.resume(returning: PluginControls(parameters: parameters,
                    presets: (au.factoryPresets ?? []).map { .init(id: $0.number, name: $0.name) },
                    selectedPreset: au.currentPreset?.number))
            }
        }
    }

    private static func parameters(_ nodes: [AUParameterNode], groups: [String] = []) -> [PluginParameter] {
        nodes.flatMap { node -> [PluginParameter] in
            if let group = node as? AUParameterGroup {
                return parameters(group.children, groups: groups + [group.displayName])
            }
            guard let parameter = node as? AUParameter else { return [] }
            let flags = parameter.flags
            let low = parameter.minValue, high = parameter.maxValue
            var value = parameter.value
            guard flags.contains(.flag_IsReadable), low.isFinite, high.isFinite,
                  value.isFinite, low <= high else { return [] }

            let kind: PluginParameter.Kind
            if !flags.contains(.flag_IsWritable) || low == high {
                kind = .readOnly
            } else if parameter.unit == .boolean {
                kind = .toggle
            } else if parameter.unit == .indexed, let names = parameter.valueStrings,
                      names.count > 1, high - low == Float(names.count - 1) {
                kind = .choices(names)
            } else {
                let indexed = parameter.unit == .indexed
                kind = .slider(logarithmic: !indexed && low > 0 && flags.contains(.flag_DisplayLogarithmic), indexed: indexed)
            }

            let text = parameter.string(fromValue: &value).trimmingCharacters(in: .whitespacesAndNewlines)
            let unit = parameter.unitName?.trimmingCharacters(in: .whitespacesAndNewlines)
            return [PluginParameter(id: parameter.address, name: parameter.displayName, range: low...high, value: value,
                                    unitName: unit.flatMap { $0.isEmpty ? nil : $0 }, vendorValueText: text, groups: groups, kind: kind)]
        }
    }

    public func setParameter(_ address: UInt64, value: Float, in id: UUID) {
        queue.async { [self] in
            guard value.isFinite, let parameter = hosted[id]?.au.parameterTree?.parameter(withAddress: address),
                  parameter.flags.contains(.flag_IsWritable), parameter.minValue <= parameter.maxValue else { return }
            MixerTrace.logger.notice("audio effects change kind=AU-parameter slot=\(id, privacy: .public) address=\(address)")
            parameter.setValue(min(max(value, parameter.minValue), parameter.maxValue), originator: nil)
        }
    }

    public func setFactoryPreset(_ number: Int, in id: UUID) {
        queue.async { [self] in
            guard let au = hosted[id]?.au, let preset = au.factoryPresets?.first(where: { $0.number == number }) else { return }
            MixerTrace.logger.notice("audio effects change kind=AU-preset slot=\(id, privacy: .public) preset=\(number)")
            au.currentPreset = preset
        }
    }

    // MARK: Editor windows

    /// Opens the plugin's own editor in a window (or a plain notice if it has none). Main thread.
    public func openEditor(_ id: UUID, onClose: @escaping @Sendable () -> Void) {
        if let w = windows[id] { w.makeKeyAndOrderFront(nil); return }
        guard let h = queue.sync(execute: { hosted[id] }) else { return }
        MixerTrace.logger.notice("audio AU editor open slot=\(id, privacy: .public)")
        h.au.requestViewController { [self] vc in
            DispatchQueue.main.async {
                let controller: NSViewController
                if let vc { controller = vc } else {
                    controller = NSViewController()
                    let label = NSTextField(wrappingLabelWithString: "\(h.slot.name) has no editor window. Its settings are saved with the chain.")
                    label.frame = NSRect(x: 20, y: 20, width: 320, height: 60)
                    let v = NSView(frame: NSRect(x: 0, y: 0, width: 360, height: 100)); v.addSubview(label); controller.view = v
                }
                let w = NSWindow(contentViewController: controller)
                w.title = h.slot.name; w.styleMask.insert(.closable); w.isReleasedWhenClosed = false
                NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: w, queue: .main) { [weak self] _ in
                    MixerTrace.logger.notice("audio AU editor close slot=\(id, privacy: .public)")
                    self?.windows[id] = nil; onClose()
                }
                self.windows[id] = w
                w.center(); w.makeKeyAndOrderFront(nil)
                NSApp.activate(ignoringOtherApps: true)
            }
        }
    }

    private func closeEditor(_ id: UUID) {
        DispatchQueue.main.async { [self] in windows[id]?.close(); windows[id] = nil }
    }

    // MARK: Loading

    private func publish() {
        os_unfair_lock_lock(&lock); let s = statuses; os_unfair_lock_unlock(&lock)
        onStatus?(s)
    }
    private func setStatus(_ id: UUID, _ st: PluginStatus, publishNow: Bool = true) {
        os_unfair_lock_lock(&lock); statuses[id] = st; os_unfair_lock_unlock(&lock)
        if publishNow { publish() }
    }

    /// nil when the plugin can run as stereo at this rate; otherwise why not.
    private static func incompatibility(_ p: HostedPlugin, rate: Double) -> String? {
        guard let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: 2, interleaved: false) else { return "No stereo format" }
        let au = p.au
        if let caps = au.channelCapabilities?.map(\.intValue), caps.count >= 2 {
            // Pairs of (inputs, outputs); a negative number means "any".
            var ok = false
            for i in stride(from: 0, to: caps.count - 1, by: 2) {
                let (a, b) = (caps[i], caps[i + 1])
                if (a == 2 || a < 0) && (b == 2 || b < 0) { ok = true }
            }
            if !ok { return "This plugin only works on mono or surround audio, not stereo." }
        }
        do {
            if au.inputBusses.count > 0 { try au.inputBusses[0].setFormat(fmt) }
            if au.outputBusses.count > 0 { try au.outputBusses[0].setFormat(fmt) }
        } catch { return "It does not accept stereo audio at \(Int(rate)) Hz." }
        return nil
    }

    private static func explain(_ e: Error, inProcess: Bool) -> String {
        let code = (e as NSError).code
        let base = "Could not load (\(code))."
        return inProcess ? base : base + " Some older plugins need “Run inside Whoprrr”."
    }

    private func instantiate(_ slot: PluginSlot, completion: @escaping (Result<HostedPlugin, Error>) -> Void) {
        let options: AudioComponentInstantiationOptions = slot.inProcess ? [.loadInProcess] : [.loadOutOfProcess]
        MixerTrace.logger.notice("audio AU instantiate slot=\(slot.id, privacy: .public) in_process=\(slot.inProcess)")
        AVAudioUnit.instantiate(with: slot.description, options: options) { node, error in
            guard let node else { completion(.failure(error ?? NSError(domain: "Whoprrr", code: 2))); return }
            completion(.success(HostedPlugin(slot: slot, node: node)))
        }
    }
}
