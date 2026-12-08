import Foundation

public enum AttendanceError: Error, Equatable {
    case invalidEntry
    case appointmentNotEligible
    case noShowBeforeStart
    case outcomeChanged
    case outcomeNeedsReview
    case attendeesNeedReview
    case refundExceedsAvailable
    case billingTermsNeedReview
}

public enum AttendanceKind: String, Codable, Sendable {
    case attended, noShow, onTimeCancellation, lateCancellation, professionalCancellation

    public var isCancellation: Bool {
        self == .onTimeCancellation || self == .lateCancellation || self == .professionalCancellation
    }

    public static func earliestCheckIn(for time: AppointmentTime) -> Date {
        time.start.addingTimeInterval(-15 * 60)
    }

    public func canRecord(for time: AppointmentTime, at date: Date) -> Bool {
        switch self {
        case .attended: date >= Self.earliestCheckIn(for: time)
        case .noShow: date >= time.start
        case .onTimeCancellation, .lateCancellation, .professionalCancellation: false
        }
    }
}

public enum GuestUsage: Int, Codable, Sendable {
    case none = 0, quarter = 1, half = 2, one = 4
}

public struct GuestTerms: Equatable, Codable, Sendable {
    public let price: Int?
    public let usage: GuestUsage?

    public init(price: Int? = nil, usage: GuestUsage? = nil) {
        self.price = price
        self.usage = usage
    }

    public func over(_ fallback: GuestTerms) -> GuestTerms {
        GuestTerms(price: price ?? fallback.price, usage: usage ?? fallback.usage)
    }
}

public struct PracticeBilling: Equatable, Codable, Sendable {
    public static let currency = "CAD"
    public let visitRate: Int
    public let guest: GuestTerms
    public let allowsLateCancellationCharge: Bool
    public let allowsNoShowCharge: Bool
    private let paymentsDisabled: Bool?

    public var tracksPayments: Bool { paymentsDisabled != true }

    public init(visitRate: Int = 0, guest: GuestTerms = GuestTerms(),
                allowsLateCancellationCharge: Bool = false, allowsNoShowCharge: Bool = false,
                tracksPayments: Bool = true) {
        self.visitRate = visitRate
        self.guest = guest
        self.allowsLateCancellationCharge = allowsLateCancellationCharge
        self.allowsNoShowCharge = allowsNoShowCharge
        paymentsDisabled = tracksPayments ? nil : true
    }

    public func permitsCharge(for kind: AttendanceKind) -> Bool {
        tracksPayments && ((kind == .lateCancellation && allowsLateCancellationCharge) ||
                           (kind == .noShow && allowsNoShowCharge))
    }
}

public struct ClientBilling: Equatable, Codable, Sendable {
    public let visitRate: Int?
    public let guest: GuestTerms

    public init(visitRate: Int? = nil, guest: GuestTerms = GuestTerms()) {
        self.visitRate = visitRate
        self.guest = guest
    }
}

public struct VisitGuest: Equatable, Codable, Sendable {
    public let attending: Bool
    public let terms: GuestTerms

    public init(attending: Bool, terms: GuestTerms = GuestTerms()) {
        self.attending = attending
        self.terms = terms
    }
}

public struct AttendanceInput: Equatable, Sendable {
    public let kind: AttendanceKind
    public let actual: AppointmentTime?
    public let reportedCancellation: Date?
    public let chargeMissedVisit: Bool

    public init(_ kind: AttendanceKind, actual: AppointmentTime? = nil,
                reportedCancellation: Date? = nil, chargeMissedVisit: Bool = false) {
        self.kind = kind
        self.actual = actual
        self.reportedCancellation = reportedCancellation
        self.chargeMissedVisit = chargeMissedVisit
    }
}

public enum SoloPackagePayment: Equatable, Codable, Sendable {
    case prepaid(UUID)
    case needsPayment

    public var purchaseID: UUID? {
        if case .prepaid(let id) = self { return id }
        return nil
    }
}

