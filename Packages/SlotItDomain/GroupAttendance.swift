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

public struct GroupAttendanceDecision: Equatable, Codable, Sendable {
    public let attendeeIDs: Set<UUID>
    public let purchaseID: UUID?
    public let guestCount: Int?
    public let overage: GroupAttendanceOverage?

    public var headcount: Int { attendeeIDs.count + (guestCount ?? 0) }
    public var needsPayment: Bool { headcount > 0 && purchaseID == nil }

    public init(attendeeIDs: Set<UUID>, purchaseID: UUID?, guestCount: Int = 0,
                overage: GroupAttendanceOverage? = nil) {
        self.attendeeIDs = attendeeIDs
        self.purchaseID = purchaseID
        self.guestCount = guestCount == 0 ? nil : guestCount
        self.overage = overage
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

    public init(appointmentID: UUID, roster: GroupRoster, scheduled: AppointmentTime, bookingHeads: Set<UUID>,
                predecessors: Set<UUID> = [], decision: GroupAttendanceDecision?,
                overageResolution: GroupOverageResolution? = nil) {
        self.appointmentID = appointmentID
        self.roster = roster
        self.scheduled = scheduled
        self.bookingHeads = bookingHeads
        self.predecessors = predecessors
        self.decision = decision
        self.overageResolution = overageResolution
    }

    public func matchesBooking(_ revision: BookingOperation) -> Bool {
        revision.appointmentID == appointmentID && revision.group == roster && revision.time == scheduled &&
            !revision.isCancelled && !revision.kind.isConfirmationChange && revision.kind != .restoreProposal
    }

    public func matchesPurchase(_ purchase: GroupPackagePurchase) -> Bool {
        guard let decision, purchase.groupID == roster.id, purchase.package.duration == scheduled.duration else { return false }
        if let overage = decision.overage { return purchase.package.people == overage.coveredPeople }
        return purchase.package.people >= decision.headcount
    }

    public func resolvesOverage(from prior: GroupAttendanceOperation) -> Bool {
        guard let overageResolution, let decision, let previous = prior.decision,
              case .open(let covered) = previous.overage,
              decision.attendeeIDs == previous.attendeeIDs, decision.guestCount == previous.guestCount,
              roster == prior.roster, scheduled == prior.scheduled else { return false }
        switch overageResolution {
        case .applyPrepaidSession:
            return decision.overage == nil && decision.purchaseID != nil && decision.purchaseID != previous.purchaseID
        case .waive:
            return decision.overage == .waived(coveredPeople: covered) && decision.purchaseID == previous.purchaseID
        }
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
    public let reviews: [UUID: GroupAttendanceReview]
    public let settledOverageResolutions: [UUID: [UUID]]
    private let claims: [UUID: Int]

    public init(entries: [LedgerEntry], purchases: [GroupPurchaseRecord], bookingRevisions: [UUID: BookingOperation]) {
        let purchasesByID = Dictionary(uniqueKeysWithValues: purchases.map { ($0.id, $0.purchase) })
        let operations = entries.compactMap { entry -> (id: UUID, operation: GroupAttendanceOperation)? in
            guard case .groupAttendance(let operation) = entry.fact else { return nil }
            return (entry.id, operation)
        }
        var resolutions: [UUID: [UUID]] = [:]
        var projected = Dictionary(grouping: operations, by: { $0.operation.appointmentID }).mapValues { stream in
            let ready = stream.filter { item in
                let operation = item.operation
                return operation.bookingHeads.allSatisfy { id in
                    bookingRevisions[id].map(operation.matchesBooking) == true
                } && (operation.decision?.purchaseID.map { id in
                    purchasesByID[id].map(operation.matchesPurchase) == true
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
        let claims = projected.values.compactMap { $0.decision?.purchaseID }.reduce(into: [UUID: Int]()) {
            $0[$1, default: 0] += 1
        }
        self.claims = claims
        for id in projected.keys {
            guard let purchaseID = projected[id]?.decision?.purchaseID, let purchase = purchasesByID[purchaseID],
                  claims[purchaseID, default: 0] > purchase.sessions else { continue }
            projected[id]?.hasPackageConflict = true
        }
        reviews = projected
    }

    public func remaining(in record: GroupPurchaseRecord, excluding appointmentID: UUID? = nil) -> Int {
        let previous = appointmentID.flatMap { reviews[$0]?.decision?.purchaseID }
        let used = claims[record.id, default: 0] - (previous == record.id ? 1 : 0)
        return max(0, record.purchase.sessions - used)
    }

    public func eligiblePurchase(in purchases: [GroupPurchaseRecord], groupID: UUID, duration: Int, headcount: Int,
                                 excluding appointmentID: UUID) -> GroupPurchaseRecord? {
        GroupPurchaseRecord.eligiblePurchase(in: purchases, ownerID: groupID, duration: duration, headcount: headcount) {
            remaining(in: $0, excluding: appointmentID)
        }
    }
}
