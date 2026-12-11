import AppKit
import CoreAudio
import Darwin
import os

struct SoundClientAddress: Hashable, Sendable {
    let pid: Int32
    let bundleID: String?

    var gainKey: String {
        if let bundleID, !bundleID.isEmpty { return ":pid:\(pid):\(bundleID)" }
        return ":pid:\(pid)"
    }
}

enum SoundClientOwner: Equatable {
    case app(String)
    case unadjusted
    case unresolved
}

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
    var soundClients: [SoundClientAddress] = []
    var soundOwnerKnown = false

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
    var isRecording: Bool = false
    var name: String? = nil
    var bundleURL: URL? = nil

    func soundOwner(in apps: [MixRunningApp], byPID: [Int32: MixRunningApp]) -> SoundClientOwner {
        if let owner = owner(in: apps, byPID: byPID) { return .app(owner.id) }
        switch bundleID {
        case "org.mozilla.plugincontainer": return .app("org.mozilla.firefox")
        case "us.zoom.CptHost": return .app("us.zoom.xos")
        default:
            if bundleID?.hasPrefix("com.apple.WebKit.") == true { return .unresolved }
            return .unadjusted
        }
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
    let pid: Int32
    let id: String
    let name: String
    var url: URL? = nil
}

private extension MixProcess {
    func owner(in apps: [MixRunningApp], byPID: [Int32: MixRunningApp]) -> MixRunningApp? {
        byPID[pid] ?? apps.first { $0.id == bundleID } ?? ancestors.lazy.compactMap { byPID[$0] }.first
    }
}

