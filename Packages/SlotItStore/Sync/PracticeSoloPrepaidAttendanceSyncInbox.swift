import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// Closed development replay. The ordinary receive and send routes do not use this inbox.
    @discardableResult
    func applyReceivedFirstSoloPrepaidAttendanceSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                               for binding: PracticeSyncBinding) throws -> Int {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else {
                throw PracticeSyncError.headChanged
            }
            try PracticeSoloPrepaidAttendanceSyncInbox.remember(operations, for: binding, in: db)
            return try PracticeSoloPrepaidAttendanceSyncInbox.applyReady(for: binding, in: self, db: db)
        }
    }
}

enum PracticeSoloPrepaidAttendanceSyncInbox {
    struct Candidate {
        let receipt: PracticeSyncStoredOperation
        let record: PracticeSoloPrepaidAttendanceSyncWire.Record
        let quarantined: Bool
        let installed: Bool

        var id: UUID { record.id }
        var visit: UUID { record.appointmentID }
        var purchase: UUID { record.proof.purchaseID }
    }

    static func remember(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                         in db: Database) throws {
        for receipt in operations {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt)
            let known = try PracticeBookingSync.variants(for: record.id, in: db)
            if known.contains(receipt) { continue }
            if let prior = known.first {
                try PracticeBookingSync.quarantine(prior, and: receipt, for: binding, in: db)
            } else {
                // A restored row has no ordinary paid receipt. Never type a row
                // under a reused ID, even if its inner ledger bytes match.
                let collides = try record.id == binding.practiceID || PracticeStore.containsBaselineOperationID(record.id, in: db)
                try PracticeBookingSync.remember(receipt, asQuarantined: collides, in: db)
            }
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Int {
        let candidates = try records(for: binding, in: db)
        guard candidates.contains(where: { !$0.installed }) else { return 0 }
        let heldChoices = try PracticeSoloMixedAttendanceChoiceDelivery.heldVisits(for: binding, in: db)
        let byVisit = Dictionary(grouping: candidates, by: \.visit)
        let otherVisits = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)
        let otherLedger = try PracticeLedgerSyncReplay.unprojectedRecords(for: binding, includingQuarantined: true, in: db)
        let heldTransfers = try PracticePersonalTransferSyncInbox.unprojectedPurchaseIDs(for: binding, in: db)
        var projectedCount = 0
        for (purchase, group) in Dictionary(grouping: candidates, by: \.purchase) {
            let visits = Set(group.map(\.visit))
            guard !heldTransfers.contains(purchase), let root = try PracticeLedgerSyncWire.stored(purchase, in: db),
                  let terms = PracticeDirectPrepaidBaselineMembership.purchase(in: root.entry)
            else { continue }
            let competingForOneSession = terms.sessions == 1 && group.count == 2
            guard (group.count <= terms.sessions || competingForOneSession),
                  group.count == visits.count, visits.isDisjoint(with: heldChoices),
                  group.contains(where: { !$0.installed }), !group.contains(where: \.quarantined),
                  group.allSatisfy({ byVisit[$0.visit]?.count == 1 && otherVisits[$0.visit, default: []].isEmpty }),
                  !otherLedger.contains(where: { touches($0.entry, purchase: purchase, visits: visits, in: store) }),
                  try group.allSatisfy({
                      let move: PracticeSoloPrepaidAttendanceSyncWire.SequentialMove =
                          competingForOneSession ? .none : ($0.installed ? .locallyPending : .waitingToReceive)
                      return try PracticeSoloPrepaidAttendanceSyncWire.hasExactDependencies($0.receipt, for: binding, allowing: move,
                                                                                           in: store, db: db)
                  })
            else { continue }
            if competingForOneSession, try !PracticeDirectPrepaidBaselineMembership.confirms(root, for: binding, in: db) {
                continue
            }
            projectedCount += try project(group, purchase: purchase, visits: visits, competingForOneSession: competingForOneSession,
                                          for: binding, in: store, db: db)
        }
        // A proven sequential move may have arrived first and waited for its
        // observed attendance. Project both before publishing the transaction.
        if projectedCount > 0 { try store.applyStagedBookingSyncOperations(for: binding, in: db) }
        return projectedCount
    }

