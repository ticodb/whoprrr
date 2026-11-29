import InputCore
import XCTest
@testable import WhopperKit

/// Loads `Fixtures/shared-setup-vectors.json`: the same file the server runs against its JavaScript checker.
enum SharedVectors {
    struct Vector {
        var name: String
        var document: JSONValue
        var ok: Bool, ordinary: Bool, tampered: Bool
        var limits: [String]
    }

    static func load() -> [Vector] {
        guard let url = Bundle.module.url(forResource: "shared-setup-vectors", withExtension: "json", subdirectory: "Fixtures"),
              let data = try? Data(contentsOf: url), let root = JSONValue.parse(data), let list = root["vectors"]?.array else { return [] }
        return list.compactMap { v in
            guard let name = v["name"]?.string, let doc = v["document"], let e = v["expect"],
                  let ok = e["ok"]?.bool, let ordinary = e["ordinary"]?.bool, let tampered = e["tampered"]?.bool else { return nil }
            return Vector(name: name, document: doc, ok: ok, ordinary: ordinary, tampered: tampered, limits: (e["limits"]?.array ?? []).compactMap(\.string))
        }
    }

    /// A vector's document, by name.
    static func document(_ name: String) -> JSONValue { load().first { $0.name == name }!.document }
}

extension JSONValue {
    /// A copy with the value at a path set ("settings.audio.effects.limiter.enabled", "gear.0.model").
    func with(_ path: String, _ value: JSONValue?) -> JSONValue {
        func go(_ v: JSONValue, _ keys: ArraySlice<String>) -> JSONValue {
            guard let k = keys.first else { return value ?? .null }
            if case .array(var a) = v, let i = Int(k) {
                if keys.count == 1, value == nil { a.remove(at: i) } else { a[i] = go(a[i], keys.dropFirst()) }
                return .array(a)
            }
            var o = v.object ?? [:]
            if keys.count == 1, value == nil { o[k] = nil } else { o[k] = go(o[k] ?? .object([:]), keys.dropFirst()) }
            return .object(o)
        }
        return go(self, path.split(separator: ".").map(String.init)[...])
    }
}

final class SharedSetupVectorTests: XCTestCase {
    func testTheVectorFileIsThere() {
        XCTAssertGreaterThan(SharedVectors.load().count, 100)
    }

    func testEveryVectorGivesTheExpectedAnswer() {
        for v in SharedVectors.load() {
            let r = SharedSetupLimits.check(value: v.document)
            XCTAssertEqual(r.ok, v.ok, "\(v.name): ok")
            XCTAssertEqual(r.limits, v.limits, "\(v.name): rules broken\n\(r.violations.map { "\($0.line) [\($0.limit)] \($0.message)" }.joined(separator: "\n"))")
            XCTAssertEqual(r.tampered, v.tampered, "\(v.name): tampered")
            XCTAssertEqual(r.ordinary, v.ordinary, "\(v.name): ordinary (\(r.unusual))")
        }
    }

    func testVectorsGiveTheSameAnswerFromBytes() {
        for v in SharedVectors.load() {
            let viaBytes = SharedSetupLimits.check(json: v.document.encoded())
            XCTAssertEqual(viaBytes.limits, SharedSetupLimits.check(value: v.document).limits, v.name)
        }
    }

    func testEveryRuleNameIsExercisedByAVector() {
        let seen = Set(SharedVectors.load().flatMap(\.limits))
        for rule in SharedSetupTable.ruleNames { XCTAssertTrue(seen.contains(rule), "no vector breaks “\(rule)”") }
        for rule in seen { XCTAssertTrue(SharedSetupTable.ruleNames.contains(rule), "“\(rule)” is not in the table of rule names") }
    }

    func testEveryViolationHasALineALimitAndAPlainSentence() {
        for v in SharedVectors.load() where !v.ok {
            for x in SharedSetupLimits.check(value: v.document).violations {
                XCTAssertFalse(x.message.isEmpty, "\(v.name)")
                XCTAssertTrue(x.message.hasSuffix(".") || x.message.hasSuffix("."), "\(v.name): “\(x.message)” should be a sentence")
                XCTAssertFalse(x.limit.isEmpty)
            }
        }
    }

    func testViolationsComeInAStableOrder() {
        let doc = SharedVectors.document("boost-band-plus-40-tampered")
        XCTAssertEqual(SharedSetupLimits.check(value: doc).violations, SharedSetupLimits.check(value: doc).violations)
    }
}

