import Foundation

struct MixProcessIdentity: Equatable {
    let pid: Int32
    let startedAtSeconds: UInt64
    let startedAtMicroseconds: UInt64
    let owner: String?
    let ownerPID: Int32?

    func isSameProcess(as other: Self) -> Bool {
        pid == other.pid && startedAtSeconds == other.startedAtSeconds && startedAtMicroseconds == other.startedAtMicroseconds
    }
}

struct MixProcessSnapshot: Equatable {
    let ids: Set<UInt32>
    let identities: [UInt32: MixProcessIdentity]
    let idle: Bool
    var soundClients: [SoundClientAddress: SoundClientOwner] = [:]
    var soundCallProcesses: Set<UInt32> = []

    func confirmedExit(_ id: UInt32, identity: MixProcessIdentity?, hasExited: (Int32) -> Bool) -> Bool {
        guard !ids.contains(id), let identity else { return false }
        return hasExited(identity.pid)
    }
}

struct MixerProcessChanges {
    private(set) var observed: MixProcessSnapshot?
    private(set) var handled: MixProcessSnapshot?
    private var lastListed: MixProcessSnapshot?
    private var seen: [UInt32: MixProcessIdentity] = [:]
    private var reassigned = Set<UInt32>()

    mutating func observe(_ snapshot: MixProcessSnapshot?) {
        observed = snapshot
        guard let snapshot else { return }
        lastListed = snapshot
        reassigned.formUnion(Self.reassignments(from: seen, to: snapshot))
        seen = seen.filter { snapshot.ids.contains($0.key) }
        seen.merge(snapshot.identities) { old, new in
            new.owner == nil && old.owner != nil && old.isSameProcess(as: new) ? old : new
        }
    }

    mutating func didReconcile() {
        if let observed { handled = observed }
        reassigned.removeAll()
    }

    func reassignments(from applied: [UInt32: MixProcessIdentity], stale: Set<UInt32>) -> Set<UInt32> {
        guard let observed else { return reassigned }
        // A confirmed dead member appearing again is reuse even before its PID can be read.
        return reassigned.union(stale.intersection(observed.ids))
            .union(Self.reassignments(from: applied, to: observed))
            .union(Self.reassignments(from: handled?.identities ?? [:], to: observed))
    }

    func unresolvedAdjusted(in adjusted: MixTapPlan, mix: MixSettings, applied: [UInt32: MixProcessIdentity],
                            held: Set<UInt32>, bypassed: Set<UInt32>) -> Set<UInt32> {
        guard let lastListed else { return [] }
        let known = seen.merging(applied) { seen, _ in seen }
        return lastListed.ids.subtracting(bypassed).filter { id in
            guard lastListed.identities[id]?.owner == nil else { return false }
            let plannedOwner = adjusted.apps.first { $0.processes.contains(id) }?.id
            if let current = lastListed.identities[id], let old = applied[id] ?? known[id],
               !old.isSameProcess(as: current) { return false }
            if let oldOwner = known[id]?.owner, mix.apps[oldOwner]?.isAdjusted == true {
                return plannedOwner != oldOwner
            }
            return held.contains(id) && plannedOwner == nil
        }
    }

    private static func reassignments(from previous: [UInt32: MixProcessIdentity], to current: MixProcessSnapshot) -> Set<UInt32> {
        Set(current.identities.compactMap { id, next in
            guard let old = previous[id], old != next, old.owner != nil || next.owner != nil else { return nil }
            return id
        })
    }
}

struct MixerRetainedRoute {
    static let staleLimit = 32
    let stale: Set<UInt32>
    let exits: [String: Int]
    let joins: Set<String>

    /// Keep the existing HAL descriptions. A new adjusted member must have
    /// a dedicated lane before it can play, even if its app already has a tap.
    init?(applied: MixTapPlan, identities: [UInt32: MixProcessIdentity], desired: MixTapPlan, mix: MixSettings,
          observed: MixProcessSnapshot, handled: MixProcessSnapshot?, hasExited: (Int32) -> Bool) {
        var dedicated = Set<UInt32>()
        var stale = Set<UInt32>()
        for app in applied.apps {
            for id in app.processes {
                dedicated.insert(id)
                let old = identities[id]
                if observed.confirmedExit(id, identity: old, hasExited: hasExited) {
                    stale.insert(id)
                } else {
                    guard let old, old.owner == app.id, observed.identities[id] == old else { return nil }
                }
            }
        }
        guard stale.count <= Self.staleLimit, stale.isEmpty || !observed.idle else { return nil }

        if let handled, handled.identities.contains(where: { id, identity in
            identity.owner != nil && observed.ids.contains(id) && observed.identities[id] == nil
        }) { return nil }

        for app in desired.apps {
            for id in app.processes where !dedicated.contains(id) {
                guard mix.apps[app.id]?.isAdjusted != true, observed.identities[id]?.owner == app.id else { return nil }
            }
        }

        let joins = Set(observed.identities.compactMap { id, identity -> String? in
            guard let app = identity.owner, !dedicated.contains(id), mix.apps[app]?.isAdjusted != true,
                  handled?.identities[id]?.owner != app else { return nil }
            return app
        })
        var exits: [String: Int] = [:]
        for (id, identity) in handled?.identities ?? [:] {
            if let app = identity.owner, observed.confirmedExit(id, identity: identity, hasExited: hasExited) {
                exits[app, default: 0] += 1
            }
        }
        self.stale = stale
        self.exits = exits
        self.joins = joins
    }
}
