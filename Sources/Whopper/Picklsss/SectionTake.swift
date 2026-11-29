import Foundation
import AudioCore
import WhopperKit

@MainActor
struct SectionTake {
    let part: SharedSection
    let setup: SharedSetup
    let plan: FitPlan
    let environment: ReceiverEnvironment

    func fit(over base: Data?) -> SharedSetupFitResult {
        var receiver = environment
        receiver.sections = [:]
        receiver.sections[part.recipePart] = base
        var sectionPlan = plan
        sectionPlan.lines = plan.lines.filter { $0.part == part.rawValue }
        return SharedSetupFit.fit(setup, plan: sectionPlan, for: receiver)
    }

    var usable: Bool { plan.lines.contains { $0.part == part.rawValue && !$0.state.isOff } }

    var saveBarSection: SaveBarSection {
        switch part {
        case .audio:
            return SaveBarSection(id: "audio", title: "Audio", fingerprint: { data in
                guard let audio = RecipeJSON.decode(AudioSettings.self, from: data) else { return nil }
                return RecipeJSON.encode(Self.audioPart(from: audio, into: AudioSettings()))
            }, copy: { source, target in
                guard let source = RecipeJSON.decode(AudioSettings.self, from: source),
                      let target = RecipeJSON.decode(AudioSettings.self, from: target) else { return nil }
                return RecipeJSON.encode(Self.audioPart(from: source, into: target))
            })
        case .microphone: return SectionReuse("audio.mic").section
        case .keys: return SectionReuse("input").section
        default: return SectionReuse(part.recipePart).section
        }
    }

    private static func audioPart(from source: AudioSettings, into target: AudioSettings) -> AudioSettings {
        var result = target
        result.eq = source.eq
        result.eq.permissionVerified = target.eq.permissionVerified
        result.inputPin = source.inputPin
        result.keepAlive = source.keepAlive
        return result
    }
}
