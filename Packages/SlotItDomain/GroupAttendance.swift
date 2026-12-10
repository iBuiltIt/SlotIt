import Foundation

public enum GroupAttendanceOverage: Equatable, Codable, Sendable {
    case open(coveredPeople: Int)
    case waived(coveredPeople: Int)

    public var coveredPeople: Int {
        switch self {
        case .open(let people), .waived(let people): people
        }
    }
}

public enum GroupOverageResolution: String, CaseIterable, Hashable, Codable, Sendable {
    case applyPrepaidSession, waive
}

public enum GroupAttendeePayment: Equatable, Codable, Sendable {
    case prepaid(UUID)
    case needsPayment
    case noCharge

    public var purchaseID: UUID? {
        if case .prepaid(let id) = self { return id }
        return nil
    }
}

public struct VisitSessionUpgrade: Equatable, Codable, Sendable {
    public let base: GroupPackage
    public let baseRate: Int
    public let fullRate: Int
    public let quote: GroupPackagePurchase

    package init?(base: GroupPackage, required: GroupPackage, offer: GroupPurchaseOffer, planID: UUID?, date: String) {
        guard let baseRate = offer.suggestedSessionPrice(for: base, planID: planID),
              let fullRate = offer.suggestedSessionPrice(for: required, planID: planID), fullRate >= baseRate,
              let quote = offer.quote(required, sessions: 1, date: date, planID: planID,
                                      overrides: .init(sessionPrice: fullRate - baseRate, discount: .amount(minorUnits: 0)))
        else { return nil }
        self.base = base
        self.baseRate = baseRate
        self.fullRate = fullRate
        self.quote = quote
    }

    package var isValid: Bool {
        base.duration == quote.package.duration && base.people > 0 && base.people < quote.package.people &&
            quote.currency.isValidPrice(baseRate) && quote.currency.isValidPrice(fullRate) && fullRate >= baseRate &&
            quote.sessions == 1 && quote.sessionPrice == fullRate - baseRate &&
            quote.discount == 0 && quote.hasValidTerms
    }
}

public enum DropInPaymentResolution: String, Codable, Sendable {
    case upgrade, purchase, noCharge
}

public struct GroupAttendanceDecision: Equatable, Codable, Sendable {
    public let attendeeIDs: Set<UUID>
    public let purchaseID: UUID?
    public let guestCount: Int?
    public let overage: GroupAttendanceOverage?
    public let payerID: UUID?
    public let upgrade: VisitSessionUpgrade?
    private let individualPayments: [UUID: GroupAttendeePayment]?
    private let complimentaryGuestCount: Int?
    private let paymentTrackingDisabled: Bool?

    public var headcount: Int { attendeeIDs.count + (guestCount ?? 0) }
    public var attendeePayments: [UUID: GroupAttendeePayment] { individualPayments ?? [:] }
    public var noChargeGuestCount: Int { complimentaryGuestCount ?? 0 }
    public var wasRecordedWithPaymentsOff: Bool { paymentTrackingDisabled == true }
    public var billedHeadcount: Int { headcount - attendeePayments.count - noChargeGuestCount }
    public var needsPayment: Bool { billedHeadcount > 0 && purchaseID == nil }
    public var hasRecordedBilling: Bool {
        billedHeadcount > 0 || attendeePayments.values.contains { $0 != .noCharge }
    }
    package var hasOpenGroupPayment: Bool {
        if case .open = overage { return true }
        return needsPayment
    }
    public var attendeesNeedingPayment: Set<UUID> { Set(attendeePayments.filter { $0.value == .needsPayment }.keys) }

    public init(attendeeIDs: Set<UUID>, purchaseID: UUID?, guestCount: Int = 0,
                overage: GroupAttendanceOverage? = nil, attendeePayments: [UUID: GroupAttendeePayment] = [:],
                payerID: UUID? = nil, noChargeGuestCount: Int = 0, upgrade: VisitSessionUpgrade? = nil,
                wasRecordedWithPaymentsOff: Bool = false) {
        self.attendeeIDs = attendeeIDs
        self.purchaseID = purchaseID
        self.guestCount = guestCount == 0 ? nil : guestCount
        self.overage = overage
        self.payerID = payerID
        self.upgrade = upgrade
        individualPayments = attendeePayments.isEmpty ? nil : attendeePayments
        complimentaryGuestCount = noChargeGuestCount == 0 ? nil : noChargeGuestCount
        paymentTrackingDisabled = wasRecordedWithPaymentsOff ? true : nil
    }

    package func groupBilledDropIns(in roster: GroupRoster) -> Set<UUID> {
        attendeeIDs.subtracting(roster.members.map(\.id)).subtracting(attendeePayments.keys)
    }

    package func attendedDropInCount(in roster: GroupRoster) -> Int {
        attendeeIDs.subtracting(roster.members.map(\.id)).count + (guestCount ?? 0)
    }

    /// People marked present who are not already named by the visit.
    /// A planned person who is absent from `attendeeIDs` is left out.
    public func presentDropIns(in roster: GroupRoster) -> PresentDropIns {
        let members = Set(roster.members.map(\.id))
        let people = Set(attendeeIDs.subtracting(members).map { id in
            PresentDropIn(clientID: id, needsOwnPayment: attendeePayments[id] == .needsPayment)
        })
        return PresentDropIns(people: people, guests: guestCount ?? 0)
    }
}

public struct PresentDropIn: Equatable, Hashable, Sendable {
    public let clientID: UUID
    public let needsOwnPayment: Bool

