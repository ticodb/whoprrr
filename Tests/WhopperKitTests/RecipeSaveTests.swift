import XCTest
@testable import WhopperKit

/// Runs scheduled work when the test says time has passed.
@MainActor
final class ManualScheduler: RecipeScheduler {
    private struct Job { let id: Int; let due: TimeInterval; let work: @MainActor () -> Void }
    private var jobs: [Job] = []
    private var cancelled = Set<Int>()
    private var next = 0
    private(set) var now: TimeInterval = 0
    var pending: Int { jobs.filter { !cancelled.contains($0.id) }.count }

    func schedule(after seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> () -> Void {
        next += 1
        let id = next
        jobs.append(Job(id: id, due: now + seconds, work: work))
        return { [weak self] in self?.cancelled.insert(id) }
    }

    func advance(_ seconds: TimeInterval) {
        let target = now + seconds
        while let job = jobs.filter({ !cancelled.contains($0.id) && $0.due <= target + 1e-9 }).min(by: { ($0.due, $0.id) < ($1.due, $1.id) }) {
            now = max(now, job.due)
            jobs.removeAll { $0.id == job.id }
            job.work()
        }
        now = target
    }
}

@MainActor
class RecipeHarnessCase: XCTestCase {
    var clock = Date(timeIntervalSince1970: 1_795_000_000)       // 2026-11-18
    var dirs: [URL] = []

    override func tearDown() {
        for d in dirs { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: d.path); try? FileManager.default.removeItem(at: d) }
        dirs = []
        super.tearDown()
    }

    func tmpDir() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("whoprrr-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        dirs.append(d)
        return d
    }

    struct Harness {
        let store: RecipeStore
        let bar: SaveBarController
        let sched: ManualScheduler
        let audio: FakeSurface
        let windows: FakeSurface
        let url: URL
    }

    func harness(url: URL? = nil) -> Harness {
        let u = url ?? tmpDir().appendingPathComponent("recipes.json")
        let s = RecipeStore(url: u, now: { [unowned self] in self.clock })
        let a = FakeSurface("audio", "home-audio"), w = FakeSurface("windows", "home-windows")
        s.register(a); s.register(w)
        let sched = ManualScheduler()
        let bar = SaveBarController(store: s, scheduler: sched, draftURL: u.deletingLastPathComponent().appendingPathComponent("save-draft.json"))
        return Harness(store: s, bar: bar, sched: sched, audio: a, windows: w, url: u)
    }

    func tick(_ s: TimeInterval = 60) { clock = clock.addingTimeInterval(s) }

    let home: [DeviceSignature] = [.init(kind: .display, key: "samsung", name: "S34CG50"), .init(kind: .audioInput, key: "rode", name: "RØDE PodMic USB")]
    let road: [DeviceSignature] = [.init(kind: .audioOutput, key: "airpods", name: "AirPods")]
}

final class AutosaveTests: RecipeHarnessCase {
    func makeDesk(_ h: Harness, includes: Set<String> = ["audio", "windows"]) -> Recipe {
        h.store.create(name: "Desk", symbol: "house", includes: includes, devices: home, autoApply: true)
    }

    func edit(_ h: Harness, audio: String) {
        h.audio.value = audio
        h.bar.settingsDidChange()
    }

    func testDebouncesAndRetainsOneEarlierVersionPerVisit() {
        let h = harness()
        let desk = makeDesk(h)
        edit(h, audio: "first")
        h.sched.advance(1.9)
        XCTAssertEqual(h.store.active, desk)
        edit(h, audio: "second")
        h.sched.advance(1.9)
        XCTAssertEqual(h.store.active, desk)
        h.sched.advance(0.1)
        XCTAssertEqual(h.bar.confirmation?.message, "Saved to Desk")
        let second = h.store.active
        h.sched.advance(4)
        XCTAssertNil(h.bar.confirmation)
        XCTAssertEqual(h.bar.changedSections, ["audio"])
        edit(h, audio: "third")
        h.bar.noteLeaving()
        XCTAssertTrue(h.bar.changedSections.isEmpty)
        XCTAssertEqual(h.store.active?.previous?.sections, desk.sections)
        let third = h.store.active
        XCTAssertNotEqual(second?.sections, third?.sections)
        edit(h, audio: "fourth")
        XCTAssertTrue(h.bar.save())
        XCTAssertEqual(h.store.active?.previous?.sections, third?.sections)
    }

