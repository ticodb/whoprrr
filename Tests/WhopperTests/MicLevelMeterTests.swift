import Combine
import XCTest
@testable import Whopper

final class MicLevelMeterTests: XCTestCase {
    @MainActor
    func testMeterPublishesOnlyChangedLevelsWithoutInvalidatingAudioControls() {
        let audio = AudioModel()
        var modelUpdates = 0
        let modelObservation = audio.objectWillChange.sink { modelUpdates += 1 }
        var meterUpdates: [[Float]] = []
        let meterObservation = audio.micLevelMeter.$levels.dropFirst().sink {
            meterUpdates.append([$0.input, $0.output])
        }

        let samples: [(Float, Float)] = [(0, 0), (0.25, 0.5), (0.25, 0.5), (0.25, 0.75), (0, 0)]
        for (input, output) in samples {
            audio.receiveMicLevels(input: input, output: output)
        }

        withExtendedLifetime((modelObservation, meterObservation)) {
            XCTAssertEqual(modelUpdates, 0)
            XCTAssertEqual(meterUpdates, [[0.25, 0.5], [0.25, 0.75], [0, 0]])
        }
    }
}
