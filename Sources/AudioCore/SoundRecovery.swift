import Darwin
import Foundation
import ServiceManagement

/// One per-user launch agent covers both renderer death and a stale lease at login.
final class SoundRecovery {
    struct Lease: Codable, Equatable {
        let pid: pid_t
        let session: UUID
        let output: String
        let renderedAt: UInt64
        let boot: String?

        func isLive(boot currentBoot: String, now: UInt64, ownerAlive: Bool) -> Bool {
            pid > 1 && boot == currentBoot && ownerAlive && SoundRecovery.recent(renderedAt, at: now)
        }
    }

    struct Job {
        let bundleID: String
        let helper: URL
        let launchAgents: URL

        var label: String { bundleID + ".sound-recovery-v1" }
        var plist: URL { launchAgents.appendingPathComponent(label + ".plist") }

        func install(from bundledHelper: URL) throws {
            let files = FileManager.default
            let location = helper.deletingLastPathComponent()
            try files.createDirectory(at: location, withIntermediateDirectories: true,
                                      attributes: [.posixPermissions: 0o700])
            // Preserve the installed executable CDHash across app updates. Change the job
            // label and helper path together if a future release changes the guard protocol.
            if !files.fileExists(atPath: helper.path) {
                let staged = location.appendingPathComponent(UUID().uuidString)
                defer { try? files.removeItem(at: staged) }
                try files.copyItem(at: bundledHelper, to: staged)
                do { try files.moveItem(at: staged, to: helper) }
                catch CocoaError.fileWriteFileExists {}
            }
            let values = try helper.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false,
                  files.isExecutableFile(atPath: helper.path) else { throw SoundSession.Problem.watchdog }

            let manifest: [String: Any] = [
                "Label": label,
                "ProgramArguments": [helper.path, "sound-recovery-agent", bundleID],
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
    }

    private static let timeout: UInt64 = 2_500_000_000
    private let job: Job
    private let bundledHelper: URL
    private let boot: String
    private let session = UUID()
    // The timer samples the IO timestamp directly while the control queue rebuilds.
    private let leaseQueue = DispatchQueue(label: "gg.tico.whopper.sound.lease")
    private var leaseTimer: DispatchSourceTimer?
    private var writeLease: (() throws -> Void)?
    private var leaseError: Error?
    private var leaseURL: URL { Self.location(job.bundleID).appendingPathExtension("lease") }
    private var readyURL: URL { Self.location(job.bundleID).appendingPathExtension("ready") }

    init?(bundle: Bundle = .main, bundledHelper: URL? = nil) {
        guard let id = bundle.bundleIdentifier, Self.valid(id), let boot = Self.bootSession else { return nil }
        let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
        let launchAgents = library.appendingPathComponent("LaunchAgents", isDirectory: true)
        let helper = Self.location(id).appendingPathExtension("v1").appendingPathComponent("WhoprrrSoundGuard")
        job = Job(bundleID: id, helper: helper, launchAgents: launchAgents)
        self.bundledHelper = bundledHelper ?? bundle.bundleURL.appendingPathComponent("Contents/Helpers/WhoprrrSoundGuard")
        self.boot = boot
    }

    func prepare() throws {
        guard Self.retireBundledAgent(bundleID: job.bundleID) else { throw SoundSession.Problem.watchdog }
        do { try job.install(from: bundledHelper) }
        catch {
            MixerTrace.logger.error("sound route recovery install failed: \(String(describing: error), privacy: .public)")
            throw SoundSession.Problem.watchdog
        }
        try checkApproval()
    }

    func start() throws {
        if isRunning { return }
        let domain = Self.domain
        let target = "\(domain)/\(job.label)"
        let loaded = Self.launchctl("print", target) == 0
        let result = loaded ? Self.launchctl("kickstart", target) : Self.launchctl("bootstrap", domain, job.plist.path)
        if result == 0 || isRunning {
            let deadline = DispatchTime.now() + .seconds(2)
            let retryAt = DispatchTime.now() + .milliseconds(750)
            var canRetry = loaded
            repeat {
                if isRunning { return }
                if canRetry, DispatchTime.now() >= retryAt {
                    // The previous lease may have ended while kickstart was deciding whether to launch.
                    canRetry = false
                    _ = Self.launchctl("kickstart", target)
                }
                Thread.sleep(forTimeInterval: 0.05)
            } while DispatchTime.now() < deadline
        }
        try checkApproval()
        MixerTrace.logger.error("sound route recovery did not acknowledge the lease, launchctl status=\(result)")
        throw SoundSession.Problem.watchdog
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

    private var isRunning: Bool {
        guard let agent = Self.read(Agent.self, from: readyURL), agent.session == session, agent.pid > 1 else {
            return false
        }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return proc_pidpath(agent.pid, &path, UInt32(path.count)) > 0
            && String(cString: path) == job.helper.resolvingSymlinksInPath().path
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
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        command.arguments = arguments
        command.standardOutput = FileHandle.nullDevice
        command.standardError = FileHandle.nullDevice
        do { try command.run() }
        catch { return -1 }
        command.waitUntilExit()
        return command.terminationStatus
    }

    func trackRenderer(output: String, renderedAt: @escaping () -> UInt64) throws {
        let url = leaseURL
        let session = session
        let boot = boot
        try leaseQueue.sync {
            let write = {
                let timestamp = renderedAt()
                guard Self.recent(timestamp, at: Self.now) else { throw SoundSession.Problem.stoppedRendering }
                do {
                    try Self.write(Lease(pid: getpid(), session: session, output: output, renderedAt: timestamp, boot: boot),
                                   to: url)
                } catch {
                    MixerTrace.logger.error("sound route recovery lease write failed: \(String(describing: error), privacy: .public)")
                    throw SoundSession.Problem.watchdog
                }
            }
            try write()
            writeLease = write
            leaseError = nil
            if leaseTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: leaseQueue)
                timer.schedule(deadline: .now() + .milliseconds(500), repeating: .milliseconds(500))
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    do {
                        try self.writeLease?()
                        self.leaseError = nil
                    } catch { self.leaseError = error }
                }
                timer.resume()
                leaseTimer = timer
            }
        }
    }