/// The limits named in the owner's brief, at their edges, written out so a failure names the number.
final class SharedSetupLimitsTests: XCTestCase {
    let base = SharedVectors.document("ordinary-audio-only")
    let full = SharedVectors.document("full-example")
    func check(_ v: JSONValue) -> SharedSetupReport { SharedSetupLimits.check(value: v) }

    func testTheFullExamplePassesButIsUnusualBecauseOfTheDisplay() {
        let r = check(full)
        XCTAssertTrue(r.ok); XCTAssertFalse(r.ordinary); XCTAssertFalse(r.tampered)
        XCTAssertTrue(r.unusual.contains { $0.contains("monitor") })
    }

    func testExactlySixDecibelsOfBoostPassesAndSixPointZeroOneFails() {
        let path = "settings.audio.equalizer.curve.bands.0.gainDb"
        let low = base.with("settings.audio.equalizer.curve.preampDb", .number(-12))
        XCTAssertTrue(check(low.with(path, .number(6))).ok)
        let over = check(low.with(path, .number(6.01)))
        XCTAssertFalse(over.ok); XCTAssertEqual(over.limits, ["boost-6db"]); XCTAssertFalse(over.tampered)
    }

    func testThePlusEighteenBassExampleReadsAsTheBriefSays() {
        let d = base.with("settings.audio.equalizer.curve.preampDb", .number(-12))
            .with("settings.audio.equalizer.curve.bands.1.gainDb", .number(12))
        let m = check(d).violations.first { $0.limit == "boost-6db" }?.message ?? ""
        XCTAssertEqual(m, "Equalizer: bass +12 dB at 64 Hz. Shared setups cannot boost more than +6 dB, so nobody’s speakers or ears are hurt.")
    }

    func testATrailingLineBreakInAGearRoleIsRefused() {
        XCTAssertTrue(check(full.with("gear.0.role", .string("speaker"))).violations.allSatisfy { $0.limit != "gear-role" })
        XCTAssertTrue(check(full.with("gear.0.role", .string("speakerss\n"))).violations.contains { $0.limit == "gear-role" })
        XCTAssertTrue(check(full.with("gear.0.role", .string("speakerss\r\n"))).violations.contains { $0.limit == "gear-role" })
    }

    func testCutsAreNotLimited() {
        XCTAssertTrue(check(base.with("settings.audio.equalizer.curve.bands.0.gainDb", .number(-12))).ok)
    }

    func testKeepAwakeToneAtMinusFiftyPassesAndMinusFortyNinePointNineFails() {
        let p = "settings.audio.keepAwake.0.levelDb"
        XCTAssertTrue(check(base.with(p, .number(-50))).ok)
        XCTAssertEqual(check(base.with(p, .number(-49.9))).limits, ["keepawake-level"])
        XCTAssertEqual(check(base.with(p, .number(-20))).limits, ["keepawake-level"])
    }

    func testKeepAwakeFrequencyStaysInsideTheAppsOwnRange() {
        let p = "settings.audio.keepAwake.0.frequencyHz"
        XCTAssertTrue(check(base.with(p, .number(15))).ok)
        XCTAssertTrue(check(base.with(p, .number(2000))).ok)
        XCTAssertTrue(check(base.with(p, .number(14.99))).limits.contains("keepawake-frequency"))
        XCTAssertTrue(check(base.with(p, .number(2000.01))).limits.contains("keepawake-frequency"))
    }

    func testTheLimiterCannotBeSwitchedOffOrRaised() {
        let l = "settings.audio.effects.limiter"
        XCTAssertEqual(check(base.with(l + ".enabled", .bool(false))).limits, ["limiter-on"])
        XCTAssertTrue(check(base.with(l + ".ceilingDb", .number(-1))).ok)
        XCTAssertEqual(check(base.with(l + ".ceilingDb", .number(-0.5))).limits, ["limiter-ceiling"])
        XCTAssertTrue(check(base.with(l + ".enabled", .bool(false))).tampered)
    }

    func testTheAudioPartMustCarryTheLimiter() {
        XCTAssertFalse(check(base.with("settings.audio.effects.limiter", nil)).ok)
    }

    func testEmergencyOffCanNeverBeRemappedOrSwitchedOff() {
        let rule = full.with("settings.keys.rules.0.trigger", .object(["type": .string("key"), "code": .number(53)]))
            .with("settings.keys.rules.0.mods", .strings(["shift", "control", "option", "command"]))
        let r = check(rule)
        XCTAssertEqual(r.limits, ["keys-emergency-off"]); XCTAssertTrue(r.tampered)
    }