    func testKeepChangesAdvancesOnlyTheSavedCheckpoint() {
        let h = harness()
        let desk = makeDesk(h, includes: ["audio"])
        edit(h, audio: "bass")
        XCTAssertFalse(h.bar.hasSavedChanges)
        h.windows.value = "tiled"
        h.bar.settingsDidChange()
        h.sched.advance(2)
        XCTAssertTrue(h.bar.hasSavedChanges)
        XCTAssertTrue(h.bar.keepChanges())
        XCTAssertEqual(h.bar.changedSections, ["windows"])
        XCTAssertFalse(h.bar.hasSavedChanges)
        XCTAssertNil(h.store.active?.sections["windows"])
        edit(h, audio: "flat")
        h.bar.putBack("audio")
        XCTAssertEqual(h.audio.value, "bass")
        XCTAssertEqual(h.store.active?.previous?.sections, desk.sections)
        XCTAssertTrue(h.bar.keepPart("windows"))
        XCTAssertTrue(h.bar.keepChanges())
        XCTAssertTrue(h.bar.changedSections.isEmpty)
    }

    func testAbsentPartStaysLiveUntilExplicitlyAdded() {
        let h = harness()
        let desk = makeDesk(h, includes: ["audio"])
        h.windows.value = "tiled"
        h.bar.settingsDidChange()
        h.sched.advance(3)
        XCTAssertEqual(h.store.active, desk)
        XCTAssertEqual(h.bar.unaddedSections.map(\.id), ["windows"])
        h.bar.noteLeaving()
        XCTAssertTrue(h.bar.changedSections.isEmpty)
        XCTAssertEqual(h.windows.value, "tiled")
        XCTAssertTrue(h.bar.keepPart("windows"))
        XCTAssertEqual(h.store.active?.sections["windows"], RecipeStore.sections(["windows": "tiled"])["windows"])
    }

    func testNoActiveRecipeHasNoRows() {
        let h = harness()
        h.bar.start()
        edit(h, audio: "bass")
        XCTAssertFalse(h.bar.pending)
        XCTAssertTrue(h.bar.changedSections.isEmpty)
    }

    func testPutBackOnlyOneSectionAndUndoSavesItAgain() {
        let h = harness()
        _ = makeDesk(h)
        edit(h, audio: "bass")
        h.windows.value = "tiled"
        XCTAssertTrue(h.bar.save())
        h.bar.putBack("audio")
        XCTAssertEqual(h.store.active?.sections, RecipeStore.sections(["audio": "home-audio", "windows": "tiled"]))
        XCTAssertEqual(h.bar.changedSections, ["windows"])
        h.bar.undoSave()
        XCTAssertEqual(h.store.active?.sections, RecipeStore.sections(["audio": "bass", "windows": "tiled"]))
    }

    func testNewRecipeKeepsLiveAndRestoresOriginalCheckpoint() {
        let h = harness()
        let desk = makeDesk(h, includes: ["audio"])
        edit(h, audio: "bass")
        XCTAssertTrue(h.bar.save())
        XCTAssertTrue(h.bar.keepPart("windows"))
        XCTAssertTrue(h.bar.saveAsNew(name: "Desk 2"))
        XCTAssertEqual(h.store.recipe(desk.id), desk)
        XCTAssertEqual(h.store.active?.sections, RecipeStore.sections(["audio": "bass", "windows": "home-windows"]))
        XCTAssertTrue(h.bar.changedSections.isEmpty)
    }

