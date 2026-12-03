#if DEBUG
import SwiftUI
import AppKit
import AudioCore
import WhopperKit

/// Debug builds only: runs a JSON list of steps against the same controllers the buttons call, and takes screenshots of the main
/// window, so the shelf can be exercised end to end against a local test server without any synthetic click or keystroke.
///
///   WHOPRRR_SCRIPT=/path/steps.json  WHOPRRR_SHOTS_DIR=/dir  (WHOPRRR_SCRIPT_QUIT=1 quits at the end)
///
/// Each step is an object with a `do` name; see `step(_:)`. Output goes to stderr and `driver.log` in the shots folder.
@MainActor
enum DebugDriver {
    private static var env: [String: String] { ProcessInfo.processInfo.environment }
    private static var log: FileHandle?
    private static var recipeSampleGear: [DeviceSignature]?

    static func startIfRequested() {
        guard let path = env["WHOPRRR_SCRIPT"], let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let steps = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
        if let dir = env["WHOPRRR_SHOTS_DIR"] {
            try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let p = dir + "/driver.log"
            FileManager.default.createFile(atPath: p, contents: nil)
            log = FileHandle(forWritingAtPath: p)
        }
        Task {
            try? await Task.sleep(nanoseconds: 2_500_000_000)       // let the window, the pass and the gear settle
            for s in steps { await step(s) }
            emit("script done")
            if env["WHOPRRR_SCRIPT_QUIT"] == "1" { NSApp.terminate(nil) }
        }
    }

    private static func emit(_ s: String) {
        FileHandle.standardError.write(Data("driver: \(s)\n".utf8))
        log?.write(Data((s + "\n").utf8))
    }

    private static var c: PicklsssController { PicklsssController.shared }