    public init(clientID: UUID, needsOwnPayment: Bool) {
        self.clientID = clientID
        self.needsOwnPayment = needsOwnPayment
    }
}

public struct PresentDropIns: Equatable, Sendable {
    public let people: Set<PresentDropIn>
    public let guests: Int

    public var isEmpty: Bool { people.isEmpty && guests == 0 }

    public init(people: Set<PresentDropIn>, guests: Int) {
        self.people = people
        self.guests = guests
    }
}

public struct GroupAttendanceOperation: Equatable, Codable, Sendable {
    public struct ReviewedMove: Equatable, Codable, Sendable {
        public let bookingTime: AppointmentTime
        public let bookingHeads: [UUID]
        public let attendanceSourceID: UUID

        package init(bookingTime: AppointmentTime, bookingHeads: Set<UUID>, attendanceSourceID: UUID) {
            self.bookingTime = bookingTime
            self.bookingHeads = bookingHeads.sorted { $0.uuidString < $1.uuidString }
            self.attendanceSourceID = attendanceSourceID
        }
    }

    public let appointmentID: UUID
    public let roster: GroupRoster
    public let scheduled: AppointmentTime
    public let bookingHeads: Set<UUID>
    public let predecessors: Set<UUID>
    public let decision: GroupAttendanceDecision?
    public let overageResolution: GroupOverageResolution?
    public let soloHostID: UUID?
    public let reassignedPayer: Bool?
    public let dropInPaymentResolution: DropInPaymentResolution?
    public let keptDropInPaymentID: UUID?
    public let reviewedMove: ReviewedMove?

    public init(appointmentID: UUID, roster: GroupRoster, scheduled: AppointmentTime, bookingHeads: Set<UUID>,
                predecessors: Set<UUID> = [], decision: GroupAttendanceDecision?,
                overageResolution: GroupOverageResolution? = nil, soloHostID: UUID? = nil,
                reassignedPayer: Bool? = nil, dropInPaymentResolution: DropInPaymentResolution? = nil,
                keptDropInPaymentID: UUID? = nil, reviewedMove: ReviewedMove? = nil) {
        self.appointmentID = appointmentID
        self.roster = roster
        self.scheduled = scheduled
        self.bookingHeads = bookingHeads
        self.predecessors = predecessors
        self.decision = decision
        self.overageResolution = overageResolution
        self.soloHostID = soloHostID
        self.reassignedPayer = reassignedPayer
        self.dropInPaymentResolution = dropInPaymentResolution
        self.keptDropInPaymentID = keptDropInPaymentID
        self.reviewedMove = reviewedMove
    }

    public func matchesBooking(_ revision: BookingOperation) -> Bool {
        let sameOwner = soloHostID.map { revision.group == nil && revision.clientID == $0 } ?? (revision.group == roster)
        return revision.appointmentID == appointmentID && sameOwner && revision.time == scheduled &&
            !revision.isCancelled && !revision.kind.isConfirmationChange && revision.kind != .restoreProposal
    }

    public func matchesPurchase(_ purchase: GroupPackagePurchase) -> Bool {
        guard let decision, decision.payerID == nil, purchase.groupID == roster.id,
              purchase.package.duration == scheduled.duration else { return false }
        return coversGroupCharge(purchase.package, decision: decision)
    }

    package func matchesHostedPurchase(_ record: GroupPurchaseRecord) -> Bool {
        let purchase = record.purchase
        guard purchase.package.duration == scheduled.duration, let decision,
              coversGroupCharge(purchase.package, decision: decision) else { return false }
        if let soloHostID { return purchase.groupID == soloHostID }
        if let payerID = decision.payerID { return purchase.groupID == payerID }
        return permitsSharedCredit(record, group: roster)
    }

    public func matchesPersonalPurchase(_ purchase: GroupPackagePurchase, clientID: UUID) -> Bool {
        purchase.groupID == clientID && purchase.package.duration == scheduled.duration && purchase.package.people >= 1
    }

    private func coversGroupCharge(_ package: GroupPackage, decision: GroupAttendanceDecision) -> Bool {
        if let upgrade = decision.upgrade { return package == upgrade.base }
        if let overage = decision.overage { return package.people == overage.coveredPeople }
        return package.people >= decision.billedHeadcount
    }

    package func settlesDropInPayment(from prior: GroupAttendanceOperation) -> Bool {
        guard let resolution = dropInPaymentResolution, let decision, let previous = prior.decision,
              previous.hasOpenGroupPayment,
              roster == prior.roster, scheduled == prior.scheduled, soloHostID == nil,
              decision.attendeeIDs == previous.attendeeIDs, decision.guestCount == previous.guestCount,
              previous.payerID == nil || decision.payerID == previous.payerID,
              let purchaseID = decision.purchaseID, decision.overage == nil else { return false }
        let dropIns = previous.groupBilledDropIns(in: roster)
        let extraGuests = (previous.guestCount ?? 0) - previous.noChargeGuestCount
        guard !dropIns.isEmpty || extraGuests > 0 else { return false }
        switch resolution {
        case .upgrade:
            guard let upgrade = decision.upgrade,
                  previous.billedHeadcount - upgrade.base.people <= dropIns.count + extraGuests else { return false }
            return decision.attendeePayments == previous.attendeePayments &&
                decision.noChargeGuestCount == previous.noChargeGuestCount &&
                (previous.purchaseID == nil || (purchaseID == previous.purchaseID &&
                    upgrade.base.people == previous.overage?.coveredPeople))
        case .purchase:
            return purchaseID != previous.purchaseID && decision.upgrade == nil &&
                decision.attendeePayments == previous.attendeePayments &&
                decision.noChargeGuestCount == previous.noChargeGuestCount
        case .noCharge:
            guard decision.upgrade == nil, decision.noChargeGuestCount >= previous.noChargeGuestCount,
                  decision.billedHeadcount < previous.billedHeadcount,
                  previous.purchaseID == nil || (purchaseID == previous.purchaseID &&
                      decision.billedHeadcount == previous.overage?.coveredPeople) else { return false }
            return previous.attendeePayments.allSatisfy { decision.attendeePayments[$0.key] == $0.value } &&
                decision.attendeePayments.allSatisfy { id, payment in
                    previous.attendeePayments[id] != nil || (dropIns.contains(id) && payment == .noCharge)
                }
        }
    }