    func testLaunchDifferencesWaitForAnAnswerAndDoNotLeakIntoOtherSaves() {
        let h = harness()
        let desk = makeDesk(h)
        let reopened = harness(url: h.url)
        reopened.audio.value = "leftover"
        reopened.bar.start()
        XCTAssertEqual(reopened.bar.startupParts, ["audio"])
        edit(reopened, audio: "new bass")
        reopened.windows.value = "tiled"
        reopened.bar.settingsDidChange()
        reopened.sched.advance(2)
        XCTAssertEqual(reopened.store.active?.sections["audio"], desk.sections["audio"])
        XCTAssertEqual(reopened.store.active?.sections["windows"], RecipeStore.sections(["windows": "tiled"])["windows"])
        XCTAssertTrue(reopened.bar.keepPart("audio"))
        XCTAssertTrue(reopened.bar.startupParts.isEmpty)
        XCTAssertEqual(reopened.store.active?.sections["audio"], RecipeStore.sections(["audio": "new bass"])["audio"])
    }

    func testLegacyCrashDraftOffersAnUnaddedChangeOnce() {
        let h = harness()
        let desk = makeDesk(h, includes: ["audio"])
        let draftURL = h.url.deletingLastPathComponent().appendingPathComponent("save-draft.json")
        let drafts = JSONStore<SaveBarDraft?>(url: draftURL)
        XCTAssertTrue(drafts.save(SaveBarDraft(recipeID: desk.id, baseline: RecipeStore.sections(["windows": "home-windows"]))))
        let reopened = harness(url: h.url)
        reopened.windows.value = "tiled"
        reopened.bar.start()
        XCTAssertEqual(reopened.bar.startupParts, ["windows"])
        XCTAssertEqual(reopened.bar.changedSections, ["windows"])
        XCTAssertNil(drafts.load(default: nil))
        reopened.bar.putBack("windows")
        XCTAssertEqual(reopened.windows.value, "home-windows")
        reopened.bar.undoSave()
        XCTAssertEqual(reopened.windows.value, "tiled")
        XCTAssertEqual(reopened.bar.startupParts, ["windows"])
        XCTAssertNil(reopened.store.active?.sections["windows"])
    }

    func testAnUnansweredLaunchDifferenceAsksBeforeAGearSwitch() {
        let h = harness()
        let desk = makeDesk(h, includes: ["windows"])
        let reopened = harness(url: h.url)
        reopened.windows.value = "tiled"
        reopened.bar.start()
        XCTAssertEqual(reopened.bar.startupParts, ["windows"])
        let gear = [DeviceSignature(kind: .display, key: "studio", name: "Studio")]
        reopened.windows.value = "studio-windows"
        let studio = reopened.store.addTaken(Recipe(name: "Studio", symbol: "house", devices: gear,
                                                    sections: reopened.store.snapshot(["windows"]), autoApply: false))
        reopened.windows.value = "tiled"
        reopened.store.setAutoApply(studio.id, true)
        guard case .ask(let pending) = reopened.store.considerAutoSwitch(connected: gear) else {
            return XCTFail("The switch must ask, not stay silent")
        }
        XCTAssertEqual(pending.currentID, desk.id)
        reopened.store.resolveSwitch(.saveThenSwitch)
        XCTAssertEqual(reopened.store.activeID, studio.id)
        XCTAssertEqual(reopened.store.recipe(desk.id)?.sections["windows"], RecipeStore.sections(["windows": "tiled"])["windows"])
        XCTAssertEqual(reopened.windows.value, "studio-windows")
    }

    func testFailedWriteKeepsTheLiveChangeForRetry() throws {
        let h = harness()
        let desk = makeDesk(h)
        let directory = h.url.deletingLastPathComponent()
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        edit(h, audio: "bass")
        h.sched.advance(2)
        XCTAssertTrue(h.bar.saveFailed)
        XCTAssertEqual(h.audio.value, "bass")
        XCTAssertEqual(h.store.active, desk)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
        XCTAssertTrue(h.bar.save())
        XCTAssertFalse(h.bar.saveFailed)
        XCTAssertEqual(h.store.active?.sections["audio"], RecipeStore.sections(["audio": "bass"])["audio"])
    }
}