public struct AttendanceDecision: Equatable, Codable, Sendable {
    public let kind: AttendanceKind
    public let scheduled: AppointmentTime
    public let actual: AppointmentTime?
    public let reportedCancellation: Date?
    public let regularValue: Int
    public let guestValue: Int
    public let guestUsage: GuestUsage
    public let chargedMissedVisit: Bool
    public let policyRevision: UUID?
    public let packagePayment: SoloPackagePayment?
    public let requiredPeople: Int?
    public let noCharge: Bool?

    init(releasingPrepaid previous: Self) {
        kind = previous.kind
        scheduled = previous.scheduled
        actual = previous.actual
        reportedCancellation = previous.reportedCancellation
        regularValue = previous.regularValue
        guestValue = previous.guestValue
        guestUsage = previous.guestUsage
        chargedMissedVisit = previous.chargedMissedVisit
        policyRevision = previous.policyRevision
        packagePayment = .needsPayment
        requiredPeople = previous.requiredPeople
        noCharge = previous.noCharge
    }

    public var visitDate: String { (actual ?? scheduled).civilDate }
    public var quarterUnits: Int {
        if noCharge == true { return 0 }
        if packagePayment == .needsPayment { return 0 }
        if packagePayment != nil { return 4 }
        if kind == .attended { return 4 + guestUsage.rawValue }
        return chargedMissedVisit ? 4 : 0
    }
    public var legacyQuarterUnits: Int { packagePayment == nil ? quarterUnits : 0 }

    public var value: Int {
        if noCharge == true { return 0 }
        if kind == .attended { return regularValue + guestValue }
        return chargedMissedVisit ? regularValue : 0
    }

    public init(input: AttendanceInput, scheduled: AppointmentTime, regularValue: Int, guestValue: Int,
                guestUsage: GuestUsage, policyRevision: UUID?, packagePayment: SoloPackagePayment? = nil,
                requiredPeople: Int? = nil, noCharge: Bool = false) {
        kind = input.kind
        actual = input.actual
        reportedCancellation = input.reportedCancellation
        chargedMissedVisit = input.chargeMissedVisit
        self.scheduled = scheduled
        self.regularValue = regularValue
        self.guestValue = guestValue
        self.guestUsage = guestUsage
        self.policyRevision = policyRevision
        self.packagePayment = packagePayment
        self.requiredPeople = requiredPeople
        self.noCharge = noCharge ? true : nil
    }
}

extension AppointmentTime: Codable {
    private enum CodingKeys: String, CodingKey {
        case civilDate, minuteOfDay, zone, duration
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(civilDate: values.decode(String.self, forKey: .civilDate),
                      minuteOfDay: values.decode(Int.self, forKey: .minuteOfDay),
                      zone: values.decode(TimeZone.self, forKey: .zone),
                      duration: values.decode(Int.self, forKey: .duration))
    }

    public func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(civilDate, forKey: .civilDate)
        try values.encode(minuteOfDay, forKey: .minuteOfDay)
        try values.encode(zone, forKey: .zone)
        try values.encode(duration, forKey: .duration)
    }
}

public struct OutcomeOperation: Equatable, Codable, Sendable {
    public let appointmentID: UUID
    public let decision: AttendanceDecision?
    public let predecessors: Set<UUID>
    public let note: String?
    public let chosenOperationID: UUID?
    /// The account credit and settled refunds visible when this legacy debit was recorded.
    public let refundContext: RefundContext?
    public let personalTransferSettlementID: UUID?
    package let directPrepaidSettlementID: UUID?
    package let ordinaryDirectPrepaidRelease: Bool?
    public let observedBookingHeads: Set<UUID>?
    // The local Clear has separate required portable coverage. This current
    // format is deliberately ineligible for ordinary ledger replay.
    package let reviewedMoveClear: ReviewedMoveClear?
    // Ordinary paid moves carry the complete comparison in the outcome record.
    package let reviewedPaidMove: ReviewedPaidMove?
    package let terminalClearChoice: TerminalClearChoice?
    package let groupAssignmentReuse: GroupAssignmentReuse?

