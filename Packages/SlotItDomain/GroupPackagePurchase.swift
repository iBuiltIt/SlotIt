import Foundation

public struct GroupPackage: Hashable, Codable, Sendable {
    public let duration: Int
    public let people: Int

    public init(duration: Int, people: Int) {
        self.duration = duration
        self.people = people
    }
}

public struct GroupPurchaseOffer: Equatable, Sendable {
    public let group: ClientGroup
    public let pricing: SessionPricing

    public init(group: ClientGroup, pricing: SessionPricing) {
        self.group = group
        self.pricing = pricing
    }

    public var plan: SessionPricing.Plan? {
        pricing.plans.first { $0.id == group.defaults.planID }
    }

    public func quote(_ package: GroupPackage, sessions: Int, date: String) -> GroupPackagePurchase? {
        guard let plan, package.people > 0, package.people <= pricing.maximumPeople,
              pricing.durations.contains(package.duration),
              let price = plan.price(duration: package.duration, people: package.people),
              let discount = pricing.discountBasisPoints(for: sessions)
        else { return nil }
        return GroupPackagePurchase(groupID: group.id, date: date, package: package, sessions: sessions,
                                    planID: plan.id, planName: plan.name, sessionPrice: price,
                                    discountBasisPoints: discount, taxBasisPoints: pricing.taxBasisPoints)
    }
}

public struct GroupPackagePurchase: Equatable, Codable, Sendable {
    public static let sessionCounts = 1...1_000_000

    public let groupID: UUID
    public let date: String
    public let package: GroupPackage
    public let sessions: Int
    public let planID: UUID
    public let planName: String
    public let sessionPrice: Int
    public let discountBasisPoints: Int
    public let taxBasisPoints: Int
    public let subtotal: Int
    public let discount: Int
    public let charge: Int
    public let includedTax: Int
    public let beforeTax: Int

    fileprivate init?(groupID: UUID, date: String, package: GroupPackage, sessions: Int, planID: UUID,
                       planName: String, sessionPrice: Int, discountBasisPoints: Int, taxBasisPoints: Int) {
        guard Self.sessionCounts.contains(sessions), (1...1440).contains(package.duration), package.people > 0,
              (0...1_000_000_000).contains(sessionPrice), (0...10_000).contains(discountBasisPoints),
              (0...10_000).contains(taxBasisPoints), !planName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return nil }
        self.groupID = groupID
        self.date = date
        self.package = package
        self.sessions = sessions
        self.planID = planID
        self.planName = planName
        self.sessionPrice = sessionPrice
        self.discountBasisPoints = discountBasisPoints
        self.taxBasisPoints = taxBasisPoints
        subtotal = sessionPrice * sessions
        discount = Self.roundedShare(of: subtotal, numerator: discountBasisPoints, denominator: 10_000)
        charge = subtotal - discount
        beforeTax = Self.roundedShare(of: charge, numerator: 10_000, denominator: 10_000 + taxBasisPoints)
        includedTax = charge - beforeTax
    }

    public var hasValidTerms: Bool {
        self == GroupPackagePurchase(groupID: groupID, date: date, package: package, sessions: sessions,
                                     planID: planID, planName: planName, sessionPrice: sessionPrice,
                                     discountBasisPoints: discountBasisPoints, taxBasisPoints: taxBasisPoints)
    }

    private static func roundedShare(of amount: Int, numerator: Int, denominator: Int) -> Int {
        // Divide before multiplying to keep the full range of allowed quotes in integer cents.
        let (whole, remainder) = amount.quotientAndRemainder(dividingBy: denominator)
        return whole * numerator + (remainder * numerator + denominator / 2) / denominator
    }
}

public struct GroupPurchaseRecord: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let purchase: GroupPackagePurchase
    public let recordedAt: Date

    public init(id: UUID, purchase: GroupPackagePurchase, recordedAt: Date = .distantPast) {
        self.id = id
        self.purchase = purchase
        self.recordedAt = recordedAt
    }
}
