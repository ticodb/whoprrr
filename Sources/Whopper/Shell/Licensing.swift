import AppKit
import IOKit
import Combine
import WhopperKit

/// Holds this Mac's pass, checks it offline at launch, activates with a key, and renews quietly.
/// The rules live in WhopperKit/License.swift; this file is storage, network and timing.
@MainActor
final class LicenseController: ObservableObject {
    static let shared = LicenseController()

    typealias Stored = StoredLicense

    @Published private(set) var state: LicenseState = .needsKey(message: nil)
    @Published private(set) var busy = false
    @Published private(set) var trialBusy = false
    @Published private(set) var trialWaitingForMic = false
    @Published private(set) var trialStatus: TrialStatus?
    @Published private(set) var trialClockWarning = false
    @Published private(set) var canRestartTrial = false
    @Published private(set) var trialRestartNotice: String?
    @Published private(set) var showsTrialStart = false
    @Published private(set) var showsTrialReminder = false
    /// What to show under the key field after a failed try.
    @Published var notice: String?
    @Published private(set) var prefersManualKey = false
    @Published var handoverNotice: String?
    @Published private(set) var stored: Stored

    private let store: JSONStore<Stored>
    private let defaults: UserDefaults
    private let send: (URLRequest) async -> (Int?, Data?)
    private var timer: Timer?
    private var trace: AnyCancellable?
    private var wake: NSObjectProtocol?
    private var sleep: NSObjectProtocol?
    private var trialTimer: Timer?
    private var trialClock: TrialClock
    private var retryMode = TrialMode.resume
    private let trialDeviceId: String
    private let trialSupportID: String
    private static let trialClockDefaultsKey = "whoprrr.trialClock"
    #if DEBUG
    private var trialTimeOffset: TimeInterval?
    #endif

    let deviceId: String
    let server: URL
    private let publicKey: Data?
    /// Development only: runs without a pass (screenshots, demo data, trying features from a debug build).
    let skipped: Bool

    var isLicensed: Bool { skipped || state.isLicensed }

    var canRun: Bool { skipped || state.canRun }
    var isTrial: Bool { state.isTrial }

    var trialID: String? {
        guard !skipped, stored.pass == nil, state.isTrial || state == .trialEnded else { return nil }
        return trialSupportID
    }

    var ownKeyIDs: Set<String> { stored.ownKeyIDs ?? [] }

    /// The pass for this Mac's current entitlement. Paid renewal still recognizes an expired paid pass.
    var currentPass: LicensePass? {
        switch state {
        case .licensed(let p), .expiredOffline(let p), .trial(let p): return p
        default: return nil
        }
    }

    /// Whether the pass says the buyer has the shared-setups extra. The server has the last word on a take.
    var hasPicklsss: Bool { PicklsssLock.hasExtra(currentPass) }

    var deviceUsage: LicenseDeviceUsage? { currentPass == nil ? nil : stored.deviceUsage }
    var legacyMacPlace: String? { stored.slot.flatMap { slot in stored.of.map { "Mac \(slot) of \($0)" } } }
    var deviceCountLine: String? { deviceUsage?.countLine ?? legacyMacPlace }

    /// The pass text for a shelf call: nil without one (nothing to send), after refreshing one that has run out.
    func passForShelf() async -> String? {
        guard !skipped else { return nil }
        if isTrial {
            refreshTrial()
            return isTrial ? stored.trialPass : nil
        }
        guard stored.pass != nil else { return nil }
        if case .expiredOffline = state { await renewIfDue(force: true) }
        return state.isLicensed ? stored.pass : nil
    }

    func passForPurchase() async -> String? {
        if case .expiredOffline = state { await renewIfDue(force: true) }
        return state.isLicensed ? stored.pass : nil
    }

    /// A shelf call was turned away because this Mac is not allowed to use its pass (removed, key off, not ours).
    /// The same handling as a refused renewal: drop the pass and say why in the server's words.
    func passRejected(_ message: String, sentPass: String) {
        guard !skipped, stored.pass == sentPass else { return }
        dropActivation(message: message)
    }

