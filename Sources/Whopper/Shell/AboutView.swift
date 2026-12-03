import SwiftUI
import WhopperKit
import AppKit

/// Version, how to report a problem, the privacy promise and who made what Whoprrr stands on.
struct AboutView: View {
    @State private var copied = false
    @State private var diagnostics: String?
    @ObservedObject private var updates = UpdateController.shared
    @ObservedObject private var license = LicenseController.shared

    /// "Activated on this Mac until 25 December 2026 · Mac 2 of 3". Never the key: the app does not keep it.
    private var activationLine: String {
        if license.skipped { return "Development build: the key check is skipped." }
        guard case .licensed(let p) = license.state else { return "This Mac is not activated." }
        let until = p.expires.formatted(date: .long, time: .omitted)
        let place = license.deviceCountLine.map { "  ·  \($0)" } ?? ""
        return "This Mac is activated. Its pass is good until \(until) and is refreshed by itself\(place)."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 16) {
                LogoMark(size: 84).shadow(color: Brand.violetDeep.opacity(0.35), radius: 8, y: 4)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 10) {
                        Wordmark(size: 34)
                        if AppInfo.isBeta { StatusChip(text: "Beta", tone: .warn) }
                    }
                    Text(AppInfo.tagline).font(Brand.body).foregroundStyle(.secondary)
                    Text(AppInfo.versionLine).font(Brand.caption).foregroundStyle(.secondary)
                }
            }

            if updates.isAvailable {
                BrandCard {
                    SectionLabel("Updates")
                    if let newer = updates.newerVersion {
                        HStack(spacing: 8) {
                            StatusChip(text: "Update available", tone: .warn)
                            Text("Whoprrr \(newer) is ready to install. You have \(AppInfo.shortVersionLine).").font(Brand.callout).fixedSize(horizontal: false, vertical: true)
                        }
                        Button("Install Whoprrr \(newer)") { updates.checkForUpdates() }.buttonStyle(.brand).disabled(!updates.canCheck)
                    } else {
                        switch updates.status {
                        case .unknown: Text("Check whether a newer version is available.").font(Brand.callout)
                        case .checking: Text("Checking for updates…").font(Brand.callout)
                        case .upToDate: StatusChip(text: "Up to date", tone: .good)
                        case .failed: StatusChip(text: "Couldn’t check for updates", tone: .warn)
                        case .available: Text("An update is available.").font(Brand.callout)
                        }
                        Button("Check for updates") { updates.checkForUpdates() }.buttonStyle(.brand).disabled(!updates.canCheck)
                    }
                }
            }

            BrandCard {
                SectionLabel("Beta")
                Text("Whoprrr is in public beta. It changes real things on your Mac: display brightness over DDC, key and mouse events, system audio. Please report anything odd, and keep Emergency off (⌃⌥⇧⌘⎋) in mind while you try the keys and mouse rules.")
                    .font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Button("Open issue form") { NSWorkspace.shared.open(AppInfo.issuesURL) }.buttonStyle(.brandOutlined)
                    Button("Review redacted diagnostics") { diagnostics = DiagnosticsReport.make() }.buttonStyle(.brandQuiet)
                    Button("Open data folder") { NSWorkspace.shared.open(Self.dataFolder) }.buttonStyle(.brandQuiet)
                }
                if copied {
                    Text("Redacted diagnostics copied.").font(Brand.caption).accessibilityAddTraits(.updatesFrequently)
                }
                Text("Diagnostics include versions, permission states and counts. You can read the report before copying it.")
                    .font(Brand.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            BrandCard {
                if let status = license.trialStatus {
                    SectionLabel("Free trial")
                    Text("Free trial until \(TrialWords.date(status))").font(Brand.headline)
                    Text(Calendar.current.isDate(status.endsAt, inSameDayAs: status.now) ? TrialWords.today(status) : "\(TrialWords.count(status)) left")
                        .font(Brand.callout).foregroundStyle(status.badge == nil ? Color.secondary : Brand.accentText)
                    Text("This Mac: \(Host.current().localizedName ?? "Mac")")
                        .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    TrialBuyButtons(license: license)
                } else {
                    SectionLabel("Activation")
                    Text(activationLine).font(Brand.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                if let id = license.trialID { TrialIDView(id: id) }
            }

            BrandCard {
                SectionLabel("Privacy")
                if license.isTrial {
                    Text("When you start a free trial, Whoprrr tells our server that a trial started on this Mac. It sends a scrambled device ID, the Mac model and the app version. No name, no email, no device name.")
                        .font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                Text("Everything stays on this Mac. Whoprrr has no account and no analytics. It talks to whoprrr.app for: a daily check for a newer version, which you can turn off in Features; activation, which sends your key once and then quietly refreshes this Mac’s pass about once a week; a fit report, sent only if you press Send; and, only if you use shared setups, the calls below. Clipboard history, rules, recipes and presets are plain files in the data folder; audio is processed live and never recorded. Otherwise it opens a web page only when you press a button.")
                    .font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("Shared setups (Picklsss). Browsing the shelf sends only the words you search for, never your gear: setups are ranked for your gear here on this Mac. Opening one sends your pass and which one. Taking one sends that you took it and your answer to “Count what you keep?”; if you said yes, 7 days later one yes or no goes back (still among your recipes, and used on at least 3 days), nothing else. A shared setup holds Whoprrr’s own settings and model names only: never a serial number, a device name you gave, text your rules type, clipboard contents, web addresses or file paths. If you share, your handle, keeps and kitchen time are public, and once a day this Mac’s check also tells the shelf you were here under your handle. Nobody else’s Mac makes that call.")
                    .font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                SectionLabel("Acknowledgments")
                ForEach(Acknowledgment.Kind.allCases, id: \.rawValue) { kind in
                    let items = Acknowledgments.all.filter { $0.kind == kind }
                    if !items.isEmpty {
                        Text(kind.rawValue).font(Brand.display(14, .semibold)).padding(.top, 4)
                        ForEach(items) { a in
                            BrandCard {
                                HStack(alignment: .firstTextBaseline) {
                                    Button(a.name) { if let u = URL(string: a.url) { NSWorkspace.shared.open(u) } }.buttonStyle(.link).font(Brand.display(14.5, .semibold))
                                    Spacer()
                                    Text(a.license).font(Brand.caption).foregroundStyle(.secondary)
                                }
                                Text(a.what).font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                }
            }

            Text("\(AppInfo.name) is released under the \(AppInfo.licenseName). It is not affiliated with or endorsed by Apple, Samsung, Logitech, RØDE or any other company named here; all names are trademarks of their owners. Full notices: ACKNOWLEDGMENTS.md and THIRD_PARTY_LICENSES.md in the project.")
                .font(Brand.caption2).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        .sheet(isPresented: Binding(get: { diagnostics != nil }, set: { if !$0 { diagnostics = nil } })) {
            if let diagnostics {
                VStack(alignment: .leading, spacing: 12) {
                    PanelHeader("Review redacted diagnostics", symbol: "doc.text")
                    ScrollView {
                        Text(diagnostics).font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 280)
                    HStack {
                        Spacer()
                        Button("Cancel") { self.diagnostics = nil }.buttonStyle(.brandPlain).keyboardShortcut(.cancelAction)
                        Button("Copy report") {
                            copied = DiagnosticsReport.copy(diagnostics)
                            if copied { self.diagnostics = nil }
                        }.buttonStyle(.brand)
                    }
                }.padding(22).frame(width: 475)
            }
        }
        .onAppear { updates.lookQuietly() }
    }

    static var dataFolder: URL {
        JSONStore<Bool>.directory()
    }
}