    private struct UpgradeCashAmount: Hashable {
        let currency: BillingCurrency
        let charge: Int
    }

    private var upgradeCashAmount: UpgradeCashAmount? {
        guard dropInPaymentResolution == .upgrade, let quote = decision?.upgrade?.quote else { return nil }
        return .init(currency: quote.currency, charge: quote.charge)
    }

    private struct UpgradeCashBase: Hashable {
        let attendanceID: UUID
        let receiptID: UUID
    }

    fileprivate static func competingUpgradeCash(in operations: [UUID: Self], ready: Set<UUID>,
                                                  ordered: (UUID, UUID) -> Bool) -> (recorded: Set<UUID>, alternatives: Set<UUID>) {
        let roots = ready.filter { operations[$0]?.predecessors.isEmpty == true }.sorted(by: ordered)
        let upgrades = ready.compactMap { id -> (id: UUID, base: UpgradeCashBase, amount: UpgradeCashAmount)? in
            guard let operation = operations[id], let amount = operation.upgradeCashAmount,
                  operation.predecessors.count == 1, let initialID = operation.predecessors.first,
                  let initial = operations[initialID], let receiptID = operation.decision?.purchaseID,
                  operation.bookingHeads == initial.bookingHeads, operation.decision?.payerID == initial.decision?.payerID,
                  operation.settlesDropInPayment(from: initial) else { return nil }
            let origin = roots.first { operations[$0] == initial } ?? initialID
            return (id, .init(attendanceID: origin, receiptID: receiptID), amount)
        }
        var recorded: Set<UUID> = []
        var alternatives: Set<UUID> = []
        for siblings in Dictionary(grouping: upgrades, by: \.base).values {
            let amounts = Dictionary(grouping: siblings, by: \.amount)
            guard amounts.count > 1 else { continue }
            // Keep one immutable cash entry for each different recorded amount.
            // Equal amounts retain the existing single payment behavior.
            alternatives.formUnion(siblings.map(\.id))
            for copies in amounts.values {
                if let id = copies.map(\.id).min(by: ordered) { recorded.insert(id) }
            }
        }
        return (recorded, alternatives)
    }

    fileprivate struct RecordedPayment {
        let dropInResolution: DropInPaymentResolution?
        let overageResolution: GroupOverageResolution?
        let purchase: GroupPackagePurchase?
        let reservesPrepaidSession: Bool
        let appliesPrepaidSession: Bool

        var isApplication: Bool { appliesPrepaidSession || overageResolution == .applyPrepaidSession }
    }

    fileprivate static func paidAlternatives(at heads: Set<UUID>, in operations: [UUID: Self],
                                              ledger: [UUID: LedgerEntry]) -> [UUID: RecordedPayment] {
        var frontier = heads
        var laterSelections: [[(UUID, Self)]] = []
        var visited: Set<Set<UUID>> = []
        while frontier.count == 2, visited.insert(frontier).inserted {
            let candidates = frontier.compactMap { id in operations[id].map { (id, $0) } }
            guard candidates.count == 2 else { return [:] }
            let first = candidates[0].1, second = candidates[1].1
            if first.keptDropInPaymentID != nil, second.keptDropInPaymentID != nil {
                guard first.predecessors == second.predecessors, first.hasValidKeptDropInPaymentLink,
                      second.hasValidKeptDropInPaymentLink else { return [:] }
                laterSelections.append(candidates)
                frontier = first.predecessors
                continue
            }

            var alternatives = originalPaidAlternatives(candidates[0], candidates[1], in: operations, ledger: ledger)
            guard !alternatives.isEmpty else { return [:] }
            // Opposite selections reopen the payment review. Keep each authored
            // choice linked to the exact earlier decision and its original quote.
            for selections in laterSelections.reversed() {
                guard selections[0].1.decision != selections[1].1.decision else { return [:] }
                var following: [UUID: RecordedPayment] = [:]
                for (id, selection) in selections {
                    guard let payment = selection.selectedPayment(from: alternatives, in: operations) else { return [:] }
                    following[id] = payment
                }
                alternatives = following
            }
            return alternatives
        }
        return [:]
    }

