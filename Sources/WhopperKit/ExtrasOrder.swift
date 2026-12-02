/// The order information and offers on the Mac's Extras page.
public struct ExtrasOrder: Sendable {
    public struct Offer: Equatable, Sendable {
        public let title: String
        public let detail: String
        public let item: BuyItem?
        public let button: String
    }

    public let deviceUsage: LicenseDeviceUsage?
    public let pass: LicensePass?

    public init(deviceUsage: LicenseDeviceUsage?, pass: LicensePass?) {
        self.deviceUsage = deviceUsage
        self.pass = pass
    }

    public static let upgradeButton = "Upgrade to The Combo"
    public static let comboDetail = "5 devices, Macs and TVs in any mix, and Picklsss (setups other people shared)."

    public var hasPicklsss: Bool { PicklsssLock.hasExtra(pass) }
    public var canUpgrade: Bool { deviceUsage?.tier == .single }

    public var deviceLine: String? {
        guard let deviceUsage else { return nil }
        return deviceUsage.tier == .single ? "\(deviceUsage.used) of \(deviceUsage.limit) used" : deviceUsage.countLine
    }

    public var picklsssOwnedDetail: String? {
        guard hasPicklsss else { return nil }
        return deviceUsage == nil ? "Setups other people shared, fitted to your gear" : "On your key. Take setups other people shared."
    }

    public var fullMessage: String? {
        guard let deviceUsage, deviceUsage.tier == .combo, deviceUsage.isFull else { return nil }
        return "This key is on \(deviceUsage.limit) devices. Remove one on your downloads page, then try again. Swapping is free and unlimited."
    }

    public var offers: [Offer] {
        switch deviceUsage?.tier {
        case .combo:
            return []
        case .single:
            var offers = [Offer(title: "More devices", detail: Self.comboDetail, item: .upgrade, button: Self.upgradeButton)]
            if !hasPicklsss {
                let price = PicklsssLock.price(tier: .single)
                offers.insert(Offer(title: "Picklsss", detail: "Take setups other people shared. \(price), paid once, for every device on your key. \(PicklsssLock.coverage)",
                                    item: .picklsss, button: "Get Picklsss · \(price)"), at: 0)
            }
            return offers
        case nil:
            var offers: [Offer] = []
            if pass?.mac == true && pass?.tv != true {
                offers.append(Offer(title: "Make it a combo", detail: "Add Whoprrr TV · $2, the difference to the Combo price", item: .combo, button: "Add"))
            }
            offers.append(Offer(title: "Frrries", detail: "4 more devices, Macs or TVs in any mix · $4", item: .frrries, button: "Add"))
            if !hasPicklsss {
                let price = PicklsssLock.price(tier: nil)
                offers.append(Offer(title: "Picklsss", detail: "Setups other people shared, fitted to your gear · \(price), paid once · free if a picklsss you share is accepted", item: .picklsss, button: "Add"))
            }
            offers.append(Offer(title: "Cookboook", detail: "Later: a curated edition, vetted setups matched to your gear automatically. Free if you bought Picklsss (setups other people shared) before it arrives.", item: nil, button: ""))
            return offers
        }
    }
}