    /// "Check now": asks the server for a fresh pass at once.
    func checkNow() async {
        await renewIfDue(force: true)
    }

    private convenience init() {
        let device = DeviceID.derive(platformUUID: Self.platformUUID())
        var trialDevice = device
        var server = URL(string: "https://whoprrr.app")!
        var spki = LicenseKeys.productionSPKI
        var skip = false
        #if DEBUG
        // Debug builds can point at a local test server with its own signing key, or skip the check. Release builds cannot.
        let env = ProcessInfo.processInfo.environment
        if let s = env["WHOPRRR_SERVER"], let u = URL(string: s) { server = u }
        if let k = env["WHOPRRR_PASS_KEY"], !k.isEmpty { spki = k }
        if let id = env["WHOPRRR_TRIAL_DEVICE"], id.hasPrefix("test-") { trialDevice = id }
        let developmentLaunch = env["WHOPPER_DEMO"] == "1"
            || env["WHOPPER_NO_START"] == "1" || env["WHOPPER_RENDER_ICON"] != nil
        skip = env["WHOPPER_LICENSE"] == "skip" || (env["WHOPPER_LICENSE"] == nil && developmentLaunch)
        #endif
        self.init(store: JSONStore(name: "license"), defaults: .standard, deviceId: device, trialDeviceId: trialDevice,
                  server: server, publicKey: LicenseKeys.rawKey(fromSPKI: spki), skipped: skip) { request in
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  let http = response as? HTTPURLResponse else { return (nil, nil) }
            return (http.statusCode, data)
        }
    }

    init(store: JSONStore<Stored>, defaults: UserDefaults, deviceId: String, trialDeviceId: String,
         server: URL, publicKey: Data?, skipped: Bool = false,
         send: @escaping (URLRequest) async -> (Int?, Data?)) {
        self.store = store
        self.defaults = defaults
        self.deviceId = deviceId
        self.trialDeviceId = trialDeviceId
        trialSupportID = TrialID.derive(deviceId: trialDeviceId)
        self.server = server
        self.publicKey = publicKey
        self.skipped = skipped
        self.send = send
        let loaded = store.load(default: Stored())
        stored = loaded
        let mirroredClock = defaults.data(forKey: Self.trialClockDefaultsKey)
            .flatMap { try? JSONDecoder().decode(TrialClock.Sample.self, from: $0) }
        // The file has priority after a server correction. The mirror survives deleting the file.
        trialClock = TrialClock(saved: loaded.trialClock ?? mirroredClock, wall: Date(), uptime: Self.uptime)
        state = evaluate()
        if stored.pass == nil, stored.trialPass != nil { refreshTrial() }
    }