    private static func originalPaidAlternatives(_ left: (UUID, Self), _ right: (UUID, Self), in operations: [UUID: Self],
                                                  ledger: [UUID: LedgerEntry]) -> [UUID: RecordedPayment] {
        let first = left.1, second = right.1
        guard first.predecessors.count == 1, second.predecessors.count == 1, first.decision != second.decision,
              let firstBaseID = first.predecessors.first, let base = operations[firstBaseID],
              let secondBaseID = second.predecessors.first, let otherBase = operations[secondBaseID],
              firstBaseID == secondBaseID || (base.predecessors.isEmpty && base == otherBase),
              base.soloHostID == nil, let original = base.decision else { return [:] }
        switch original.overage {
        case .open where original.purchaseID != nil:
            break
        case nil where original.needsPayment:
            break
        default:
            return [:]
        }
        func payment(_ id: UUID, _ candidate: Self) -> RecordedPayment? {
            guard candidate.appointmentID == base.appointmentID, candidate.bookingHeads == base.bookingHeads,
                  candidate.decision?.payerID == base.decision?.payerID, candidate.soloHostID == nil,
                  let decision = candidate.decision, let purchaseID = decision.purchaseID else { return nil }
            if let resolution = candidate.overageResolution {
                guard candidate.dropInPaymentResolution == nil, candidate.resolvesOverage(from: base) else { return nil }
                return .init(dropInResolution: nil, overageResolution: resolution, purchase: nil,
                             reservesPrepaidSession: resolution == .applyPrepaidSession, appliesPrepaidSession: false)
            }
            guard let resolution = candidate.dropInPaymentResolution else {
                // An ordinary application on an unpaid visit writes the same
                // attendance and payer with one newly applied receipt.
                guard original.needsPayment, candidate.roster == base.roster, candidate.scheduled == base.scheduled,
                      candidate.keptDropInPaymentID == nil, candidate.reviewedMove == nil, candidate.reassignedPayer != true,
                      decision.attendeeIDs == original.attendeeIDs, decision.guestCount == original.guestCount,
                      decision.attendeePayments == original.attendeePayments,
                      decision.noChargeGuestCount == original.noChargeGuestCount,
                      decision.overage == nil, decision.upgrade == nil else { return nil }
                return .init(dropInResolution: nil, overageResolution: nil, purchase: nil,
                             reservesPrepaidSession: true, appliesPrepaidSession: true)
            }
            guard candidate.settlesDropInPayment(from: base) else { return nil }
            if resolution == .purchase {
                guard let application = ledger[id], let receipt = ledger[purchaseID], receipt.matchesPaymentApplication(application),
                      case .groupPurchase(let terms) = receipt.fact else { return nil }
                return .init(dropInResolution: resolution, overageResolution: nil, purchase: terms,
                             reservesPrepaidSession: true, appliesPrepaidSession: false)
            }
            guard original.needsPayment || purchaseID == original.purchaseID else { return nil }
            return .init(dropInResolution: resolution, overageResolution: nil, purchase: nil,
                         reservesPrepaidSession: original.needsPayment, appliesPrepaidSession: false)
        }
        guard let firstPayment = payment(left.0, first), let secondPayment = payment(right.0, second) else { return [:] }
        if firstPayment.isApplication && secondPayment.isApplication {
            guard first.decision?.purchaseID != second.decision?.purchaseID else { return [:] }
        } else if let firstOverage = firstPayment.overageResolution, let secondOverage = secondPayment.overageResolution {
            guard firstOverage != secondOverage else { return [:] }
        } else if let firstDropIn = firstPayment.dropInResolution, let secondDropIn = secondPayment.dropInResolution {
            let separateComplimentaryPlaces = firstDropIn == .noCharge && secondDropIn == .noCharge &&
                first.decision?.purchaseID == second.decision?.purchaseID
            let separateUpgradeAmounts = first.decision?.purchaseID == second.decision?.purchaseID &&
                first.upgradeCashAmount != nil && second.upgradeCashAmount != nil && first.upgradeCashAmount != second.upgradeCashAmount
            guard firstDropIn != secondDropIn || separateComplimentaryPlaces || separateUpgradeAmounts ||
                (firstDropIn == .purchase && first.decision?.purchaseID != second.decision?.purchaseID) else { return [:] }
        }
        return [left.0: firstPayment, right.0: secondPayment]
    }

    package var hasValidKeptDropInPaymentLink: Bool {
        guard let keptDropInPaymentID else { return true }
        return predecessors.count == 2 && predecessors.contains(keptDropInPaymentID) &&
            dropInPaymentResolution == nil && overageResolution == nil && soloHostID == nil && reassignedPayer != true &&
            decision != nil && reviewedMove == nil
    }

    package func keepsRecordedDropInPayment(in operations: [UUID: Self], ledger: [UUID: LedgerEntry]) -> Bool {
        guard keptDropInPaymentID != nil, hasValidKeptDropInPaymentLink else { return false }
        let alternatives = Self.paidAlternatives(at: predecessors, in: operations, ledger: ledger)
        return selectedPayment(from: alternatives, in: operations) != nil
    }

    private func selectedPayment(from alternatives: [UUID: RecordedPayment], in operations: [UUID: Self]) -> RecordedPayment? {
        guard let keptDropInPaymentID, let chosen = operations[keptDropInPaymentID],
              appointmentID == chosen.appointmentID, roster == chosen.roster, scheduled == chosen.scheduled,
              bookingHeads == chosen.bookingHeads, decision == chosen.decision else { return nil }
        return alternatives[keptDropInPaymentID]
    }

    public func resolvesOverage(from prior: GroupAttendanceOperation) -> Bool {
        guard let overageResolution, let decision, let previous = prior.decision,
              case .open(let covered) = previous.overage,
              decision.attendeeIDs == previous.attendeeIDs, decision.guestCount == previous.guestCount,
              decision.noChargeGuestCount == previous.noChargeGuestCount, decision.upgrade == nil,
              decision.attendeePayments == previous.attendeePayments,
              previous.payerID == nil || decision.payerID == previous.payerID,
              roster == prior.roster, scheduled == prior.scheduled else { return false }
        switch overageResolution {
        case .applyPrepaidSession:
            return decision.overage == nil && decision.purchaseID != nil && decision.purchaseID != previous.purchaseID
        case .waive:
            return decision.overage == .waived(coveredPeople: covered) && decision.purchaseID == previous.purchaseID
        }
    }

