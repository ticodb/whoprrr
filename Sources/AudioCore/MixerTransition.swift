import Foundation

struct MixerRoute: Equatable {
    let uid: String
    let deviceID: UInt32
    let rate: Double
    let verified: Bool
    let scopedOnly: Bool
    let plan: MixTapPlan

    func rebuildReason(after previous: Self?, restart: Bool, retry: Bool, layoutFailed: Bool) -> String? {
        if restart { return "capture restart" }
        guard let previous else { return "initial build" }
        if uid != previous.uid || deviceID != previous.deviceID { return "output changed" }
        if rate != previous.rate { return "sample rate changed" }
        if verified != previous.verified { return "capture permission verified" }
        if scopedOnly != previous.scopedOnly { return "output tap scope changed" }
        if plan != previous.plan { return "audio processes changed" }
        if layoutFailed { return "IO layout failed" }
        if retry { return "retry mixer routing" }
        return nil
    }

    func with(plan: MixTapPlan) -> Self {
        Self(uid: uid, deviceID: deviceID, rate: rate, verified: verified, scopedOnly: scopedOnly, plan: plan)
    }

    /// Same device, rate and tap scope: a replacement can run beside this route.
    func differsOnlyInApps(from other: Self) -> Bool {
        uid == other.uid && deviceID == other.deviceID && rate == other.rate
            && verified == other.verified && scopedOnly == other.scopedOnly && plan != other.plan
    }

    func unprotected(_ adjusted: MixTapPlan, routedApps: [String], fallback: MixerFallback?, mix: MixSettings) -> MixTapPlan {
        let dedicated = fallback?.separate ?? plan
        return MixTapPlan(apps: adjusted.apps.filter { app in
            if app.processes.isEmpty { return false }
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
        // Apps that are only waiting to be opened must not quieten everything else.
        let running = plan.apps.filter { !$0.processes.isEmpty }
        separate = MixTapPlan(apps: running.filter { mix.apps[$0.id]?.gain == 0 })
        sharedGain = running.compactMap { mix.apps[$0.id]?.gain }.filter { $0 > 0 }.min() ?? 1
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

struct MixerHoldWindow {
    enum Action: Equatable { case wait, release, expire }

    let started: DispatchTime
    var deadline: DispatchTime { started + .milliseconds(1500) }

    func action(now: DispatchTime, enabled: Bool, rendering: Bool) -> Action {
        if !enabled || rendering { return .release }
        return now >= deadline ? .expire : .wait
    }
}
