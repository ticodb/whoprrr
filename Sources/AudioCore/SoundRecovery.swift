import CoreAudio
import Darwin
import Foundation
import ServiceManagement
import notify

/// One per-user launch agent covers both renderer death and a stale lease at login.
final class SoundRecovery {
    struct LevelFloor: Codable, Equatable {
        let gain: Float
        let muted: Bool

        static let unity = LevelFloor(gain: 1, muted: false)

        init(gain: Float, muted: Bool) {
            self.gain = gain
            self.muted = muted
        }

        init(mix: MixSettings) {
            // A process snapshot can be incomplete or already stale at hand-back.
            let levels = mix.apps.values
            self.init(gain: levels.map(\.gain).min() ?? 1, muted: levels.contains(where: \.muted))
        }
    }

    struct OriginalVolume: Codable, Equatable {
        let output: String
        let controls: SoundHardwareVolume.Snapshot
    }

    static let protocolVersion = 6

    // Only the app publishes. The per-user name lives while either process holds
    // a token. A new session cannot inherit a previous renderer's timestamp.
    final class Heartbeat {
        let session: UUID
        private let token: Int32

        init(session: UUID) throws {
            let name = "user.uid.\(getuid()).gg.tico.whopper.sound.\(session.uuidString)"
            var token: Int32 = 0
            guard notify_register_check(name, &token) == NOTIFY_STATUS_OK else { throw SoundSession.Problem.watchdog }
            self.token = token
            self.session = session
        }

        func publish(_ timestamp: UInt64) throws {
            guard notify_set_state(token, timestamp) == NOTIFY_STATUS_OK else { throw SoundSession.Problem.watchdog }
        }

        var timestamp: UInt64 {
            var value: UInt64 = 0
            return notify_get_state(token, &value) == NOTIFY_STATUS_OK ? value : 0
        }

        deinit { notify_cancel(token) }
    }

    struct Lease: Codable, Equatable {
        let pid: pid_t
        let session: UUID
        let output: String
        let renderedAt: UInt64
        let boot: String?
        var levelFloor: LevelFloor? = nil
        var appPath: String? = nil
        var originalVolume: OriginalVolume? = nil
        var version: Int? = nil

        // Both processes call this under the route lock. Save before touching
        // hardware, and never compound a reduction after an interrupted switch.
        mutating func protect(output: String, floor: LevelFloor, observed: SoundHardwareVolume.Snapshot?,
                              persist: (Lease) throws -> Void,
                              limit: (SoundHardwareVolume.Snapshot) -> Bool) -> Bool {
            if floor == .unity { return true }
            guard let observed, observed.canLimit(to: floor),
                  originalVolume == nil || originalVolume?.output == output else { return false }
            let original = originalVolume?.controls ?? observed
            guard original.canLimit(to: floor), original.levels.keys == observed.levels.keys else { return false }
            if originalVolume == nil && original.changes(for: floor) {
                var saved = self
                saved.originalVolume = OriginalVolume(output: output, controls: original)
                do { try persist(saved) } catch { return false }
                self = saved
            }
            return limit(original)
        }

        mutating func restore(output: String, apply: (SoundHardwareVolume.Snapshot) -> Bool,
                              persist: (Lease) throws -> Void) -> Bool {
            guard let saved = originalVolume, saved.output == output, apply(saved.controls) else { return false }
            originalVolume = nil
            do { try persist(self) } catch { originalVolume = saved; return false }
            return true
        }

        func ownerAlive(boot currentBoot: String) -> Bool {
            pid > 1 && boot == currentBoot && kill(pid, 0) == 0
        }

        func isLive(boot currentBoot: String, now: UInt64, ownerAlive: Bool, heartbeat: UInt64 = 0) -> Bool {
            guard pid > 1, boot == currentBoot, ownerAlive else { return false }
            // v4 and earlier stored the callback time in the plist.
            guard let version else { return SoundRecovery.recent(renderedAt, at: now) }
            return version == protocolVersion && SoundRecovery.recent(heartbeat, at: now)
        }
    }

    // Never wait on the route lock or HAL to record a committed quit. Serialize
    // only with this process's lease publications, including a startup in flight.
    final class QuitGate {
        private let lock = NSLock()
        private var quitting = false

        var started: Bool {
            lock.lock(); defer { lock.unlock() }
            return quitting
        }

        func publish(_ lease: Lease, at location: URL) throws {
            lock.lock(); defer { lock.unlock() }
            guard !quitting else { throw SoundSession.Problem.changedOutput }
            try write(lease, to: location.appendingPathExtension("lease"))
        }

        func begin(at location: URL, boot: String) throws -> UUID? {
            lock.lock(); defer { lock.unlock() }
            quitting = true
            guard let lease = read(Lease.self, from: location.appendingPathExtension("lease")),
                  lease.pid == getpid() || !lease.ownerAlive(boot: boot) else { return nil }
            try write(QuitIntent(session: lease.session), to: location.appendingPathExtension("quit"))
            return lease.session
        }
    }