    public func reassignsUnpaidVisit(from prior: GroupAttendanceOperation) -> Bool {
        guard reassignedPayer == true, let decision, let previous = prior.decision,
              decision.needsPayment, previous.needsPayment, let payerID = decision.payerID, payerID != previous.payerID else { return false }
        return decision.attendeeIDs == previous.attendeeIDs && decision.guestCount == previous.guestCount &&
            decision.noChargeGuestCount == previous.noChargeGuestCount &&
            decision.attendeePayments == previous.attendeePayments && roster == prior.roster && scheduled == prior.scheduled
    }

    fileprivate func matchesPaidCorrectionBase(_ base: Self) -> Bool {
        guard isPlainGroupCorrection, base.isPlainGroupCorrection,
              roster == base.roster, scheduled == base.scheduled, bookingHeads == base.bookingHeads,
              let previous = base.decision, previous.purchaseID != nil else { return false }
        guard let decision else { return true }
        return decision.purchaseID == previous.purchaseID && decision.payerID == previous.payerID &&
            decision.attendeePayments == previous.attendeePayments
    }

    fileprivate func matchesRecordedChoice(_ choice: Self) -> Bool {
        isPlainGroupCorrection && choice.isPlainGroupCorrection && appointmentID == choice.appointmentID &&
            roster == choice.roster && scheduled == choice.scheduled && bookingHeads == choice.bookingHeads && decision == choice.decision
    }

    fileprivate func matchesRecordedPayerChoice(_ choice: Self) -> Bool {
        soloHostID == nil && overageResolution == nil && dropInPaymentResolution == nil && keptDropInPaymentID == nil &&
            reassignedPayer != true && reviewedMove == nil && decision?.needsPayment == true && decision?.payerID != nil &&
            appointmentID == choice.appointmentID && roster == choice.roster && scheduled == choice.scheduled &&
            bookingHeads == choice.bookingHeads && decision == choice.decision
    }

    private var isPlainGroupCorrection: Bool {
        guard soloHostID == nil, overageResolution == nil, dropInPaymentResolution == nil, keptDropInPaymentID == nil,
              reassignedPayer != true else { return false }
        guard let decision else { return true }
        return decision.overage == nil && decision.upgrade == nil && decision.noChargeGuestCount == 0
    }

    fileprivate func mergingAttendeeApplication(_ sibling: Self, from base: Self, heads: Set<UUID>) -> Self? {
        guard overageResolution == .applyPrepaidSession, resolvesOverage(from: base),
              soloHostID == nil, bookingHeads == base.bookingHeads,
              sibling.soloHostID == nil, sibling.bookingHeads == base.bookingHeads, sibling.roster == base.roster,
              sibling.scheduled == base.scheduled, sibling.dropInPaymentResolution == nil, sibling.overageResolution == nil,
              sibling.keptDropInPaymentID == nil, sibling.reassignedPayer != true, sibling.reviewedMove == nil,
              let before = base.decision, let host = decision, let attendee = sibling.decision,
              attendee.attendeeIDs == before.attendeeIDs, attendee.guestCount == before.guestCount,
              attendee.purchaseID == before.purchaseID, attendee.payerID == before.payerID, attendee.overage == before.overage,
              attendee.noChargeGuestCount == before.noChargeGuestCount, attendee.upgrade == before.upgrade,
              Set(attendee.attendeePayments.keys) == Set(before.attendeePayments.keys) else { return nil }
        let changes = attendee.attendeePayments.filter { before.attendeePayments[$0.key] != $0.value }
        guard changes.count == 1, let change = changes.first, before.attendeePayments[change.key] == .needsPayment,
              let receipt = change.value.purchaseID, receipt != host.purchaseID else { return nil }
        let combined = GroupAttendanceDecision(attendeeIDs: host.attendeeIDs, purchaseID: host.purchaseID,
            guestCount: host.guestCount ?? 0, attendeePayments: attendee.attendeePayments, payerID: host.payerID,
            noChargeGuestCount: host.noChargeGuestCount)
        return Self(appointmentID: appointmentID, roster: roster, scheduled: scheduled, bookingHeads: bookingHeads,
                    predecessors: heads, decision: combined)
    }

    fileprivate func mergingPaidPresence(with sibling: Self, from base: Self, heads: Set<UUID>) -> Self? {
        // Combine attendance only. A business decision about the payment must keep its own history.
        guard matchesPaidCorrectionBase(base), sibling.matchesPaidCorrectionBase(base),
              let previous = base.decision, let left = decision, let right = sibling.decision else { return nil }
        let oldGuests = previous.guestCount ?? 0
        let leftGuests = left.guestCount ?? 0
        let rightGuests = right.guestCount ?? 0
        guard leftGuests == rightGuests || leftGuests == oldGuests || rightGuests == oldGuests else { return nil }
        let guests = leftGuests == oldGuests ? rightGuests : leftGuests
        let people = left.attendeeIDs.intersection(right.attendeeIDs).intersection(previous.attendeeIDs)
            .union(left.attendeeIDs.union(right.attendeeIDs).subtracting(previous.attendeeIDs))
        guard !people.isEmpty || guests > 0 else { return nil }
        let decision = GroupAttendanceDecision(attendeeIDs: people, purchaseID: previous.purchaseID, guestCount: guests,
                                               attendeePayments: previous.attendeePayments,
                                               payerID: previous.payerID)
        return Self(appointmentID: appointmentID, roster: roster, scheduled: scheduled, bookingHeads: bookingHeads,
                    predecessors: heads, decision: decision)
    }
}