final class AutosaveReplacementTests: RecipeHarnessCase {
    func testSwitchFlushesFirstAndFailedApplyDoesNotWriteBack() {
        let h = harness()
        let desk = h.store.create(name: "Desk", symbol: "house", includes: ["audio", "windows"], devices: [], autoApply: false)
        h.audio.value = "road"
        h.windows.value = "road windows"
        let road = h.store.create(name: "Road", symbol: "car", includes: ["audio", "windows"], devices: [], autoApply: false)
        h.store.apply(desk.id)
        h.audio.value = "desk bass"
        h.bar.settingsDidChange()
        h.windows.failApply = true
        XCTAssertEqual(h.store.apply(road.id), ["Windows"])
        XCTAssertTrue(h.bar.changedSections.isEmpty)
        h.audio.value = "road bass"
        h.bar.settingsDidChange()
        h.sched.advance(2)
        XCTAssertEqual(h.store.recipe(desk.id)?.sections["audio"], RecipeStore.sections(["audio": "desk bass"])["audio"])
        XCTAssertEqual(h.store.recipe(road.id)?.sections["windows"], road.sections["windows"])
        XCTAssertEqual(h.store.recipe(road.id)?.sections["audio"], RecipeStore.sections(["audio": "road bass"])["audio"])
        XCTAssertTrue(h.store.apply(road.id).contains("Windows"))
        XCTAssertTrue(h.bar.changedSections.isEmpty)
    }

    func testGoingBackAndAuthorsOriginalDoNotScheduleAnotherSave() {
        let h = harness()
        let original = RecipeStore.sections(["audio": "author"])
        var taken = Recipe(name: "Taken", symbol: "house", devices: [], sections: original, autoApply: false)
        taken.authorsOriginal = AuthorsOriginal(title: "Taken", madeBy: nil, setup: Data(), fittedSections: original, takenAt: clock)
        h.store.addTaken(taken)
        h.store.apply(taken.id)
        h.audio.value = "mine"
        h.bar.settingsDidChange()
        h.sched.advance(2)
        XCTAssertTrue(h.store.hasChangedTakenCopy(taken.id))
        XCTAssertFalse(h.store.isModified(taken.id))
        XCTAssertEqual(h.store.goBack(taken.id), [])
        XCTAssertFalse(h.store.hasChangedTakenCopy(taken.id))
        XCTAssertEqual(h.store.goBack(taken.id), [])
        XCTAssertEqual(h.store.goToAuthorsOriginal(taken.id), [])
        h.bar.settingsDidChange()
        h.sched.advance(10)
        XCTAssertEqual(h.store.active?.sections, original)
        XCTAssertEqual(h.store.active?.previous?.sections, RecipeStore.sections(["audio": "mine"]))
    }

    func testRestoringBeforeTakeDeactivatesADifferentRecipeAndKeepsItsSavedEdits() {
        let h = harness()
        let taken = h.store.create(name: "Taken", symbol: "house", includes: ["audio"], devices: [], autoApply: false)
        h.audio.value = "desk"
        let desk = h.store.create(name: "Desk", symbol: "house", includes: ["audio"], devices: [], autoApply: false)
        h.audio.value = "desk bass"
        h.bar.settingsDidChange()
        XCTAssertTrue(h.store.restoreBeforeTake(RecipeStore.sections(["audio": "before take"]), removing: taken.id))
        h.bar.settingsDidChange()
        h.sched.advance(2)
        XCTAssertNil(h.store.activeID)
        XCTAssertNil(h.store.recipe(taken.id))
        XCTAssertEqual(h.audio.value, "before take")
        XCTAssertEqual(h.store.recipe(desk.id)?.sections, RecipeStore.sections(["audio": "desk bass"]))
    }

