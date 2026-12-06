import Foundation

struct MixerRoute: Equatable {
    let uid: String
    let deviceID: UInt32
    let rate: Double
    let verified: Bool
    let scopedOnly: Bool
    let plan: MixTapPlan
    var bypassedProcesses: [UInt32] = []

    func rebuildReason(after previous: Self?, restart: Bool, retry: Bool, layoutFailed: Bool,
                       ignoringProcessChanges: Bool = false) -> String? {
        if restart { return "capture restart" }
        guard let previous else { return "initial build" }
        if uid != previous.uid || deviceID != previous.deviceID { return "output changed" }
        if rate != previous.rate { return "sample rate changed" }
        if verified != previous.verified { return "capture permission verified" }
        if scopedOnly != previous.scopedOnly { return "output tap scope changed" }
        if bypassedProcesses != previous.bypassedProcesses { return "call routes changed" }
        if !ignoringProcessChanges, plan != previous.plan { return "audio processes changed" }
        if layoutFailed { return "IO layout failed" }
        if retry { return "retry mixer routing" }
        return nil
    }

    func unprotected(_ adjusted: MixTapPlan, routedApps: [String], fallback: MixerFallback?, mix: MixSettings,
                     reassigned: Set<UInt32> = []) -> MixTapPlan {
        let dedicated = fallback?.separate ?? plan
        return MixTapPlan(apps: adjusted.apps.filter { app in
            // A reused object can be on a stale dedicated lane at another app's gain.
            if !reassigned.isDisjoint(with: app.processes) { return true }
            let routed = dedicated.apps.first { $0.id == app.id }
            if let routed, routedApps.contains(app.id), Set(routed.processes).isSuperset(of: app.processes) {
                return false
            }
            return fallback.map { $0.sharedGain > (mix.apps[app.id]?.gain ?? 1) } ?? true
        })
    }
}

enum MixerBuildPath: Equatable {
    case full, fallback, exhausted

    init(sameRoute: Bool, ioFailed: Bool, restart: Bool, usingFallback: Bool, canReduce: Bool) {
        if !sameRoute || !ioFailed || restart { self = .full }
        else if !usingFallback && canReduce { self = .fallback }
        else { self = .exhausted }
    }
}

/// Keep explicit mutes on their own streams. A single shared stream can safely
/// play the remaining apps at the quietest of their requested gains.
struct MixerFallback: Equatable {
    let separate: MixTapPlan
    let sharedGain: Float

    init(plan: MixTapPlan, mix: MixSettings) {
        separate = MixTapPlan(apps: plan.apps.filter { mix.apps[$0.id]?.gain == 0 })
        sharedGain = plan.apps.compactMap { mix.apps[$0.id]?.gain }.filter { $0 > 0 }.min() ?? 1
    }
}

/// Whether a newly built route has proved itself. A tapped route can sit idle, with no IO at all, until something plays,
/// so silence is only a failure when an app being held down is playing and still nothing comes through.
enum MixerReadiness: Equatable {
    case ready, wait, idle, failed

    init(rendered: Bool, deadlinePassed: Bool, adjustedAppPlaying: Bool) {
        if rendered { self = .ready }
        else if !deadlinePassed { self = .wait }
        else { self = adjustedAppPlaying ? .failed : .idle }
    }
}

/// Keep topology changes out of the window where Bluetooth changes its streams and clock.
struct BluetoothMixerProfile {
    enum Phase: Equatable { case settling, handsFree, stereo }

    private var deviceID: UInt32?
    private var rate: Double?
    private var since: DispatchTime?
    private(set) var phase: Phase = .settling

    mutating func observe(deviceID: UInt32, rate: Double?, now: DispatchTime) -> Phase {
        if self.deviceID != deviceID || self.rate != rate {
            self.deviceID = deviceID
            self.rate = rate
            since = now
        }
        guard let rate, let since, now >= since + .milliseconds(300) else {
            phase = .settling
            return phase
        }
        phase = rate < 44_100 ? .handsFree : .stereo
        return phase
    }

    mutating func streamsChanged() {
        deviceID = nil
        since = nil
        phase = .settling
    }
}

protocol MixerMuteHold: AnyObject {
    var deviceUID: String { get }
    var processes: Set<UInt32> { get }
    var confirmed: Bool { get }
    func retain(_ desired: Set<UInt32>) -> Bool
}

/// The renderer's muters can drop out when Core Audio restarts IO even if the
/// renderer itself is never rebuilt. Keep independent mute IO running for
/// saved levels across both those restarts and the mixer's own rebuilds.
struct MixerMuteCoverage<Hold: MixerMuteHold> {
    private var holds: [Hold] = []

    var processes: Set<UInt32> { Set(holds.flatMap(\.processes)) }

    func processes(on uid: String) -> Set<UInt32> {
        Set(holds.lazy.filter { $0.deviceUID == uid }.flatMap(\.processes))
    }

    func covers(_ desired: Set<UInt32>, on uid: String, refreshing: Set<UInt32> = []) -> Bool {
        desired.isSubset(of: processes(on: uid).subtracting(refreshing))
    }

    @discardableResult
    mutating func protect(_ desired: Set<UInt32>, on uid: String, profile: BluetoothMixerProfile.Phase,
                          refreshing: Set<UInt32> = [], create: (Set<UInt32>) -> Hold?) -> Bool {
        let missing = desired.subtracting(processes(on: uid).subtracting(refreshing))
        guard !missing.isEmpty else { return true }
        guard profile == .stereo, let hold = create(missing), hold.confirmed else { return false }
        if !refreshing.isEmpty {
            holds.removeAll { old in
                guard old.deviceUID == uid, !old.processes.isDisjoint(with: refreshing) else { return false }
                let remaining = old.processes.subtracting(refreshing)
                if remaining.isEmpty { return true }
                _ = old.retain(remaining)
                return false
            }
        }
        holds.append(hold)
        return covers(desired, on: uid)
    }

    mutating func retain(_ desired: Set<UInt32>, uncertain: Set<UInt32> = []) {
        holds.removeAll { hold in
            // A failed membership write must not discard mute coverage for an unresolved client.
            !hold.retain(desired.union(uncertain)) && hold.processes.isDisjoint(with: uncertain)
        }
    }

    mutating func replacementConfirmed(on uid: String) {
        holds.removeAll { $0.deviceUID != uid }
    }

    mutating func release() { holds.removeAll() }
}
