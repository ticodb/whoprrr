import AppKit
import Darwin

enum SoundProcessAncestry {
    // Launch services can reparent an XPC helper to launchd. Use its responsible PID when
    // this Darwin symbol is present, then fall back to ordinary parents and the helper's ID.
    private typealias ResponsiblePID = @convention(c) (pid_t) -> pid_t
    private static let responsiblePID: ResponsiblePID? = {
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid")
        else { return nil }
        return unsafeBitCast(symbol, to: ResponsiblePID.self)
    }()

    static func ancestors(of pid: pid_t, parent: pid_t? = nil) -> [pid_t] {
        var seen: Set<pid_t> = [pid]
        var result: [pid_t] = []
        // A parent that owns the app is better evidence than a responsible app (which
        // may simply be the terminal or launcher that started it).
        func follow(_ start: pid_t) {
            var next = start
            while next > 1, seen.insert(next).inserted {
                result.append(next)
                next = self.parent(of: next)
            }
        }
        follow(parent ?? self.parent(of: pid))
        follow(responsiblePID?(pid) ?? 0)
        return result
    }

    private static func parent(of pid: pid_t) -> pid_t {
        var info = proc_bsdshortinfo()
        let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { return 0 }
        return pid_t(info.pbsi_ppid)
    }
}

struct SoundAttribution {
    // WebKit's helpers share a bundle ID across Safari, Mail and third-party apps.
    // Use the XPC executable identity and the same owner resolution as the HAL monitor.
    static func scan() -> [String: [SoundClientAddress]] {
        let owners = Dictionary(uniqueKeysWithValues: NSWorkspace.shared.runningApplications.compactMap { app in
            guard !app.isTerminated, app.activationPolicy == .regular, let id = app.bundleIdentifier else { return nil as (pid_t, String)? }
            return (app.processIdentifier, id)
        })
        guard !owners.isEmpty else { return [:] }

        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [:] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 32)
        let actual = pids.withUnsafeMutableBufferPointer {
            proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.stride))
        }
        guard actual > 0 else { return [:] }

        var result: [String: [SoundClientAddress]] = [:]
        var name = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        for pid in pids.prefix(Int(actual)) where pid > 1 {
            guard proc_name(pid, &name, UInt32(name.count)) > 0 else { continue }
            let executable = String(cString: name)
            guard executable.hasPrefix("com.apple.WebKit") || executable.hasPrefix("WebKit"),
                  proc_pidpath(pid, &path, UInt32(path.count)) > 0 else { continue }
            let components = String(cString: path).split(separator: "/")
            guard let service = components.last(where: { $0.hasPrefix("com.apple.WebKit.") && $0.hasSuffix(".xpc") }),
                  let owner = SoundProcessAncestry.ancestors(of: pid).lazy.compactMap({ owners[$0] }).first
            else { continue }
            let bundleID = String(service.dropLast(4))
            result[owner, default: []].append(SoundClientAddress(pid: pid, bundleID: bundleID))
        }
        return result
    }
}
