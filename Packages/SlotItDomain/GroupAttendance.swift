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

    public var headcount: Int { attendeeIDs.count + (guestCount ?? 0) }
    public var attendeePayments: [UUID: GroupAttendeePayment] { individualPayments ?? [:] }
    public var noChargeGuestCount: Int { complimentaryGuestCount ?? 0 }
    public var billedHeadcount: Int { headcount - attendeePayments.count - noChargeGuestCount }
    public var needsPayment: Bool { billedHeadcount > 0 && purchaseID == nil }
    package var hasOpenGroupPayment: Bool {
        if case .open = overage { return true }
        return needsPayment
    }
    public var attendeesNeedingPayment: Set<UUID> { Set(attendeePayments.filter { $0.value == .needsPayment }.keys) }

    public init(attendeeIDs: Set<UUID>, purchaseID: UUID?, guestCount: Int = 0,
                overage: GroupAttendanceOverage? = nil, attendeePayments: [UUID: GroupAttendeePayment] = [:],
                payerID: UUID? = nil, noChargeGuestCount: Int = 0, upgrade: VisitSessionUpgrade? = nil) {
        self.attendeeIDs = attendeeIDs
        self.purchaseID = purchaseID
        self.guestCount = guestCount == 0 ? nil : guestCount
        self.overage = overage
        self.payerID = payerID
        self.upgrade = upgrade
        individualPayments = attendeePayments.isEmpty ? nil : attendeePayments
        complimentaryGuestCount = noChargeGuestCount == 0 ? nil : noChargeGuestCount
    }

    package func groupBilledDropIns(in roster: GroupRoster) -> Set<UUID> {
        attendeeIDs.subtracting(roster.members.map(\.id)).subtracting(attendeePayments.keys)
    }

    package func attendedDropInCount(in roster: GroupRoster) -> Int {
        attendeeIDs.subtracting(roster.members.map(\.id)).count + (guestCount ?? 0)
    }
}

public struct GroupAttendanceOperation: Equatable, Codable, Sendable {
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

    public init(appointmentID: UUID, roster: GroupRoster, scheduled: AppointmentTime, bookingHeads: Set<UUID>,
                predecessors: Set<UUID> = [], decision: GroupAttendanceDecision?,
                overageResolution: GroupOverageResolution? = nil, soloHostID: UUID? = nil,
                reassignedPayer: Bool? = nil, dropInPaymentResolution: DropInPaymentResolution? = nil) {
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
}

public struct GroupAttendanceReview: Equatable, Sendable {
    public let settled: GroupAttendanceOperation?
    public let headIDs: Set<UUID>
    public let hasPendingOperations: Bool
    public let hasAttendanceConflict: Bool
    public fileprivate(set) var hasPackageConflict = false
    fileprivate let settledID: UUID?

    public var decision: GroupAttendanceDecision? { settled?.decision }
    public var needsReview: Bool { hasPendingOperations || hasAttendanceConflict || hasPackageConflict }
    public var blocksBookingEdit: Bool { decision != nil || needsReview }
}

public struct GroupAttendanceProjection: Sendable {
    public private(set) var reviews: [UUID: GroupAttendanceReview]
    public let settledOverageResolutions: [UUID: [UUID]]
    package let settledUpgrades: [UUID]
    package let incompatiblePurchases: Set<UUID>
    private let claims: [UUID: Int]
    private let reservedCredit: [UUID: Int]

    public init(entries: [LedgerEntry], purchases: [GroupPurchaseRecord], bookingRevisions: [UUID: BookingOperation],
                personalPurchases: [UUID: [GroupPurchaseRecord]] = [:], existingSoloOutcomes: Set<UUID> = [],
                reservedCredit: [UUID: Int] = [:], historicalPurchases: [UUID: [GroupPurchaseRecord]] = [:]) {
        self.reservedCredit = reservedCredit
        let purchasesByID = Dictionary(uniqueKeysWithValues: purchases.map { ($0.id, $0) })
        let personalByID = Dictionary(uniqueKeysWithValues: personalPurchases.flatMap { owner, records in
            records.map { ($0.id, (owner, $0)) }
        })
        let operations = entries.compactMap { entry -> (id: UUID, operation: GroupAttendanceOperation)? in
            guard case .groupAttendance(let operation) = entry.fact else { return nil }
            return (entry.id, operation)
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
        var upgrades: [UUID] = []
        var projected = Dictionary(grouping: operations, by: { $0.operation.appointmentID }).mapValues { stream in
            let ready = stream.filter { item in
                let operation = item.operation
                guard !existingSoloOutcomes.contains(operation.appointmentID) else { return false }
                return operation.bookingHeads.allSatisfy { id in
                    bookingRevisions[id].map(operation.matchesBooking) == true
                } && unmatchedPurchases(operation, includeHistory: predecessorIDs.contains(item.id)).isEmpty
            }
            let graph = LedgerAncestry(Dictionary(uniqueKeysWithValues: ready.map { ($0.id, $0.operation.predecessors) }))
            let byID = Dictionary(uniqueKeysWithValues: ready.map { ($0.id, $0.operation) })
            let pending = graph.ready.count != stream.count

            func project(_ ids: Set<UUID>) -> GroupAttendanceReview {
                let heads = graph.heads(in: ids)
                let ordered = heads.sorted {
                    (byID[$0]?.overageResolution == nil ? 1 : 0, $0.uuidString) <
                        (byID[$1]?.overageResolution == nil ? 1 : 0, $1.uuidString)
                }
                let effects = ordered.compactMap { byID[$0] }
                guard let first = effects.first else {
                    return GroupAttendanceReview(settled: nil, headIDs: [], hasPendingOperations: pending,
                                                 hasAttendanceConflict: false, settledID: nil)
                }
                if effects.allSatisfy({ $0.decision == first.decision && $0.scheduled == first.scheduled && $0.roster == first.roster }) {
                    return GroupAttendanceReview(settled: first, headIDs: heads, hasPendingOperations: pending,
                                                 hasAttendanceConflict: false, settledID: ordered.first)
                }
                let prior = project(graph.commonAncestors(of: heads))
                return GroupAttendanceReview(settled: prior.settled, headIDs: heads, hasPendingOperations: pending,
                                             hasAttendanceConflict: true, settledID: prior.settledID)
            }
            let review = project(graph.ready)
            if stream.contains(where: { $0.operation.overageResolution != nil || $0.operation.dropInPaymentResolution == .upgrade }) {
                var settled = review
                while let id = settled.settledID, let operation = settled.settled {
                    if operation.overageResolution != nil {
                        resolutions[operation.appointmentID, default: []].append(id)
                    }
                    if operation.dropInPaymentResolution == .upgrade { upgrades.append(id) }
                    settled = project(graph.ancestors(of: id))
                }
            }
            return review
        }
        settledOverageResolutions = resolutions
        settledUpgrades = upgrades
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
        return max(0, record.purchase.sessions - used - reservedCredit[record.id, default: 0])
    }

    public func eligiblePurchase(in purchases: [GroupPurchaseRecord], groupID: UUID, duration: Int, headcount: Int,
                                 excluding appointmentID: UUID) -> GroupPurchaseRecord? {
        GroupPurchaseRecord.eligiblePurchase(in: purchases, ownerID: groupID, duration: duration, headcount: headcount) {
            remaining(in: $0, excluding: appointmentID)
        }
    }
}
