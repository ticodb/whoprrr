import Combine
import WhopperKit
import XCTest
@testable import AudioCore
@testable import Whopper

final class MixerStartupTests: XCTestCase {
    @MainActor
    func testStartupPublishesFirstAppToMixerModel() async {
        let app = MixApp(id: "example.player", name: "Player", isPlaying: true, processIDs: [42])
        await checkStartup(apps: [app])
    }

    @MainActor
    func testStartupPublishesEmptyFirstListAndReconciles() async {
        await checkStartup(apps: [])
    }

    @MainActor
    private func checkStartup(apps: [MixApp]) async {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = JSONStore<AudioSettings>(url: folder.appendingPathComponent("audio.json"))
        var settings = AudioSettings()
        settings.eq.enabled = true
        settings.eq.permissionVerified = true
        XCTAssertTrue(store.save(settings))

        let system = NoOutputSystem()
        let engine = OutputEQEngine(system: system) { _, changed in
            StartupProcessMonitor(apps: apps, changed: changed)
        }
        let model = AudioModel(system: system, store: store, outputEQEngine: engine)
        let appList = expectation(description: "first list delivered to the mixer")
        let firstReconcile = expectation(description: "first reconcile checks for the output device")
        let state = model.$eqState.first { $0 == .unavailable("No output device") }.sink { _ in
            firstReconcile.fulfill()
        }

        // An empty list reaches the same callback, but the model already displays an empty list.
        var list: AnyCancellable?
        if apps.isEmpty {
            let receiveList = engine.onMixApps
            engine.onMixApps = {
                XCTAssertEqual($0, [])
                receiveList?($0)
                appList.fulfill()
            }
        } else {
            list = model.$mixApps.first { $0 == apps }.sink { _ in appList.fulfill() }
        }

        model.setActive(audio: true, mic: false)
        await fulfillment(of: [appList, firstReconcile], timeout: 2)
        withExtendedLifetime((list, state)) {
            XCTAssertEqual(model.mixApps, apps)
        }
    }

    private final class StartupProcessMonitor: MixProcessMonitoring {
        var onBluetoothMicUse: ((BluetoothMicUse) -> Void)?
        private let apps: [MixApp]
        private let changed: ([MixApp], CallBypass, MixProcessSnapshot?) -> Void

        init(apps: [MixApp], changed: @escaping ([MixApp], CallBypass, MixProcessSnapshot?) -> Void) {
            self.apps = apps
            self.changed = changed
        }

        func refresh() {
            let snapshot = MixProcessSnapshot(ids: Set(apps.flatMap(\.processIDs)), identities: [:], idle: apps.isEmpty)
            changed(apps, CallBypass(processIDs: [], names: []), snapshot)
        }

        func stop() {}
    }

    private final class NoOutputSystem: AudioSystem {
        func devices() -> [AudioDeviceInfo] { [] }
        func defaultInputUID() -> String? { nil }
        func defaultOutputUID() -> String? { nil }
        func setDefaultInput(uid: String) -> Bool { false }
        func observe(_ handler: @escaping @Sendable () -> Void) -> @Sendable () -> Void { {} }
    }
}