func groupMixProcesses(_ processes: [MixProcess], apps: [MixRunningApp], ownPID: Int32) -> [MixApp] {
    let owners = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
    var groups: [String: MixApp] = [:]
    for app in apps.sorted(by: { $0.pid < $1.pid }) where app.pid != ownPID && groups[app.id] == nil {
        var group = MixApp(id: app.id, name: app.name, bundleURL: app.url, isPlaying: false)
        group.soundOwnerKnown = true
        groups[app.id] = group
    }
    for process in processes.sorted(by: { $0.objectID < $1.objectID }) where process.pid != ownPID {
        let owner = process.owner(in: apps, byPID: owners)
        if owner?.pid == ownPID || process.ancestors.contains(ownPID) { continue }
        let fallback = owner == nil ? process.unownedApp : nil
        guard let id = owner?.id ?? fallback?.id else { continue }
        let existing = groups[id]
        var group = MixApp(id: id, name: existing?.name ?? owner?.name ?? fallback?.name ?? id,
                           bundleURL: existing?.bundleURL ?? owner?.url ?? fallback?.url,
                           isPlaying: process.isPlaying || existing?.isPlaying == true,
                           processIDs: (existing?.processIDs ?? []) + [process.objectID])
        group.soundClients = existing?.soundClients ?? []
        group.soundOwnerKnown = existing?.soundOwnerKnown == true || owner != nil
        if let owner, let bundleID = process.bundleID,
           bundleID.hasPrefix("com.apple.WebKit.") || bundleID.hasPrefix(owner.id + ".") {
            group.soundClients.append(SoundClientAddress(pid: process.pid, bundleID: bundleID))
        }
        groups[id] = group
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
        return apps.map { app in
            var copy = MixApp(id: app.id, name: app.name, bundleURL: app.bundleURL, isPlaying: app.isPlaying,
                              processIDs: app.processIDs, hasPlayedAudio: heard.contains(app.id))
            copy.soundClients = app.soundClients
            copy.soundOwnerKnown = app.soundOwnerKnown
            return copy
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

    /// An unadjusted newcomer can play through an existing shared stream while
    /// the dedicated streams keep running. Give it a tap if its fader is set.
    func preservingTaps(from previous: MixTapPlan, mix: MixSettings) -> MixTapPlan {
        let existing = Set(previous.apps.map(\.id))
        return MixTapPlan(apps: apps.filter { existing.contains($0.id) || mix.apps[$0.id] != nil })
    }

    init(mix: MixSettings, live: [MixApp], bypassing excluded: Set<UInt32> = []) {
        apps = live.filter { $0.hasPlayedAudio || mix.apps[$0.id] != nil }
            .compactMap { app in
                let processes = app.processIDs.filter { !excluded.contains($0) }.sorted()
                return processes.isEmpty ? nil : App(id: app.id, processes: processes)
            }
            .sorted { $0.id < $1.id }
    }

    func resolve<T>(own: [UInt32], create: (App) -> T?) -> (taps: [T], ids: [String], failed: Set<String>, exclusions: [UInt32]) {
        var taps: [T] = []
        var ids: [String] = []
        var failed = Set<String>()
        var exclusions = own
        for app in apps {
            guard let tap = create(app) else { failed.insert(app.id); continue }
            taps.append(tap)
            ids.append(app.id)
            exclusions.append(contentsOf: app.processes)
        }
        return (taps, ids, failed, exclusions)
    }
}

struct CallBypass: Equatable {
    let processIDs: [AudioObjectID]
    let names: [String]
}

/// Protect input clients as soon as HAL reports capture, including before voice IO starts output.
/// Hold the decision through brief IO restarts.
struct CallActivity {
    private var lastInputAt: [AudioObjectID: DispatchTime] = [:]

    mutating func update(_ processes: [MixProcess], now: DispatchTime) -> Set<AudioObjectID> {
        let current = Set(processes.map(\.objectID))
        lastInputAt = lastInputAt.filter { current.contains($0.key) && now < $0.value + .seconds(2) }
        for process in processes where process.isRecording {
            lastInputAt[process.objectID] = now
        }
        return Set(lastInputAt.keys)
    }
}

public struct BluetoothMicUse: Sendable, Equatable {
    public let appName: String
    public let appBundleID: String?
    public let appPID: Int32
    public let speakerName: String
    public let speakerUID: String
}

struct BluetoothMicWarnings {
    struct Capture {
        let appBundleID: String?
        let appPID: Int32
        let appName: String
        let inputDevices: Set<AudioObjectID>
        let belongsToWhoprrr: Bool

        var appID: String { appBundleID ?? "pid-\(appPID)" }
    }

    struct Speaker {
        let device: BluetoothAudioDevice
        let name: String
        let nominalRate: Double?
    }

    private var lastActiveAt: [String: DispatchTime] = [:]
    private var warned = Set<String>()
    private var lastWarning: DispatchTime?
    private var lastOutputRate: (device: BluetoothAudioDevice, rate: Double)?

    mutating func update(captures: [Capture], activePlayback: Set<String> = [],
                         speaker: Speaker?, now: DispatchTime,
                         inputDevice: (AudioObjectID) -> BluetoothAudioDevice?) -> BluetoothMicUse? {
        let otherApps = captures.filter { !$0.belongsToWhoprrr }
        // A call may keep receiving sound while it temporarily closes its input.
        for appID in activePlayback.union(otherApps.map(\.appID)) { lastActiveAt[appID] = now }
        lastActiveAt = lastActiveAt.filter { now < $0.value + .seconds(8) }
        warned.formIntersection(lastActiveAt.keys)

        let previousRate = lastOutputRate
        if previousRate?.device != speaker?.device { lastOutputRate = nil }
        guard let speaker else { return nil }
        if let rate = speaker.nominalRate, rate > 0 { lastOutputRate = (speaker.device, rate) }

        guard !otherApps.isEmpty, lastWarning.map({ now >= $0 + .seconds(60) }) ?? true else { return nil }
        // VoiceProcessingIO can list the output itself as an echo reference in the input scope.
        let pairedInputs = Set(captures.flatMap(\.inputDevices)).filter { id in
            id != speaker.device.id && inputDevice(id)?.sharesHardware(with: speaker.device) == true
        }
        let pairedCaptures = captures.filter { !$0.inputDevices.isDisjoint(with: pairedInputs) }
        let droppedToHandsFree = previousRate?.device == speaker.device
            && (previousRate?.rate ?? 0) >= 44_100
            && speaker.nominalRate.map { AudioTransport.bluetooth.isHandsFree(at: $0) } == true
        let candidates = pairedCaptures.isEmpty && droppedToHandsFree ? otherApps : pairedCaptures
        guard let app = candidates.first(where: { !$0.belongsToWhoprrr && !warned.contains($0.appID) }) else { return nil }
        warned.insert(app.appID)
        lastWarning = now
        return BluetoothMicUse(appName: app.appName, appBundleID: app.appBundleID, appPID: app.appPID,
                               speakerName: speaker.name, speakerUID: speaker.device.uid)
    }

    static func isWhoprrr(_ bundleID: String?) -> Bool {
        guard let id = bundleID?.lowercased() else { return false }
        return id == "gg.tico.whopper" || id.hasPrefix("gg.tico.whopper.")
    }
}

protocol MixProcessMonitoring: AnyObject {
    var onBluetoothMicUse: ((BluetoothMicUse) -> Void)? { get set }
    func refresh()
    func stop()
}

/// Owns the HAL listeners on the engine's work queue. No tap or device is opened here.
final class MixProcessMonitor: MixProcessMonitoring, @unchecked Sendable {
    private let queue: DispatchQueue
    private let changed: ([MixApp], CallBypass, MixProcessSnapshot?) -> Void
    private var observedIDs: [AudioObjectPropertySelector: Set<AudioObjectID>] = [:]
    private static let activitySelectors = [kAudioProcessPropertyIsRunningInput, kAudioProcessPropertyIsRunningOutput]
    private var applications: [NSObjectProtocol] = []
    private var last: [MixApp]?
    private var playback = MixPlaybackHistory()
    private var calls = CallActivity()
    private var lastBypass: CallBypass?
    private var lastSnapshot: MixProcessSnapshot?
    private var idleSince: DispatchTime?
    private var micWarnings = BluetoothMicWarnings()
    var onBluetoothMicUse: ((BluetoothMicUse) -> Void)?
    private var listening = true
    private var poller: DispatchSourceTimer?
    private lazy var listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in self?.refresh() }

    init(queue: DispatchQueue, changed: @escaping ([MixApp], CallBypass, MixProcessSnapshot?) -> Void) {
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
        guard listening else { return }
        guard let ids = Self.readProcessIDs() else {
            idleSince = nil
            if lastSnapshot != nil, let last, let lastBypass {
                lastSnapshot = nil
                changed(last, lastBypass, nil)
            }
            return
        }
        for selector in Self.activitySelectors {
            var address = HAL.address(selector)
            var observed = observedIDs[selector] ?? []
            observed.formIntersection(ids)
            for id in ids.subtracting(observed) {
                if AudioObjectAddPropertyListenerBlock(id, &address, queue, listener) == noErr { observed.insert(id) }
            }
            observedIDs[selector] = observed
        }

        let apps = NSWorkspace.shared.runningApplications.compactMap { app -> MixRunningApp? in
            guard !app.isTerminated, app.activationPolicy == .regular, let id = app.bundleIdentifier else { return nil }
            return MixRunningApp(pid: app.processIdentifier, id: id, name: app.localizedName ?? id, url: app.bundleURL)
        }
        let owners = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let ownPID = getpid()
        let guardPID = SoundRecovery.playbackPID()
        var identities: [AudioObjectID: MixProcessIdentity] = [:]
        var soundClients: [SoundClientAddress: SoundClientOwner] = [:]
        var faceTimeDaemons = Set<AudioObjectID>()
        var outputIdle = true
        var internalIDs = Set<AudioObjectID>()
        let processes = ids.compactMap { id -> MixProcess? in
            let pid = Self.processPID(id)
            // The guard can have physical IO during app startup and may have
            // no bundle ID in HAL because it runs from Application Support.
            if let guardPID, pid == guardPID {
                internalIDs.insert(id)
                return nil
            }
            let info = pid.flatMap(Self.processInfo)
            let parents = pid.map { SoundProcessAncestry.ancestors(of: $0, parent: info.map { pid_t($0.pbi_ppid) }) } ?? []
            let bundleID = HAL.string(id, kAudioProcessPropertyBundleID)
            if Self.isInternalIO(pid: pid, ownPID: ownPID, parents: parents, bundleID: bundleID, outputUIDs: {
                // Regular application clients cannot open a private hold.
                guard pid.flatMap({ owners[$0] }) == nil else { return [] }
                return HAL.objectIDs(id, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeOutput)
                    .compactMap { HAL.string($0, kAudioDevicePropertyDeviceUID) }
            }) {
                internalIDs.insert(id)
                return nil
            }
            guard let pid else {
                outputIdle = false
                return nil
            }
            let runningOutput = HAL.get(id, kAudioProcessPropertyIsRunningOutput, UInt32(0))
            outputIdle = outputIdle && runningOutput == 0
            let recording = HAL.get(id, kAudioProcessPropertyIsRunningInput, UInt32(0)) == 1
            let app = NSRunningApplication(processIdentifier: pid)
            let process = MixProcess(objectID: id, pid: pid, bundleID: bundleID ?? app?.bundleIdentifier,
                                     ancestors: parents, isPlaying: runningOutput == 1, isRecording: recording,
                                     name: app?.localizedName, bundleURL: app?.bundleURL)
            soundClients[SoundClientAddress(pid: pid, bundleID: bundleID)] = process.soundOwner(in: apps, byPID: owners)
            if process.bundleID == "com.apple.avconferenced"
                || (process.bundleID == nil && Self.executableName(pid) == "avconferenced") {
                faceTimeDaemons.insert(id)
            }
            if let info {
                let owner = process.owner(in: apps, byPID: owners)
                // A helper's fallback row can exist before its real owner is known.
                // A standalone application can also be identified by its own app bundle.
                let standalone = process.bundleURL?.pathExtension == "app"
                    && process.bundleID?.localizedCaseInsensitiveContains("helper") != true
                    && process.bundleID?.hasPrefix("com.apple.WebKit.") != true
                let ownerID = owner?.id ?? (standalone ? process.unownedApp?.id : nil)
                identities[id] = MixProcessIdentity(pid: pid, startedAtSeconds: info.pbi_start_tvsec,
                                                     startedAtMicroseconds: info.pbi_start_tvusec,
                                                     owner: ownerID, ownerPID: owner?.pid)
            }
            return process
        }
        let now = DispatchTime.now()
        idleSince = outputIdle ? (idleSince ?? now) : nil
        var snapshot = MixProcessSnapshot(ids: ids.subtracting(internalIDs), identities: identities,
                                          idle: idleSince.map { now >= $0 + .seconds(1) } ?? false)
        snapshot.soundClients = soundClients
        let current = playback.update(groupMixProcesses(processes, apps: apps, ownPID: ownPID))
        let exempt = calls.update(processes, now: now)
        if processes.contains(where: { exempt.contains($0.objectID) && $0.bundleID == "com.apple.FaceTime" })
            || !exempt.isDisjoint(with: faceTimeDaemons) {
            snapshot.soundCallProcesses = faceTimeDaemons
        }
        if let onBluetoothMicUse, let warning = bluetoothMicUse(in: processes, apps: current, runningApps: apps) {
            MixerTrace.logger.notice("Bluetooth speaker microphone in use app=\(warning.appName, privacy: .public) speaker=\(warning.speakerName, privacy: .public)")
            onBluetoothMicUse(warning)
        }
        let names = Set(processes.filter { exempt.contains($0.objectID) }.map { process in
            guard let bundleID = process.bundleID, !bundleID.isEmpty else { return process.name ?? "An app" }
            return current.first { $0.processIDs.contains(process.objectID) }?.name ?? process.name ?? bundleID
        })
        let bypass = CallBypass(processIDs: exempt.sorted(), names: names.sorted())
        if current != last || bypass != lastBypass || snapshot != lastSnapshot {
            last = current
            lastBypass = bypass
            lastSnapshot = snapshot
            changed(current, bypass, snapshot)
        }
    }

    static func isInternalIO(pid: pid_t?, ownPID: pid_t, parents: [pid_t], bundleID: String?,
                             outputUIDs: () -> [String]) -> Bool {
        pid == ownPID || parents.contains(ownPID) || BluetoothMicWarnings.isWhoprrr(bundleID)
            || outputUIDs().contains { $0.hasPrefix(MuteHold.aggregateUIDPrefix) }
    }

    private func bluetoothMicUse(in processes: [MixProcess], apps: [MixApp], runningApps: [MixRunningApp]) -> BluetoothMicUse? {
        let recording = processes.filter(\.isRecording).sorted { $0.pid < $1.pid }
        let owners = Dictionary(runningApps.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var speaker: BluetoothMicWarnings.Speaker?
        // Sample the output before recording starts so the fallback can detect a rate drop.
        if let id = HAL.defaultDevice(kAudioHardwarePropertyDefaultOutputDevice), let output = HAL.bluetoothDevice(id) {
            let rate = HAL.get(id, kAudioDevicePropertyNominalSampleRate, Double(0))
            let name = recording.isEmpty ? output.uid : HAL.string(id, kAudioObjectPropertyName) ?? output.uid
            speaker = .init(device: output, name: name, nominalRate: rate)
        }
        let captures = recording.map { process in
            let app = apps.first { $0.processIDs.contains(process.objectID) }
            let owner = process.owner(in: runningApps, byPID: owners)
            let name = app?.name ?? process.name ?? Self.executableName(process.pid) ?? process.bundleID ?? "An app"
            // The input scope is essential. The output list also includes apps
            // using a separate microphone while playing through this speaker.
            let inputs = speaker == nil ? [] : HAL.objectIDs(
                process.objectID, kAudioProcessPropertyDevices, scope: kAudioObjectPropertyScopeInput
            )
            return BluetoothMicWarnings.Capture(
                appBundleID: app?.id ?? process.bundleID, appPID: owner?.pid ?? process.pid,
                appName: name, inputDevices: Set(inputs),
                belongsToWhoprrr: BluetoothMicWarnings.isWhoprrr(process.bundleID)
                    || BluetoothMicWarnings.isWhoprrr(app?.id)
            )
        }
        let playing = Set(processes.filter(\.isPlaying).map { process in
            apps.first { $0.processIDs.contains(process.objectID) }?.id
                ?? process.bundleID ?? "pid-\(process.pid)"
        })
        return micWarnings.update(captures: captures, activePlayback: playing, speaker: speaker, now: .now()) { id in
            guard let device = HAL.bluetoothDevice(id),
                  HAL.channelCount(id, scope: kAudioObjectPropertyScopeInput) > 0 else { return nil }
            return device
        }
    }

    private static func executableName(_ pid: pid_t) -> String? {
        var name = [CChar](repeating: 0, count: 256)
        let count = proc_name(pid, &name, UInt32(name.count))
        guard count > 0 else { return nil }
        return String(decoding: name.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    func stop() {
        guard listening else { return }
        listening = false
        poller?.cancel()
        poller = nil
        var address = HAL.address(kAudioHardwarePropertyProcessObjectList)
        AudioObjectRemovePropertyListenerBlock(HAL.system, &address, queue, listener)
        for (selector, ids) in observedIDs {
            address = HAL.address(selector)
            for id in ids { AudioObjectRemovePropertyListenerBlock(id, &address, queue, listener) }
        }
        applications.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
    }

    private static func readProcessIDs() -> Set<AudioObjectID>? {
        var address = HAL.address(kAudioHardwarePropertyProcessObjectList)
        let stride = MemoryLayout<AudioObjectID>.stride
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(HAL.system, &address, 0, nil, &size) == noErr else { return nil }
        if size == 0 {
            guard AudioObjectGetPropertyDataSize(HAL.system, &address, 0, nil, &size) == noErr, size == 0 else { return nil }
            return []
        }
        let expectedSize = size
        guard Int(size).isMultiple(of: stride) else { return nil }
        var ids = [AudioObjectID](repeating: 0, count: Int(size) / stride)
        // A list that changed size between reads is evidence for neither a
        // disappearance nor a join. The listener or poll will read it again.
        guard AudioObjectGetPropertyData(HAL.system, &address, 0, nil, &size, &ids) == noErr,
              size == expectedSize, !ids.contains(kAudioObjectUnknown) else { return nil }
        let unique = Set(ids)
        return unique.count == ids.count ? unique : nil
    }

    private static func processPID(_ id: AudioObjectID) -> pid_t? {
        var address = HAL.address(kAudioProcessPropertyPID)
        var pid: pid_t = 0
        let expectedSize = UInt32(MemoryLayout.size(ofValue: pid))
        var size = expectedSize
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &pid) == noErr,
              size == expectedSize, pid > 0 else { return nil }
        return pid
    }

    static func hasExited(_ pid: pid_t) -> Bool {
        // EPERM can mean the process is alive. Only ESRCH confirms its exit.
        kill(pid, 0) == -1 && errno == ESRCH
    }

    private static func processInfo(_ pid: pid_t) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }
}
