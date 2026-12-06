import Foundation

/// Only apps whose playback differs from the default are kept.
public struct MixSettings: Codable, Equatable, Sendable {
    public struct Adjustment: Codable, Equatable, Sendable {
        public let volume: Double
        public let muted: Bool
        public let name: String

        fileprivate init(volume: Double, muted: Bool, name: String) {
            self.volume = volume.isFinite ? min(max(volume, 0), 1) : 1
            self.muted = muted
            self.name = name
        }

        var isAdjusted: Bool { volume < 1 || muted }
        var gain: Float { muted ? 0 : Float(volume) }
    }

    public private(set) var apps: [String: Adjustment] = [:]
    public init() {}

    /// Mutes and zero levels apply only to attributed audio. Limit how far a
    /// positive level can turn down the entire shared stream.
    var unidentifiedGainCeiling: Float {
        let lowest = apps.values.lazy.filter { !$0.muted && $0.volume > 0 }.map(\.volume).min() ?? 1
        return Float(max(0.10, lowest))
    }

    public mutating func set(_ bundleID: String, volume: Double, muted: Bool, name: String) {
        // A level saved for system sounds by an earlier version is dropped: they only follow the system volume.
        guard bundleID != MixApp.systemID else { apps[bundleID] = nil; return }
        let adjustment = Adjustment(volume: volume, muted: muted, name: name)
        apps[bundleID] = adjustment.isAdjusted ? adjustment : nil
    }

    public mutating func reset(_ bundleID: String) { apps.removeValue(forKey: bundleID) }

    func soundGains(for liveApps: [MixApp], prescanned: [String: [SoundClientAddress]] = [:]) -> [String: Float] {
        var gains: [String: Float] = ["@pending": apps.values.map(\.gain).min() ?? 1]
        func insert(_ key: String, _ value: Float) {
            guard gains.count < 512 || gains[key] != nil else { return }
            gains[key] = value
        }
        // Send reductions before any unity entries. Omitted entries stay at the pending ceiling.
        let known = Set(apps.keys).union(liveApps.filter(\.soundOwnerKnown).map(\.id))
        let adjusted = apps.keys.sorted()
        let unadjusted = known.subtracting(apps.keys).sorted()
        // A partial prefix map can match a broader owner when a specific reduction was omitted.
        guard adjusted.count < 256 else { return gains }
        var helperOwners: [String: String] = [:]
        for id in prescanned.keys.sorted() {
            for client in prescanned[id] ?? [] { helperOwners[client.gainKey] = id }
        }
        // HAL owner information supersedes the scan. Unknown helpers keep pending gain.
        for app in liveApps where app.soundOwnerKnown {
            for client in app.soundClients { helperOwners[client.gainKey] = app.id }
        }
        for id in adjusted { insert(id, apps[id]?.gain ?? 1) }
        for id in adjusted { insert("@prefix:" + id + ".", apps[id]?.gain ?? 1) }
        for key in helperOwners.keys.sorted() {
            if let id = helperOwners[key], let adjustment = apps[id] { insert(key, adjustment.gain) }
        }
        for id in unadjusted { insert(id, 1) }
        for id in unadjusted { insert("@prefix:" + id + ".", 1) }
        for key in helperOwners.keys.sorted() where helperOwners[key].map({ apps[$0] == nil }) == true {
            insert(key, 1)
        }
        return gains
    }

    /// A renamed app retains its setting without counting as an edit to a recipe or preset.
    public func matchesLevels(of other: Self) -> Bool {
        apps.count == other.apps.count && apps.allSatisfy { id, adjustment in
            guard let saved = other.apps[id] else { return false }
            return adjustment.volume == saved.volume && adjustment.muted == saved.muted
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        for (bundleID, adjustment) in try container.decode([String: Adjustment].self) {
            set(bundleID, volume: adjustment.volume, muted: adjustment.muted, name: adjustment.name)
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(apps)
    }
}