    func testBackupReplacementEstablishesACheckpointWithoutSavingTheRestoredSettings() {
        let h = harness()
        let desk = h.store.create(name: "Desk", symbol: "house", includes: ["audio"], devices: [], autoApply: false)
        h.audio.value = "edit before restore"
        h.bar.settingsDidChange()
        XCTAssertTrue(h.store.replaceLiveSettings {
            h.audio.value = "restored"
            h.bar.settingsDidChange()
        })
        h.bar.settingsDidChange()
        h.sched.advance(2)
        XCTAssertTrue(h.bar.changedSections.isEmpty)
        XCTAssertEqual(h.store.recipe(desk.id)?.sections, RecipeStore.sections(["audio": "edit before restore"]))
    }
}

// MARK: Previous version

final class PreviousVersionTests: RecipeHarnessCase {
    func testEverySaveKeepsTheVersionBeforeIt() {
        let h = harness()
        let r = h.store.create(name: "Desk", symbol: "house", includes: ["audio"], devices: home, autoApply: false)
        let t0 = h.store.recipe(r.id)!.updatedAt
        h.audio.value = "v2"; tick(); h.store.save(r.id)
        XCTAssertEqual(h.store.recipe(r.id)?.previous?.sections["audio"], RecipeJSON.encode(["v": "home-audio"]))
        XCTAssertEqual(h.store.recipe(r.id)?.previous?.savedAt, t0)
        XCTAssertEqual(h.store.recipe(r.id)?.previous?.replacedAt, clock)
        h.audio.value = "v3"; tick(); h.store.save(r.id)
        XCTAssertEqual(h.store.recipe(r.id)?.previous?.sections["audio"], RecipeJSON.encode(["v": "v2"]))     // one version only
        XCTAssertEqual(h.store.recipe(r.id)?.sections["audio"], RecipeJSON.encode(["v": "v3"]))
    }

    func testGoingBackSwapsAndDoingItAgainReturns() {
        let h = harness()
        let r = h.store.create(name: "Desk", symbol: "house", includes: ["audio", "windows"], devices: home, autoApply: false)
        h.audio.value = "v2"; tick(); h.store.save(r.id)
        let saved = h.store.recipe(r.id)!

        XCTAssertEqual(h.store.goBack(r.id), [])
        XCTAssertEqual(h.audio.value, "home-audio")
        XCTAssertEqual(h.store.recipe(r.id)?.sections["audio"], RecipeJSON.encode(["v": "home-audio"]))
        XCTAssertEqual(h.store.recipe(r.id)?.previous?.sections, saved.sections)
        XCTAssertTrue(h.store.recipe(r.id)!.previous!.isNewer)
        XCTAssertFalse(h.store.isModified(r.id))

        XCTAssertEqual(h.store.goBack(r.id), [])                            // and back again
        XCTAssertEqual(h.audio.value, "v2")
        XCTAssertEqual(h.store.recipe(r.id)?.sections, saved.sections)
        XCTAssertEqual(h.store.recipe(r.id)?.updatedAt, saved.updatedAt)
        XCTAssertEqual(h.store.recipe(r.id)?.previous?.sections, saved.previous?.sections)
        XCTAssertFalse(h.store.recipe(r.id)!.previous!.isNewer)
        XCTAssertFalse(h.store.isModified(r.id))
    }

    func testGoingBackOnARecipeThatIsNotActiveChangesOnlyTheRecipe() {
        let h = harness()
        let a = h.store.create(name: "Desk", symbol: "house", includes: ["audio"], devices: home, autoApply: false)
        h.audio.value = "v2"; h.store.save(a.id)
        let b = h.store.create(name: "Road", symbol: "airplane", includes: ["audio"], devices: road, autoApply: false)
        XCTAssertEqual(h.store.activeID, b.id)
        XCTAssertEqual(h.store.goBack(a.id), [])
        XCTAssertEqual(h.audio.value, "v2")
        XCTAssertEqual(h.store.activeID, b.id)
        XCTAssertEqual(h.store.recipe(a.id)?.sections["audio"], RecipeJSON.encode(["v": "home-audio"]))
    }

