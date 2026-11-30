import Foundation
import GRDB
import SlotItDomain

public struct GroupOverageVisit: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let time: AppointmentTime
    public let headcount: Int
    public let chargedPackage: GroupPackage
    public let payerName: String?
    public let needsReview: Bool
    public let replacement: GroupPackage?
    public let replacementOwnerName: String?
}

public struct GroupOverageAdjustment: Equatable, Identifiable, Sendable {
    public let id: UUID
    public let recordedAt: Date
    public let visitTime: AppointmentTime
    public let chargedPackage: GroupPackage
    public let replacement: GroupPackage?
}

public struct GroupOveragePreview: Equatable, Sendable {
    fileprivate let account: PackagePurchaseAccount
    public var groupID: UUID { account.id }
    public let resolution: GroupOverageResolution
    public let selectedIDs: Set<UUID>
    public let visits: [GroupOverageVisit]
    public let balancesAfter: [GroupPackage: Int]
    public var resolvedIDs: Set<UUID> { Set(changes.map(\.operation.appointmentID)) }

    fileprivate struct Change: Equatable, Sendable {
        let id: UUID
        let operation: GroupAttendanceOperation
    }

    fileprivate let changes: [Change]
}

extension PracticeStore {
    public func groupOverageSummary(groupID: UUID) throws -> (openCount: Int, history: [GroupOverageAdjustment]) {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let history = snapshot.groupAttendance.settledOverageResolutions.values.flatMap { ids in
                ids.compactMap { id -> GroupOverageAdjustment? in
                    guard case .groupAttendance(let visit) = snapshot.byID[id]?.fact, visit.roster.id == groupID
                    else { return nil }
                    return snapshot.overageAdjustment(id)
                }
            }.sorted { ($0.recordedAt, $0.visitTime.start, $0.id.uuidString) > ($1.recordedAt, $1.visitTime.start, $1.id.uuidString) }
            return (snapshot.openOverages(for: .group(groupID)).count, history)
        }
    }

    public func previewGroupOverages(groupID: UUID, resolution: GroupOverageResolution,
                                     selecting selectedIDs: Set<UUID>? = nil) throws -> GroupOveragePreview {
        try db.read { db in
            try groupOveragePreview(account: .group(groupID), resolution: resolution, selecting: selectedIDs,
                                     snapshot: ledgerSnapshot(db), in: db)
        }
    }

    public func saveGroupOverages(_ preview: GroupOveragePreview) throws {
        guard !preview.changes.isEmpty else { throw AttendanceError.invalidEntry }
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let recorded = preview.changes.filter { snapshot.byID[$0.id] != nil }
            if !recorded.isEmpty {
                guard recorded == preview.changes, recorded.allSatisfy({ change in
                    let entry = snapshot.byID[change.id]
                    return entry?.clientID == nil && entry?.fact == .groupAttendance(change.operation)
                }) else { throw AttendanceError.invalidEntry }
                return
            }

            let requestIDs = Dictionary(uniqueKeysWithValues: preview.changes.map { ($0.operation.appointmentID, $0.id) })
            let current = try groupOveragePreview(account: preview.account, resolution: preview.resolution,
                                                  selecting: preview.selectedIDs, requestIDs: requestIDs,
                                                  snapshot: snapshot, in: db)
            guard current == preview else { throw AttendanceError.outcomeChanged }
            let recordedAt = now()
            for change in current.changes {
                let entry = LedgerEntry(id: change.id, clientID: nil, recordedAt: recordedAt,
                                        fact: .groupAttendance(change.operation))
                try validateLedgerEntry(entry, in: db)
                try validateDependencies(entry, with: snapshot.byID)
                try LedgerRecords.append(entry, in: db)
            }
        }
    }

    func groupOveragePreview(account: PackagePurchaseAccount, resolution: GroupOverageResolution,
                             selecting selectedIDs: Set<UUID>?, requestIDs: [UUID: UUID] = [:],
                             snapshot: LedgerSnapshot, bookings: [BookingState]? = nil,
                             in db: Database) throws -> GroupOveragePreview {
        let open = snapshot.openOverages(for: account)
        let bookings = open.isEmpty ? [:] : Dictionary(uniqueKeysWithValues:
            try (bookings ?? bookingStates(in: db)).map { ($0.id, $0) })
        let purchases: [GroupPurchaseRecord]
        switch account {
        case .group(let id):
            let members = try currentGroupMembers(id, in: db)
            let eligible = open.flatMap { visit, _ in
                if let payerID = visit.decision?.payerID ?? visit.decision?.purchaseID.flatMap({ snapshot.byID[$0]?.clientID }) {
                    return snapshot.soloPurchases[payerID, default: []]
                }
                return snapshot.groupCredit(for: visit.roster, currentMembers: members)
            }
            purchases = Array(Dictionary(eligible.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first }).values)
        case .personal(let id):
            purchases = snapshot.soloPurchases[id, default: []]
        case .groupBuyer:
            throw AttendanceError.invalidEntry
        }
        let balance: (GroupPurchaseRecord) -> Int = { snapshot.remainingCredit(in: $0) }
        var remaining = Dictionary(uniqueKeysWithValues: purchases.map { ($0.id, balance($0)) })
        var visits: [GroupOverageVisit] = []
        var changes: [GroupOveragePreview.Change] = []
        var selection: Set<UUID> = []
        var balanceChanges: [GroupPackage: Int] = [:]
        let cutoff = now()
        for (previous, review) in open {
            guard let decision = previous.decision, case .open(let covered) = decision.overage else { continue }
            let payerID = decision.payerID ?? decision.purchaseID.flatMap { snapshot.byID[$0]?.clientID }
            let id = previous.appointmentID
            let booking = bookings[id]
            let sameOwner = previous.soloHostID.map { booking?.group == nil && booking?.clientID == $0 }
                ?? (booking?.group == previous.roster)
            let canResolve = !review.needsReview && booking?.canEdit == true && booking?.overlappingBookingIDs.isEmpty == true &&
                booking?.time == previous.scheduled && sameOwner && previous.scheduled.end <= cutoff
            let charged = GroupPackage(duration: previous.scheduled.duration, people: covered)
            var replacement: GroupPackage?
            var replacementOwnerName: String?
            if canResolve, selectedIDs?.contains(id) != false, let booking {
                selection.insert(id)
                let eligible = purchases.filter {
                    if let payerID, previous.soloHostID == nil { return $0.purchase.groupID == payerID }
                    return $0.purchase.groupID == account.id ||
                        (previous.soloHostID == nil && permitsSharedCredit($0, group: previous.roster))
                }
                let nextPurchase = resolution == .applyPrepaidSession
                    ? GroupPurchaseRecord.eligiblePurchase(in: eligible, ownerID: nil, duration: charged.duration,
                                                           headcount: decision.billedHeadcount) { remaining[$0.id, default: 0] }
                    : nil
                if resolution == .waive || nextPurchase != nil {
                    let revised = GroupAttendanceDecision(
                        attendeeIDs: decision.attendeeIDs, purchaseID: nextPurchase?.id ?? decision.purchaseID,
                        guestCount: decision.guestCount ?? 0,
                        overage: resolution == .waive ? .waived(coveredPeople: covered) : nil,
                        attendeePayments: decision.attendeePayments,
                        payerID: previous.soloHostID == nil ? payerID : nil,
                        noChargeGuestCount: decision.noChargeGuestCount
                    )
                    let operation = GroupAttendanceOperation(appointmentID: id, roster: previous.roster,
                                                             scheduled: previous.scheduled, bookingHeads: booking.headIDs,
                                                             predecessors: review.headIDs, decision: revised,
                                                             overageResolution: resolution, soloHostID: previous.soloHostID)
                    changes.append(.init(id: requestIDs[id] ?? UUID(), operation: operation))
                }
                if let nextPurchase {
                    let package = nextPurchase.purchase.package
                    remaining[nextPurchase.id, default: 0] -= 1
                    replacement = package
                    replacementOwnerName = try packageOwnerName(nextPurchase.id, snapshot: snapshot, in: db)
                    if let oldID = decision.purchaseID, remaining[oldID] != nil {
                        remaining[oldID, default: 0] += 1
                        balanceChanges[charged, default: 0] += 1
                    }
                    balanceChanges[package, default: 0] -= 1
                }
            }
            let payer = try packageOwnerName(decision.purchaseID, snapshot: snapshot, in: db)
            visits.append(GroupOverageVisit(id: id, time: previous.scheduled, headcount: decision.billedHeadcount,
                                            chargedPackage: charged, payerName: payer, needsReview: !canResolve, replacement: replacement,
                                            replacementOwnerName: replacementOwnerName))
        }

        let oneAccount = Set(purchases.map { $0.purchase.groupID }).count <= 1
        let balancesAfter = oneAccount ? purchases.reduce(into: balanceChanges) { balances, record in
            let package = record.purchase.package
            if balances[package] != nil { balances[package, default: 0] += balance(record) }
        } : [:]
        return GroupOveragePreview(account: account, resolution: resolution, selectedIDs: selection,
                                    visits: visits, balancesAfter: balancesAfter, changes: changes)
    }
}