public struct GroupAttendanceReview: Equatable, Sendable {
    public struct RecordedChoice: Identifiable, Equatable, Sendable {
        public let id: UUID
        public let decision: GroupAttendanceDecision?
        public let dropInPaymentResolution: DropInPaymentResolution?
        public let overageResolution: GroupOverageResolution?
        public let purchase: GroupPackagePurchase?
        public let appliedReceipt: GroupPackagePurchase?
        package let reservesPrepaidSession: Bool
        public let isPayerChoice: Bool
        public let appliesPrepaidSession: Bool

        public var isPaymentChoice: Bool { dropInPaymentResolution != nil || overageResolution != nil || appliesPrepaidSession }
    }

    public let settled: GroupAttendanceOperation?
    public let headIDs: Set<UUID>
    public let hasPendingOperations: Bool
    public let hasAttendanceConflict: Bool
    public fileprivate(set) var hasPackageConflict = false
    fileprivate let settledID: UUID?
    fileprivate let choices: [RecordedChoice]

    public var decision: GroupAttendanceDecision? { settled?.decision }
    public var recordedChoices: [RecordedChoice] { hasPackageConflict || hasPendingOperations ? [] : choices }
    public var requiresPaymentChoice: Bool { recordedChoices.contains { $0.isPaymentChoice || $0.isPayerChoice } }
    public var needsReview: Bool { hasPendingOperations || hasAttendanceConflict || hasPackageConflict }
    public var blocksBookingEdit: Bool { decision != nil || needsReview }
}

public struct GroupAttendanceProjection: Sendable {
    public private(set) var reviews: [UUID: GroupAttendanceReview]
    public let settledOverageResolutions: [UUID: [UUID]]
    package let settledUpgrades: [UUID]
    package let incompatiblePurchases: Set<UUID>
    package let paymentHolds: [UUID: Set<UUID>]
    private let claims: [UUID: Int]
    private let reservedCredit: [UUID: Int]