    func testNothingToGoBackToIsReportedNotInvented() {
        let h = harness()
        let r = h.store.create(name: "Desk", symbol: "house", includes: ["audio"], devices: [], autoApply: false)
        XCTAssertFalse(h.store.canGoBack(r.id))
        XCTAssertNil(h.store.goBack(r.id))
        XCTAssertNil(h.store.goBack(UUID()))
    }

    func testGoingBackReportsAPartThatCouldNotBeApplied() {
        let h = harness()
        let r = h.store.create(name: "Desk", symbol: "house", includes: ["audio", "windows"], devices: [], autoApply: false)
        h.windows.value = "w2"; h.store.save(r.id)
        h.windows.failApply = true
        XCTAssertEqual(h.store.goBack(r.id), ["Windows"])
    }

    func testPreviousVersionSurvivesARelaunch() {
        let url = tmpDir().appendingPathComponent("recipes.json")
        let h = harness(url: url)
        let r = h.store.create(name: "Desk", symbol: "house", includes: ["audio"], devices: home, autoApply: false)
        h.audio.value = "v2"; tick(); h.store.save(r.id); _ = h.store.goBack(r.id)
        let h2 = harness(url: url)
        XCTAssertEqual(h2.store.recipe(r.id), h.store.recipe(r.id))
        XCTAssertEqual(h2.store.recipe(r.id)?.previous?.isNewer, true)
    }

    func testSavingKeepsEachRecipesOwnCopy() {
        let h = harness()
        let a = h.store.create(name: "Desk", symbol: "house", includes: ["audio"], devices: home, autoApply: false)
        let b = h.store.create(name: "Road", symbol: "airplane", includes: ["audio"], devices: road, autoApply: false)
        h.audio.value = "bass"; h.store.save(b.id)
        XCTAssertEqual(h.store.recipe(a.id)?.sections["audio"], RecipeJSON.encode(["v": "home-audio"]))
        XCTAssertNil(h.store.recipe(a.id)?.previous)
    }

    func testMenuWording() {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let loc = Locale(identifier: "en_GB")
        let now = utc(2026, 11, 26, 10, 0)
        func title(replaced: Date, newer: Bool = false, saved: Date? = nil) -> String {
            RecipeWording.goBackTitle(RecipeVersion(sections: [:], savedAt: saved ?? replaced, replacedAt: replaced, isNewer: newer), now: now, calendar: cal, locale: loc)
        }
        XCTAssertEqual(title(replaced: utc(2026, 11, 26, 8, 0)), "Go back to the version before today’s save")
        XCTAssertEqual(title(replaced: utc(2026, 11, 25, 18, 42)), "Go back to the version before yesterday’s save")
        XCTAssertEqual(title(replaced: utc(2026, 11, 23, 9, 0)), "Go back to the version before Monday’s save")
        XCTAssertEqual(title(replaced: utc(2026, 11, 12, 9, 0)), "Go back to the version before the save on 12 Nov")
        XCTAssertEqual(title(replaced: utc(2026, 11, 25, 18, 42), newer: true), "Go forward to the version you saved yesterday")
    }

    func utc(_ y: Int, _ m: Int, _ d: Int, _ h: Int, _ min: Int, _ s: Int = 0) -> Date {
        var c = DateComponents(); c.year = y; c.month = m; c.day = d; c.hour = h; c.minute = min; c.second = s
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        return cal.date(from: c)!
    }
}

extension RecipeStore {
    /// The sections a recipe of the fake surfaces holds, for comparing.
    static func sections(_ values: [String: String]) -> [String: Data] { values.mapValues { RecipeJSON.encode(["v": $0])! } }
}

