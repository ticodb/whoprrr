import Foundation

public struct AudioSettings: Codable, Equatable, Sendable {
    public var inputPin = InputPinPolicy(enabled: false, preferredUIDs: [])
    public var keepAlive: [String: KeepAliveSettings] = [:]
    public var eq = OutputEQSettings()
    public var mic = MicSettings()
    public var mix = MixSettings()
    public var useSoundByDefault = false
    /// Last-seen names, so a device's settings stay visible while it is disconnected.
    public var knownNames: [String: String] = [:]
    public init() {}

    private enum CodingKeys: String, CodingKey { case inputPin, keepAlive, eq, mic, knownNames, mix, useSoundByDefault }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        inputPin = try c.decodeIfPresent(InputPinPolicy.self, forKey: .inputPin) ?? InputPinPolicy(enabled: false, preferredUIDs: [])
        keepAlive = try c.decodeIfPresent([String: KeepAliveSettings].self, forKey: .keepAlive) ?? [:]
        eq = try c.decodeIfPresent(OutputEQSettings.self, forKey: .eq) ?? OutputEQSettings()
        mic = try c.decodeIfPresent(MicSettings.self, forKey: .mic) ?? MicSettings()
        knownNames = try c.decodeIfPresent([String: String].self, forKey: .knownNames) ?? [:]
        mix = try c.decodeIfPresent(MixSettings.self, forKey: .mix) ?? MixSettings()
        useSoundByDefault = try c.decodeIfPresent(Bool.self, forKey: .useSoundByDefault) ?? false
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(inputPin, forKey: .inputPin)
        try c.encode(keepAlive, forKey: .keepAlive)
        try c.encode(eq, forKey: .eq)
        try c.encode(mic, forKey: .mic)
        try c.encode(knownNames, forKey: .knownNames)
        // Keep the previous canonical bytes for recipes without any adjustments.
        if !mix.apps.isEmpty { try c.encode(mix, forKey: .mix) }
        if useSoundByDefault { try c.encode(true, forKey: .useSoundByDefault) }
    }
}
