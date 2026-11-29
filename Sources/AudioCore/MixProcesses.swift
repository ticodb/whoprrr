import AppKit
import CoreAudio
import Darwin

public struct MixApp: Identifiable, Equatable, Sendable {
    /// The id earlier versions gave to everything that is not an app (alert and system sounds). It is never a fader now:
    /// those sounds follow the system's own volume.
    public static let systemID = "gg.tico.whopper.system-sounds"
    public let id: String
    public let name: String
    public let bundleURL: URL?
    public let isPlaying: Bool
    /// Remains true after playback pauses, until the app quits or monitoring stops.
    public let hasPlayedAudio: Bool
    public let processIDs: [UInt32]

    public init(id: String, name: String, bundleURL: URL? = nil, isPlaying: Bool, processIDs: [UInt32] = [], hasPlayedAudio: Bool = false) {
        self.id = id
        self.name = name
        self.bundleURL = bundleURL
        self.isPlaying = isPlaying
        self.hasPlayedAudio = hasPlayedAudio || isPlaying
        self.processIDs = processIDs
    }
}

struct MixProcess {
    let objectID: UInt32
    let pid: Int32
    let bundleID: String?
    let ancestors: [Int32]
    let isPlaying: Bool
    var name: String? = nil
    var bundleURL: URL? = nil

    var started: UInt64? = nil
    var rememberedOwner: MixRunningApp.Identity? = nil
    var lostOwner = false

    /// Remember metadata for the same process, and keep an owner only while that exact app instance exists.
    func remembering(_ earlier: MixProcess?, owners: [MixRunningApp] = []) -> MixProcess {
        guard let earlier, earlier.pid == pid, let started, started == earlier.started else { return self }
        var current = MixProcess(objectID: objectID, pid: pid, bundleID: bundleID ?? earlier.bundleID,
                                 ancestors: ancestors, isPlaying: isPlaying, name: name ?? earlier.name,
                                 bundleURL: bundleURL ?? earlier.bundleURL, started: started)
        if let owner = earlier.rememberedOwner, owners.contains(where: { $0.identity == owner }) {
            current.rememberedOwner = owner
        } else {
            current.lostOwner = earlier.lostOwner || earlier.rememberedOwner != nil
        }
        return current
    }

    func owner(in apps: [MixRunningApp], byPID: [Int32: MixRunningApp]) -> MixRunningApp? {
        byPID[pid] ?? apps.first { $0.id == bundleID }
            ?? ancestors.lazy.compactMap { byPID[$0] }.first { app in
                // A PID reported for an ancestor can have been reused after this process started.
                guard let started, let ownerStarted = app.started else { return false }
                return ownerStarted <= started
            }
            ?? apps.first { $0.identity != nil && $0.identity == rememberedOwner }
    }

    var unownedApp: (id: String, name: String, url: URL?)? {
        guard let bundleID, !bundleID.isEmpty else { return nil }
        if let bundleURL, bundleURL.pathExtension == "app", !bundleURL.path.hasPrefix("/System/Library/") {
            return (bundleID, name ?? bundleURL.deletingPathExtension().lastPathComponent, bundleURL)
        }
        if bundleID.localizedCaseInsensitiveContains("helper") || bundleID.hasPrefix("com.apple.WebKit.") {
            return (bundleID, name ?? bundleID, bundleURL)
        }
        return nil
    }
}

struct MixRunningApp {
    struct Identity: Equatable {
        let pid: Int32
        let id: String
        let started: UInt64
    }
    let pid: Int32
    let id: String
    let name: String
    var url: URL? = nil
    var started: UInt64? = nil

    var identity: Identity? { started.map { Identity(pid: pid, id: id, started: $0) } }
}

func groupMixProcesses(_ processes: [MixProcess], apps: [MixRunningApp], ownPID: Int32) -> [MixApp] {
    let owners = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
    var groups: [String: MixApp] = [:]
    for app in apps.sorted(by: { $0.pid < $1.pid }) where app.pid != ownPID && groups[app.id] == nil {
        groups[app.id] = MixApp(id: app.id, name: app.name, bundleURL: app.url, isPlaying: false)
    }
    for process in processes.sorted(by: { $0.objectID < $1.objectID }) where process.pid != ownPID {
        let owner = process.owner(in: apps, byPID: owners)
        if owner?.pid == ownPID || process.ancestors.contains(ownPID) { continue }
        let fallback = owner == nil && !process.lostOwner ? process.unownedApp : nil
        guard let id = owner?.id ?? fallback?.id else { continue }
        let existing = groups[id]
        groups[id] = MixApp(id: id, name: existing?.name ?? owner?.name ?? fallback?.name ?? id,
                            bundleURL: existing?.bundleURL ?? owner?.url ?? fallback?.url,
                            isPlaying: process.isPlaying || existing?.isPlaying == true,
                            processIDs: (existing?.processIDs ?? []) + [process.objectID])
    }
    return groups.values.sorted { $0.id < $1.id }
}