    private struct QuitIntent: Codable { let session: UUID }
    private static let quitGate = QuitGate()

    static func quitting(_ lease: Lease, at location: URL) -> Bool {
        read(QuitIntent.self, from: location.appendingPathExtension("quit"))?.session == lease.session
    }

    static var isQuitting: Bool { quitGate.started }

    static func beginQuit() -> UUID? {
        guard let id = Bundle.main.bundleIdentifier, valid(id), let boot = bootSession else { return nil }
        do { return try quitGate.begin(at: location(id), boot: boot) }
        catch {
            MixerTrace.logger.error("Sound could not record quit intent")
            return nil
        }
    }

    // Shared by the app and the guard. The guard retries an interrupted switch
    // without opening the ring, launching the app or applying per-app gains.
    static func finishQuit(at location: URL, session: UUID, preferred: String? = nil,
                           blocking: Bool = false, switchOutput: (String) -> Bool = returnToMac,
                           restore: (OriginalVolume) -> Bool = restoreAfterQuit) -> Bool {
        guard let lock = routeLock(at: location, blocking: blocking) else { return false }
        defer { try? lock.close() }
        let url = location.appendingPathExtension("lease")
        guard let lease = read(Lease.self, from: url), lease.session == session,
              quitting(lease, at: location), switchOutput(preferred ?? lease.output) else { return false }
        if let saved = lease.originalVolume, !restore(saved) { return false }
        do { try FileManager.default.removeItem(at: url) } catch { return false }
        try? FileManager.default.removeItem(at: location.appendingPathExtension("quit"))
        return true
    }

    private static func returnToMac(_ preferred: String) -> Bool {
        guard let current = SoundOutput.currentUID() else { return false }
        return current != SoundOutput.uid || SoundOutput.recover(previousUID: preferred, reason: "quit") != nil
    }

    private static func restoreAfterQuit(_ saved: OriginalVolume) -> Bool {
        guard let output = HAL.device(uid: saved.output), SoundOutput.physical(output),
              HAL.string(output.objectID, kAudioDevicePropertyDeviceUID) == saved.output else { return false }
        return SoundHardwareVolume(id: output.objectID).restore(saved.controls)
    }

    static func finishQuit(session: UUID?, preferred: String?) {
        guard let id = Bundle.main.bundleIdentifier, valid(id) else { return }
        if let session {
            _ = finishQuit(at: location(id), session: session, preferred: preferred, blocking: true)
        } else if !SoundOutput.otherCopyIsRunning {
            // An inherited Sound default can predate any lease.
            _ = returnToMac(preferred ?? "")
        }
    }

    struct LeaseWriter {
        let heartbeat: Heartbeat
        let output: String
        let boot: String
        let appPath: String

        // Called under the route lock. Keep the guard's saved controls and commit
        // any change in protection before advertising a fresh callback.
        func refresh(floor: LevelFloor, renderedAt: UInt64, now: UInt64, previous: Lease?,
                     persist: (Lease) throws -> Void) throws {
            guard SoundRecovery.recent(renderedAt, at: now) else {
                // A mute saved during a stall must survive a subsequent crash.
                // Never renew a stale heartbeat or replace a different session.
                if var old = previous, old.session == heartbeat.session, old.levelFloor != floor {
                    old.levelFloor = floor
                    try persist(old)
                }
                throw SoundSession.Problem.stoppedRendering
            }
            // Zero makes a v4 reader take its expired-lease path with the same floor.
            let lease = Lease(pid: getpid(), session: heartbeat.session, output: output, renderedAt: 0, boot: boot,
                              levelFloor: floor, appPath: appPath, originalVolume: previous?.originalVolume,
                              version: protocolVersion)
            if lease != previous {
                do { try persist(lease) }
                catch { throw SoundSession.Problem.watchdog }
            }
            try heartbeat.publish(renderedAt)
        }
    }

    struct Job {
        let bundleID: String
        let helper: URL
        let launchAgents: URL
        var powerSettings = AudioPowerSettings.localURL

        var label: String { bundleID + ".sound-recovery-v\(protocolVersion)" }
        var plist: URL { launchAgents.appendingPathComponent(label + ".plist") }

        func retire(version: String, domain: String, helper oldHelper: URL,
                    launchctl: (String, String) -> Int32) throws {
            let label = bundleID + ".sound-recovery-" + version
            let target = "\(domain)/\(label)"
            if launchctl("print", target) == 0, launchctl("bootout", target) != 0,
               launchctl("print", target) == 0 { throw SoundSession.Problem.watchdog }
            for url in [launchAgents.appendingPathComponent(label + ".plist"), oldHelper] {
                do { try FileManager.default.removeItem(at: url) }
                catch CocoaError.fileNoSuchFile {}
            }
        }

