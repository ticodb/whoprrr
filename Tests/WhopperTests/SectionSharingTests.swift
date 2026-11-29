import AudioCore
import InputCore
import WhopperKit
import XCTest
@testable import Whopper

final class SectionSharingTests: XCTestCase {
    @MainActor
    func testSectionShareUsesTheExistingOnePartFormatAndKeepsOtherSettingsPrivate() throws {
        var input = InputSettings()
        input.rules = [Rule(name: "Tico’s hidden label", trigger: .mouse(2), tap: .command("common.back"))]
        let mic = DeviceSignature(kind: .audioInput, key: "AppleUSBAudioEngine:Shure:42", name: "Shure MV7")
        let mouse = DeviceSignature(kind: .logitech, key: "046d:c52b:55", name: "MX Ergo")
        let inputData = try XCTUnwrap(RecipeJSON.encode(input))
        let audioData = try XCTUnwrap(RecipeJSON.encode(AudioSettings()))
        let recipe = ShareSession.sectionRecipe(.keys, live: ["input": inputData, "audio": audioData], gear: [mic, mouse])
        let result = SharedSetupExport.export(title: "Mouse shortcuts", line: "For my trackball.", recipe: recipe,
                                              parts: [SharedSection.keys.rawValue], includeTypingLanguage: false)
        let shared = try XCTUnwrap(result.setup)
        XCTAssertEqual(shared.parts, ["keys"])
        XCTAssertEqual(shared.gear.map(\.model), ["MX Ergo"])
        XCTAssertEqual(Array(shared.settings.keys), ["keys"])
        XCTAssertTrue(SharedSetupLimits.check(shared).ok)
        XCTAssertNil(shared.typingLanguage)
        let document = String(decoding: shared.encoded(), as: UTF8.self)
        for privateValue in ["Tico’s hidden label", mic.key, mouse.key, mic.name] {
            XCTAssertFalse(document.contains(privateValue))
        }
    }

    @MainActor
    func testTakingASharedMicSectionFitsOverTheDestinationAudio() throws {
        var author = AudioSettings()
        author.mic.gainDB = 5
        let recipe = Recipe(name: "Recorded voice", sections: ["audio": try XCTUnwrap(RecipeJSON.encode(author))])
        let export = SharedSetupExport.export(title: recipe.name, line: "A little more gain.", recipe: recipe, parts: ["microphone"])
        let setup = try XCTUnwrap(export.setup)
        var target = AudioSettings()
        target.eq.defaultProfile.preampDB = -5
        target.mix.set("com.apple.Music", volume: 0.35, muted: true, name: "Music")
        target.mic.gainDB = 2
        let data = try XCTUnwrap(RecipeJSON.encode(target))
        let environment = ReceiverEnvironment()
        let plan = SharedSetupFit.plan(setup, for: environment)
        let take = SectionTake(part: .microphone, setup: setup, plan: plan, environment: environment)
        XCTAssertTrue(take.usable)
        let fitted = try XCTUnwrap(take.fit(over: data).recipe.sections["audio"])
        let result = try XCTUnwrap(RecipeJSON.decode(AudioSettings.self, from: fitted))
        XCTAssertEqual(result.mic.gainDB, 5)
        XCTAssertEqual(result.eq, target.eq)
        XCTAssertEqual(result.mix, target.mix)
    }

    @MainActor
    func testSharingStillIncludesEachRoutingSettingOnce() throws {
        var audio = AudioSettings()
        audio.inputPin = InputPinPolicy(enabled: true, preferredUIDs: ["mic"])
        audio.keepAlive = ["speaker": KeepAliveSettings(enabled: true)]
        let data = try XCTUnwrap(RecipeJSON.encode(audio))
        let gear = [
            DeviceSignature(kind: .audioInput, key: "mic", name: "USB Mic"),
            DeviceSignature(kind: .audioOutput, key: "speaker", name: "Desk Speaker"),
        ]
        let recipe = ShareSession.sectionRecipe(.audio, live: ["audio": data], gear: gear)
        let one = SharedSetupExport.export(title: "Desk audio", line: "My settings.", recipe: recipe, parts: ["audio"])
        let both = SharedSetupExport.export(title: "Desk audio", line: "My settings.", recipe: recipe, parts: ["audio", "microphone"])
        let settings = try XCTUnwrap(both.setup?.settings)
        let output = try XCTUnwrap(settings["audio"])
        XCTAssertEqual(one.setup?.settings["audio"], output)
        XCTAssertEqual(output["keepInput"]?["enabled"]?.bool, true)
        XCTAssertEqual(output["keepInput"]?["gear"]?.array?.count, 1)
        XCTAssertEqual(output["keepAwake"]?.array?.count, 1)
        XCTAssertNil(settings["microphone"]?["keepInput"])
        XCTAssertNil(settings["microphone"]?["keepAwake"])
    }
}
