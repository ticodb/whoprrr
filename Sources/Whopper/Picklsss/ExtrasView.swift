import SwiftUI
import WhopperKit

/// What this Mac's order includes, what can be added, how many devices are in use, and the one privacy switch of the shelf.
/// Every menu name sits beside its plain meaning. Buying always opens the buyer's page in the browser: the app never handles cards.
struct ExtrasView: View {
    @ObservedObject private var c = PicklsssController.shared
    @ObservedObject private var license = LicenseController.shared
    @State private var key = ""
    @State private var enteringKey = false

    private var pass: LicensePass? { license.currentPass }
    private var order: ExtrasOrder { ExtrasOrder(deviceUsage: license.deviceUsage, pass: pass) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PanelHeader("Extras", symbol: "plus.rectangle.on.rectangle", subtitle: "Your order and what can be added to it")
            if let status = license.trialStatus {
                trialOrder(status)
            } else {
                paidOrder
            }
            SectionLabel("Count what you keep").padding(.top, 4)
            BrandCard {
                Toggle(isOn: Binding(get: { c.countChoice == .yes }, set: { c.setCount($0 ? .yes : .no) })) {
                    Text("Tell the shelf, 7 days after I take a picklsss, whether I kept it").font(Brand.headline)
                }.toggleStyle(.switch)
                Text(c.countChoice == .unasked ? "Not asked yet. You are asked once, the first time you take a picklsss. Taking works the same either way." : "Your answer is private. Taking works the same either way.")
                    .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Text("Cooks earn their rank from people who keep their picklsss. When this is on, Whoprrr works out on this Mac whether you kept one, and sends the shelf one yes or no with a take code: never your settings, your gear or anything else. A picklsss counts as kept when, on day 7, it is still among your recipes and was the active recipe on at least 3 different days.")
                    .font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task { await c.refreshMine() }
        .onAppear { c.refreshPagePass(forExtras: true) }
    }

    @ViewBuilder private var paidOrder: some View {
        if order.canUpgrade || (order.deviceUsage == nil && !order.hasPicklsss) { alreadyPaid }
        if c.awaitingPurchase && (order.canUpgrade || !order.hasPicklsss) { waiting }
        BuyLinkProblem()
        if c.checkStatus == .found {
            HStack(spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text(order.deviceUsage?.tier == .combo ? "Your key now covers up to 5 devices and includes shared setups." : "Found your order. Picklsss (setups other people shared) is on your key.")
                    .font(Brand.subheadline)
                Spacer(minLength: 0)
            }
                .padding(12).background(Color.green.opacity(0.1), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
        if order.deviceUsage != nil { devices }
        SectionLabel("Yours")
        GroupedCard(items: owned, id: \.0) { item in
            GroupedRow(title: item.0, detail: item.1) {
                StatusChip(text: "Yours", tone: .good).fixedSize()
            }
        }
        if !order.offers.isEmpty {
            SectionLabel("Add to your order").padding(.top, 4)
            GroupedCard(items: order.offers, id: \.title) { offer in
                GroupedRow(title: offer.title, detail: offer.detail) {
                    if let item = offer.item {
                        Button(offer.button) { Task { await c.openBuyPage(item) } }
                            .buttonStyle(.brandOutlined).disabled(c.makingLink || license.busy)
                            .accessibilityLabel(offer.button == "Add" ? "Add \(offer.title)" : offer.button)
                    } else {
                        StatusChip(text: "Not yet", tone: .neutral).fixedSize()
                    }
                }
            }
        }
        if order.deviceUsage == nil { devices }
    }

    private func trialOrder(_ status: TrialStatus) -> some View {
        Group {
            SectionLabel("Yours")
            BrandCard {
                GroupedRow(title: "Free trial", detail: Calendar.current.isDate(status.endsAt, inSameDayAs: status.now)
                           ? TrialWords.today(status) : "\(TrialWords.count(status)) left, until \(TrialWords.date(status))") {
                    StatusChip(text: Calendar.current.isDate(status.endsAt, inSameDayAs: status.now) ? "Ends today" : TrialWords.count(status),
                               tone: status.badge == nil ? .neutral : .warn)
                }
            }
            SectionLabel("Add to your order")
            BrandCard {
                GroupedRow(title: "Picklsss", detail: "Included during your free trial. Taking and sharing both work.") {
                    StatusChip(text: "Included", tone: .good)
                }
            }
            SectionLabel("Devices")
            BrandCard {
                GroupedRow(title: Host.current().localizedName ?? "Mac", detail: "This Mac · on the free trial") {
                    EmptyView()
                }
                TrialBuyButtons(license: license)
            }
        }
    }

    // MARK: What is owned, what can be added

    private var owned: [(String, String)] {
        var out: [(String, String)] = []
        let place = license.legacyMacPlace.map { "This Mac is \($0)" }
        if order.deviceUsage?.tier == .combo { out.append(("The Combo", ExtrasOrder.comboDetail)) }
        else if order.deviceUsage?.tier == .single { out.append(("Single device", "Whoprrr for Mac")) }
        else if pass?.mac == true && pass?.tv == true { out.append(("The Combo", "Whoprrr for Mac and Whoprrr TV together" + (place.map { " · \($0)" } ?? ""))) }
        else if pass?.mac == true { out.append(("Whoprrr for Mac", place ?? "Activated on this Mac")) }
        else if license.skipped { out.append(("Development build", "The key check is skipped")) }
        out.append(("Free refills", "Every update, at no cost"))
        if let detail = order.picklsssOwnedDetail { out.append(("Picklsss", detail)) }
        return out
    }

    @ViewBuilder private var devices: some View {
        SectionLabel("Devices").padding(.top, 4)
        BrandCard {
            GroupedRow(title: "This Mac", detail: deviceLine) {
                if pass?.mac == true {
                    StatusChip(text: "Connected", tone: .good).fixedSize()
                }
            }
            if let message = order.fullMessage {
                Text(message).font(Brand.subheadline).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            if pass?.tv == true {
                Divider()
                GroupedRow(title: "Whoprrr TV", detail: "") {
                    Button("Connect") { Shared.presentSheet { AddTVView() } }
                        .buttonStyle(.brand).accessibilityLabel("Connect Whoprrr TV")
                }
            }
            Divider()
            HStack(spacing: 8) {
                Button("Manage devices") { c.openPersonalPage(forPurchase: false) }.buttonStyle(.brandQuiet)
                Button("I have a key") { enteringKey.toggle() }.buttonStyle(.brandQuiet)
            }
            if enteringKey { keyEntry }
        }
    }

    private var deviceLine: String {
        if let count = order.deviceLine {
            return [count, Host.current().localizedName].compactMap { $0 }.joined(separator: " · ")
        }
        if let place = license.legacyMacPlace { return "This Mac is \(place) on your order. Removing a device you no longer use frees its place at once; that is done on your page in the browser." }
        return license.skipped ? "Development build: no key is used." : "Your order allows up to 3 devices. Removing one you no longer use is done on your page in the browser."
    }

    // MARK: Paid, but not unlocked yet

    private var waiting: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Finish in your browser").font(Brand.display(15, .semibold))
            Text("whoprrr.app opened in your browser. Pay there, and Whoprrr checks your order when you come back.").font(Brand.subheadline).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button("Open it again") { Task { await c.openBuyPage() } }.buttonStyle(.brandQuiet).disabled(c.makingLink)
                Button("Cancel") { c.stopWaiting() }.buttonStyle(.brandPlain)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(Brand.violet.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Brand.violetBright.opacity(0.4)))
    }

    private var alreadyPaid: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Text("Already paid?").font(Brand.subheadline)
                Button(c.checkStatus == .checking ? "Checking" : "Check for updates") { Task { await c.checkNow() } }.buttonStyle(.brandOutlined).disabled(c.checkStatus == .checking)
            }
            switch c.checkStatus {
            case .notYet: Text(PurchaseWords.notYet).font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            default: Text("Whoprrr asks for a fresh pass when you press this, and by itself when you come back from paying. Nothing to restart.").font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var keyEntry: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Your key is in your receipt email. Entering a key from another order activates this Mac on that order too.").font(Brand.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                TextField("WHOP-XXXX-XXXX-XXXX-XXXX", text: $key).textFieldStyle(.roundedBorder).font(.system(size: 14, design: .monospaced)).frame(maxWidth: 300).onSubmit(activate).accessibilityLabel("Your key")
                Button("Use this key", action: activate).buttonStyle(.brandOutlined).disabled(key.trimmingCharacters(in: .whitespaces).isEmpty || license.busy)
            }
            if let n = license.notice { Text(n).font(Brand.caption).foregroundStyle(Brand.accentText).fixedSize(horizontal: false, vertical: true) }
        }
    }

    private func activate() { Task { await license.activate(key: key); if license.state.isLicensed, license.notice == nil { key = ""; enteringKey = false } } }
}
