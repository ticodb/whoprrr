import CryptoKit
import Foundation

public enum TrialID {
    public static func derive(deviceId: String) -> String {
        let alphabet = Array("0123456789ABCDEFGHJKMNPQRSTVWXYZ")
        let digest = SHA256.hash(data: Data("whoprrr-trial-id-v1:\(deviceId)".utf8))
        let bits = digest.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } >> 2
        let characters = stride(from: 25, through: 0, by: -5).map { shift in
            alphabet[Int((bits >> shift) & 31)]
        }
        return String(characters.prefix(3)) + "-" + String(characters.suffix(3))
    }
}

/// Trial time advances monotonically during a run. The wall clock fills in time between launches,
/// while a saved high-water mark prevents a rollback from giving back time already used.
public struct TrialClock: Sendable {
    public struct Sample: Codable, Equatable, Sendable {
        public let seen: Date
        public let wall: Date
    }

    private var anchor: Sample
    private var uptime: TimeInterval
    public private(set) var rolledBack: Bool

    public init(saved: Sample? = nil, wall: Date, uptime: TimeInterval) {
        self.uptime = uptime
        let latestWall = max(saved?.wall ?? wall, wall)
        let seen = saved.map { $0.seen.addingTimeInterval(latestWall.timeIntervalSince($0.wall)) } ?? wall
        anchor = Sample(seen: seen, wall: latestWall)
        rolledBack = latestWall.timeIntervalSince(wall) > 86_400
    }

    public func now(uptime: TimeInterval) -> Date {
        anchor.seen.addingTimeInterval(max(0, uptime - self.uptime))
    }

    public mutating func synchronize(server: Date, wall: Date, uptime: TimeInterval) {
        anchor = Sample(seen: server, wall: wall)
        self.uptime = uptime
        rolledBack = false
    }

    public mutating func snapshot(wall: Date, uptime: TimeInterval) -> Sample {
        let elapsed = max(0, uptime - self.uptime)
        let expected = anchor.wall.addingTimeInterval(elapsed)
        rolledBack = expected.timeIntervalSince(wall) > 86_400
        return Sample(seen: now(uptime: uptime), wall: expected)
    }
}

public struct TrialStatus: Equatable, Sendable {
    public let endsAt: Date
    public let secondsLeft: TimeInterval

    public init(endsAt: Date, now: Date) {
        self.endsAt = endsAt
        secondsLeft = max(0, endsAt.timeIntervalSince(now))
    }

    public var now: Date { endsAt.addingTimeInterval(-secondsLeft) }
    public var daysLeft: Int { Int(ceil(secondsLeft / 86_400)) }
    public var badge: String? {
        guard (1...3).contains(daysLeft) else { return nil }
        return secondsLeft <= 3600 ? "!" : String(daysLeft)
    }
}

/// All new storage is optional so the beta 22 file decodes without migration.
public struct StoredLicense: Codable, Sendable {
    public var pass: String?
    public var lastRenewAttempt: Date?
    public var slot: Int?
    public var of: Int?
    public var deviceUsage: LicenseDeviceUsage?
    public var trialPass: String?
    public var trialClock: TrialClock.Sample?
    public var lastTrialCheck: Date?
    public var ownKeyIDs: Set<String>?

    public init() {}

    public mutating func rememberKey(_ id: String) {
        if !id.isEmpty { ownKeyIDs = (ownKeyIDs ?? []).union([id]) }
    }

    public mutating func clearActivation() {
        pass = nil
        lastRenewAttempt = nil
        slot = nil
        of = nil
        deviceUsage = nil
    }

    public func evaluate(deviceId: String, trialDeviceId: String, publicKey: Data?, now: Date, trialNow: Date) -> LicenseState {
        if let pass {
            guard let publicKey else { return .needsKey(message: nil) }
            switch PassVerifier.check(pass, deviceId: deviceId, publicKeyRaw: publicKey, now: now) {
            case .valid(let p) where p.trial != true: return .licensed(p)
            case .expired(let p, renewable: true): return .expiredOffline(p)
            case .expired(let p, renewable: false) where p.trial != true:
                return .needsKey(message: "This Mac’s activation ran out. Enter your key to activate it again.")
            default: return .needsKey(message: nil)
            }
        }
        if let trialPass, let publicKey {
            switch PassVerifier.check(trialPass, deviceId: trialDeviceId, publicKeyRaw: publicKey, now: trialNow) {
            case .valid(let p) where p.trial == true: return .trial(p)
            case .expired(let p, _) where p.trial == true: return .trialEnded
            default: break
            }
        }
        return .trialChecking
    }
}

public enum TrialMode: String, Encodable, Sendable { case resume, start }

public struct TrialRequest: Encodable, Sendable {
    public let mode: TrialMode
    public let deviceId: String
    public let kind = "mac"
    public let model: String
    public let appVersion: String

    public init(mode: TrialMode, deviceId: String, model: String, appVersion: String) {
        self.mode = mode
        self.deviceId = deviceId
        self.model = model
        self.appVersion = appVersion
    }
}

public enum TrialReply: Equatable, Sendable {
    case found(pass: String, now: Date, ended: Bool)
    case noTrial, disabled, busy, unreachable

    public static func parse(status: Int?, body: Data?) -> Self {
        guard let status else { return .unreachable }
        let reply = body.flatMap { try? JSONDecoder().decode(Body.self, from: $0) }
        switch (status, reply?.error) {
        case (404, "no_trial"): return .noTrial
        case (503, "trials_off"): return .disabled
        case (200, _):
            guard let reply, let pass = reply.pass, let now = reply.now,
                  reply.status == "active" || reply.status == "ended" else { return .busy }
            return .found(pass: pass, now: now.date, ended: reply.status == "ended")
        default: return .busy
        }
    }

    private struct Body: Decodable {
        var error: String?
        var status: String?
        var pass: String?
        var now: Timestamp?
    }

    private struct Timestamp: Decodable {
        let date: Date

        init(from decoder: Decoder) throws {
            let value = try decoder.singleValueContainer()
            if let seconds = try? value.decode(Double.self), seconds.isFinite {
                date = Date(timeIntervalSince1970: seconds)
                return
            }
            let iso = try value.decode(String.self)
            let formatter = ISO8601DateFormatter()
            formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            let fractional = formatter.date(from: iso)
            formatter.formatOptions = [.withInternetDateTime]
            guard let date = fractional ?? formatter.date(from: iso) else {
                throw DecodingError.dataCorruptedError(in: value, debugDescription: "Expected a trial timestamp")
            }
            self.date = date
        }
    }
}

/// A live microphone may finish its current use for up to two hours, measured from the signed end.
public enum TrialMicPause {
    public static func remaining(secondsSinceEnd: TimeInterval) -> TimeInterval {
        max(0, 2 * 60 * 60 - max(0, secondsSinceEnd))
    }

    public static func shouldDefer(inUse: Bool, secondsSinceEnd: TimeInterval) -> Bool {
        inUse && remaining(secondsSinceEnd: secondsSinceEnd) > 0
    }
}

extension LicenseState {
    public func runtimeFeatures(_ enabled: Set<Feature>, progress: SetupProgress, skipped: Bool = false) -> Set<Feature> {
        skipped || canRun ? progress.allowed(enabled) : []
    }
}