final class AutoSwitchTests: RecipeHarnessCase {
    private func scene() -> (Harness, Recipe, Recipe) {
        let h = harness()
        let desk = h.store.create(name: "Desk", symbol: "house", includes: ["audio"], devices: home, autoApply: true)
        h.audio.value = "road audio"
        h.windows.value = "road windows"
        let car = h.store.create(name: "Road", symbol: "car", includes: ["audio", "windows"], devices: road, autoApply: true)
        h.store.apply(desk.id)
        h.windows.value = "home-windows"
        h.bar.noteLeaving()
        return (h, desk, car)
    }

    func testAnEditedPartTheRecipeHoldsSavesAndSwitchesSilently() {
        let (h, desk, car) = scene()
        h.audio.value = "bass+3"
        XCTAssertEqual(h.store.considerAutoSwitch(connected: road), .switchNow(car.id))
        XCTAssertEqual(h.store.activeID, car.id)
        XCTAssertEqual(h.store.recipe(desk.id)?.sections, RecipeStore.sections(["audio": "bass+3"]))
        XCTAssertNil(h.store.pendingSwitch)
        XCTAssertNil(h.store.notice)
    }

    func testUnaddedEditPromptsWhenTheCandidateCouldReplaceIt() {
        let (h, desk, car) = scene()
        h.windows.value = "desk windows"
        let expected = PendingSwitch(candidateID: car.id, candidateName: car.name, currentID: desk.id, currentName: desk.name, parts: ["Windows"])
        XCTAssertEqual(h.store.considerAutoSwitch(connected: road), .ask(expected))
        h.store.resolveSwitch(.stay)
        XCTAssertEqual(h.store.activeID, desk.id)
        XCTAssertNil(h.store.pendingSwitch)
        XCTAssertEqual(h.windows.value, "desk windows")
        h.store.considerAutoSwitch(connected: road)
        h.store.resolveSwitch(.saveThenSwitch)
        XCTAssertEqual(h.store.activeID, car.id)
        XCTAssertEqual(h.store.recipe(desk.id)?.sections["windows"], RecipeStore.sections(["windows": "desk windows"])["windows"])
        XCTAssertEqual(h.windows.value, "road windows")
    }

    func testSwitchWithoutItLeavesTheUnaddedPartOut() {
        let (h, desk, car) = scene()
        h.windows.value = "desk windows"
        h.store.considerAutoSwitch(connected: road)
        h.store.resolveSwitch(.switchWithoutSaving)
        XCTAssertEqual(h.store.activeID, car.id)
        XCTAssertNil(h.store.recipe(desk.id)?.sections["windows"])
    }

    func testWhenCandidateDoesNotHoldTheUnaddedPartItStaysLive() {
        let (h, _, car) = scene()
        var candidate = car
        candidate.sections["windows"] = nil
        h.store.replaceTaken(candidate)
        h.windows.value = "desk windows"
        XCTAssertEqual(h.store.considerAutoSwitch(connected: road), .switchNow(car.id))
        XCTAssertEqual(h.windows.value, "desk windows")
    }

    func testAutomaticSwitchDoesNotReplaceProtectedLaunchChanges() {
        let (h, desk, _) = scene()
        let relaunched = harness(url: h.url)
        relaunched.audio.value = "leftover"
        relaunched.bar.start()
        // It asks, and changes nothing until answered; staying silent would hide why gear switching stopped.
        guard case .ask = relaunched.store.considerAutoSwitch(connected: road) else { return XCTFail("Expected a question") }
        XCTAssertEqual(relaunched.store.activeID, desk.id)
        XCTAssertEqual(relaunched.audio.value, "leftover")
        XCTAssertTrue(relaunched.bar.keepPart("audio"))
        guard case .switchNow = relaunched.store.considerAutoSwitch(connected: road) else { return XCTFail("Expected automatic switch") }
    }
}