        func install(from bundledHelper: URL) throws {
            let files = FileManager.default
            let location = helper.deletingLastPathComponent()
            // Core Audio's driver host runs as a different user and Security.framework
            // must be able to traverse this directory and read the running Mach-O.
            // Only the console user may write here. Leases and locks stay private.
            if mkdir(location.path, 0o711) == 0 {
                guard chmod(location.path, 0o711) == 0 else { throw SoundSession.Problem.watchdog }
            } else if errno != EEXIST {
                throw SoundSession.Problem.watchdog
            }
            var info = stat()
            guard lstat(location.path, &info) == 0, info.st_uid == getuid(),
                  info.st_mode == (S_IFDIR | 0o711) else { throw SoundSession.Problem.watchdog }

            // Keep the CDHash stable across updates. Bump the job and directory
            // versions together when the guard changes.
            if !files.fileExists(atPath: helper.path) {
                let staged = location.appendingPathComponent(UUID().uuidString)
                defer { try? files.removeItem(at: staged) }
                try files.copyItem(at: bundledHelper, to: staged)
                guard chmod(staged.path, 0o755) == 0 else { throw SoundSession.Problem.watchdog }
                do { try files.moveItem(at: staged, to: helper) }
                catch CocoaError.fileWriteFileExists {}
            }
            guard lstat(helper.path, &info) == 0, info.st_uid == getuid(),
                  info.st_mode == (S_IFREG | 0o755) else { throw SoundSession.Problem.watchdog }

            let manifest: [String: Any] = [
                "Label": label,
                "ProgramArguments": [helper.path, "sound-recovery-agent-v\(protocolVersion)", bundleID, powerSettings.path],
                "AssociatedBundleIdentifiers": [bundleID],
                "LimitLoadToSessionType": "Aqua",
                "ProcessType": "Background",
                "RunAtLoad": true,
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: manifest, format: .binary, options: 0)
            try files.createDirectory(at: launchAgents, withIntermediateDirectories: true)
            if let existing = try? Data(contentsOf: plist),
               let decoded = try? PropertyListSerialization.propertyList(from: existing, options: [], format: nil),
               (decoded as? NSDictionary)?.isEqual(to: manifest) == true { return }
            try data.write(to: plist, options: .atomic)
        }
    }

    private struct Agent: Codable {
        let pid: pid_t
        let session: UUID
        var playing = false
    }

    private static let timeout: UInt64 = 2_500_000_000
    private let job: Job
    private let bundledHelper: URL
    private let appPath: String
    private let boot: String
    private let session = UUID()
    // The timer samples the IO timestamp directly while the control queue rebuilds.
    private let leaseQueue = DispatchQueue(label: "gg.tico.whopper.sound.lease")
    private var leaseTimer: DispatchSourceTimer?
    private var writeLease: (() throws -> Void)?
    private var leaseError: Error?
    private var levelFloor = LevelFloor.unity
    private var location: URL { Self.location(job.bundleID) }
    private var leaseURL: URL { location.appendingPathExtension("lease") }

    init?(bundle: Bundle = .main, bundledHelper: URL? = nil) {
        guard let id = bundle.bundleIdentifier, Self.valid(id), let boot = Self.bootSession else { return nil }
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let launchAgents = library.appendingPathComponent("LaunchAgents", isDirectory: true)
        let helper = Self.installedHelper(bundleID: id)
        job = Job(bundleID: id, helper: helper, launchAgents: launchAgents)
        self.bundledHelper = bundledHelper ?? bundle.bundleURL.appendingPathComponent("Contents/Helpers/WhoprrrSoundGuard")
        self.appPath = bundle.bundleURL.path
        self.boot = boot
    }

    func prepare() throws {
        guard Self.retireBundledAgent(bundleID: job.bundleID) else { throw SoundSession.Problem.watchdog }
        do {
            let privateDirectory = location.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: privateDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
            try job.install(from: bundledHelper)
            try checkApproval()
            for version in ["v1", "v2", "v3", "v4", "v5"] {
                let oldHelper = ["v3", "v4", "v5"].contains(version)
                    ? Self.installedHelper(bundleID: job.bundleID, version: version)
                    : location.appendingPathExtension(version).appendingPathComponent("WhoprrrSoundGuard")
                try job.retire(version: version, domain: Self.domain, helper: oldHelper) {
                    Self.launchctl($0, $1)
                }
            }
        } catch SoundSession.Problem.loginGuard {
            throw SoundSession.Problem.loginGuard
        } catch {
            MixerTrace.logger.error("sound route recovery install failed: \(String(describing: error), privacy: .public)")
            throw SoundSession.Problem.watchdog
        }
    }