    private static func waitUntil(_ timeout: Double = 8, _ ok: () -> Bool) async -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end { if ok() { return true }; try? await Task.sleep(nanoseconds: 100_000_000) }
        return ok()
    }

    private static func step(_ s: [String: Any]) async {
        let name = s["do"] as? String ?? ""
        let str = { (k: String) in s[k] as? String ?? "" }
        switch name {
        case "wait": try? await Task.sleep(nanoseconds: UInt64((s["secs"] as? Double ?? 1) * 1e9))
        case "trial-start":
            guard AppInfo.isQA else { return }
            await LicenseController.shared.startTrial()
        case "trial-retry":
            guard AppInfo.isQA else { return }
            await LicenseController.shared.retryTrial()
        case "trial-activate":
            guard AppInfo.isQA, let code = SetupCode.normalize(str("code")) else { return }
            await LicenseController.shared.activate(setupCode: code)
        case "trial-status":
            guard AppInfo.isQA else { return }
            let license = LicenseController.shared
            let progress = SetupController.shared.progress
            let runtime = license.state.runtimeFeatures(Shared.features.enabled, progress: progress)
            let features = runtime.map(\.rawValue).sorted().joined(separator: ",")
            emit("trial: active=\(license.isTrial) paid=\(license.isLicensed) canRun=\(license.canRun) days=\(license.trialStatus?.daysLeft ?? 0) badge=\(license.trialStatus?.badge ?? "-") micDeferred=\(license.trialWaitingForMic) step=\(SetupController.shared.step) runtime=\(features)")
        case "page": Shared.nav.page = AppPage(name: str("name")) ?? .recipes
        case "audio-section":
            guard env["WHOPPER_NO_START"] == "1", let section = AudioSection(rawValue: str("name")) else { return }
            Shared.nav.audioSection = section
            Shared.nav.page = .feature(.audio)
        case "shot": shot(str("name"))
        case "window": Shared.showWindow()   // the real window, with its title bar
        case "drawer-fit":
            guard env["WHOPPER_NO_START"] == "1" else { return }
            let panel = Shared.drawer
            panel.present()
            let overview = panel.frame
            Shared.openSection(.recipes)
            try? await Task.sleep(for: .milliseconds(200))
            let drawer = panel.frame
            Shared.closeDrawerSection()
            try? await Task.sleep(for: .milliseconds(200))
            let restored = panel.frame == overview
            panel.dismiss(animated: false)
            emit("drawer anchor preserved: \(drawer.maxX == overview.maxX && drawer.maxY == overview.maxY), overview restored: \(restored)")
        case "routing-sample":
            guard env["WHOPPER_NO_START"] == "1" else { return }
            let bt = AudioDeviceInfo(objectID: 1, uid: "bt", name: "Desk speaker", transport: .bluetooth, inputChannels: 0, outputChannels: 2)
            let mac = AudioDeviceInfo(objectID: 2, uid: "mac", name: "MacBook Speakers", transport: .builtIn, inputChannels: 0, outputChannels: 2)
            let usb = AudioDeviceInfo(objectID: 3, uid: "usb", name: "USB audio interface", transport: .usb, inputChannels: 2, outputChannels: 2)
            let empty = s["empty"] as? Bool ?? false
            Shared.audio.setPreviewDevices(empty ? [mac, usb] : [bt, mac, usb], defaultInput: usb.uid)
            Shared.audio.setPinned(usb.uid)
            Shared.audio.settings.keepAlive = empty ? [:] : [usb.uid: KeepAliveSettings(enabled: true)]
        case "preset-replace-sample":
            guard env["WHOPPER_NO_START"] == "1" else { return }
            let reuse = SectionReuse("audio.outputfx")
            for name in ["Desk effects", "TV effects"] {
                guard reuse.saveCopy(named: name, notes: "", in: Shared.presets) else { emit("could not seed \(name)"); return }
            }
            Shared.audio.settings.eq.enabled = true
            Shared.audio.settings.eq.dynamics.compressor.enabled.toggle()
            Shared.presentSheet(page: .feature(.audio)) { ReplaceSectionCopy(reuse: reuse) }
            emit("preset replacement sheet opened with two saved copies")
        case "effects-controls-sample":
            guard env["WHOPPER_NO_START"] == "1",
                  let info = PluginCatalog.effects().first(where: {
                      $0.isApple && $0.name.localizedCaseInsensitiveContains("lowpass")
                  }) else { return }
            let slot = info.makeSlot()
            Shared.audio.settings.eq.enabled = true
            Shared.audio.settings.eq.plugins = [slot]
            try? await Task.sleep(for: .milliseconds(150))
            Shared.audio.eqEngine.rack.apply(slots: [slot], sampleRate: 48000)
            Shared.showWindow(page: .feature(.audio))
            _ = await waitUntil { Shared.audio.pluginStatus[slot.id] == .ready }
            emit("Audio Unit fixture ready: \(Shared.audio.pluginStatus[slot.id] == .ready)")
        case "recipe-save-seed":
            Shared.nav.page = .feature(.windows)
            let parts = Set(s["parts"] as? [String] ?? ["windows"])
            let recipeName = s["name"] as? String ?? "Home Office"
            _ = Shared.recipes.create(name: recipeName, symbol: "house", includes: parts, devices: [], autoApply: false)
        case "recipe-detail-sample":
            guard env["WHOPPER_NO_START"] == "1" else { return }
            let speakers = DeviceSignature(kind: .audioOutput, key: "desk", name: "Edifier R1280")
            let mouse = DeviceSignature(kind: .logitech, key: "mouse", name: "MX Ergo")
            let recipe = Shared.recipes.create(name: "Desk", symbol: "house", includes: ["windows"],
                                               devices: [speakers], autoApply: true)
            Shared.nav.page = .recipes
            Shared.nav.selectedRecipe = recipe.id
            recipeSampleGear = [speakers, mouse]
        case "recipe-save-change":
            Shared.windows.settings.gap = s["gap"] as? Double ?? 18
            Shared.saveBar.settingsDidChange()
        case "recipe-save-change-many":
            guard env["WHOPPER_NO_START"] == "1" else { return }
            Shared.windows.settings.gap += 6
            Shared.clipboard.settings.maxAgeDays += 1
            Shared.input.settings.invertMouseWheel.toggle()
            Shared.audio.settings.eq.defaultProfile.preampDB -= 2
            Shared.audio.settings.eq.dynamics.ceilingDB -= 1
            Shared.audio.settings.mic.gainDB += 1
            Shared.audio.settings.inputPin.enabled.toggle()
            Shared.audio.settings.mix.set("example", volume: 0.4, muted: false, name: "Example")
            Shared.saveBar.settingsDidChange()
        case "recipe-save-put-back": Shared.saveBar.putBack(str("section"))
        case "recipe-popover-show":
            guard env["WHOPPER_NO_START"] == "1", let window = NSApp.windows.first(where: { $0 is MainWindow }), let screen = window.screen else { return }
            let original = window.frame
            defer { window.setFrame(original, display: true) }
            var frame = original
            let visible = screen.visibleFrame
            frame.origin = NSPoint(x: visible.maxX - frame.width, y: visible.maxY - frame.height)
            window.setFrame(frame, display: true)
            try? await Task.sleep(for: .milliseconds(250))
            let before = Set(NSApp.windows.filter(\.isVisible))
            NotificationCenter.default.post(name: .debugShowRecipeChanges, object: true, userInfo: s)
            let found = await waitUntil(2) { NSApp.windows.contains { !before.contains($0) && $0.isVisible } }
            if found, let popover = NSApp.windows.first(where: { !before.contains($0) && $0.isVisible }) {
                emit("native popover \(str("shot")): window=\(popover.windowNumber) frame=\(popover.frame) fits=\(visible.contains(popover.frame))")
                if let hold = s["hold"] as? Double { try? await Task.sleep(for: .seconds(hold)) }
            } else {
                emit("native popover \(str("shot")): not found")
            }
            NotificationCenter.default.post(name: .debugShowRecipeChanges, object: false)
        case "recipe-save-now": Shared.saveBar.save()
        case "recipe-save-state":
            emit("recipe save: \(Shared.saveBar.changedTitles.joined(separator: ", "))")
        case "mixer-preview":
            guard env["WHOPPER_NO_START"] == "1" else { return }
            let rows = s["apps"] as? [[String: Any]] ?? []
            var mix = MixSettings()
            var failures = Set<String>()
            let apps = rows.compactMap { row -> MixApp? in
                guard let id = row["id"] as? String, let name = row["name"] as? String else { return nil }
                mix.set(id, volume: row["volume"] as? Double ?? 1, muted: row["muted"] as? Bool ?? false, name: name)
                if row["failed"] as? Bool == true { failures.insert(id) }
                guard row["status"] as? String != "offline" else { return nil }
                return MixApp(id: id, name: name, isPlaying: row["status"] as? String != "running")
            }
            Shared.nav.page = .feature(.audio)
            Shared.audio.showDebugMixer(apps: apps, equalizerOn: s["equalizer"] as? Bool ?? true, failures: failures)
            Shared.audio.settings.mix = mix
            if let recipe = s["recipe"] as? String {
                _ = Shared.recipes.create(name: recipe, symbol: "house", includes: ["audio"], devices: [], autoApply: false)
            }
            Shared.saveBar.settingsDidChange()
        case "preset-seed":
            Shared.nav.page = .feature(.audio)
            let uid = "debug-xm4"
            Shared.audio.settings.eq.targetUID = uid
            Shared.audio.settings.knownNames[uid] = "Tico’s XM4s"
            Shared.audio.settings.eq.profiles[uid] = .flat
            let surface = PresetSurfaces.eq(Shared.audio)
            if let data = surface.capture() {
                Shared.presets.save("M1 MacBook Air", data: data, for: surface.key)
                Shared.presets.save("Xiaomi SO", data: data, for: surface.key)
                Shared.presets.saveNew("Sony XM4", data: data, at: surface.location)
            }
            _ = Shared.recipes.create(name: "Home Office", symbol: "house", includes: ["audio"], devices: [], autoApply: false)
        case "preset-change-eq":
            Shared.audio.eqProfile.preampDB = s["preamp"] as? Double ?? -2
            Shared.saveBar.settingsDidChange()
        case "preset-undo":
            Shared.saveBar.undoSave()
            emit("preset undo: preamp=\(Shared.audio.eqProfile.preampDB)")
        case "milestone-show":
            let rank = CookRank(shelfName: s["rank"] as? String)
            let count = s["pickles"] as? Int ?? 0
            let kind: PicklsssMilestone.Kind
            switch str("kind") {
            case "rank":
                guard let rank else { emit("milestone: missing rank"); return }
                kind = .rank(rank)
            case "keep": kind = .firstKeep
            case "first-take": kind = .firstTake(title: str("title"), inRecipes: true)
            case "ten": kind = .tenTakes
            case "twenty-five": kind = .twentyFiveTakes
            case "fifty": kind = .fiftyTakes
            default: kind = .pickle
            }
            let sample = PicklsssMilestone(kind: kind, rank: rank, pickles: count)
            c.showDebugMilestone(sample)
            emit("milestone: \(sample.title), rank=\(rank?.name ?? "-"), pickles=\(count)")
        case "say": emit("\(str("what")): \(describe())")
        case "shelf":
            if let t = s["tab"] as? String, let tab = PicklsssController.BrowseTab(rawValue: t) { c.tab = tab }
            if let q = s["search"] as? String { c.search = q }
            c.route = .shelf; c.close(); await c.loadShelf()
            emit("shelf: \(c.cards.map(\.title)) failure=\(String(describing: c.shelfFailure))")
        case "shelf-list-sample", "shelf-detail-sample":
            guard env["WHOPPER_NO_START"] == "1" else { return }
            var audio = AudioSettings()
            audio.eq.enabled = true
            audio.eq.profiles["desk-speakers"] = .flat
            let devices: [DeviceSignature] = [
                .init(kind: .display, key: "monitor", name: "Studio Display"),
                .init(kind: .audioOutput, key: "desk-speakers", name: "Edifier R1280"),
                .init(kind: .audioInput, key: "phone-mic", name: "iPhone Microphone")
            ]
            guard let data = RecipeJSON.encode(audio) else { return }
            let recipe = Recipe(name: "Desk speakers", devices: devices, sections: ["audio": data])
            guard var setup = SharedSetupExport.export(title: recipe.name, line: "A curve for small desk speakers.",
                                                       recipe: recipe, parts: ["audio"]).setup else { return }
            if let path = s["document"] as? String { try? setup.encoded().write(to: URL(fileURLWithPath: path)) }
            // An older upload had unrelated gear in both its document and card.
            setup.gear += [SharedGear(devices[0]), SharedGear(devices[2])]
            let card = ShelfCard(id: "sample", title: setup.title, line: setup.line, parts: setup.parts,
                                 gear: setup.gear, cook: ShelfCook(handle: "desk-cook"))
            Shared.nav.page = .picklsss
            let receiver = ReceiverEnvironment(gear: [devices[1]], macOS: "15.0",
                                               permissions: [.systemAudio: .notDetermined])
            if name == "shelf-list-sample" {
                let whole = ShelfCard(id: "whole", title: "Desk recipe", line: "Speakers and window layouts.",
                                      parts: ["audio", "windows"], gear: setup.gear, cook: card.cook)
                c.showDebugShelf([card, whole], gear: receiver.gear)
            } else {
                let environment = s["sampleReceiver"] as? Bool == true ? receiver : nil
                c.take = TakeSession(controller: c, card: card, debugSetup: setup, environment: environment)
            }
        case "open":
            guard let card = c.cards.first(where: { $0.title.hasPrefix(str("title")) }) else { emit("open: no card \(str("title"))"); return }
            Shared.nav.page = .picklsss
            await c.open(card)
            _ = await waitUntil { c.take?.stage != .loading }
            emit("open: stage=\(String(describing: c.take?.stage)) lines=\(c.take?.plan?.lines.map { "\($0.id):\($0.state.isOff ? "off" : "on")" } ?? [])")
        case "match": c.take?.toMatch()
        case "review": c.take?.toReview()
        case "toggle": c.take?.toggle(str("line"), on: s["on"] as? Bool ?? true)
        case "toggle-part": c.take?.toggle(s["lines"] as? [String] ?? [], on: s["on"] as? Bool ?? true)
        case "open-groups":
            if let t = c.take { t.openGroups = Set((s["ids"] as? [String]) ?? (t.grouping?.stays.map(\.id) ?? [])) }
            emit("groups: \(c.take?.grouping?.stays.map { "\($0.title) [\($0.lines.count)]" } ?? [])")
        case "choose":
            if let t = c.take, let i = s["index"] as? Int {
                let m = str("model"); t.choose(authorIndex: i, device: t.env.gear.first { $0.model == m })
            }
        case "apply":
            c.take?.requestApply()
            if s["nowait"] as? Bool == true { return }
            _ = await waitUntil(12) { c.take?.stage == .done || c.take?.showLock == true || c.take?.askCount == true || c.take?.message != nil }
            emit("apply: stage=\(String(describing: c.take?.stage)) lock=\(c.take?.showLock ?? false) ask=\(c.take?.askCount ?? false) message=\(c.take?.message ?? "-")")
        case "count":
            c.take?.answerCount(str("answer") == "yes" ? .yes : .no)
            if s["nowait"] as? Bool == true { return }
            _ = await waitUntil(12) { c.take?.stage == .done || c.take?.showLock == true || c.take?.message != nil }
            emit("count: stage=\(String(describing: c.take?.stage)) lock=\(c.take?.showLock ?? false) message=\(c.take?.message ?? "-")")
        case "part":
            c.take?.requestPart(str("part"), tryNow: s["try"] as? Bool ?? false)
            _ = await waitUntil(12) { c.take?.presetNote != nil || c.take?.showLock == true || c.take?.askCount == true || c.take?.message != nil }
            emit("part: note=\(c.take?.presetNote ?? "-") lock=\(c.take?.showLock ?? false) ask=\(c.take?.askCount ?? false) message=\(c.take?.message ?? "-")")
        case "part-picker": c.take?.openPartPicker()
        case "put-back": c.take?.putEverythingBack(); emit("put-back: recipes=\(c.recipes.recipes.map(\.name))")
        case "preview-report": c.take?.previewReport(str("outcome") == "off" ? .somethingOff : .works)
        case "send-report": c.take?.sendReport(); try? await Task.sleep(nanoseconds: 1_500_000_000); emit("report: \(String(describing: c.take?.sending))")
        case "flag": c.take?.markSomethingOff(); try? await Task.sleep(nanoseconds: 1_500_000_000); emit("flag: \(String(describing: c.take?.flag))")
        case "close": c.close(); c.fileProblem = nil; c.sharing = nil
        case "checknow": await c.checkNow(); emit("checknow: pick=\(c.hasExtra) status=\(c.checkStatus)")
        case "awaiting": c.openPersonalPage()
        case "front": NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil); try? await Task.sleep(nanoseconds: 2_000_000_000); emit("front: pick=\(c.hasExtra)")
        case "daily": await c.runDaily(); emit("daily: day=\(c.state.lastDayCall ?? "-") shared=\(c.state.shared.map { "\($0.title):\($0.state)" }) notices=\(c.notices.map(\.kind.rawValue))")
        case "notices": await c.refreshNotices(); emit("notices: \(c.notices.map { "\($0.kind.rawValue):\($0.title)" })")
        case "see-update":
            if let n = c.notices.first(where: { $0.kind == .update }) { await c.seeUpdate(n); _ = await waitUntil { c.take?.stage != .loading }; emit("see-update: stage=\(String(describing: c.take?.stage)) note=\(c.take?.updateNote ?? "-")") }
        case "put-back-notice":
            if let n = c.notices.first(where: { $0.kind == .removed }) { emit("put-back-notice: can=\(c.canPutBack(n))"); if c.canPutBack(n) { c.putBack(n) }; emit("recipes=\(c.recipes.recipes.map(\.name))") }
        case "mine": c.route = .mine; Shared.nav.page = .picklsss; await c.refreshMine(); emit("mine: \(c.mine?.picklsss.map { "\($0.title):\($0.state ?? "?")" } ?? []) failure=\(String(describing: c.mineFailure))")
        case "share-open":
            if let section = SharedSection(rawValue: str("section")) {
                ShareSession.startSharing(section, controller: c)
                return
            }
            guard let r = c.recipes.recipes.first(where: { $0.name == str("recipe") }) else { emit("share-open: no recipe"); return }
            let mode: ShareSession.Mode = str("mode") == "file" ? .file : .share
            c.sharing = ShareSession(controller: c, recipe: r, mode: mode)
            emit("share-open: rows=\(c.sharing?.rows.map { "\($0.part):\($0.violations.count)v" } ?? []) blocking=\(c.sharing?.blocking.map(\.message) ?? [])")
        case "share-open-update":
            guard let r = c.recipes.recipes.first(where: { $0.name == str("recipe") }), let rec = c.sharedRecord(forRecipe: r.id) else { emit("share-open-update: nothing shared"); return }
            c.sharing = ShareSession(controller: c, recipe: r, mode: .update(rec))
            await c.sharing?.loadPrevious()
            emit("share-open-update: newer=\(c.isNewerThanShared(rec)) rows=\(c.sharing?.rows.map { "\($0.part):\(String(describing: $0.changed))" } ?? []) canSend=\(c.sharing?.canSend ?? false)")
        case "tweak-recipe":
            // Changes a saved recipe's window gap, as a save would.
            if var r = c.recipes.recipes.first(where: { $0.name == str("recipe") }), let d = r.sections["windows"], var j = JSONValue.parse(d)?.object { j["gap"] = .int(s["gap"] as? Int ?? 21); r.sections["windows"] = JSONValue.object(j).encoded(); r.updatedAt = Date(); c.recipes.replaceTaken(r); emit("tweak-recipe: ok newer=\(c.sharedRecord(forRecipe: r.id).map(c.isNewerThanShared) ?? false)") }
        case "share-set":
            guard let sh = c.sharing else { return }
            if let t = s["title"] as? String { sh.title = t }
            if let l = s["line"] as? String { sh.line = l }
            if let h = s["handle"] as? String { sh.handleText = h }
            if let n = s["note"] as? String { sh.note = n }
            if let off = s["off"] as? [String] { for p in off { sh.toggle(p, on: false) } }
            if let on = s["on"] as? [String] { for p in on { sh.toggle(p, on: true) } }
            emit("share-set: canContinue=\(sh.canContinue) canSend=\(sh.canSend) blocking=\(sh.blocking.count)")
        case "share-next": c.sharing?.next()
        case "share-back": c.sharing?.back()
        case "share-send":
            await c.sharing?.send()
            emit("share-send: step=\(String(describing: c.sharing?.step)) outcome=\(String(describing: c.sharing?.outcome)) message=\(c.sharing?.message ?? "-") errors=\(c.sharing?.errors.map(\.message) ?? []) closed=\(c.sharing?.closedReason ?? "-") handleProblem=\(c.sharing?.handleProblem ?? "-")")
        case "share-file":
            // Saves the file without the panel: same encoder, written where the script says.
            if let sh = c.sharing, var setup = sh.export?.setup {
                setup.title = sh.title; setup.line = sh.line
                if case .success(let d) = SharedSetupFile.encode(setup, madeBy: c.license.currentPass?.kid ?? "") { try? d.write(to: URL(fileURLWithPath: str("path"))); emit("share-file: wrote \(d.count) bytes madeBy=\(c.license.currentPass?.kid ?? "")") }
            }
        case "takedown":
            if let card = c.mine?.picklsss.first(where: { $0.title.hasPrefix(str("title")) }) { do { try await c.takeDown(card.id); emit("takedown: ok") } catch { emit("takedown: \(error)") } }
        case "open-file": c.openFile(URL(fileURLWithPath: str("path"))); try? await Task.sleep(nanoseconds: 500_000_000); emit("open-file: stage=\(String(describing: c.take?.stage)) problem=\(c.fileProblem?.why ?? "-") lines=\(c.take?.plan?.lines.map(\.id) ?? [])")
        case "recipe-menu-original":
            if let r = c.recipes.recipes.first(where: { $0.name.hasPrefix(str("recipe")) }) { emit("original: \(String(describing: c.recipes.goToAuthorsOriginal(r.id)))") }
        case "http":
            guard let url = URL(string: str("url")) else { return }
            var req = URLRequest(url: url); req.httpMethod = s["method"] as? String ?? "POST"
            if let b = s["body"] { req.httpBody = try? JSONSerialization.data(withJSONObject: b); req.setValue("application/json", forHTTPHeaderField: "Content-Type") }
            let r = try? await URLSession.shared.data(for: req)
            emit("http \(url.path): \(String(data: r?.0 ?? Data(), encoding: .utf8)?.prefix(200) ?? "-")")
        case "recipes": emit("recipes: \(c.recipes.recipes.map { "\($0.name)[prev=\($0.previous != nil) orig=\($0.authorsOriginal != nil) skipped=\($0.skipped.count)]" }) active=\(c.recipes.active?.name ?? "-")")
        case "take-record": emit("takes: \(c.state.takes.map { "\($0.title) counted=\($0.counted) token=\($0.takeToken != nil) days=\($0.activeDays.count) verdict=\(String(describing: $0.verdict))" })")
        default: emit("unknown step \(name)")
        }
    }

    private static func describe() -> String {
        "stage=\(String(describing: c.take?.stage)) lock=\(c.take?.showLock ?? false) pick=\(c.hasExtra) count=\(c.countChoice) handle=\(c.handle ?? "-") notices=\(c.notices.count)"
    }

    /// The main window's content as a PNG, drawn by SwiftUI itself (no screen-recording permission). The window's own view cannot be
    /// copied (its text lives in layers `cacheDisplay` does not see), so the same view is rendered from the same controllers. Sheets
    /// are separate windows, so the one that is open is drawn into its own file.
    private static func shot(_ name: String) {
        guard let dir = env["WHOPRRR_SHOTS_DIR"] else { return }
        let size = env["WHOPRRR_WINDOW_SIZE"]?.split(separator: "x").compactMap { Double($0) }.filter { $0 > 0 } ?? [940, 700]
        let w = size.count == 2 ? size[0] : 940, h = size.count == 2 ? size[1] : 700
        func write(_ content: some View, _ file: String, _ width: Double, _ height: Double?) {
            let framed = content.frame(width: CGFloat(width), height: height.map { CGFloat($0) }).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, env["WHOPPER_APPEARANCE"] == "light" ? .light : .dark)
            let r = ImageRenderer(content: framed)
            r.scale = 1.5
            guard let cg = r.cgImage else { emit("shot \(file) FAILED"); return }
            var screenshot = cg
            // App icons can make SwiftUI render in extended color. Encode the screenshot in ordinary sRGB.
            if cg.bitsPerComponent > 8, let space = CGColorSpace(name: CGColorSpace.sRGB),
               let context = CGContext(data: nil, width: cg.width, height: cg.height, bitsPerComponent: 8,
                                       bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) {
                context.draw(cg, in: CGRect(x: 0, y: 0, width: cg.width, height: cg.height))
                screenshot = context.makeImage() ?? cg
            }
            try? NSBitmapImageRep(cgImage: screenshot).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(dir)/\(file).png"))
            emit("shot \(file) \(screenshot.width)x\(screenshot.height)")
        }
        if name.hasPrefix("recipe-popover") {
            let recipeName = name.hasSuffix("-new") ? "Home Office Copy" : nil
            write(Shared.wrap(RecipeChangesPopover(name: recipeName)), name, 360, nil)
            return
        }
        if name.hasPrefix("recipe-mark") {
            write(Shared.wrap(RecipeSaveMark().padding(12)), name, w, h)
            return
        }
        if name.hasPrefix("trial-panel") {
            write(Shared.wrap(QuickRoot()), name, LicenseController.shared.canRun ? 400 : 320, nil)
            return
        }
        if name.hasPrefix("window-") {
            write(Shared.wrap(MainWindowView()).preferredColorScheme(env["WHOPPER_APPEARANCE"] == "light" ? .light : .dark), name, w, h)
            return
        }
        // The page as the window lays it out (a ScrollView draws nothing in an image, so the page is drawn without one): the same
        // 680-wide column with 28 points around it, with any notices.
        let page = VStack(alignment: .leading, spacing: 16) {
            NoticesBar()
            if Shared.nav.page == .recipes, let gear = recipeSampleGear {
                RecipesView(previewGear: gear)
            } else {
                PageContent(page: Shared.nav.page)
            }
        }.padding(28).frame(width: 680 + 56, alignment: .topLeading)
            .overlay(alignment: .top) {
                if let milestone = c.milestone {
                    PicklsssMilestoneView(milestone: milestone).padding(.top, 76)
                }
            }
        write(Shared.wrap(page).tint(Brand.violetBright), name, 680 + 56, nil)
        if let t = c.take, t.askCount { write(Shared.wrap(CountSheet(s: t)).padding(20), "\(name)-sheet", 560, nil) }
        if let sh = c.sharing { write(Shared.wrap(ShareFlowView(s: sh).content), "\(name)-share", 560, nil) }
    }
}
#endif