    func checkLease() throws {
        try leaseQueue.sync {
            if let leaseError { throw leaseError }
        }
    }

    func refreshLease() {
        leaseQueue.sync { try? writeLease?() }
    }

    func didHandBack() {
        leaseQueue.sync {
            leaseTimer?.cancel()
            leaseTimer = nil
            writeLease = nil
        }
        guard let lease = Self.read(Lease.self, from: leaseURL), lease.session == session,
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

    static func watch(bundleID: String) {
        guard valid(bundleID), let boot = bootSession else { return }
        let location = location(bundleID)
        let readyURL = location.appendingPathExtension("ready")
        let leaseURL = location.appendingPathExtension("lease")
        var acknowledged: UUID?
        while autoreleasepool(invoking: {
            guard let lease = read(Lease.self, from: leaseURL), lease.pid > 1 else { return false }
            if lease.isLive(boot: boot, now: now, ownerAlive: kill(lease.pid, 0) == 0) {
                if acknowledged != lease.session {
                    do { try write(Agent(pid: getpid(), session: lease.session), to: readyURL) }
                    catch { return false }
                    acknowledged = lease.session
                    MixerTrace.logger.notice("sound route recovery agent ready")
                }
            } else if let current = SoundOutput.currentUID(), lease == read(Lease.self, from: leaseURL) {
                if current == SoundOutput.uid {
                    SoundOutput.recover(previousUID: lease.output, reason: "renderer lease expired")
                }
                if let output = SoundOutput.currentUID(), output != SoundOutput.uid,
                   lease == read(Lease.self, from: leaseURL) {
                    try? FileManager.default.removeItem(at: leaseURL)
                }
            }
            return true
        }) {
            Thread.sleep(forTimeInterval: 0.5)
        }
    }
}

public extension SoundOutput {
    static func watchRenderer(bundleID: String) { SoundRecovery.watch(bundleID: bundleID) }
}