    /// Call once at launch: refresh an expired pass at once, and check for the weekly renewal now, daily, and after waking.
    func start() {
        guard !skipped else { return }
        #if DEBUG
        // Test aids for debug builds: WHOPRRR_LICENSE_TRACE=1 prints each state; WHOPRRR_TEST_KEY activates with that key at launch.
        let env = ProcessInfo.processInfo.environment
        if env["WHOPRRR_LICENSE_TRACE"] == "1" {
            trace = $state.combineLatest($notice).sink { st, n in
                let name: String
                switch st {
                case .licensed(let p): name = "licensed iat=\(p.iat) exp=\(p.exp)"
                case .expiredOffline: name = "expiredOffline"
                case .needsKey(let m): name = "needsKey [\(m ?? "")]"
                case .trial(let p): name = "trial exp=\(p.exp)"
                case .trialEnded: name = "trialEnded"
                case .trialChecking: name = "trialChecking"
                case .trialOffer: name = "trialOffer"
                case .trialWaiting: name = "trialWaiting"
                }
                FileHandle.standardError.write(Data("license: \(name) | notice: \(n ?? "")\n".utf8))
            }
        }
        if let k = env["WHOPRRR_TEST_KEY"] { Task { await renewIfDue(); await activate(key: k) }; return }
        if env["WHOPRRR_FORCE_RENEW"] == "1" { Task { await renewIfDue(force: true) }; return }
        #endif
        Task { await maintenance(launch: true) }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 60 * 60, repeats: true) { [weak self] _ in
            Task { @MainActor in await self?.maintenance() }
        }
        let center = NSWorkspace.shared.notificationCenter
        wake = center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.refreshTrial(persist: true)
                await self?.maintenance()
            }
        }
        sleep = center.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTrial(persist: true) }
        }
    }

    private static let clockOrigin = ContinuousClock.now
    private static var uptime: TimeInterval {
        let elapsed = clockOrigin.duration(to: .now).components
        return Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
    }

    private var trialNow: Date {
        let now = trialClock.now(uptime: Self.uptime)
        #if DEBUG
        return now.addingTimeInterval(trialTimeOffset ?? 0)
        #else
        return now
        #endif
    }

    private func evaluate(now: Date = Date()) -> LicenseState {
        stored.evaluate(deviceId: deviceId, trialDeviceId: trialDeviceId, publicKey: publicKey, now: now, trialNow: trialNow)
    }

    func maintenance(launch: Bool = false) async {
        if stored.pass != nil { await renewIfDue(); return }
        if launch, state == .trialChecking { await requestTrial(.resume); return }
        guard stored.trialPass != nil, !prefersManualKey else { return }
        if launch || trialClock.now(uptime: Self.uptime).timeIntervalSince(stored.lastTrialCheck ?? .distantPast) >= 86_400 {
            await requestTrial(.resume, background: true)
        }
    }

    func checkPausedTrial() async {
        guard state == .trialEnded else { return }
        await requestTrial(.resume, background: true)
    }

    func startTrial() async {
        guard state == .trialOffer(retry: false) || (state == .trialEnded && canRestartTrial) else { return }
        await requestTrial(.start)
    }
    func retryTrial() async {
        guard state.isTrialEntry, state != .trialEnded else { return }
        await requestTrial(retryMode)
    }

    private func requestTrial(_ mode: TrialMode, background: Bool = false) async {
        guard !skipped, stored.pass == nil, !trialBusy, !busy, !prefersManualKey else { return }
        let restarting = mode == .start && state == .trialEnded
        if restarting { trialRestartNotice = nil }
        if !background { retryMode = mode }
        trialBusy = true
        defer { trialBusy = false }
        let request = TrialRequest(mode: mode, deviceId: trialDeviceId, model: Self.sysctl("hw.model"), appVersion: AppInfo.version)
        let (status, data) = await post("api/trial", encoded: try? JSONEncoder().encode(request))
        guard stored.pass == nil else { return }
        let reply = TrialReply.parse(status: status, body: data)
        switch reply {
        case .found(let pass, let now, let ended):
            guard let publicKey else { break }
            let checked = PassVerifier.check(pass, deviceId: trialDeviceId, publicKeyRaw: publicKey, now: now)
            let verified: LicensePass?
            switch checked {
            case .valid(let p) where !ended: verified = p
            case .expired(let p, _): verified = p
            default: verified = nil
            }
            guard let verified, verified.trial == true, verified.pick, verified.kid.hasPrefix("t") else { break }
            trialClock.synchronize(server: now, wall: Date(), uptime: Self.uptime)
            let sample = trialClock.snapshot(wall: Date(), uptime: Self.uptime)
            #if DEBUG
            if trialTimeOffset == nil { setDebugTrialClock(endsAt: verified.expires, now: now) }
            #endif
            save {
                $0.trialPass = pass
                $0.trialClock = sample
                $0.lastTrialCheck = now
                $0.rememberKey(verified.kid)
            }
            canRestartTrial = false
            trialRestartNotice = nil
            showsTrialStart = mode == .start && !ended && !prefersManualKey
            refreshTrial(persist: true)
            return
        case .noTrial where mode == .resume:
            if state == .trialEnded {
                // Keep the expired pass for the ID and stay paused until a start returns a valid pass.
                canRestartTrial = true
                trialRestartNotice = nil
            } else if !background {
                state = .trialOffer(retry: false)
            }
            return
        case .disabled where state == .trialEnded:
            canRestartTrial = false
            trialRestartNotice = restarting ? "Free trials are unavailable right now." : nil
            return
        case .disabled:
            if !background { state = .needsKey(message: nil) }
            return
        default:
            break
        }

        if restarting {
            trialRestartNotice = reply == .unreachable ? "Connect to the internet and try again." : TrialWords.retry
        } else if !background {
            if reply == .unreachable {
                let wasWaiting = state == .trialWaiting(retry: false) || state == .trialWaiting(retry: true)
                state = .trialWaiting(retry: wasWaiting)
            } else {
                state = .trialOffer(retry: true)
            }
        }
    }

    #if DEBUG
    private func setDebugTrialClock(endsAt: Date, now: Date) {
        let env = ProcessInfo.processInfo.environment
        if let remaining = env["WHOPRRR_TRIAL_END_IN"].flatMap(Double.init), remaining.isFinite {
            trialTimeOffset = endsAt.timeIntervalSince(now) - remaining
        }
    }
    #endif

    func refreshTrial(persist: Bool = false) {
        guard !skipped, stored.pass == nil, stored.trialPass != nil else { return }
        var next = evaluate()
        #if DEBUG
        if trialTimeOffset == nil, case .trial(let pass) = next {
            setDebugTrialClock(endsAt: pass.expires, now: trialNow)
            next = evaluate()
        }
        #endif
        let sample = trialClock.snapshot(wall: Date(), uptime: Self.uptime)
        if persist || sample.seen.timeIntervalSince(stored.trialClock?.seen ?? .distantPast) >= 600 {
            persistTrialClock(sample)
        }
        if trialClockWarning != trialClock.rolledBack { trialClockWarning = trialClock.rolledBack }
        if case .trial(let pass) = next {
            let status = TrialStatus(endsAt: pass.expires, now: trialNow)
            if trialStatus != status { trialStatus = status }
            scheduleTrialRefresh(after: status.secondsLeft)
        } else {
            trialStatus = nil
            trialTimer?.invalidate()
            if next == .trialEnded {
                if state.isTrial { persistTrialClock(sample) }
                showsTrialStart = false
                showsTrialReminder = false
            }
        }
        if next != state { state = next }
    }

    private func persistTrialClock(_ sample: TrialClock.Sample) {
        if stored.trialClock != sample { save { $0.trialClock = sample } }
        if let mirror = try? JSONEncoder().encode(sample) {
            defaults.set(mirror, forKey: Self.trialClockDefaultsKey)
        }
    }

    private func scheduleTrialRefresh(after seconds: TimeInterval) {
        trialTimer?.invalidate()
        let lastHour = seconds > 3600 ? seconds - 3600 : seconds
        let dailyBoundary = seconds.truncatingRemainder(dividingBy: 86_400)
        let interval = max(0.01, min(30, seconds, lastHour, dailyBoundary == 0 ? 30 : dailyBoundary))
        let next = Timer(timeInterval: interval, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshTrial() }
        }
        RunLoop.main.add(next, forMode: .common)
        trialTimer = next
    }

    func secondsSinceTrialEnd(_ endsAt: Date) -> TimeInterval {
        trialNow.timeIntervalSince(endsAt)
    }

    func setTrialMicDeferred(_ deferred: Bool) {
        if trialWaitingForMic != deferred { trialWaitingForMic = deferred }
    }

    func offerTrialReminder() {
        guard trialStatus?.badge != nil, !SetupController.shared.showsSetup else { return }
        let key = "whoprrr.trialReminderDay"
        let today = Calendar.current.startOfDay(for: trialNow)
        guard UserDefaults.standard.object(forKey: key) as? Date != today else { return }
        UserDefaults.standard.set(today, forKey: key)
        showsTrialReminder = true
    }

    func dismissTrialReminder() { showsTrialReminder = false }

    private func dropActivation(message: String?) {
        let previousKey = currentPass?.kid
        save {
            if let previousKey { $0.rememberKey(previousKey) }
            $0.clearActivation()
        }
        if stored.trialPass != nil { refreshTrial() }
        else {
            state = .needsKey(message: message)
            Task {
                await requestTrial(.resume, background: message != nil)
            }
        }
    }

    private func save(_ change: (inout Stored) -> Void) { var s = stored; change(&s); stored = s; store.save(s) }

    // MARK: Activate

    func activate(key: String) async {
        let typed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !typed.isEmpty else { return }
        await activate(using: "key", value: typed)
    }

    /// A code from a validated `whoprrr://activate` link. Any stored pass (valid, renewing or expired offline) wins:
    /// a link never replaces this Mac's activation, so a code from another order can't take it over.
    func activate(setupCode code: String) async {
        while busy {
            try? await Task.sleep(for: .milliseconds(150))
            if Task.isCancelled { return }
        }
        if isLicensed || stored.pass != nil {
            handoverNotice = "This Mac is already activated."
            return
        }
        await activate(using: "setupCode", value: code)
        if isTrial, notice != nil { showKeyEntry() }
    }

    /// From the hand-over notice: the key screen while not activated, otherwise Extras, which has "I have a key".
    func buyTrial(combo: Bool = false) {
        var checkout = URLComponents(url: server, resolvingAgainstBaseURL: false)
        checkout?.queryItems = [
            URLQueryItem(name: "from", value: "app-mac"),
            URLQueryItem(name: "buy", value: combo ? "combo" : "single"),
            URLQueryItem(name: "kind", value: "mac"),
        ]
        if let url = checkout?.url { NSWorkspace.shared.open(url) }
    }

    func showKeyEntry() {
        handoverNotice = nil
        if isLicensed { Shared.nav.page = .extras }
        else { prefersManualKey = true }
        Shared.showWindow()
    }

    func closeKeyEntry() {
        prefersManualKey = false
        notice = nil
    }

    func chooseKeyEntry() { prefersManualKey = true }

    private func activate(using field: String, value: String) async {
        guard !busy else { return }
        busy = true
        notice = nil
        defer { busy = false }
        let body: [String: Any] = [field: value, "deviceId": deviceId, "kind": "mac", "name": Host.current().localizedName ?? "Mac",
                                   "model": Self.sysctl("hw.model"), "appVersion": AppInfo.version]
        let (status, data) = await post("api/activate", body)
        switch LicenseReplies.activate(status: status, body: data) {
        case .activated(let pass, let slot, let of, let usage):
            // Trust nothing the check does not confirm: the pass must verify here before it counts.
            guard let publicKey, case .valid(let p) = PassVerifier.check(pass, deviceId: deviceId, publicKeyRaw: publicKey), p.trial != true else {
                notice = "The response didn’t match this Mac. Try again, and write to hello@whoprrr.app if it keeps happening."
                return
            }
            let previousKey = currentPass?.kid
            save {
                if let previousKey { $0.rememberKey(previousKey) }
                $0.clearActivation()
                $0.pass = pass
                $0.slot = slot
                $0.of = of
                $0.deviceUsage = usage
                $0.rememberKey(p.kid)
            }
            trialTimer?.invalidate()
            trialStatus = nil
            canRestartTrial = false
            trialRestartNotice = nil
            showsTrialStart = false
            showsTrialReminder = false
            closeKeyEntry()
            state = .licensed(p)
        case .refused(let code, let message):
            notice = message
            if code == "code_expired" { prefersManualKey = true }
        case .tryLater:
            notice = status == nil ? "Could not reach whoprrr.app. Check your internet connection and try again."
                                   : "The server could not activate this Mac just now. Try again in a few minutes."
        }
    }

    // MARK: Renew

    /// Renews when the pass is over 7 days old (at most once a day), or at once when it has expired.
    func renewIfDue(force: Bool = false) async {
        guard !skipped, !busy, let pass = stored.pass else { return }
        let now = Date()
        switch evaluate(now: now) {
        case .licensed(let p):
            state = .licensed(p)
            guard force || PassVerifier.needsRenewal(p, now: now, lastAttempt: stored.lastRenewAttempt) else { return }
        case .expiredOffline(let p):
            state = .expiredOffline(p)
            // Expired: try on every check, but not more than once a minute.
            if !force, let last = stored.lastRenewAttempt, now.timeIntervalSince(last) < 60 { return }
        case .needsKey(let message):
            dropActivation(message: message)
            return
        default:
            return
        }
        busy = true
        defer { busy = false }
        save { $0.lastRenewAttempt = now }
        let (status, data) = await post("api/pass/renew", ["pass": pass])
        switch LicenseReplies.renew(status: status, body: data) {
        case .renewed(let fresh, let usage):
            guard let publicKey, case .valid(let p) = PassVerifier.check(fresh, deviceId: deviceId, publicKeyRaw: publicKey) else { return }   // keep the old one
            let previousKey = currentPass?.kid
            save {
                $0.pass = fresh
                $0.deviceUsage = usage
                if let previousKey, previousKey != p.kid { $0.rememberKey(previousKey) }
            }
            state = .licensed(p); notice = nil
        case .revoked(let message):
            dropActivation(message: message)
        case .tryLater:
            break       // network trouble never costs anyone their pass
        }
    }

    /// Asks for a one-time TV setup code using this Mac's verified device pass.
    func makeTVSetupCode() async throws -> String {
        guard currentPass?.tv == true, let pass = await passForShelf() else {
            throw TVInstallError.service("This Mac needs an active order that includes Whoprrr TV.")
        }
        var (status, data) = await post("api/setup-code", ["pass": pass])
        if status == 401 {
            await renewIfDue(force: true)
            guard state.isLicensed, let fresh = stored.pass, fresh != pass else {
                throw TVInstallError.service("Connect this Mac to the internet to refresh its activation.")
            }
            (status, data) = await post("api/setup-code", ["pass": fresh])
        }
        struct Reply: Decodable { var code: String?; var message: String? }
        let reply = data.flatMap { try? JSONDecoder().decode(Reply.self, from: $0) }
        if status == 200, let code = reply?.code.flatMap(SetupCode.normalize) { return code }
        if let message = reply?.message, !message.isEmpty { throw TVInstallError.service(message) }
        throw TVInstallError.noSetupCode
    }

    // MARK: Plumbing

    /// (status, body). Status nil when no answer came back.
    private func post(_ path: String, _ body: [String: Any]) async -> (Int?, Data?) {
        await post(path, encoded: try? JSONSerialization.data(withJSONObject: body))
    }

    private func post(_ path: String, encoded: Data?) async -> (Int?, Data?) {
        var req = URLRequest(url: server.appendingPathComponent(path), timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.httpBody = encoded
        return await send(req)
    }

    private static func platformUUID() -> String {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { if service != 0 { IOObjectRelease(service) } }
        if service != 0, let v = IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String { return v }
        // No hardware id (should not happen on a Mac): fall back to an id kept in the data folder.
        let key = "gg.tico.whoprrr.fallbackDeviceID"
        if let s = UserDefaults.standard.string(forKey: key) { return s }
        let s = UUID().uuidString; UserDefaults.standard.set(s, forKey: key); return s
    }

    static func sysctl(_ name: String) -> String {
        var size = 0
        sysctlbyname(name, nil, &size, nil, 0)
        guard size > 0 else { return "Mac" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname(name, &buf, &size, nil, 0)
        return String(cString: buf)
    }
}