    package struct GroupAssignmentReuse: Equatable, Codable, Sendable {
        package let choiceID: UUID
        package let clearID: UUID

        package init(choiceID: UUID, clearID: UUID) {
            self.choiceID = choiceID
            self.clearID = clearID
        }

        package var dependencies: Set<UUID> { [choiceID, clearID] }
    }

    package struct TerminalClearChoice: Equatable, Codable, Sendable {
        package let clearIDs: [UUID]
        package let comparison: ReviewedMoveClear

        package init(clearIDs: Set<UUID>, comparison: ReviewedMoveClear) {
            self.clearIDs = clearIDs.sorted { $0.uuidString < $1.uuidString }
            self.comparison = comparison
        }
    }

    package struct ReviewedPaidMove: Equatable, Codable, Sendable {
        package let keepsAttendance: Bool
        package let comparison: ReviewedMoveClear

        package init(keepsAttendance: Bool, comparison: ReviewedMoveClear) {
            self.keepsAttendance = keepsAttendance
            self.comparison = comparison
        }
    }

    package struct ReviewedMoveClear: Equatable, Codable, Sendable {
        package let bookingHeads: [UUID]
        package let bookingTime: AppointmentTime
        package let competingMoveIDs: [UUID]

        package init(bookingHeads: Set<UUID>, bookingTime: AppointmentTime, competingMoveIDs: Set<UUID>) {
            self.bookingHeads = bookingHeads.sorted { $0.uuidString < $1.uuidString }
            self.bookingTime = bookingTime
            self.competingMoveIDs = competingMoveIDs.sorted { $0.uuidString < $1.uuidString }
        }
    }

    public struct RefundContext: Equatable, Codable, Sendable {
        public let purchases: Set<UUID>
        public let appliedRefunds: Set<UUID>

        public init(purchases: Set<UUID>, appliedRefunds: Set<UUID>) {
            self.purchases = purchases
            self.appliedRefunds = appliedRefunds
        }
    }

    public var debitKey: String? { decision.map { "appt:\(appointmentID.uuidString):reason:\($0.kind.rawValue)" } }

    public init(appointmentID: UUID, decision: AttendanceDecision?, predecessors: Set<UUID> = [],
                note: String? = nil, chosenOperationID: UUID? = nil, refundContext: RefundContext? = nil,
                personalTransferSettlementID: UUID? = nil, observedBookingHeads: Set<UUID>? = nil) {
        self.init(appointmentID: appointmentID, decision: decision, predecessors: predecessors, note: note,
                  chosenOperationID: chosenOperationID, refundContext: refundContext,
                  personalTransferSettlementID: personalTransferSettlementID, observedBookingHeads: observedBookingHeads,
                  reviewedMoveClear: nil)
    }

    package init(appointmentID: UUID, decision: AttendanceDecision?, predecessors: Set<UUID>,
                 note: String?, chosenOperationID: UUID? = nil, refundContext: RefundContext? = nil,
                 personalTransferSettlementID: UUID? = nil, observedBookingHeads: Set<UUID>? = nil,
                 reviewedMoveClear: ReviewedMoveClear?, directPrepaidSettlementID: UUID? = nil,
                 reviewedPaidMove: ReviewedPaidMove? = nil, ordinaryDirectPrepaidRelease: Bool? = nil,
                 terminalClearChoice: TerminalClearChoice? = nil, groupAssignmentReuse: GroupAssignmentReuse? = nil) {
        self.appointmentID = appointmentID
        self.decision = decision
        self.predecessors = predecessors
        self.note = note
        self.refundContext = refundContext
        self.chosenOperationID = chosenOperationID
        self.personalTransferSettlementID = personalTransferSettlementID
        self.directPrepaidSettlementID = directPrepaidSettlementID
        self.ordinaryDirectPrepaidRelease = ordinaryDirectPrepaidRelease
        self.observedBookingHeads = observedBookingHeads
        self.reviewedMoveClear = reviewedMoveClear
        self.reviewedPaidMove = reviewedPaidMove
        self.terminalClearChoice = terminalClearChoice
        self.groupAssignmentReuse = groupAssignmentReuse
    }
}