    private static func project(_ group: [Candidate], purchase: UUID, visits: Set<UUID>, competingForOneSession: Bool,
                                for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Int {
        let installed = Set(group.filter(\.installed).map(\.id))
        let pending = group.filter { !$0.installed }
        let entries = try LedgerRecords.entries(in: db)
        let before = try store.ledgerSnapshot(db, entries: entries)
        let uses = relatedLedgerIDs(in: entries, purchase: purchase, visits: visits, store: store)
        guard uses == installed, before.soloPackageClaims[purchase, default: 0] == installed.count else { return 0 }

        let after = try store.ledgerSnapshot(db, entries: entries + pending.map { $0.record.ledger.entry })
        guard let original = after.credits.records[purchase],
              after.soloPackageClaims[purchase, default: 0] == group.count,
              after.remainingSoloSessions(in: original) == max(0, original.purchase.sessions - group.count),
              after.soloPackageConflicts == before.soloPackageConflicts.union(competingForOneSession ? visits : []),
              group.allSatisfy({ item in
                  let outcome = after.outcomes[item.visit]
                  return outcome?.headIDs == [item.id] && outcome?.decision == item.record.decision &&
                      outcome?.needsResolution == false && !after.hasPendingOutcome(item.visit)
              })
        else { return 0 }
        for candidate in pending {
            let ledger = candidate.record.ledger
            try store.validateLedgerEntry(ledger.entry, in: db)
            try store.validateDependencies(ledger.entry, with: after.byID)
            try PracticeLedgerSyncWire.insert(ledger, in: db)
            try PracticeSoloPrepaidAttendanceWireEvidence.record(candidate.receipt, for: binding, in: db)
        }
        return pending.count
    }

    static func relatedLedgerIDs(in entries: [LedgerEntry], purchase: UUID, visits: Set<UUID>,
                                 store: PracticeStore) -> Set<UUID> {
        Set(entries.filter { touches($0, purchase: purchase, visits: visits, in: store) }.map(\.id))
    }

    static func permitsAdditionalClaim(_ purchase: PracticeLedgerSyncWire.Record, on visit: UUID, adding id: UUID? = nil,
                                       for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Bool {
        guard let terms = PracticeDirectPrepaidBaselineMembership.purchase(in: purchase.entry),
              try !PracticePersonalTransferSyncInbox.unprojectedPurchaseIDs(for: binding, in: db).contains(purchase.id)
        else { return false }
        let claims = try records(for: binding, in: db).filter { $0.purchase == purchase.id || $0.visit == visit }
        let visits = Set(claims.map(\.visit))
        guard claims.count < terms.sessions, visits.count == claims.count, !visits.contains(visit),
              claims.allSatisfy({ $0.installed && !$0.quarantined }) else { return false }
        let otherAttendance = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)
        guard visits.union([visit]).allSatisfy({ otherAttendance[$0] == nil }),
              try claims.allSatisfy({ try PracticeSoloPrepaidAttendanceSyncWire.hasExactDependencies(
                  $0.receipt, for: binding, in: store, db: db) })
        else { return false }
        let funding = try LedgerRecords.entries(in: db) +
            PracticeLedgerSyncReplay.unprojectedRecords(for: binding, includingQuarantined: true, in: db).map(\.entry)
        return relatedLedgerIDs(in: funding, purchase: purchase.id, visits: visits.union([visit]), store: store) ==
            Set(claims.map(\.id)).union(id.map { [$0] } ?? [])
    }

    private static func touches(_ entry: LedgerEntry, purchase: UUID, visits: Set<UUID>, in store: PracticeStore) -> Bool {
        switch entry.fact {
        case .outcome(let outcome) where visits.contains(outcome.appointmentID): return true
        case .groupAttendance(let outcome) where visits.contains(outcome.appointmentID): return true
        case .billing(let revision):
            if case .visit(let id, _) = revision.change, visits.contains(id) { return true }
        default: break
        }
        return PracticeLedgerSyncReplay.dependencies(entry, predecessors: store.previousEntries(for: entry)).contains(purchase)
    }

    /// A direct comparison must account for every paid receipt in its purchase or either visit.
    static func hasExactClaims(_ receipts: [PracticeSyncStoredOperation], purchaseID: UUID, visits: Set<UUID>,
                               for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let related = try records(for: binding, in: db).filter { $0.purchase == purchaseID || visits.contains($0.visit) }
        return related.count == receipts.count && related.allSatisfy {
            $0.installed && !$0.quarantined && receipts.contains($0.receipt)
        }
    }

    static func heldVisits(in db: Database) throws -> Set<UUID> {
        guard let binding = try acceptedBinding(in: db) else { return [] }
        let groups = Dictionary(grouping: try records(for: binding, in: db), by: \.purchase)
        return try PracticeSoloMixedAttendanceChoiceDelivery.heldVisits(for: binding, in: db)
            .union(PracticeDirectPrepaidChoiceSync.heldVisits(for: binding, in: db))
            .union(groups.values.filter { $0.contains { !$0.installed || $0.quarantined } }.flatMap { $0.map(\.visit) })
    }

    /// Clear and correction successors of typed paid history have no closed receiver.
    static func holdsOrdinaryCorrection(for visit: UUID, heads: Set<UUID>, in db: Database) throws -> Bool {
        guard !heads.isEmpty else { return false }
        guard let binding = try acceptedBinding(in: db) else {
            // A restored typed choice still requires its exact four ledger entries for export.
            for id in heads {
                guard let entry = try PracticeLedgerSyncWire.stored(id, in: db),
                      case .outcome(let outcome) = entry.entry.fact, outcome.appointmentID == visit,
                      outcome.directPrepaidSettlementID != nil, outcome.ordinaryDirectPrepaidRelease != true
                else { continue }
                return true
            }
            return false
        }
        let current = try records(for: binding, in: db).filter { $0.visit == visit && $0.installed }
        if !current.isEmpty {
            let paid = Set(current.map(\.id))
            return try !heads.isDisjoint(with: paid) || holdsDirectPrepaidRelease(for: visit, heads: heads, paidRoots: paid, in: db) ||
                PracticeSoloMixedAttendanceConflictSync.holdsLocalChoice(for: visit, heads: heads, paidRoots: paid, binding: binding, in: db)
        }
        return try PracticeSoloPrepaidAttendanceWireEvidence.containsVisit(visit, in: db)
    }

    private static func holdsDirectPrepaidRelease(for visit: UUID, heads: Set<UUID>, paidRoots: Set<UUID>,
                                                  in db: Database) throws -> Bool {
        for id in heads {
            guard let release = try PracticeLedgerSyncWire.stored(id, in: db),
                  case .outcome(let outcome) = release.entry.fact, outcome.appointmentID == visit,
                  let auditID = outcome.directPrepaidSettlementID,
                  let audit = try PracticeLedgerSyncWire.stored(auditID, in: db),
                  case .settleDirectPrepaid(let choice) = audit.entry.fact,
                  choice.releaseID == id, choice.released.visitID == visit,
                  outcome.predecessors == [choice.released.attendanceID], paidRoots.contains(choice.released.attendanceID)
            else { continue }
            return true
        }
        return false
    }

    struct PortableEvidence {
        let mixed: [PracticeSoloMixedAttendanceChoiceWireEvidence.RowValue]
        let direct: [PracticeDirectPrepaidChoiceSync.Record]
    }

    static func requirePortableProjection(in db: Database) throws -> PortableEvidence {
        let mixed = try PracticeSoloMixedAttendanceChoiceWireEvidence.portableRows(in: db)
        let direct = try PracticeDirectPrepaidChoiceWireEvidence.portableRecords(in: db)
        let verifiedSettledPaidIDs = Set(mixed.map(\.paidID) +
            direct.flatMap { [$0.choice.kept.attendanceID, $0.choice.released.attendanceID] })
        let evidence = PortableEvidence(mixed: mixed, direct: direct)
        guard let binding = try acceptedBinding(in: db) else {
            let unboundReceipt = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM practice_sync_received
                WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?))
                """, arguments: [PracticeSoloPrepaidAttendanceSyncWire.recordType, PracticeLedgerSyncWire.personalPurchaseRecordType]) == true
            guard !unboundReceipt else { throw PracticeBackupError.attendanceChangesHeld }
            try PracticeSoloPrepaidAttendanceWireEvidence.validateForExport(currentReceiptIDs: [], binding: nil,
                                                                            verifiedSettledPaidIDs: verifiedSettledPaidIDs, in: db)
            return evidence
        }
        let blocked = try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db)
        guard !blocked.contains(where: {
            $0.operation.recordType == PracticeSoloPrepaidAttendanceSyncWire.recordType ||
                $0.operation.recordType == PracticeLedgerSyncWire.personalPurchaseRecordType
        }), try !PracticeLedgerSyncReplay.hasUnrepresentedPersonalPurchases(for: binding, in: db)
        else { throw PracticeBackupError.attendanceChangesHeld }
        let claims = try records(for: binding, in: db)
        for claim in claims {
            guard !claim.quarantined, claim.installed,
                  try PracticeSoloPrepaidAttendanceWireEvidence.matches(claim.receipt, in: db)
            else { throw PracticeBackupError.attendanceChangesHeld }
        }
        try PracticeSoloPrepaidAttendanceWireEvidence.validateForExport(currentReceiptIDs: Set(claims.map(\.id)),
                                                                         binding: binding, verifiedSettledPaidIDs: verifiedSettledPaidIDs, in: db)
        return evidence
    }

    static func records(for binding: PracticeSyncBinding, in db: Database) throws -> [Candidate] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined, ledger.payload AS installed
            FROM practice_sync_received received LEFT JOIN ledger_op ledger ON ledger.id = received.op_id
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
            """, arguments: [PracticeSoloPrepaidAttendanceSyncWire.recordType])
        return try rows.map { row in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt)
            return Candidate(receipt: receipt, record: record, quarantined: row["quarantined"],
                             installed: record.ledger.payload == (row["installed"] as Data?))
        }
    }

    static func acceptedBinding(in db: Database) throws -> PracticeSyncBinding? {
        try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1").flatMap {
            try JSONDecoder().decode(PracticeSyncInitializationState.self, from: $0).acceptedBinding
        }
    }
}