    func start() throws {
        if isRunning { return }
        let domain = Self.domain
        let target = "\(domain)/\(job.label)"
        let launchDeadline = DispatchTime.now() + .seconds(2)
        let loaded = Self.launchctl(["print", target], deadline: launchDeadline) == 0
        let arguments = loaded ? ["kickstart", target] : ["bootstrap", domain, job.plist.path]
        let result = Self.launchctl(arguments, deadline: launchDeadline)
        if isRunning { return }
        if result == 0, Self.waitForAcknowledgement(
            now: { .now() },
            sleepUntil: { deadline in
                let now = DispatchTime.now().uptimeNanoseconds
                Thread.sleep(forTimeInterval: Double(max(deadline.uptimeNanoseconds, now) - now) / 1_000_000_000)
            },
            acknowledged: { self.isRunning },
            kickstartAgain: loaded ? { deadline in
                _ = Self.launchctl(["kickstart", target], deadline: deadline)
            } : nil
        ) { return }
        try checkApproval()
        MixerTrace.logger.error("sound route recovery did not acknowledge the lease, launchctl status=\(result)")
        let reply = Self.read(Agent.self, from: location.appendingPathExtension("ready"))
        // A matching reply from an unverified executable is a validation failure.
        throw Self.startFailure(status: result, matchingReply: reply?.session == session, verified: isRunning)
    }

    static func startFailure(status: Int32, matchingReply: Bool, verified: Bool) -> SoundSession.Problem {
        // A valid reply just past the deadline still needs a fresh attempt.
        status == 0 && (!matchingReply || verified) ? .recoveryTimeout : .watchdog
    }

    static func waitForAcknowledgement(now: () -> DispatchTime, sleepUntil: (DispatchTime) -> Void,
                                       acknowledged: () -> Bool, kickstartAgain: ((DispatchTime) -> Void)?) -> Bool {
        let start = now()
        let deadline = start + .seconds(3)
        let retryAt = start + .milliseconds(750)
        var retry = kickstartAgain
        while true {
            let time = now()
            guard time <= deadline else { return false }
            if acknowledged() { return true }
            guard time < deadline else { return false }
            if let kickstart = retry, time >= retryAt {
                // The previous lease may have ended during the first kickstart.
                retry = nil
                kickstart(min(deadline, time + .milliseconds(250)))
            } else {
                sleepUntil(min(deadline, time + .milliseconds(50)))
            }
        }
    }

    private func checkApproval() throws {
        if SMAppService.statusForLegacyPlist(at: job.plist) == .requiresApproval {
            throw SoundSession.Problem.loginGuard
        }
    }

    func checkAgent() throws {
        guard isRunning else {
            try checkApproval()
            throw SoundSession.Problem.watchdog
        }
    }

    // A helper that has taken over playback still counts: the app has to pass this check to take it back.
    private var isRunning: Bool {
        runningAgent?.session == session
    }

    var helperIsPlaying: Bool { runningAgent?.playing == true }

    private var runningAgent: Agent? {
        Self.runningAgent(at: location, helper: job.helper)
    }

    static func playbackPID(bundle: Bundle = .main) -> pid_t? {
        guard let bundleID = bundle.bundleIdentifier, valid(bundleID) else { return nil }
        let location = location(bundleID)
        guard let agent = runningAgent(at: location, helper: installedHelper(bundleID: bundleID)),
              agent.playing else { return nil }
        return agent.pid
    }

    private static func runningAgent(at location: URL, helper: URL) -> Agent? {
        guard let agent = read(Agent.self, from: location.appendingPathExtension("ready")), agent.pid > 1 else { return nil }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        guard proc_pidpath(agent.pid, &path, UInt32(path.count)) > 0,
              String(cString: path) == helper.resolvingSymlinksInPath().path else { return nil }
        return agent
    }

    // Serialize ring attachment and the final protected default switch across
    // processes. The helper can still acknowledge a new lease after unlock.
    func lockRoute() throws -> FileHandle {
        guard let lock = Self.routeLock(at: location, blocking: true) else { throw SoundSession.Problem.watchdog }
        return lock
    }