    func testTheProtectedKeysCannotBeLeftDoingNothing() {
        let nothing = JSONValue.object(["type": .string("nothing")])
        for code in [36, 49, 53, 48, 51, 123, 124, 125, 126] {
            let d = full.with("settings.keys.rules.0.trigger", .object(["type": .string("key"), "code": .number(Double(code))])).with("settings.keys.rules.0.tap", nothing)
            XCTAssertEqual(check(d).limits, ["keys-protected-key"], "key \(code)")
        }
    }

    func testThePrimaryMouseClickCannotBeSwallowed() {
        let d = full.with("settings.keys.rules.1.trigger", .object(["type": .string("mouse"), "button": .number(0)]))
        XCTAssertEqual(check(d).limits, ["keys-primary-click"])
    }

    func testAnIgnoreListThatRemovesADefaultIsRefusedAndTampered() {
        let d = SharedVectors.document("clipboard-ignore-list-removes-a-default")
        let r = check(d)
        XCTAssertEqual(r.limits, ["clipboard-ignore-list"]); XCTAssertTrue(r.tampered)
    }

    func testDisplayRefusesInputSwitchingAndManufacturerCodes() {
        for code in ["input", "vcpe0", "volume", "red"] {
            let d = SharedVectors.document("display-input-switch-code").with("settings.display.values", .object(["brightness": .number(10), code: .number(1)]))
            XCTAssertEqual(check(d).limits, ["display-codes"], code); XCTAssertTrue(check(d).tampered)
        }
    }

    func testTitleAndLineLengths() {
        XCTAssertTrue(check(base.with("title", .string(String(repeating: "t", count: 60)))).ok)
        XCTAssertEqual(check(base.with("title", .string(String(repeating: "t", count: 61)))).limits, ["text-length"])
        XCTAssertTrue(check(base.with("line", .string(String(repeating: "l", count: 160)))).ok)
        XCTAssertEqual(check(base.with("line", .string(String(repeating: "l", count: 161)))).limits, ["text-length"])
    }

    func testMoreThanFortyRulesIsUnusualNotRefused() {
        let rules = (0..<41).map { i in JSONValue.object(["enabled": .bool(true), "trigger": .object(["type": .string("key"), "code": .number(Double(i))]), "mods": .array([]), "anyExtraMods": .bool(false),
                                                          "tap": .object(["type": .string("chord"), "key": .number(36), "mods": .array([])]), "holdMs": .number(200),
                                                          "scope": .object(["mode": .string("everywhere"), "apps": .array([])])]) }
        let d = SharedVectors.document("windows-gap-30-passes").with("parts", .strings(["keys"]))
            .with("settings", .object(["keys": .object(["enabled": .bool(true), "invertMouseWheel": .bool(false), "hid": .array([]), "rules": .array(rules)])]))
        let r = check(d)
        XCTAssertTrue(r.ok, "\(r.violations)"); XCTAssertFalse(r.ordinary); XCTAssertFalse(r.tampered)
    }

    func testTheSizeCapIsSixtyFourKilobytes() {
        let over = SharedVectors.document("keys-over-64kb")
        XCTAssertGreaterThan(over.encoded().count, SharedSetupTable.maxBytes)
        XCTAssertEqual(check(over).limits, ["size"])
        XCTAssertLessThan(full.encoded().count, SharedSetupTable.maxBytes)
    }

    func testAnUnknownFieldIsRefusedAndTampered() {
        let r = check(base.with("settings.audio.extra", .bool(true)))
        XCTAssertEqual(r.limits, ["shape"]); XCTAssertTrue(r.tampered)
    }

    func testANewerFormatIsRefusedWithoutBeingCalledTampered() {
        let r = check(base.with("formatVersion", .number(2)))
        XCTAssertEqual(r.limits, ["format"]); XCTAssertFalse(r.tampered)
    }

    func testBytesThatAreNotASetupAreRefused() {
        XCTAssertFalse(SharedSetupLimits.check(json: Data("not json".utf8)).ok)
        XCTAssertFalse(SharedSetupLimits.check(json: Data("[1,2]".utf8)).ok)
    }

