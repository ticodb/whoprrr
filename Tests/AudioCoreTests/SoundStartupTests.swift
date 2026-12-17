import XCTest
@testable import AudioCore

final class SoundStartupTests: XCTestCase {
    func testLaunchLeavesInheritedSoundDefaultForMainRenderer() async throws {
        let recoveryRead = expectation(description: "startup recovery reads the default")
        recoveryRead.isInverted = true
        let system = InheritedSoundSystem(recoveryRead: recoveryRead)
        let engine = OutputEQEngine(system: system)
        engine.recoverSoundAtStartup(expectingMainSound: true, savedMix: MixSettings())
        await fulfillment(of: [recoveryRead], timeout: 0.2)

        let output = AudioDeviceInfo(objectID: 12, uid: "speakers", name: "Speakers",
                                     transport: .builtIn, inputChannels: 0, outputChannels: 2)
        XCTAssertEqual(try SoundSession.previousOutput(current: system.inherited, target: output,
                                                       canAdoptSound: true), output)
        withExtendedLifetime(engine) {}
    }

    private final class InheritedSoundSystem: AudioSystem {
        let recoveryRead: XCTestExpectation
        let inherited = AudioDeviceInfo(objectID: 11, uid: SoundOutput.uid, name: "Whoprrr Sound",
                                        transport: .virtual, inputChannels: 2, outputChannels: 2)

        init(recoveryRead: XCTestExpectation) { self.recoveryRead = recoveryRead }

        func devices() -> [AudioDeviceInfo] { [inherited] }
        func defaultInputUID() -> String? { nil }
        func defaultOutputUID() -> String? {
            recoveryRead.fulfill()
            // Stop an unexpected recovery before it can access the real HAL.
            return nil
        }
        func setDefaultInput(uid: String) -> Bool { false }
        func observe(_ handler: @escaping @Sendable () -> Void) -> @Sendable () -> Void { {} }
    }
}