    private static func routeLock(at location: URL, blocking: Bool = false) -> FileHandle? {
        let fd = open(location.appendingPathExtension("lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return nil }
        guard flock(fd, LOCK_EX | (blocking ? 0 : LOCK_NB)) == 0 else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func retireBundledAgent(bundle: Bundle = .main) {
        guard let id = bundle.bundleIdentifier, valid(id) else { return }
        let plist = bundle.bundleURL.appendingPathComponent("Contents/Library/LaunchAgents/\(id).sound-guard.plist")
        guard FileManager.default.fileExists(atPath: plist.path) else { return }
        _ = retireBundledAgent(bundleID: id)
    }

    private static func retireBundledAgent(bundleID: String) -> Bool {
        let label = bundleID + ".sound-guard"
        let target = "\(domain)/\(label)"
        let service = SMAppService.agent(plistName: label + ".plist")
        let status = service.status
        let registered = status == .enabled || status == .requiresApproval
        let loaded = launchctl("print", target) == 0
        guard registered || loaded else { return true }
        let retired: Bool
        do {
            try service.unregister()
            retired = true
        } catch {
            MixerTrace.logger.error("sound route old guard removal failed: \(String(describing: error), privacy: .public)")
            // The replaced signature may not own the old BTM record. Disable only that job.
            retired = launchctl("disable", target) == 0
            if !retired { MixerTrace.logger.error("sound route old guard could not be disabled") }
        }
        if launchctl("print", target) == 0, launchctl("bootout", target) != 0,
           launchctl("print", target) == 0 {
            MixerTrace.logger.error("sound route old guard could not be unloaded")
            return false
        }
        return retired
    }

    private static var domain: String { "gui/\(getuid())" }

    private static func launchctl(_ arguments: String...) -> Int32 {
        launchctl(arguments, deadline: nil)
    }

    private static func launchctl(_ arguments: [String], deadline: DispatchTime?) -> Int32 {
        if let deadline, DispatchTime.now() >= deadline { return -1 }
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        command.arguments = arguments
        command.standardOutput = FileHandle.nullDevice
        command.standardError = FileHandle.nullDevice
        let exited = DispatchSemaphore(value: 0)
        if deadline != nil { command.terminationHandler = { _ in exited.signal() } }
        do { try command.run() }
        catch { return -1 }
        if let deadline {
            if exited.wait(timeout: deadline) == .timedOut {
                command.terminate()
                return -1
            }
        } else {
            command.waitUntilExit()
        }
        return command.terminationStatus
    }

    // The caller holds the route lock through renderer creation and this write.
    func trackRenderer(output: String, floor: LevelFloor, renderedAt: @escaping () -> UInt64) throws {
        let url = leaseURL
        try leaseQueue.sync {
            levelFloor = floor
            let heartbeat = try Heartbeat(session: session)
            let writer = LeaseWriter(heartbeat: heartbeat, output: output, boot: boot, appPath: appPath)
            let write = { [unowned self] in
                try writer.refresh(floor: self.levelFloor, renderedAt: renderedAt(), now: Self.now,
                                   previous: Self.read(Lease.self, from: url)) { lease in
                    try Self.quitGate.publish(lease, at: self.location)
                }
            }
            try write()
            writeLease = write
            leaseError = nil
            if leaseTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: leaseQueue)
                timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
                timer.setEventHandler { [weak self] in
                    self?.refreshLease()
                }
                timer.resume()
                leaseTimer = timer
                MixerTrace.logger.notice("Sound recovery lease writer started")
            }
        }
    }

    func checkLease() throws {
        try leaseQueue.sync {
            if let leaseError { throw leaseError }
        }
    }

    private func refreshLease() {
        guard let lock = Self.routeLock(at: location) else { return }
        defer { try? lock.close() }
        do {
            try writeLease?()
            leaseError = nil
        } catch { leaseError = error }
    }

    func updateFloor(_ floor: LevelFloor) {
        leaseQueue.sync {
            guard levelFloor != floor else { return }
            levelFloor = floor
            refreshLease()
        }
    }

    func didHandBack() {
        leaseQueue.sync {
            if leaseTimer != nil { MixerTrace.logger.notice("Sound recovery lease writer stopped") }
            leaseTimer?.cancel()
            leaseTimer = nil
            writeLease = nil
        }
        guard let lease = Self.read(Lease.self, from: leaseURL), lease.session == session,
              lease.originalVolume == nil,
              let current = SoundOutput.currentUID(), current != SoundOutput.uid else { return }
        try? FileManager.default.removeItem(at: leaseURL)
    }

    private static var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
    private static func recent(_ then: UInt64, at now: UInt64) -> Bool {
        then > 0 && now >= then && now - then < timeout
    }

    private static var bootSession: String? {
        var buffer = [CChar](repeating: 0, count: 64)
        var count = buffer.count
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &count, nil, 0) == 0 else { return nil }
        return String(cString: buffer)
    }

    private static func valid(_ id: String) -> Bool {
        (id == "gg.tico.whopper" || id.hasPrefix("gg.tico.whopper.qa."))
            && id.utf8.allSatisfy { (45...46).contains($0) || (48...57).contains($0) || (97...122).contains($0) }
    }

    private static func location(_ id: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Whoprrr Sound Recovery", isDirectory: true)
            .appendingPathComponent(id + ".sound-guard")
    }

    private static func installedHelper(bundleID: String, version: String = "v\(protocolVersion)") -> URL {
        URL(fileURLWithPath: "/Users/Shared", isDirectory: true)
            .appendingPathComponent("\(bundleID).sound-recovery-\(version).\(getuid())", isDirectory: true)
            .appendingPathComponent("WhoprrrSoundGuard")
    }

    static func previousOutputUID(bundle: Bundle = .main) -> String? {
        guard let id = bundle.bundleIdentifier, valid(id), let boot = bootSession,
              let lease = read(Lease.self, from: location(id).appendingPathExtension("lease")),
              lease.boot == boot, !lease.output.isEmpty else { return nil }
        return lease.output
    }

