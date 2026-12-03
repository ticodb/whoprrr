import AppKit
import SwiftUI
import WhopperKit

enum TrialWords {
    static let offline = "Connect to the internet to start your free trial"
    static let keyNote = "One key covers the devices on your order. Whoprrr needs a connection to activate."
    static let pausePanel = "Whoprrr is paused. Your free trial has ended."
    static let micDeferred = "Your free trial has ended. Whoprrr pauses as soon as your microphone is free."
    static let retry = "Whoprrr couldn’t start your free trial right now. Try again in a few minutes."

    static func date(_ status: TrialStatus) -> String {
        status.endsAt.formatted(.dateTime.day().month(.abbreviated).year())
    }

    static func time(_ status: TrialStatus) -> String {
        status.endsAt.formatted(.dateTime.hour().minute())
    }

    static func today(_ status: TrialStatus) -> String {
        "Your free trial ends today at \(time(status))"
    }

    static func count(_ status: TrialStatus) -> String {
        "\(status.daysLeft) \(status.daysLeft == 1 ? "day" : "days")"
    }

    static func panel(_ status: TrialStatus) -> String {
        if status.secondsLeft <= 3600 { return "Free trial pauses at \(time(status))" }
        if Calendar.current.isDate(status.endsAt, inSameDayAs: status.now) { return today(status) }
        if status.daysLeft <= 3 { return "\(count(status)) left in your free trial" }
        return "Free trial · \(count(status)) left"
    }
}

struct TrialIDView: View {
    let id: String
    var alignment: HorizontalAlignment = .leading

    var body: some View {
        VStack(alignment: alignment, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Trial ID").font(Brand.caption)
                Text(id).font(Brand.caption.monospaced().weight(.semibold))
                Button("Copy") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(id, forType: .string)
                }
                .buttonStyle(.brandText)
                .accessibilityLabel("Copy Trial ID")
            }
            Text("Tell us this ID if you write to us.")
                .font(Brand.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct TrialEntryView: View {
    @ObservedObject var license: LicenseController

    var body: some View {
        switch license.state {
        case .trialChecking:
            status("Connecting")
            keyButton
        case .trialOffer(let retry):
            welcome(retry: retry)
        case .trialWaiting(let retry):
            offline(retry: retry)
        case .trialEnded:
            paused
        default:
            EmptyView()
        }
    }

    private func title(_ value: String) -> some View {
        Text(value).font(Brand.display(26, .semibold)).multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func bodyText(_ value: String) -> some View {
        Text(value).font(Brand.body).foregroundStyle(.secondary)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }

    private func detail(_ value: String) -> some View {
        Text(value).font(Brand.caption).foregroundStyle(.secondary)
            .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
    }

    private var keyButton: some View {
        Button("I have a key") { license.chooseKeyEntry() }.buttonStyle(.brandPlain)
    }

    private func status(_ message: String) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(message).font(Brand.callout)
        }
    }

    private func welcome(retry: Bool) -> some View {
        Group {
            title("Welcome to Whoprrr")
            bodyText("Try everything free for 14 days. No account, no card.")
            VStack(alignment: .leading, spacing: 9) {
                step(1, "Today", "Everything is on, Picklsss included.")
                step(2, "In the last 3 days", "A small reminder in the menu bar panel.")
                step(3, "Day 15", "Whoprrr pauses and keeps your settings. Buy once to carry on.")
            }
            if license.trialBusy { status("Connecting") }
            else if retry { detail(TrialWords.retry) }
            HStack {
                if retry {
                    Button("Try again") { Task { await license.retryTrial() } }.buttonStyle(.brand)
                        .disabled(license.trialBusy)
                } else {
                    Button("Start free trial") { Task { await license.startTrial() } }.buttonStyle(.brand)
                        .disabled(license.trialBusy)
                }
                keyButton
            }
            detail("Starting the trial tells our server that a trial began on this device. It sends a scrambled device ID, the Mac model and the app version. No name, no email.")
        }
    }

    private func step(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text("\(number)").font(Brand.caption.weight(.semibold)).foregroundStyle(Brand.accentText)
                .frame(width: 23, height: 23).background(Brand.violet.opacity(0.16), in: Circle())
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(Brand.headline)
                Text(detail).font(Brand.caption).foregroundStyle(.secondary)
            }
        }
    }

    private func offline(retry: Bool) -> some View {
        Group {
            title(TrialWords.offline)
            bodyText("Whoprrr needs a connection once, to start your 14 free days. No account, no card.")
            if license.trialBusy { status("Connecting") }
            else if retry { detail("Still no connection. Check your Wi-Fi, then try again.") }
            HStack {
                Button("Try again") { Task { await license.retryTrial() } }.buttonStyle(.brand)
                    .disabled(license.trialBusy)
                keyButton
            }
        }
    }

    private var paused: some View {
        Group {
            title("Your free trial has ended")
                .onAppear { Task { await license.checkPausedTrial() } }
            bodyText("Whoprrr is paused. Your settings and recipes are saved. Everything comes back the moment you buy.")
            if license.busy { status("Activating this Mac") }
            if let notice = license.notice { detail(notice) }
            if let notice = license.trialRestartNotice { detail(notice) }
            if license.canRestartTrial {
                Button("Start free trial") { Task { await license.startTrial() } }.buttonStyle(.brand)
                    .disabled(license.trialBusy || license.busy)
            }
            HStack {
                Button("Buy for this Mac · $10") { license.buyTrial() }
                    .buttonStyle(license.canRestartTrial ? .brandQuiet : .brand)
                Button("Get The Combo · $21") { license.buyTrial(combo: true) }.buttonStyle(.brandQuiet)
                keyButton
            }.disabled(license.busy)
            VStack(spacing: 6) {
                detail("Pay once. No subscription.")
                detail(TrialWords.keyNote)
                if license.trialWaitingForMic { detail(TrialWords.micDeferred) }
                detail("If an app still uses Whoprrr Mic, pick your own microphone in that app.")
            }
            if let id = license.trialID { TrialIDView(id: id, alignment: .center) }
        }
    }
}

struct TrialBuyButtons: View {
    @ObservedObject var license: LicenseController

    var body: some View {
        HStack {
            Button("Buy Whoprrr · $10") { license.buyTrial() }.buttonStyle(.brand)
            Button("I have a key") { license.showKeyEntry() }.buttonStyle(.brandPlain)
        }
    }
}

struct TrialReminderCard: View {
    @ObservedObject var license: LicenseController
    var status: TrialStatus

    var body: some View {
        BrandCard {
            Text(heading).font(Brand.headline)
            Text("Buy once and keep everything you set up. Your settings and recipes are saved either way.")
                .font(Brand.callout).foregroundStyle(.secondary)
            HStack {
                Button("Buy Whoprrr · $10") { license.buyTrial() }.buttonStyle(.brand)
                Button("Not now") { license.dismissTrialReminder() }.buttonStyle(.brandPlain)
            }
        }
    }

    private var heading: String {
        if Calendar.current.isDate(status.endsAt, inSameDayAs: status.now) { return TrialWords.today(status) }
        if let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: status.now),
           Calendar.current.isDate(status.endsAt, inSameDayAs: tomorrow) { return "Your free trial ends tomorrow" }
        return "Your free trial ends in \(TrialWords.count(status))"
    }
}