/// HAL registers dormant audio clients too. Only actual output earns a mixer row. Keep
/// that row (and its tap) through pauses, so adjusting or resetting a fader never reroutes it.
struct MixPlaybackHistory {
    private var heard = Set<String>()

    mutating func update(_ apps: [MixApp]) -> [MixApp] {
        heard.formIntersection(apps.map(\.id))
        heard.formUnion(apps.filter(\.isPlaying).map(\.id))
        return apps.map {
            MixApp(id: $0.id, name: $0.name, bundleURL: $0.bundleURL, isPlaying: $0.isPlaying,
                   processIDs: $0.processIDs, hasPlayedAudio: heard.contains($0.id))
        }
    }
}

struct MixTapPlan: Equatable {
    struct App: Equatable {
        let id: String
        let processes: [UInt32]
    }
    let apps: [App]

    init(apps: [App]) { self.apps = apps }

    func adjusted(by mix: MixSettings) -> MixTapPlan {
        MixTapPlan(apps: apps.filter { mix.apps[$0.id] != nil })
    }

    /// Every turned-down app is in the plan, running or not: its tap is then already there when it opens.
    init(mix: MixSettings, live: [MixApp]) {
        let running = live.filter { ($0.hasPlayedAudio || mix.apps[$0.id] != nil) && !$0.processIDs.isEmpty }
            .map { App(id: $0.id, processes: $0.processIDs.sorted()) }
        let ids = Set(running.map(\.id))
        let waiting = mix.apps.keys.filter { !ids.contains($0) && $0 != MixApp.systemID }.map { App(id: $0, processes: []) }
        apps = (running + waiting).sorted { $0.id < $1.id }
    }

    var withoutEmptyTaps: MixTapPlan { MixTapPlan(apps: apps.filter { !$0.processes.isEmpty }) }

    /// A snapshot failure cannot establish that any process ended. Carry live, unclaimed
    /// members into the replacement, including apps that no longer have a mixer row.
    func replacing(_ effective: MixTapPlan, alive: Set<UInt32>?) -> MixTapPlan? {
        guard let alive else { return nil }
        let claimed = Set(apps.flatMap(\.processes))
        var membership = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, Set($0.processes).intersection(alive)) })
        for app in effective.apps {
            let retained = Set(app.processes).intersection(alive).subtracting(claimed)
            if !retained.isEmpty { membership[app.id, default: []].formUnion(retained) }
        }
        return MixTapPlan(apps: membership.map { App(id: $0.key, processes: $0.value.sorted()) }.sorted { $0.id < $1.id })
    }

    /// A route can be activated beside the old one only when it adds taps without
    /// moving or removing any process currently captured by the old route.
    func onlyAddsTaps(to effective: MixTapPlan) -> Bool {
        let next = Dictionary(uniqueKeysWithValues: apps.map { ($0.id, $0.processes) })
        return effective.withoutEmptyTaps.apps.allSatisfy { next[$0.id] == $0.processes }
    }

    func resolve<T>(own: [UInt32], create: (App) -> T?) -> (taps: [T], ids: [String], failed: Set<String>, exclusions: [UInt32]) {
        var taps: [T] = []
        var ids: [String] = []
        var failed = Set<String>()
        var exclusions = own
        for app in apps {
            // An app that is not running has nothing to lose if its waiting tap cannot be made.
            guard let tap = create(app) else { if !app.processes.isEmpty { failed.insert(app.id) }; continue }
            taps.append(tap)
            ids.append(app.id)
            exclusions.append(contentsOf: app.processes)
        }
        return (taps, ids, failed, exclusions)
    }
}