extension LedgerSnapshot {
    func overageAdjustment(_ id: UUID) -> GroupOverageAdjustment? {
        guard let entry = byID[id], case .groupAttendance(let visit) = entry.fact,
              let resolution = visit.overageResolution,
              let predecessorID = visit.predecessors.first,
              case .groupAttendance(let prior) = byID[predecessorID]?.fact,
              let covered = prior.decision?.overage?.coveredPeople else { return nil }
        let charged = GroupPackage(duration: visit.scheduled.duration, people: covered)
        let replacement: GroupPackage?
        if resolution == .applyPrepaidSession {
            guard let id = visit.decision?.purchaseID, let record = credits.records[id] else { return nil }
            replacement = record.purchase.package
        } else {
            replacement = nil
        }
        return GroupOverageAdjustment(id: id, recordedAt: entry.recordedAt, visitTime: visit.scheduled,
                                      chargedPackage: charged, replacement: replacement)
    }

    fileprivate func openOverages(for account: PackagePurchaseAccount) -> [(GroupAttendanceOperation, GroupAttendanceReview)] {
        groupAttendance.reviews.values.compactMap { review in
            guard let visit = review.settled, visit.roster.id == account.id, case .open = visit.decision?.overage,
                  account == (visit.soloHostID.map(PackagePurchaseAccount.personal) ?? .group(visit.roster.id))
            else { return nil }
            return (visit, review)
        }.sorted {
            ($0.0.scheduled.start, $0.0.appointmentID.uuidString) < ($1.0.scheduled.start, $1.0.appointmentID.uuidString)
        }
    }
}