public struct SessionPurchase: Equatable, Codable, Sendable {
    public let date: String
    public let sessions: Int
    public let amount: Int
    public let listedRate: Int?
    public let note: String?

    public var currency: String { PracticeBilling.currency }

    public init(date: String, sessions: Int, amount: Int, listedRate: Int? = nil, note: String? = nil) {
        self.date = date
        self.sessions = sessions
        self.amount = amount
        self.listedRate = listedRate
        self.note = note
    }
}

public struct SessionRefund: Equatable, Codable, Sendable {
    public struct Funding: Equatable, Codable, Sendable {
        public let purchases: Set<UUID>
        public let charges: Set<UUID>

        public init(purchases: Set<UUID>, charges: Set<UUID>) {
            self.purchases = purchases
            self.charges = charges
        }
    }

    public let funding: Funding?
    /// Attendance revisions that returned previously used sessions to this account.
    public let creditReleases: Set<UUID>?
    public let purchaseID: UUID
    public let date: String
    public let sessions: Int
    public let amount: Int
    public let predecessors: Set<UUID>
    public let note: String?

    public init(purchaseID: UUID, date: String, sessions: Int, amount: Int,
                predecessors: Set<UUID> = [], note: String? = nil, funding: Funding? = nil,
                creditReleases: Set<UUID>? = nil) {
        self.creditReleases = creditReleases
        self.funding = funding
        self.purchaseID = purchaseID
        self.date = date
        self.sessions = sessions
        self.amount = amount
        self.predecessors = predecessors
        self.note = note
    }
}

public struct RefundResolution: Equatable, Codable, Sendable {
    public let purchaseID: UUID
    public let predecessors: Set<UUID>
    public let keeping: Set<UUID>
    /// Includes zero-debit attendance corrections that freed credit for the owner's choice.
    public let funding: Funding?

    public struct Funding: Equatable, Codable, Sendable {
        public let credit: SessionRefund.Funding
        public let outcomes: Set<UUID>

        public init(credit: SessionRefund.Funding, outcomes: Set<UUID>) {
            self.credit = credit
            self.outcomes = outcomes
        }
    }

    public init(purchaseID: UUID, predecessors: Set<UUID>, keeping: Set<UUID>, funding: Funding? = nil) {
        self.funding = funding
        self.purchaseID = purchaseID
        self.predecessors = predecessors
        self.keeping = keeping
    }
}

public enum BillingChange: Equatable, Codable, Sendable {
    case practice(PracticeBilling)
    case sessionPricing(SessionPricing)
    case client(ClientBilling)
    case visit(appointmentID: UUID, VisitGuest)
}

public struct BillingRevision: Equatable, Codable, Sendable {
    public let change: BillingChange
    public let predecessors: Set<UUID>
    public let pricingSelection: SessionPricingFieldSelection?
    public let policySelection: BillingPolicySelection?

    public init(change: BillingChange, predecessors: Set<UUID> = [], pricingSelection: SessionPricingFieldSelection? = nil,
                policySelection: BillingPolicySelection? = nil) {
        self.change = change
        self.predecessors = predecessors
        self.pricingSelection = pricingSelection
        self.policySelection = policySelection
    }
}

public struct LedgerEntry: Identifiable, Equatable, Codable, Sendable {
    public enum Fact: Equatable, Codable, Sendable {
        case billing(BillingRevision)
        case outcome(OutcomeOperation)
        case purchase(SessionPurchase)
        case groupPurchase(GroupPackagePurchase)
        case reviseGroupPurchase(GroupPurchaseRevision)
        case packageCreditMove(PackageCreditMove)
        case groupAttendance(GroupAttendanceOperation)
        case refund(SessionRefund)
        case resolveRefunds(RefundResolution)
        case settlePersonalTransfer(PersonalTransferSettlement)
        case settleDirectPrepaid(DirectPrepaidSettlement)
        case resolveGroupCreditAssignment(GroupCreditAssignmentDecision)
        case settleGroupAssignmentReuse(GroupAssignmentReuseSettlement)
    }

