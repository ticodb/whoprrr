import Darwin
import Foundation
import ServiceManagement

/// A launchd agent survives the app and checks the previous lease again at login after a reboot.
final class SoundRecovery {
    private struct Lease: Codable {
        let pid: pid_t
        let session: UUID
        let output: String
        let renderedAt: UInt64
    }

    private struct Agent: Codable {
        let pid: pid_t
    }

    private static let timeout: UInt64 = 2_500_000_000
    private let label: String
    private let executablePath: String
    private let session = UUID()
    // The timer samples the IO timestamp directly while the control queue rebuilds.
    private let leaseQueue = DispatchQueue(label: "gg.tico.whopper.sound.lease")
    private var leaseTimer: DispatchSourceTimer?
    private var writeLease: (() throws -> Void)?
    private var leaseError: Error?
    private var service: SMAppService { .agent(plistName: label + ".plist") }
    private var leaseURL: URL { Self.location(label).appendingPathExtension("lease") }
    private var agentURL: URL { Self.location(label).appendingPathExtension("agent") }

    init?(bundle: Bundle = .main) {
        guard let id = bundle.bundleIdentifier, Self.valid(id + ".sound-guard") else { return nil }
        label = id + ".sound-guard"
        executablePath = bundle.bundleURL.appendingPathComponent("Contents/Helpers/WhoprrrSoundGuard")
            .resolvingSymlinksInPath().path
    }

    func start() throws {
        // An ad hoc app that never registered reports notFound, not notRegistered.
        if service.status == .notRegistered || service.status == .notFound {
            do { try service.register() }
            catch {
                MixerTrace.logger.error("sound route guard registration failed: \(String(describing: error), privacy: .public)")
            }
        }
        if service.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
        guard service.status == .enabled else {
            MixerTrace.logger.error("sound route guard status=\(String(describing: self.service.status), privacy: .public)")
            throw SoundSession.Problem.loginGuard
        }
        let deadline = DispatchTime.now() + .seconds(2)
        repeat {
            if isRunning { return }
            Thread.sleep(forTimeInterval: 0.05)
        } while DispatchTime.now() < deadline
        throw SoundSession.Problem.watchdog
    }

    var isRunning: Bool {
        guard service.status == .enabled, let agent = Self.read(Agent.self, from: agentURL), agent.pid > 1 else {
            return false
        }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        return proc_pidpath(agent.pid, &path, UInt32(path.count)) > 0 && String(cString: path) == executablePath
    }

    func unregister() {
        guard service.status == .enabled || service.status == .requiresApproval else { return }
        do { try service.unregister() }
        catch {
            MixerTrace.logger.error("sound route guard removal failed: \(String(describing: error), privacy: .public)")
        }
    }

    func trackRenderer(output: String, renderedAt: @escaping () -> UInt64) throws {
        let url = leaseURL
        let session = session
        try leaseQueue.sync {
            let write = {
                let timestamp = renderedAt()
                guard Self.recent(timestamp, at: Self.now) else { throw SoundSession.Problem.stoppedRendering }
                let lease = Lease(pid: getpid(), session: session, output: output, renderedAt: timestamp)
                try Self.write(lease, to: url)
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

    private static func valid(_ label: String) -> Bool {
        label.hasPrefix("gg.tico.whopper.") && label.hasSuffix(".sound-guard")
            && label.utf8.allSatisfy { (45...46).contains($0) || (48...57).contains($0) || (97...122).contains($0) }
    }

    private static func location(_ label: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Whoprrr Sound Recovery", isDirectory: true)
            .appendingPathComponent(label)
    }

    private static func read<T: Decodable>(_ type: T.Type, from url: URL) -> T? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListDecoder().decode(type, from: data)
    }

    private static func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                               attributes: [.posixPermissions: 0o700])
        try PropertyListEncoder().encode(value).write(to: url, options: .atomic)
    }

    static func watch(label: String) {
        guard valid(label) else { return }
        let location = location(label)
        let agentURL = location.appendingPathExtension("agent")
        let leaseURL = location.appendingPathExtension("lease")
        do { try write(Agent(pid: getpid()), to: agentURL) }
        catch { return }
        MixerTrace.logger.notice("sound route recovery agent ready")
        while true {
            autoreleasepool {
                guard let lease = read(Lease.self, from: leaseURL), lease.pid > 1,
                      !recent(lease.renderedAt, at: now) || kill(lease.pid, 0) != 0,
                      let current = SoundOutput.currentUID(),
                      let latest = read(Lease.self, from: leaseURL),
                      lease.session == latest.session, lease.renderedAt == latest.renderedAt else { return }
                if current == SoundOutput.uid {
                    SoundOutput.recover(previousUID: lease.output, reason: "renderer heartbeat expired")
                }
                if let output = SoundOutput.currentUID(), output != SoundOutput.uid,
                   let latest = read(Lease.self, from: leaseURL), lease.session == latest.session,
                   lease.renderedAt == latest.renderedAt {
                    try? FileManager.default.removeItem(at: leaseURL)
                }
            }
            Thread.sleep(forTimeInterval: 0.5)
        }
    }
}

public extension SoundOutput {
    static func watchRenderer(label: String) { SoundRecovery.watch(label: label) }
}