    func testTheCheckerReadsBytesLikeTheServerWould() {
        let r = SharedSetupLimits.check(json: Data(#"{"formatVersion":1,"title":"x","line":"y","parts":["audio"],"gear":[],"requirements":{"plugins":[],"minMacOS":null,"permissions":[]},"settings":{"audio":{"typo":1}}}"#.utf8))
        XCTAssertTrue(r.tampered); XCTAssertEqual(r.limits, ["shape"])
    }

    func testFilesGoToAWhoprrrFolderInTheHomeFolderAndNeverReplaceAnEarlierOne() {
        let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)
        XCTAssertEqual(SharedSetupFiles.folder(environment: [:], home: home).path, "/Users/someone/Whoprrr")
        XCTAssertEqual(SharedSetupFiles.folder(environment: ["WHOPPER_DATA_DIR": "/tmp/x"], home: home).path, "/tmp/x/Files")
        let folder = URL(fileURLWithPath: "/Users/someone/Whoprrr", isDirectory: true)
        var taken: Set<String> = []
        let exists: (URL) -> Bool = { taken.contains($0.lastPathComponent) }
        XCTAssertEqual(SharedSetupFiles.freeURL(in: folder, fileName: "Desk.whoprrr-setup", exists: exists).lastPathComponent, "Desk.whoprrr-setup")
        taken = ["Desk.whoprrr-setup", "Desk 2.whoprrr-setup"]
        XCTAssertEqual(SharedSetupFiles.freeURL(in: folder, fileName: "Desk.whoprrr-setup", exists: exists).lastPathComponent, "Desk 3.whoprrr-setup")
        XCTAssertEqual(SharedSetupFiles.freeURL(in: folder, fileName: "a/b:c.whoprrr-setup", exists: { _ in false }).lastPathComponent, "a-b-c.whoprrr-setup")
    }
}

extension SharedSetupVectorTests {
    func testSharedKeyActionsCannotDisableReturn() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "shared-key-action-vectors", withExtension: "json", subdirectory: "Fixtures"))
        let vectors = try XCTUnwrap(JSONValue.parse(Data(contentsOf: url))?.array)
        XCTAssertFalse(vectors.isEmpty)
        for vector in vectors {
            let name = try XCTUnwrap(vector["name"]?.string)
            let slot = try XCTUnwrap(vector["slot"]?.string)
            let action = try XCTUnwrap(vector["action"])
            let blocked = try XCTUnwrap(vector["blocked"]?.bool)
            for (fixture, path) in [("full-example", "settings.keys.rules.0"), ("single-key-rule", "settings.key-rule")] {
                let document = SharedVectors.document(fixture)
                    .with(path + ".trigger", .object(["type": .string("key"), "code": .int(36)]))
                    .with(path + ".mods", .array([]))
                    .with(path + "." + slot, action)
                XCTAssertEqual(SharedSetupLimits.check(value: document).limits, blocked ? ["keys-protected-key"] : [], "\(fixture): \(name)")
            }
        }
    }
}

extension SharedSetupVectorTests {
    private func keyVectors(_ name: String) throws -> [JSONValue] {
        let url = try XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json", subdirectory: "Fixtures"))
        return try XCTUnwrap(JSONValue.parse(Data(contentsOf: url))?.array)
    }

    private func rule(_ key: Int, tap: JSONValue? = nil, hold: JSONValue? = nil, layer: JSONValue? = nil,
                      mods: JSONValue = .array([]), app: JSONValue? = nil, apps: JSONValue? = nil, enabled: JSONValue = .bool(true)) -> JSONValue {
        .object([
            "trigger": .object(["type": .string("key"), "code": .int(key)]), "enabled": enabled,
            "tap": tap ?? .object(["type": .string("chord"), "key": .int(key), "mods": .array([])]),
            "hold": hold, "layer": layer, "mods": mods, "holdMs": .int(200), "anyExtraMods": .bool(false),
            "scope": .object(["mode": .string(app == nil && apps == nil ? "everywhere" : "only"), "apps": apps ?? .array(app.map { [$0] } ?? [])]),
        ].compactMapValues { $0 })
    }

    func testSharedLayerSafetyVectors() throws {
        let document = SharedVectors.document("full-example")
        for vector in try keyVectors("shared-key-layer-vectors") {
            let rules = try XCTUnwrap(vector["rules"]?.array).map {
                rule($0["key"]!.integer!, tap: $0["tap"], hold: $0["hold"], layer: $0["layer"],
                     mods: $0["mods"] ?? .array([]), app: $0["app"], apps: $0["apps"], enabled: $0["enabled"] ?? .bool(true))
            }
            let result = SharedSetupLimits.check(value: document.with("settings.keys.rules", .array(rules)))
            XCTAssertEqual(result.ok, vector["blocked"]?.bool == false, "\(vector["name"]?.string ?? ""): \(result.limits)")
        }
    }