    private static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(type, from: data)
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try PropertyListEncoder().encode(value).write(to: url, options: .atomic)
    }

    // The guard already owns the lock when calling limitedHandBack. The app
    // must also serialize with it, including when adopting a stale default.
    static func handBack(to output: AudioDeviceInfo, floor: LevelFloor, reason: String) -> Bool {
        guard !isQuitting, let id = Bundle.main.bundleIdentifier, valid(id),
              HAL.string(output.objectID, kAudioDevicePropertyDeviceUID) == output.uid else { return false }
        let location = location(id)
        let url = location.appendingPathExtension("lease")
        guard FileManager.default.fileExists(atPath: url.path) else {
            return floor == .unity && SoundOutput.handBack(to: output, reason: reason, log: false)
        }
        guard let lock = routeLock(at: location) else { return false }
        defer { try? lock.close() }
        if floor == .unity { return SoundOutput.handBack(to: output, reason: reason, log: false) }
        guard var lease = read(Lease.self, from: url) else { return false }
        return limitedHandBack(to: output, floor: floor, reason: reason, lease: &lease, url: url)
    }

    private static func limitedHandBack(to output: AudioDeviceInfo, floor: LevelFloor, reason: String,
                                        lease: inout Lease, url: URL) -> Bool {
        guard SoundOutput.currentUID() == SoundOutput.uid,
              HAL.string(output.objectID, kAudioDevicePropertyDeviceUID) == output.uid else { return false }
        if floor != .unity {
            let hardware = SoundHardwareVolume(id: output.objectID)
            guard lease.protect(output: output.uid, floor: floor, observed: hardware.snapshot(),
                                persist: { try write($0, to: url) },
                                limit: { hardware.limit(to: floor, original: $0) }) else { return false }
        }
        return SoundOutput.handBack(to: output, reason: reason, log: false)
    }

    @discardableResult
    static func restoreVolume(on output: AudioDeviceInfo, bundle: Bundle = .main) -> Bool {
        guard let id = bundle.bundleIdentifier, valid(id) else { return false }
        let location = location(id)
        let url = location.appendingPathExtension("lease")
        guard read(Lease.self, from: url)?.originalVolume?.output == output.uid,
              let lock = routeLock(at: location, blocking: true) else { return false }
        defer { try? lock.close() }
        guard var lease = read(Lease.self, from: url), let saved = lease.originalVolume, saved.output == output.uid,
              HAL.string(output.objectID, kAudioDevicePropertyDeviceUID) == output.uid,
              lease.restore(output: output.uid, apply: SoundHardwareVolume(id: output.objectID).restore,
                            persist: { try write($0, to: url) }) else { return false }
        MixerTrace.logger.notice("sound route recovery volume restored output=\(output.uid, privacy: .public) original_volume=\(Self.volumeText(saved.controls.volume), privacy: .public)")
        return true
    }

    static func watch(bundleID: String, powerSettings: URL) {
        guard valid(bundleID), let boot = bootSession else { return }
        let guardJob = Guard(bundleID: bundleID, boot: boot, powerSettings: powerSettings)
        while autoreleasepool(invoking: guardJob.tick) {
            Thread.sleep(forTimeInterval: guardJob.pollInterval)
        }
    }

    private static func volumeText(_ scalar: Float?) -> String {
        scalar.map { String(format: "%.3f", $0) } ?? "unavailable"
    }

    private final class Guard {
        let bundleID: String
        let boot: String
        let location: URL
        var readyURL: URL { location.appendingPathExtension("ready") }
        var leaseURL: URL { location.appendingPathExtension("lease") }
        var pollInterval: TimeInterval {
            recovering != nil && lastFailure == nil ? 0.05 : 0.25
        }
        private var heartbeat: Heartbeat?
        private var acknowledged: UUID?
        private var recovering: UUID?
        private var playback: TapChain?
        private var deadline: DispatchTime?
        private var relaunch: String?
        private var nextRelaunch: DispatchTime?
        private var lastFailure: String?

        private let powerSettings: URL
        // Created only when the guard is about to play. Starting the HAL here would
        // delay the ready acknowledgement past the app's two second wait.
        private var sleepPolicy: AudioSleepPolicy?

        init(bundleID: String, boot: String, powerSettings: URL) {
            self.powerSettings = powerSettings
            self.bundleID = bundleID
            self.boot = boot
            self.location = SoundRecovery.location(bundleID)
        }

        private static func readKeepMacAwake(from url: URL) -> Bool {
            guard let data = try? Data(contentsOf: url),
                  let settings = try? JSONDecoder().decode(AudioPowerSettings.self, from: data) else { return false }
            return settings.keepMacAwake
        }

        func tick() -> Bool {
            guard let lease = read(Lease.self, from: leaseURL), lease.pid > 1 else { return false }
            // On downgrade, leave the old app's ready file and recovery to its own guard.
            if lease.version == nil || lease.version == 5,
               let old = runningAgent(at: location, helper: installedHelper(bundleID: bundleID, version: lease.version == 5 ? "v5" : "v4")),
               old.pid != getpid(), old.session == lease.session { return false }
            if quitting(lease, at: location) {
                finishPlayback(lease, reason: "quit")
                guard !lease.ownerAlive(boot: boot) else { return true }
                return !finishQuit(at: location, session: lease.session)
            }
            sleepPolicy?.update(keepMacAwake: Self.readKeepMacAwake(from: powerSettings))
            if isLive(lease) {
                let reason = playback?.soundRing?.status.revoked == true ? "ring revoked" : "renderer lease renewed"
                finishPlayback(lease, reason: reason)
                recovering = nil
                if acknowledged != lease.session {
                    do { try write(Agent(pid: getpid(), session: lease.session), to: readyURL) }
                    catch { return false }
                    acknowledged = lease.session
                    MixerTrace.logger.notice("sound route recovery agent ready protocol=\(protocolVersion)")
                }
                return true
            }
            guard let current = SoundOutput.currentUID() else { return true }
            if current != SoundOutput.uid {
                finishPlayback(lease, reason: "default changed")
                guard let lock = routeLock(at: location) else { return true }
                defer { try? lock.close() }
                guard lease == read(Lease.self, from: leaseURL), !isLive(lease),
                      let current = SoundOutput.currentUID(), current != SoundOutput.uid else { return true }
                // A live app may quit later while the physical output is still lowered.
                if quitting(lease, at: location) || (lease.originalVolume != nil && lease.ownerAlive(boot: boot)) {
                    return true
                }
                if recovering != nil { decision("ended", lease: lease, reason: "default changed", output: current) }
                removeExpired(lease)
                return false
            }

            if let playback, recovering == lease.session {
                if playback.soundRing?.isUsable() == true, !playback.layoutFailed,
                   recent(playback.renderedAt, at: now) {
                    retryRelaunch(lease, outcome: "playing", reason: "output-only readback=sharedRing")
                    return true
                }
                let reason = playback.soundRing?.status.revoked == true ? "ring revoked" : "renderer stopped"
                finishPlayback(lease, reason: reason)
                wait(lease, reason: reason)
            }

            guard let lock = routeLock(at: location) else { return true }
            defer { try? lock.close() }
            guard var latest = read(Lease.self, from: leaseURL), !isLive(latest),
                  SoundOutput.currentUID() == SoundOutput.uid, !quitting(latest, at: location) else { return true }
            if recovering != latest.session {
                finishPlayback(latest, reason: "lease changed")
                recovering = latest.session
                deadline = nil
                lastFailure = nil
                do {
                    let renderer = try startPlayback(latest)
                    try write(Agent(pid: getpid(), session: latest.session, playing: true), to: readyURL)
                    playback = renderer
                    requestRecoveryRelaunch(latest)
                    decision("playing", lease: latest, reason: "output-only readback=sharedRing")
                } catch {
                    requestRecoveryRelaunch(latest)
                    wait(latest, reason: String(describing: error))
                }
            } else {
                retryRelaunch(latest, outcome: "waiting", reason: lastFailure ?? "renderer lease expired")
            }
            guard let deadline, DispatchTime.now() >= deadline else { return true }
            if handBack(&latest) { return false }
            self.deadline = .now() + .seconds(2)
            return true
        }

        private func isLive(_ lease: Lease) -> Bool {
            let ownerAlive = lease.ownerAlive(boot: boot)
            guard ownerAlive else { return false }
            if lease.version == protocolVersion, heartbeat?.session != lease.session {
                heartbeat = try? Heartbeat(session: lease.session)
            }
            let timestamp = heartbeat?.timestamp ?? 0
            return lease.isLive(boot: boot, now: now, ownerAlive: ownerAlive, heartbeat: timestamp)
        }

        private enum PlaybackFailure: String, Error {
            case previousBoot, outputUnavailable, driverUnavailable, gainTableUnavailable
        }

        private func startPlayback(_ lease: Lease) throws -> TapChain {
            guard lease.boot == boot else { throw PlaybackFailure.previousBoot }
            if sleepPolicy == nil {
                sleepPolicy = AudioSleepPolicy(keepMacAwake: Self.readKeepMacAwake(from: powerSettings))
            }
            guard let output = HAL.device(uid: lease.output), SoundOutput.physical(output) else {
                throw PlaybackFailure.outputUnavailable
            }
            guard let sound = HAL.device(uid: SoundOutput.uid) else { throw PlaybackFailure.driverUnavailable }
            var selector = HAL.address(SoundRing.selector)
            guard AudioObjectHasProperty(sound.objectID, &selector) else { throw SoundRing.Failure.missingProperty }
            guard SoundSession.hasGainTable(on: sound.objectID) else { throw PlaybackFailure.gainTableUnavailable }
            let rate = try SoundSession.outputRate(output)
            let ring = try SoundRing.attach(to: sound.objectID)
            // The driver may have restarted between the HAL preflight and attach.
            guard SoundSession.hasGainTable(on: sound.objectID) else { throw PlaybackFailure.gainTableUnavailable }
            let routing = try SoundPhysicalOutput(output: output, ring: ring, rate: rate, sound: sound.objectID)
            let trace = MixerTrace(device: output.name, rate: rate, mix: MixSettings())
            let renderer = try TapChain(deviceUID: output.uid, sampleRate: rate, muted: true, renders: true,
                                        profile: EQProfile(), trace: trace, reason: "recovery", gapStart: nil,
                                        sound: routing, bypassesEffects: true)
            try SoundSession.startRenderer(renderer)
            return renderer
        }

        private func finishPlayback(_ lease: Lease, reason: String) {
            guard let playback else { return }
            playback.stop(reason: reason)
            playback.soundRing?.detach()
            self.playback = nil
            // Force a new ack even when the same process rebuilt its renderer.
            acknowledged = nil
            try? write(Agent(pid: getpid(), session: lease.session), to: readyURL)
            MixerTrace.logger.notice("sound route recovery stopped reason=\(reason, privacy: .public)")
        }

        private func wait(_ lease: Lease, reason: String) {
            deadline = .now() + .seconds(5)
            decision("waiting", lease: lease, reason: reason)
        }

        private func retryRelaunch(_ lease: Lease, outcome: String, reason: String) {
            guard let nextRelaunch, relaunch == "owner-alive" || DispatchTime.now() >= nextRelaunch,
                  !lease.ownerAlive(boot: boot) else { return }
            let previous = relaunch
            requestRecoveryRelaunch(lease)
            if relaunch != previous || relaunch == "requested" || relaunch == "request-failed" {
                decision(outcome, lease: lease, reason: reason)
            }
        }

        private func requestRecoveryRelaunch(_ lease: Lease) {
            relaunch = requestRelaunch(lease)
            nextRelaunch = .now() + .seconds(15)
        }

        private func requestRelaunch(_ lease: Lease) -> String {
            guard !lease.ownerAlive(boot: boot) else { return "owner-alive" }
            guard !quitting(lease, at: location),
                  read(Lease.self, from: leaseURL)?.session == lease.session else { return "session-ended" }
            guard let path = lease.appPath, path.hasPrefix("/"),
                  Bundle(url: URL(fileURLWithPath: path))?.bundleIdentifier == bundleID else { return "app-path-unavailable" }
            let openApp = Process()
            openApp.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            openApp.arguments = ["-g", path]
            openApp.standardOutput = FileHandle.nullDevice
            openApp.standardError = FileHandle.nullDevice
            openApp.terminationHandler = { process in
                if process.terminationStatus != 0 {
                    MixerTrace.logger.error("sound route recovery relaunch failed status=\(process.terminationStatus)")
                }
            }
            do { try openApp.run(); return "requested" }
            catch { return "request-failed" }
        }

        private func handBack(_ lease: inout Lease) -> Bool {
            guard let output = SoundOutput.recoveryOutputs(previousUID: lease.output).first else {
                return handBackPending(lease, reason: "no physical output")
            }
            // While the owner is alive it has the latest settings and owns
            // the fallback decision. A stale heartbeat isn't permission to
            // override a newer mute or a pending user choice.
            guard !lease.ownerAlive(boot: boot), !quitting(lease, at: location) else { return false }
            guard lease.version == protocolVersion, let floor = lease.levelFloor,
                  limitedHandBack(to: output, floor: floor, reason: "renderer lease expired",
                                  lease: &lease, url: leaseURL) else {
                return handBackPending(lease, reason: "safe switch unconfirmed", output: output.uid)
            }
            decision("handed back", lease: lease, reason: "safe level confirmed", output: output.uid,
                     effective: SoundHardwareVolume(id: output.objectID).snapshot()?.volume)
            removeExpired(lease)
            return true
        }

        private func handBackPending(_ lease: Lease, reason: String, output: String? = nil) -> Bool {
            if lastFailure != reason { decision("waiting", lease: lease, reason: reason, output: output) }
            lastFailure = reason
            return false
        }

        private func removeExpired(_ lease: Lease) {
            if lease.originalVolume == nil { try? FileManager.default.removeItem(at: leaseURL) }
        }

        private func decision(_ outcome: String, lease: Lease, reason: String, output: String? = nil,
                              original: Float? = nil, effective: Float? = nil) {
            let floor = lease.levelFloor ?? .unity
            let scalar = volumeText(floor.gain)
            let originalVolume = volumeText(original ?? lease.originalVolume?.controls.volume)
            MixerTrace.logger.notice("sound route recovery \(outcome, privacy: .public) volume_floor=\(scalar, privacy: .public) original_volume=\(originalVolume, privacy: .public) effective_volume=\(volumeText(effective), privacy: .public) muted=\(floor.muted, privacy: .public) output=\(output ?? lease.output, privacy: .public) relaunch=\(self.relaunch ?? "none", privacy: .public) reason=\(reason, privacy: .public)")
        }

        deinit {
            playback?.stop(reason: "recovery ended")
        }
    }
}

public extension SoundOutput {
    static func watchRenderer(bundleID: String, powerSettings: URL) {
        SoundRecovery.watch(bundleID: bundleID, powerSettings: powerSettings)
    }
}
