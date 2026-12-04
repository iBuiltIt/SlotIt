import Foundation
import GRDB
import SlotItDomain

/// Portable proof for the aggregate choice. The booking, purchase and both paid
/// originals keep their own historical rows. Account and delivery state remain local.
enum PracticeDirectPrepaidChoiceWireEvidence {
    static let table = "ledger_direct_prepaid_choice_wire_evidence"
    static let migration = "direct-prepaid-choice-wire-evidence"
    static let baselineRecordType = "ledger-with-direct-prepaid-choice-wire-v1"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                ledger_op_id TEXT PRIMARY KEY NOT NULL REFERENCES ledger_op(id) ON DELETE CASCADE,
                payload_json TEXT NOT NULL
            )
            """)
    }

    static func portableRecords(in db: Database) throws -> [PracticeDirectPrepaidChoiceSync.Record] {
        do {
            let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db)
            let current = try currentChoices(for: binding, in: db)
            var byID = Dictionary(uniqueKeysWithValues: try installed(in: db).map { ($0.id, $0) })
            for record in current {
                if let prior = byID[record.id], prior.operation != record.operation { throw PracticeBackupError.damaged }
                byID[record.id] = record
            }
            let choices = byID.values.sorted { $0.id.uuidString < $1.id.uuidString }
            try validate(choices, binding: binding, liveIDs: Set(current.map(\.id)), in: db)
            return choices
        } catch PracticeBackupError.damaged {
            throw PracticeBackupError.attendanceChangesHeld
        } catch is PracticeSyncImportError {
            throw PracticeBackupError.attendanceChangesHeld
        } catch PracticeSyncError.headChanged {
            throw PracticeBackupError.attendanceChangesHeld
        }
    }

    static func validateRestored(in db: Database) throws -> Set<UUID> {
        do {
            let choices = try installed(in: db)
            try validate(choices, binding: nil, liveIDs: [], in: db)
            return Set(choices.flatMap { [$0.choice.kept.attendanceID, $0.choice.released.attendanceID] })
        } catch is PracticeSyncImportError {
            throw PracticeBackupError.damaged
        }
    }

    private static func installed(in db: Database) throws -> [PracticeDirectPrepaidChoiceSync.Record] {
        try Row.fetchAll(db, sql: "SELECT ledger_op_id, payload_json FROM \(table)").map { row in
            let operation = PracticeSyncOperation(id: row["ledger_op_id"], recordType: PracticeDirectPrepaidChoiceSync.recordType,
                                                  payloadJSON: row["payload_json"])
            return try PracticeDirectPrepaidChoiceSync.decode(operation)
        }
    }

    private static func currentChoices(for binding: PracticeSyncBinding?, in db: Database) throws -> [PracticeDirectPrepaidChoiceSync.Record] {
        guard let binding, binding.account.environment == .development else {
            guard try !PracticeDirectPrepaidChoiceSync.hasJournalEvidence(in: db)
            else { throw PracticeBackupError.damaged }
            return []
        }
        let blocked = try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db)
        guard !blocked.contains(where: { $0.operation.recordType == PracticeDirectPrepaidChoiceSync.recordType })
        else { throw PracticeBackupError.damaged }
        return try PracticeDirectPrepaidChoiceSync.acknowledgedChoices(for: binding, in: db)
    }

    private static func validate(_ records: [PracticeDirectPrepaidChoiceSync.Record], binding: PracticeSyncBinding?,
                                 liveIDs: Set<UUID>, in db: Database) throws {
        guard !records.isEmpty else { return }
        guard Set(records.map(\.purchaseID)).count == records.count,
              Set(records.flatMap(\.visits)).count == records.count * 2
        else { throw PracticeBackupError.damaged }

        let ledger = try LedgerRecords.entries(in: db)
        let ledgerByID = Dictionary(uniqueKeysWithValues: ledger.map { ($0.id, $0) })
        let bookingHistory = try Dictionary(grouping: BookingRecords.operations(in: db), by: \.appointmentID)
        let bookings = Dictionary(uniqueKeysWithValues: BookingSchedule.project(bookingHistory.values.flatMap { $0 }).map { ($0.id, $0) })
        let plans = try PlannedAttendeeRecords.plans(in: db)
        let pending = try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox"))
        let quarantined = try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM practice_sync_received WHERE quarantined = 1"))
        let bookingChanges = try binding.map { try PracticeSoloAttendanceTypedOutbox.pendingBookingChanges(for: $0, in: db) } ?? []
        let observed = try binding.map { try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: $0, in: db) } ?? [:]
        let currentPaid = try binding.map { try PracticeSoloPrepaidAttendanceSyncInbox.records(for: $0, in: db) } ?? []
        let otherLedger = try binding.map {
            try PracticeLedgerSyncReplay.unprojectedRecords(for: $0, includingQuarantined: true, in: db).map(\.entry)
        } ?? []

        for record in records {
            let choice = record.choice
            let kept = try original(choice.kept, in: db)
            let released = try original(choice.released, in: db)
            let originals = [kept, released]
            let purchase = kept.purchase
            let visits = record.visits
            let paidIDs: Set<UUID> = [choice.kept.attendanceID, choice.released.attendanceID]
            let rowIDs = paidIDs.union([record.id, choice.releaseID])
            let touches: (LedgerEntry) -> Bool = { entry in
                visits.contains { PracticeSoloPrepaidAttendanceWireEvidence.touches(entry, visit: $0, purchase: purchase.id) }
            }
            let history = ledger.filter(touches)
            guard purchase.id == released.purchase.id, purchase.id == record.purchaseID,
                  let client = purchase.entry.clientID,
                  try record.matches(purchase: purchase, kept: kept.operation, released: released.operation),
                  try PracticeLedgerSyncWire.stored(record.id, in: db)?.payload == record.audit.payload,
                  try PracticeLedgerSyncWire.stored(choice.releaseID, in: db)?.payload == record.release.payload,
                  choice.matches(id: record.id, clientID: client, in: ledgerByID),
                  Set(history.map(\.id)) == rowIDs, !otherLedger.contains(where: touches),
                  pending.isDisjoint(with: rowIDs.union([purchase.id])),
                  quarantined.isDisjoint(with: rowIDs.union([kept.booking.id, released.booking.id, purchase.id])),
                  bookingChanges.isDisjoint(with: visits), visits.allSatisfy({ observed[$0] == nil }),
                  originals.allSatisfy({ original in
                      let booking = original.booking
                      return bookingHistory[booking.appointmentID] == [booking] &&
                          bookings[booking.appointmentID]?.overlappingBookingIDs.isEmpty == true &&
                          !plans.conflicts.contains(booking.appointmentID) &&
                          plans.settled[booking.appointmentID]?.dropIns.isEmpty != false &&
                          plans.settled[booking.appointmentID]?.away.contains(.client(client)) != true
                  })
            else { throw PracticeBackupError.damaged }

            let related = currentPaid.filter { $0.purchase == purchase.id || visits.contains($0.visit) }
            if liveIDs.contains(record.id), let binding {
                guard related.count == 2, Set(related.map(\.id)) == paidIDs,
                      try PracticeDirectPrepaidBaselineMembership.confirms(purchase, for: binding, in: db),
                      try originals.allSatisfy({ original in
                          guard let claim = related.first(where: { $0.id == original.operation.id }),
                                claim.installed, !claim.quarantined, claim.receipt.operation == original.operation,
                                try PracticeBookingSync.variants(for: claim.id, in: db) == [claim.receipt],
                                let create = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(original.booking.id,
                                                                                                       for: binding, in: db),
                                try PracticeSoloAttendanceSyncInbox.isReady(original.booking, in: db)
                          else { return false }
                          return PracticeSoloPrepaidAttendanceSyncWire.matchesWitnesses(claim.record, bookingCreate: create,
                                                                                         purchase: purchase)
                      })
                else { throw PracticeBackupError.damaged }
            } else if !related.isEmpty {
                // A historical proof does not attest to any receipt in the new binding.
                throw PracticeBackupError.damaged
            }

            let projection = LedgerSnapshot([purchase.entry] + history,
                bookingClients: [choice.kept.visitID: client, choice.released.visitID: client], groupBookingRevisions: [:])
            guard projection.outcomes[choice.kept.visitID]?.headIDs == [choice.kept.attendanceID],
                  projection.outcomes[choice.kept.visitID]?.decision == kept.paid.decision,
                  projection.outcomes[choice.released.visitID]?.headIDs == [choice.releaseID],
                  projection.outcomes[choice.released.visitID]?.decision ==
                    choice.releasedPayment(from: released.paid.decision, settlementID: record.id).decision,
                  visits.allSatisfy({ !projection.hasPendingOutcome($0) && projection.outcomes[$0]?.needsResolution == false }),
                  projection.soloPackageConflicts.isEmpty, projection.soloPackageClaims[purchase.id] == 1,
                  let package = projection.credits.records[purchase.id], projection.remainingSoloSessions(in: package) == 0
            else { throw PracticeBackupError.damaged }
        }
    }

    private struct Original {
        let operation: PracticeSyncOperation
        let paid: PracticeSoloPrepaidAttendanceSyncWire.Record
        let booking: BookingOperation
        let purchase: PracticeLedgerSyncWire.Record
    }

    private static func original(_ claim: DirectPrepaidSettlement.Claim, in db: Database) throws -> Original {
        guard let operation = try PracticeSoloPrepaidAttendanceWireEvidence.operation(for: claim.attendanceID, in: db)
        else { throw PracticeBackupError.damaged }
        let paid = try PracticeSoloPrepaidAttendanceSyncWire.decode(operation)
        let (booking, purchase) = try PracticeSoloPrepaidAttendanceWireEvidence.originalRows(for: paid, in: db)
        guard booking.appointmentID == claim.visitID, booking.id == claim.bookingCreateID
        else { throw PracticeBackupError.damaged }
        return Original(operation: operation, paid: paid, booking: booking, purchase: purchase)
    }
}
