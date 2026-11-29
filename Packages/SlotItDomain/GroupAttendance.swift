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

public struct GroupAttendanceDecision: Equatable, Codable, Sendable {
    public let attendeeIDs: Set<UUID>
    public let purchaseID: UUID?
    public let guestCount: Int?
    public let overage: GroupAttendanceOverage?
    public let payerID: UUID?
    private let individualPayments: [UUID: GroupAttendeePayment]?

    public var headcount: Int { attendeeIDs.count + (guestCount ?? 0) }
    public var attendeePayments: [UUID: GroupAttendeePayment] { individualPayments ?? [:] }
    public var billedHeadcount: Int { headcount - attendeePayments.count }
    public var needsPayment: Bool { billedHeadcount > 0 && purchaseID == nil }
    public var attendeesNeedingPayment: Set<UUID> { Set(attendeePayments.filter { $0.value == .needsPayment }.keys) }

    public init(attendeeIDs: Set<UUID>, purchaseID: UUID?, guestCount: Int = 0,
                overage: GroupAttendanceOverage? = nil, attendeePayments: [UUID: GroupAttendeePayment] = [:],
                payerID: UUID? = nil) {
        self.attendeeIDs = attendeeIDs
        self.purchaseID = purchaseID
        self.guestCount = guestCount == 0 ? nil : guestCount
        self.overage = overage
        self.payerID = payerID
        individualPayments = attendeePayments.isEmpty ? nil : attendeePayments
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

    public init(appointmentID: UUID, roster: GroupRoster, scheduled: AppointmentTime, bookingHeads: Set<UUID>,
                predecessors: Set<UUID> = [], decision: GroupAttendanceDecision?,
                overageResolution: GroupOverageResolution? = nil, soloHostID: UUID? = nil,
                reassignedPayer: Bool? = nil) {
        self.appointmentID = appointmentID
        self.roster = roster
        self.scheduled = scheduled
        self.bookingHeads = bookingHeads
        self.predecessors = predecessors
        self.decision = decision
        self.overageResolution = overageResolution
        self.soloHostID = soloHostID
        self.reassignedPayer = reassignedPayer
    }

    public func matchesBooking(_ revision: BookingOperation) -> Bool {
        let sameOwner = soloHostID.map { revision.group == nil && revision.clientID == $0 } ?? (revision.group == roster)
        return revision.appointmentID == appointmentID && sameOwner && revision.time == scheduled &&
            !revision.isCancelled && !revision.kind.isConfirmationChange && revision.kind != .restoreProposal
    }

    public func matchesPurchase(_ purchase: GroupPackagePurchase) -> Bool {
        guard let decision, decision.payerID == nil, purchase.groupID == roster.id,
              purchase.package.duration == scheduled.duration else { return false }
        if let overage = decision.overage { return purchase.package.people == overage.coveredPeople }
        return purchase.package.people >= decision.billedHeadcount
    }

    package func matchesHostedPurchase(_ record: GroupPurchaseRecord) -> Bool {
        let purchase = record.purchase
        guard purchase.package.duration == scheduled.duration, let decision else { return false }
        if let overage = decision.overage {
            guard purchase.package.people == overage.coveredPeople else { return false }
        } else if purchase.package.people < decision.billedHeadcount {
            return false
        }
        if let soloHostID { return purchase.groupID == soloHostID }
        if let payerID = decision.payerID { return purchase.groupID == payerID }
        return permitsSharedCredit(record, group: roster)
    }

    public func matchesPersonalPurchase(_ purchase: GroupPackagePurchase, clientID: UUID) -> Bool {
        purchase.groupID == clientID && purchase.package.duration == scheduled.duration && purchase.package.people >= 1
    }

    public func resolvesOverage(from prior: GroupAttendanceOperation) -> Bool {
        guard let overageResolution, let decision, let previous = prior.decision,
              case .open(let covered) = previous.overage,
              decision.attendeeIDs == previous.attendeeIDs, decision.guestCount == previous.guestCount,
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
    private let claims: [UUID: Int]
    private let reservedCredit: [UUID: Int]

    public init(entries: [LedgerEntry], purchases: [GroupPurchaseRecord], bookingRevisions: [UUID: BookingOperation],
                personalPurchases: [UUID: [GroupPurchaseRecord]] = [:], existingSoloOutcomes: Set<UUID> = [], reservedCredit: [UUID: Int] = [:]) {
        self.reservedCredit = reservedCredit
        let purchasesByID = Dictionary(uniqueKeysWithValues: purchases.map { ($0.id, $0.purchase) })
        let personalByID = Dictionary(uniqueKeysWithValues: personalPurchases.flatMap { owner, records in
            records.map { ($0.id, (owner, $0)) }
        })
        let operations = entries.compactMap { entry -> (id: UUID, operation: GroupAttendanceOperation)? in
            guard case .groupAttendance(let operation) = entry.fact else { return nil }
            return (entry.id, operation)
        }
        var resolutions: [UUID: [UUID]] = [:]
        var projected = Dictionary(grouping: operations, by: { $0.operation.appointmentID }).mapValues { stream in
            let ready = stream.filter { item in
                let operation = item.operation
                guard !existingSoloOutcomes.contains(operation.appointmentID) else { return false }
                return operation.bookingHeads.allSatisfy { id in
                    bookingRevisions[id].map(operation.matchesBooking) == true
                } && (operation.decision?.purchaseID.map { id in
                    if let (owner, record) = personalByID[id] {
                        return owner == record.purchase.groupID && operation.matchesHostedPurchase(record)
                    }
                    return operation.soloHostID == nil && purchasesByID[id].map(operation.matchesPurchase) == true
                } ?? true) && (operation.decision?.attendeePayments.allSatisfy { clientID, payment in
                    guard let id = payment.purchaseID else { return true }
                    guard let (owner, purchase) = personalByID[id], owner == clientID else { return false }
                    return operation.matchesPersonalPurchase(purchase.purchase, clientID: clientID)
                } ?? true)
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
                let prior = project(ids.subtracting(heads))
                return GroupAttendanceReview(settled: prior.settled, headIDs: heads, hasPendingOperations: pending,
                                             hasAttendanceConflict: true, settledID: prior.settledID)
            }
            let review = project(graph.ready)
            if stream.contains(where: { $0.operation.overageResolution != nil }) {
                var settled = review
                while let id = settled.settledID, let operation = settled.settled {
                    if operation.overageResolution != nil {
                        resolutions[operation.appointmentID, default: []].append(id)
                    }
                    settled = project(graph.ancestors(of: id))
                }
            }
            return review
        }
        settledOverageResolutions = resolutions
        let claims = projected.values.compactMap { $0.decision?.purchaseID }.filter { purchasesByID[$0] != nil }.reduce(into: [UUID: Int]()) {
            $0[$1, default: 0] += 1
        }
        self.claims = claims
        for id in projected.keys {
            guard let purchaseID = projected[id]?.decision?.purchaseID, let purchase = purchasesByID[purchaseID],
                  claims[purchaseID, default: 0] + reservedCredit[purchaseID, default: 0] > purchase.sessions else { continue }
            projected[id]?.hasPackageConflict = true
        }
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
