import Foundation

public struct GroupAttendanceDecision: Equatable, Codable, Sendable {
    public let attendeeIDs: Set<UUID>
    public let purchaseID: UUID?

    public var needsPayment: Bool { !attendeeIDs.isEmpty && purchaseID == nil }

    public init(attendeeIDs: Set<UUID>, purchaseID: UUID?) {
        self.attendeeIDs = attendeeIDs
        self.purchaseID = purchaseID
    }
}

public struct GroupAttendanceOperation: Equatable, Codable, Sendable {
    public let appointmentID: UUID
    public let roster: GroupRoster
    public let scheduled: AppointmentTime
    public let bookingHeads: Set<UUID>
    public let predecessors: Set<UUID>
    public let decision: GroupAttendanceDecision?

    public init(appointmentID: UUID, roster: GroupRoster, scheduled: AppointmentTime, bookingHeads: Set<UUID>,
                predecessors: Set<UUID> = [], decision: GroupAttendanceDecision?) {
        self.appointmentID = appointmentID
        self.roster = roster
        self.scheduled = scheduled
        self.bookingHeads = bookingHeads
        self.predecessors = predecessors
        self.decision = decision
    }

    public func matchesBooking(_ revision: BookingOperation) -> Bool {
        revision.appointmentID == appointmentID && revision.group == roster && revision.time == scheduled &&
            !revision.isCancelled && !revision.kind.isConfirmationChange
    }

    public func matchesPurchase(_ purchase: GroupPackagePurchase) -> Bool {
        purchase.groupID == roster.id && purchase.package.duration == scheduled.duration &&
            purchase.package.people >= (decision?.attendeeIDs.count ?? 0)
    }
}

public struct GroupAttendanceReview: Equatable, Sendable {
    public let settled: GroupAttendanceOperation?
    public let headIDs: Set<UUID>
    public let hasPendingOperations: Bool
    public let hasAttendanceConflict: Bool
    public fileprivate(set) var hasPackageConflict = false

    public var decision: GroupAttendanceDecision? { settled?.decision }
    public var needsReview: Bool { hasPendingOperations || hasAttendanceConflict || hasPackageConflict }
    public var blocksBookingEdit: Bool { decision != nil || needsReview }
}

public struct GroupAttendanceProjection: Sendable {
    public let reviews: [UUID: GroupAttendanceReview]
    private let claims: [UUID: Int]

    public init(entries: [LedgerEntry], purchases: [GroupPurchaseRecord], bookingRevisions: [UUID: BookingOperation]) {
        let purchasesByID = Dictionary(uniqueKeysWithValues: purchases.map { ($0.id, $0.purchase) })
        let operations = entries.compactMap { entry -> (id: UUID, operation: GroupAttendanceOperation)? in
            guard case .groupAttendance(let operation) = entry.fact else { return nil }
            return (entry.id, operation)
        }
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
                let effects = heads.sorted { $0.uuidString < $1.uuidString }.compactMap { byID[$0] }
                guard let first = effects.first else {
                    return GroupAttendanceReview(settled: nil, headIDs: [], hasPendingOperations: pending,
                                                 hasAttendanceConflict: false)
                }
                if effects.allSatisfy({ $0.decision == first.decision && $0.scheduled == first.scheduled && $0.roster == first.roster }) {
                    return GroupAttendanceReview(settled: first, headIDs: heads, hasPendingOperations: pending,
                                                 hasAttendanceConflict: false)
                }
                let prior = project(ids.subtracting(heads)).settled
                return GroupAttendanceReview(settled: prior, headIDs: heads, hasPendingOperations: pending,
                                             hasAttendanceConflict: true)
            }
            return project(graph.ready)
        }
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
        guard headcount > 0 else { return nil }
        return purchases.filter {
            $0.purchase.groupID == groupID && $0.purchase.package.duration == duration &&
                $0.purchase.package.people >= headcount && remaining(in: $0, excluding: appointmentID) > 0
        }.min {
            ($0.purchase.package.people, $0.purchase.date, $0.recordedAt, $0.id.uuidString) <
                ($1.purchase.package.people, $1.purchase.date, $1.recordedAt, $1.id.uuidString)
        }
    }
}
