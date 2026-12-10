import os
import XCTest
@testable import AudioCore

final class AudioDeviceNotificationTests: XCTestCase {
    func testStartupNotificationStormTriggersOneDeviceReadPerBurst() throws {
        var postBurst: (() -> Void)?
        let system = CoreAudioSystem { queue, notify in
            postBurst = {
                queue.sync {
                    for _ in 0..<1_024 { notify() }
                }
            }
        }
        let reads = OSAllocatedUnfairLock(initialState: 0)
        let first = expectation(description: "first device refresh")
        let second = expectation(description: "next device refresh")
        let cancel = system.observe {
            let count = reads.withLock { count in
                count += 1
                return count
            }
            if count == 1 { first.fulfill() }
            if count == 2 { second.fulfill() }
        }
        defer { cancel() }
        let post = try XCTUnwrap(postBurst)

        post()
        wait(for: [first], timeout: 2)
        XCTAssertEqual(reads.withLock { $0 }, 1)

        post()
        wait(for: [second], timeout: 2)
        XCTAssertEqual(reads.withLock { $0 }, 2)
    }
}