    func testAcceptedSharedRulesProduceOutputInTheRemapEngine() throws {
        let document = SharedVectors.document("full-example")
        let actionVectors = try keyVectors("shared-key-action-vectors")
        let actions = actionVectors.compactMap { $0["action"] } + [
            .object(["type": .string("text"), "text": .string("")]),
            .object(["type": .string("openURL"), "url": .string("")]),
            .object(["type": .string("openApp"), "bundle": .string("")]),
            .object(["type": .string("shell"), "command": .string("")]),
            .object(["type": .string("future-action")]),
        ]
        let app = JSONValue.string("com.apple.Safari")
        let nav = JSONValue.string("nav")
        let more = JSONValue.string("more")
        let activator = rule(79, hold: .object(["type": .string("layer"), "name": nav]))
        let nested = rule(80, hold: .object(["type": .string("layer"), "name": more]), layer: nav)
        var accepted = 0
        var refused = 0
        for key in SharedSetupTable.protectedKeys {
            let trigger = Trigger.key(key)
            for action in actions {
                for onHold in [false, true] {
                    for layerDepth in 0...2 {
                        let inLayer = layerDepth > 0
                        let activeLayer = layerDepth == 2 ? more : nav
                        let mods: Mods = inLayer ? .shift : []
                        let bundle = inLayer ? app.string : nil
                        let candidate = rule(key, tap: onHold ? nil : action, hold: onHold ? action : nil,
                                             layer: inLayer ? activeLayer : nil, mods: inLayer ? .strings(["shift"]) : .array([]),
                                             app: inLayer ? app : nil)
                        let fallback = rule(key)
                        var values = inLayer ? [fallback, activator, rule(34, layer: nav), candidate] : [candidate]
                        if layerDepth == 2 { values += [nested, rule(35, layer: more)] }
                        let share = document.with("settings.keys.rules", .array(values))
                        guard SharedSetupLimits.check(value: share).ok else { refused += 1; continue }
                        accepted += 1
                        let rules = try values.map { try XCTUnwrap(SharedSetupFit.itemRule($0).decode(Rule.self)) }
                        for (releaseAt, tick, interrupt) in [(0.1, false, false), (0.4, true, false), (0.1, false, true)] {
                            let engine = RemapEngine(rules: rules)
                            if inLayer {
                                _ = engine.handle(InputEvent(.down, .key(79), time: 0))
                                _ = engine.tick(now: 0.3)
                                XCTAssertEqual(engine.layers, ["nav"])
                            }
                            if layerDepth == 2 {
                                _ = engine.handle(InputEvent(.down, .key(80), time: 0.4))
                                _ = engine.tick(now: 0.7)
                                XCTAssertEqual(engine.layers, ["nav", "more"])
                            }
                            let down = engine.handle(InputEvent(.down, trigger, mods: mods, bundle: bundle, time: 1))
                            var output = down.emits
                            if tick { output += engine.tick(now: 1.3) }
                            if interrupt {
                                output += engine.handle(InputEvent(.down, .key(95), mods: mods, bundle: bundle, time: 1.05)).emits
                            }
                            let heldLayer = rules.first { $0.trigger == trigger && $0.hold != nil }?.hold
                            let openedLayer: Bool
                            if case .layer(let name)? = heldLayer { openedLayer = engine.layers.contains(name) }
                            else { openedLayer = false }
                            let up = engine.handle(InputEvent(.up, trigger, mods: mods, bundle: bundle, time: 1 + releaseAt))
                            output += up.emits
                            let meaningful = output.contains { emit in
                                switch emit {
                                case .key, .media, .mouse: return true
                                case .modifier(let mods, _): return !mods.isEmpty
                                case .command(let id), .protectedCommand(let id, _): return SharedSetupTable.commands.contains(id)
                                case .replayKey: return true
                                default: return false
                                }
                            }
                            XCTAssertTrue(!down.swallow || meaningful || openedLayer, "key \(key), hold \(onHold), layer depth \(layerDepth): \(action)")
                        }
                    }
                }
            }
        }
        XCTAssertGreaterThan(accepted, 100)
        XCTAssertGreaterThan(refused, 100)
    }
}

extension SharedSetupVectorTests {
    func testSharedRuleProvenanceSurvivesAnOlderAppSavingTheRule() throws {
        let wire = try XCTUnwrap(SharedVectors.document("single-key-rule")["settings"]?["key-rule"])
        let stored = SharedSetupFit.itemRule(wire)
        var knownFields = try XCTUnwrap(stored.object)
        knownFields["shared"] = nil
        let oldAppCopy = JSONValue.object(knownFields)
        let imported = try XCTUnwrap(oldAppCopy.decode(Rule.self))
        XCTAssertEqual(imported.shared, true)
        let own = Rule(trigger: .key(36), tap: .nothing)
        let ownReloaded = try XCTUnwrap(JSONValue.of(own)?.decode(Rule.self))
        XCTAssertNil(ownReloaded.shared)
    }
}