    public init(entries: [LedgerEntry], purchases: [GroupPurchaseRecord], bookingRevisions: [UUID: BookingOperation],
                personalPurchases: [UUID: [GroupPurchaseRecord]] = [:], existingSoloOutcomes: Set<UUID> = [],
                reservedCredit: [UUID: Int] = [:], historicalPurchases: [UUID: [GroupPurchaseRecord]] = [:],
                heldAssignmentAttendance: Set<UUID> = []) {
        self.reservedCredit = reservedCredit
        let purchasesByID = Dictionary(uniqueKeysWithValues: purchases.map { ($0.id, $0) })
        let personalByID = Dictionary(uniqueKeysWithValues: personalPurchases.flatMap { owner, records in
            records.map { ($0.id, (owner, $0)) }
        })
        var operations: [(id: UUID, operation: GroupAttendanceOperation)] = []
        var paymentEntries: [UUID: LedgerEntry] = [:]
        for entry in entries {
            switch entry.fact {
            case .groupPurchase:
                paymentEntries[entry.id] = entry
            case .groupAttendance(let operation):
                operations.append((entry.id, operation))
                if operation.dropInPaymentResolution == .purchase { paymentEntries[entry.id] = entry }
            default:
                break
            }
        }
        let predecessorIDs = historicalPurchases.isEmpty ? [] : Set(operations.flatMap { $0.operation.predecessors })
        let historicalPersonalIDs = Set(entries.compactMap { entry in
            entry.clientID != nil && historicalPurchases[entry.id] != nil ? entry.id : nil
        })
        func unmatchedPurchases(_ operation: GroupAttendanceOperation, includeHistory: Bool) -> [UUID] {
            guard let decision = operation.decision else { return [] }
            var unmatched: [UUID] = []
            if let id = decision.purchaseID {
                func matches(_ record: GroupPurchaseRecord, hasPersonalOwner: Bool) -> Bool {
                    if operation.dropInPaymentResolution == .purchase &&
                        (record.isMovedCredit || record.purchase.package.people != decision.billedHeadcount) {
                        return false
                    }
                    return hasPersonalOwner
                        ? operation.matchesHostedPurchase(record)
                        : operation.soloHostID == nil && operation.matchesPurchase(record.purchase)
                }
                let current = if let (owner, record) = personalByID[id] {
                    owner == record.purchase.groupID && matches(record, hasPersonalOwner: true)
                } else {
                    purchasesByID[id].map { matches($0, hasPersonalOwner: false) } == true
                }
                let historical = includeHistory && historicalPurchases[id]?.contains {
                    matches($0, hasPersonalOwner: historicalPersonalIDs.contains(id))
                } == true
                if !current && !historical { unmatched.append(id) }
            }
            for (clientID, payment) in decision.attendeePayments {
                guard let id = payment.purchaseID else { continue }
                let current = personalByID[id].map { owner, record in
                    owner == clientID && operation.matchesPersonalPurchase(record.purchase, clientID: clientID)
                } == true
                let historical = includeHistory && historicalPersonalIDs.contains(id) && historicalPurchases[id]?.contains {
                    operation.matchesPersonalPurchase($0.purchase, clientID: clientID)
                } == true
                if !current && !historical { unmatched.append(id) }
            }
            return unmatched
        }
        var resolutions: [UUID: [UUID]] = [:]
        var upgrades: Set<UUID> = []
        var projected = Dictionary(grouping: operations, by: { $0.operation.appointmentID }).mapValues { stream in
            let ready = stream.filter { item in
                let operation = item.operation
                return operation.bookingHeads.allSatisfy { id in
                    bookingRevisions[id].map(operation.matchesBooking) == true
                } && unmatchedPurchases(operation, includeHistory: predecessorIDs.contains(item.id)).isEmpty
            }
            let history = LedgerAncestry(Dictionary(uniqueKeysWithValues: ready.map { ($0.id, $0.operation.predecessors) }))
            let byID = Dictionary(uniqueKeysWithValues: ready.map { ($0.id, $0.operation) })
            func ordered(_ left: UUID, _ right: UUID) -> Bool {
                (byID[left]?.overageResolution == nil ? 1 : 0, left.uuidString) <
                    (byID[right]?.overageResolution == nil ? 1 : 0, right.uuidString)
            }
            func equivalent(_ left: UUID, _ right: UUID) -> Bool {
                guard let a = byID[left], let b = byID[right] else { return false }
                return a.decision == b.decision && a.scheduled == b.scheduled && a.roster == b.roster && a.soloHostID == b.soloHostID
            }
            var representatives: [UUID: UUID] = [:]
            let graph = history.coalescingAttendance(orderedBy: ordered, equivalent: equivalent) { id, representative in
                representatives[id] = representative
            }
            typealias SiblingEdits = (baseID: UUID, base: GroupAttendanceOperation, corrections: [(UUID, GroupAttendanceOperation)])
            func siblingEdits(_ heads: Set<UUID>) -> SiblingEdits? {
                let ids = heads.sorted(by: ordered)
                guard ids.count == 2, let first = byID[ids[0]], let second = byID[ids[1]],
                      let parents = graph.predecessors[ids[0]], parents.count == 1, parents == graph.predecessors[ids[1]],
                      let baseID = parents.first, let base = byID[baseID] else { return nil }
                return (baseID, base, [(ids[0], first), (ids[1], second)])
            }
            func correctionSiblings(_ heads: Set<UUID>) -> SiblingEdits? {
                guard let siblings = siblingEdits(heads), siblings.corrections.allSatisfy({ $0.1.matchesPaidCorrectionBase(siblings.base) })
                else { return nil }
                return siblings
            }
            func project(_ ids: Set<UUID>) -> (id: UUID?, merged: GroupAttendanceOperation?, conflict: Bool) {
                let heads = graph.heads(in: ids)
                guard let first = heads.min(by: ordered) else { return (nil, nil, false) }
                if heads.allSatisfy({ equivalent(first, $0) }) { return (first, nil, false) }
                if let siblings = correctionSiblings(heads),
                   let combined = siblings.corrections[0].1.mergingPaidPresence(with: siblings.corrections[1].1,
                                                                              from: siblings.base, heads: heads),
                   unmatchedPurchases(combined, includeHistory: false).isEmpty {
                    return (siblings.baseID, combined, false)
                }
                if let siblings = siblingEdits(heads),
                   let host = siblings.corrections.first(where: { $0.1.overageResolution == .applyPrepaidSession }),
                   let attendee = siblings.corrections.first(where: { $0.0 != host.0 }),
                   let combined = host.1.mergingAttendeeApplication(attendee.1, from: siblings.base, heads: heads),
                   unmatchedPurchases(combined, includeHistory: false).isEmpty {
                    return (host.0, combined, false)
                }
                let previous = project(graph.commonAncestors(of: heads))
                return (previous.id, previous.merged, true)
            }
            func choiceOperations(at heads: Set<UUID>) -> (candidates: [(UUID, GroupAttendanceOperation)], payer: Bool)? {
                if let siblings = correctionSiblings(heads) { return (siblings.corrections, false) }
                let ids = heads.sorted(by: ordered)
                guard ids.count == 2, let first = byID[ids[0]], let second = byID[ids[1]],
                      first.predecessors == second.predecessors, let parents = graph.predecessors[ids[0]],
                      parents == graph.predecessors[ids[1]] else { return nil }
                let candidates = [(ids[0], first), (ids[1], second)]
                if first.predecessors.count == 1, let id = first.predecessors.first, let base = byID[id], base.soloHostID == nil,
                   first.bookingHeads == base.bookingHeads, second.bookingHeads == base.bookingHeads,
                   first.reassignsUnpaidVisit(from: base), second.reassignsUnpaidVisit(from: base) {
                    return (candidates, true)
                }
                // Both operations selected an existing alternative on the same
                // review. Present the new authored heads as the choices.
                guard parents.count > 1, project(parents).conflict, let previous = choiceOperations(at: parents) else { return nil }
                let alternatives = previous.candidates.map(\.1)
                let firstMatches = previous.payer ? first.matchesRecordedPayerChoice : first.matchesRecordedChoice
                let secondMatches = previous.payer ? second.matchesRecordedPayerChoice : second.matchesRecordedChoice
                guard alternatives.contains(where: firstMatches), alternatives.contains(where: secondMatches) else { return nil }
                return (candidates, previous.payer)
            }
            let effect = project(graph.ready)
            let heads = history.heads(in: history.ready)
            let settled = effect.merged ?? effect.id.flatMap { byID[$0] }
            let hasPending = history.ready.count != stream.count || !heads.isDisjoint(with: heldAssignmentAttendance)
            if let appointmentID = stream.first?.operation.appointmentID, existingSoloOutcomes.contains(appointmentID) {
                // A fully settled clear can precede a new solo outcome. Hold shared
                // attendance for review if it still has an outcome or missing evidence.
                guard let settled, settled.decision == nil, !effect.conflict, !hasPending else {
                    return GroupAttendanceReview(settled: nil, headIDs: [], hasPendingOperations: true,
                                                 hasAttendanceConflict: false, settledID: nil, choices: [])
                }
            }
            func recordedChoices() -> [GroupAttendanceReview.RecordedChoice] {
                let payments = GroupAttendanceOperation.paidAlternatives(at: heads, in: byID, ledger: paymentEntries)
                if !payments.isEmpty {
                    return payments.sorted { ordered($0.key, $1.key) }.map { id, payment in
                        let decision = byID[id]?.decision
                        let appliedReceipt: GroupPackagePurchase?
                        if payment.isApplication, let purchaseID = decision?.purchaseID,
                           case .groupPurchase(let terms) = paymentEntries[purchaseID]?.fact {
                            appliedReceipt = terms
                        } else {
                            appliedReceipt = nil
                        }
                        return .init(id: id, decision: decision, dropInPaymentResolution: payment.dropInResolution,
                                     overageResolution: payment.overageResolution, purchase: payment.purchase,
                                     appliedReceipt: appliedReceipt, reservesPrepaidSession: payment.reservesPrepaidSession,
                                     isPayerChoice: false, appliesPrepaidSession: payment.appliesPrepaidSession)
                    }
                }
                guard let alternatives = choiceOperations(at: graph.heads(in: graph.ready)) else { return [] }
                return alternatives.candidates.map { id, operation in
                    .init(id: id, decision: operation.decision, dropInPaymentResolution: nil, overageResolution: nil,
                          purchase: nil, appliedReceipt: nil, reservesPrepaidSession: false, isPayerChoice: alternatives.payer,
                          appliesPrepaidSession: false)
                }
            }
            let displayedChoices = effect.conflict ? recordedChoices() : []
            let review = GroupAttendanceReview(settled: settled, headIDs: heads,
                                               hasPendingOperations: hasPending,
                                               hasAttendanceConflict: effect.conflict, settledID: effect.id, choices: displayedChoices)
            if stream.contains(where: { $0.operation.overageResolution != nil || $0.operation.dropInPaymentResolution == .upgrade }) {
                let competing = GroupAttendanceOperation.competingUpgradeCash(in: byID, ready: history.ready, ordered: ordered)
                upgrades.formUnion(competing.recorded)
                var settledID = effect.id
                while let id = settledID, let operation = byID[id] {
                    if operation.overageResolution != nil {
                        resolutions[operation.appointmentID, default: []].append(id)
                    }
                    if operation.dropInPaymentResolution == .upgrade && !competing.alternatives.contains(id) { upgrades.insert(id) }
                    if operation.keepsRecordedDropInPayment(in: byID, ledger: paymentEntries) {
                        settledID = operation.keptDropInPaymentID
                    } else {
                        settledID = project(graph.ancestors(of: representatives[id] ?? id)).id
                    }
                }
            }
            return review
        }
        settledOverageResolutions = resolutions
        settledUpgrades = upgrades.sorted { $0.uuidString < $1.uuidString }
        paymentHolds = projected.compactMapValues { review in
            let receipts = Set(review.choices.compactMap { $0.reservesPrepaidSession ? $0.decision?.purchaseID : nil })
            return receipts.isEmpty ? nil : receipts
        }
        let claims = projected.values.compactMap { $0.decision?.purchaseID }.filter { purchasesByID[$0] != nil }.reduce(into: [UUID: Int]()) {
            $0[$1, default: 0] += 1
        }
        self.claims = claims
        var incompatible: Set<UUID> = []
        for id in projected.keys {
            if let settled = projected[id]?.settled, !historicalPurchases.isEmpty {
                let unmatched = unmatchedPurchases(settled, includeHistory: false)
                incompatible.formUnion(unmatched)
                if !unmatched.isEmpty { projected[id]?.hasPackageConflict = true }
            }
            guard let purchaseID = projected[id]?.decision?.purchaseID, let purchase = purchasesByID[purchaseID],
                  claims[purchaseID, default: 0] + reservedCredit[purchaseID, default: 0] > purchase.purchase.sessions else { continue }
            projected[id]?.hasPackageConflict = true
        }
        incompatiblePurchases = incompatible
        reviews = projected
    }