    public let id: UUID
    public let clientID: UUID?
    public let recordedAt: Date
    public let fact: Fact
    public let paymentApplicationID: UUID?

    public init(id: UUID = UUID(), clientID: UUID?, recordedAt: Date, fact: Fact, paymentApplicationID: UUID? = nil) {
        self.id = id
        self.clientID = clientID
        self.recordedAt = recordedAt
        self.fact = fact
        self.paymentApplicationID = paymentApplicationID
    }

    package func matchesPaymentApplication(_ entry: LedgerEntry) -> Bool {
        guard paymentApplicationID == entry.id, recordedAt == entry.recordedAt, entry.clientID == nil,
              case .groupPurchase(let purchase) = fact, case .groupAttendance(let operation) = entry.fact,
              operation.dropInPaymentResolution == .purchase, let decision = operation.decision
        else { return false }
        return decision.purchaseID == id && decision.payerID == clientID &&
            operation.scheduled.duration == purchase.package.duration && decision.billedHeadcount == purchase.package.people
    }
}

public struct OutcomeState: Equatable, Sendable {
    public let decision: AttendanceDecision?
    package let settledID: UUID?
    /// For each settled legacy debit quarter, the operations that first spent it.
    package let debitOrigins: [Set<UUID>]
    public let headIDs: Set<UUID>
    public let needsResolution: Bool
    public let hasPendingOperations: Bool
}

public struct SessionBalance: Equatable, Sendable {
    public enum Warning: Equatable, Sendable {
        case oneRemaining, depleted
    }

    public let purchased: Int
    public let refunded: Int
    public let usedQuarterUnits: Int
    public var remainingQuarterUnits: Int { 4 * (purchased - refunded) - usedQuarterUnits }
    public var warning: Warning? {
        if remainingQuarterUnits <= 0 { return .depleted }
        return remainingQuarterUnits <= 4 ? .oneRemaining : nil
    }

    public init(purchased: Int, refunded: Int, usedQuarterUnits: Int) {
        self.purchased = purchased
        self.refunded = refunded
        self.usedQuarterUnits = usedQuarterUnits
    }
}

public struct AttendanceImpact: Equatable, Sendable {
    public let previous: AttendanceDecision?
    public let proposed: AttendanceDecision?
    public let balanceChangeInQuarterUnits: Int

    public init(previous: AttendanceDecision?, proposed: AttendanceDecision?) {
        self.previous = previous
        self.proposed = proposed
        balanceChangeInQuarterUnits = (previous?.quarterUnits ?? 0) - (proposed?.quarterUnits ?? 0)
    }
}

public struct RefundImpact: Equatable, Sendable {
    public let remainingQuarterUnits: Int
    public let returnedAmount: Int

    public init(remainingQuarterUnits: Int, returnedAmount: Int) {
        self.remainingQuarterUnits = remainingQuarterUnits
        self.returnedAmount = returnedAmount
    }
}

public struct DailyPracticeValue: Equatable, Sendable {
    public let projected: Int
    public let recorded: Int
    public let paymentsByCurrency: [BillingCurrency: Int]
    public var paymentsCollected: Int { paymentsByCurrency[.canadianDollar, default: 0] }
    public var estimated: Int { projected + recorded }

    public init(projected: Int, recorded: Int, paymentsCollected: Int) {
        self.init(projected: projected, recorded: recorded,
                  paymentsByCurrency: paymentsCollected == 0 ? [:] : [.canadianDollar: paymentsCollected])
    }

    public init(projected: Int, recorded: Int, paymentsByCurrency: [BillingCurrency: Int]) {
        self.projected = projected
        self.recorded = recorded
        self.paymentsByCurrency = paymentsByCurrency
    }
}