/// Owns the HAL listeners on the engine's work queue. No tap or device is opened here.
final class MixProcessMonitor: @unchecked Sendable {
    private let queue: DispatchQueue
    private let changed: ([MixApp]) -> Void
    private var observedIDs = Set<AudioObjectID>()
    private var playingDevices = Set<AudioObjectID>()
    private var playingOnUnknownDevice = false
    private var applications: [NSObjectProtocol] = []
    private var last: [MixApp]?
    private var playback = MixPlaybackHistory()
    private var described: [AudioObjectID: MixProcess] = [:]
    private var listening = true
    private var poller: DispatchSourceTimer?
    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }

    // Launch services can reparent an XPC helper to launchd. Use its responsible PID when
    // this Darwin symbol is present, then fall back to ordinary parents and the helper's ID.
    private typealias ResponsiblePID = @convention(c) (pid_t) -> pid_t
    private let responsiblePID: ResponsiblePID? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsiblePID.self)
    }()

    init(queue: DispatchQueue, changed: @escaping ([MixApp]) -> Void) {
        self.queue = queue
        self.changed = changed
        var address = HAL.address(kAudioHardwarePropertyProcessObjectList)
        AudioObjectAddPropertyListenerBlock(HAL.system, &address, queue, listener)
        let center = NSWorkspace.shared.notificationCenter
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1, repeating: 1, leeway: .milliseconds(150))
        timer.setEventHandler { [weak self] in self?.refresh() }
        timer.resume()
        poller = timer
        applications = [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification].map {
            center.addObserver(forName: $0, object: nil, queue: nil) { [weak self] _ in
                self?.queue.async { [weak self] in self?.refresh() }
            }
        }
    }

    func refresh() {
        guard listening, let ids = Self.readProcessIDs() else { return }
        var address = HAL.address(kAudioProcessPropertyIsRunningOutput)
        for id in observedIDs.subtracting(ids) { AudioObjectRemovePropertyListenerBlock(id, &address, queue, listener) }
        observedIDs.formIntersection(ids)
        for id in ids.subtracting(observedIDs) {
            if AudioObjectAddPropertyListenerBlock(id, &address, queue, listener) == noErr { observedIDs.insert(id) }
        }

        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> MixRunningApp? in
            guard !app.isTerminated, app.activationPolicy == .regular, let id = app.bundleIdentifier else { return nil }
            return MixRunningApp(pid: app.processIdentifier, id: id, name: app.localizedName ?? id,
                                 url: app.bundleURL, started: Self.startTime(of: app.processIdentifier))
        }
        let byPID = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var outputs = Set<AudioObjectID>()
        var unknownOutput = false
        let processes = ids.compactMap { id -> MixProcess? in
            guard let pid = HAL.get(id, kAudioProcessPropertyPID, pid_t(0)), pid > 0, pid != getpid() else { return nil }
            let bundleID = HAL.string(id, kAudioProcessPropertyBundleID)
            let playing = HAL.get(id, kAudioProcessPropertyIsRunningOutput, UInt32(0)) == 1
            if playing {
                if let devices = Self.readObjectIDs(id, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput),
                   !devices.isEmpty {
                    outputs.formUnion(devices)
                } else {
                    unknownOutput = true
                }
            }
            let parents = ancestors(of: pid)
            let app = NSRunningApplication(processIdentifier: pid)
            var process = MixProcess(objectID: id, pid: pid, bundleID: bundleID ?? app?.bundleIdentifier,
                                     ancestors: parents, isPlaying: playing, name: app?.localizedName,
                                     bundleURL: app?.bundleURL, started: Self.startTime(of: pid))
                .remembering(described[id], owners: apps)
            if let owner = process.owner(in: apps, byPID: byPID)?.identity {
                process.rememberedOwner = owner
                process.lostOwner = false
            }
            return process
        }
        playingDevices = outputs
        playingOnUnknownDevice = unknownOutput
        described = Dictionary(processes.map { ($0.objectID, $0) }, uniquingKeysWith: { first, _ in first })
        let current = playback.update(groupMixProcesses(processes, apps: apps, ownPID: getpid()))
        if current != last { last = current; changed(current) }
    }

    func stop() {
        guard listening else { return }
        listening = false
        poller?.cancel()
        poller = nil
        var address = HAL.address(kAudioHardwarePropertyProcessObjectList)
        AudioObjectRemovePropertyListenerBlock(HAL.system, &address, queue, listener)
        address = HAL.address(kAudioProcessPropertyIsRunningOutput)
        for id in observedIDs { AudioObjectRemovePropertyListenerBlock(id, &address, queue, listener) }
        applications.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

    func isPlaying(on device: AudioObjectID) -> Bool {
        playingDevices.contains(device) || playingOnUnknownDevice
    }

    static func readProcessIDs() -> Set<AudioObjectID>? {
        readObjectIDs(HAL.system, kAudioHardwarePropertyProcessObjectList)
    }

    private static func readObjectIDs(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                      scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> Set<AudioObjectID>? {
        var address = HAL.address(selector, scope)
        let stride = MemoryLayout<AudioObjectID>.stride
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(object, &address, 0, nil, &size) == noErr,
              Int(size) % stride == 0 else { return nil }
        if size == 0 { return [] }
        let count = Int(size) / stride
        var ids = [AudioObjectID](repeating: 0, count: count)
        // A list that grew between these calls can fail the read. Keep the previous snapshot.
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &ids) == noErr,
              Int(size) % stride == 0, Int(size) / stride <= count else { return nil }
        return Set(ids.prefix(Int(size) / stride))
    }

    private func ancestors(of pid: pid_t) -> [pid_t] {
        var seen: Set<pid_t> = [pid]
        var result: [pid_t] = []
        // A parent that owns the app is better evidence than a responsible app (which
        // may simply be the terminal or launcher that started it).
        func follow(_ start: pid_t) {
            var next = start
            while next > 1, seen.insert(next).inserted {
                result.append(next)
                next = parent(of: next)
            }
        }
        follow(parent(of: pid))
        follow(responsiblePID?(pid) ?? 0)
        return result
    }

    private static func startTime(of pid: pid_t) -> UInt64? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec
    }

    private func parent(of pid: pid_t) -> pid_t {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { return 0 }
        return pid_t(info.pbsi_ppid)
    }
}