    package mutating func markPersonalPackageConflicts(_ purchaseIDs: Set<UUID>) {
        for id in reviews.keys where reviews[id]?.decision?.attendeePayments.values.contains(where: {
            $0.purchaseID.map(purchaseIDs.contains) == true
        }) == true || reviews[id]?.decision?.purchaseID.map(purchaseIDs.contains) == true {
            reviews[id]?.hasPackageConflict = true
        }
    }

    public func remaining(in record: GroupPurchaseRecord, excluding appointmentID: UUID? = nil) -> Int {
        let previous = appointmentID.flatMap { reviews[$0]?.decision?.purchaseID }
        let used = claims[record.id, default: 0] - (previous == record.id ? 1 : 0)
        let held = paymentHeldSessions(in: record.id, excluding: appointmentID)
        return max(0, record.purchase.sessions - used - held - reservedCredit[record.id, default: 0])
    }

    package func paymentHeldSessions(in purchaseID: UUID, excluding appointmentID: UUID?) -> Int {
        paymentHolds.count { $0.key != appointmentID && $0.value.contains(purchaseID) }
    }

    public func eligiblePurchase(in purchases: [GroupPurchaseRecord], groupID: UUID, duration: Int, headcount: Int,
                                 excluding appointmentID: UUID) -> GroupPurchaseRecord? {
        GroupPurchaseRecord.eligiblePurchase(in: purchases, ownerID: groupID, duration: duration, headcount: headcount) {
            remaining(in: $0, excluding: appointmentID)
        }
    }
}
