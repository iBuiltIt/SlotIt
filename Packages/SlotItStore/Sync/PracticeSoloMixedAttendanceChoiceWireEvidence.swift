import Foundation
import GRDB
import SlotItDomain

/// Historical evidence only. Retaining a choice never enrolls it in a new generation.
enum PracticeSoloMixedAttendanceChoiceWireEvidence {
    static let table = "ledger_mixed_attendance_choice_wire_evidence"
    static let migration = "dated-solo-paid-choice-wire-evidence"
    static let baselineRecordType = "ledger-with-mixed-attendance-choice-wire-v1"

    struct RowValue {
        fileprivate let choice: PracticeSoloMixedAttendanceChoiceDelivery.Record
        let noShowPayload: String

        var choiceID: UUID { choice.id }
        var choicePayload: String { choice.operation.payloadJSON }
        var paidID: UUID { choice.paidID }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                ledger_op_id TEXT PRIMARY KEY NOT NULL REFERENCES ledger_op(id) ON DELETE CASCADE,
                no_show_payload_json TEXT NOT NULL,
                choice_payload_json TEXT NOT NULL
            )
            """)
    }

    static func portableRows(in db: Database) throws -> [RowValue] {
        do {
            let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db)
            let live = try currentRows(for: binding, in: db)
            var byID = Dictionary(uniqueKeysWithValues: try storedRows(in: db).map { ($0.choiceID, $0) })
            for row in live {
                if let stored = byID[row.choiceID] {
                    guard stored.choice.operation == row.choice.operation,
                          stored.noShowPayload.utf8.elementsEqual(row.noShowPayload.utf8)
                    else { throw PracticeBackupError.damaged }
                }
                byID[row.choiceID] = row
            }
            let rows = byID.values.sorted { $0.choiceID.uuidString < $1.choiceID.uuidString }
            try validate(rows, binding: binding, liveIDs: Set(live.map(\.choiceID)), in: db)
            return rows
        } catch PracticeBackupError.damaged {
            throw PracticeBackupError.attendanceChangesHeld
        } catch is PracticeSyncImportError {
            throw PracticeBackupError.attendanceChangesHeld
        } catch PracticeSyncError.headChanged {
            throw PracticeBackupError.attendanceChangesHeld
        }
    }

    @discardableResult
    static func validateRestored(in db: Database) throws -> Set<UUID> {
        do {
            let rows = try storedRows(in: db)
            try validate(rows, binding: nil, liveIDs: [], in: db)
            return Set(rows.map(\.paidID))
        } catch is PracticeSyncImportError {
            throw PracticeBackupError.damaged
        }
    }

    private static func storedRows(in db: Database) throws -> [RowValue] {
        try Row.fetchAll(db, sql: "SELECT ledger_op_id, no_show_payload_json, choice_payload_json FROM \(table)").map { row in
            let operation = PracticeSyncOperation(id: row["ledger_op_id"], recordType: PracticeSoloMixedAttendanceChoiceDelivery.recordType,
                                                  payloadJSON: row["choice_payload_json"])
            return try RowValue(choice: PracticeSoloMixedAttendanceChoiceDelivery.decode(operation),
                                noShowPayload: row.decode(forColumn: "no_show_payload_json"))
        }
    }

    private static func currentRows(for binding: PracticeSyncBinding?, in db: Database) throws -> [RowValue] {
        let envelopes = try PracticeSoloMixedAttendanceChoiceDelivery.journalEnvelopes(in: db)
        guard let binding else {
            guard envelopes.isEmpty else { throw PracticeBackupError.damaged }
            return []
        }
        let blocked = try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db)
        guard !blocked.contains(where: { $0.operation.recordType == PracticeSoloMixedAttendanceChoiceDelivery.recordType })
        else { throw PracticeBackupError.damaged }
        return try envelopes.map { envelope in
            try PracticeBookingSync.requireAddress(envelope, for: binding)
            let choice = try PracticeSoloMixedAttendanceChoiceDelivery.decode(envelope)
            guard try canonicalReceipt(choice.id, type: envelope.operation.recordType, for: binding, in: db) == envelope,
                  let noShow = try canonicalReceipt(choice.noShowID, type: PracticeSoloAttendanceSyncWire.recordType, for: binding, in: db)
            else { throw PracticeBackupError.damaged }
            return RowValue(choice: choice, noShowPayload: noShow.operation.payloadJSON)
        }
    }

    private static func canonicalReceipt(_ id: UUID, type: String, for binding: PracticeSyncBinding,
                                         in db: Database) throws -> PracticeSyncStoredOperation? {
        let variants = try PracticeBookingSync.variants(for: id, in: db)
        guard variants.count == 1, let receipt = variants.first, receipt.operation.recordType == type,
              try !PracticeBookingSync.isQuarantined(id, in: db)
        else { return nil }
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        return receipt
    }

    private static func validate(_ rows: [RowValue], binding: PracticeSyncBinding?, liveIDs: Set<UUID>,
                                 in db: Database) throws {
        guard !rows.isEmpty else { return }
        guard Set(rows.map { $0.choice.visit }).count == rows.count,
              Set(rows.map(\.paidID)).count == rows.count
        else { throw PracticeBackupError.damaged }
        let ledger = try LedgerRecords.entries(in: db)
        let bookingHistory = try Dictionary(grouping: BookingRecords.operations(in: db), by: \.appointmentID)
        let bookings = BookingSchedule.project(bookingHistory.values.flatMap { $0 })
        let plans = try PlannedAttendeeRecords.plans(in: db)
        let pending = try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox"))
        let quarantined = try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM practice_sync_received WHERE quarantined = 1"))
        let otherLedger = try binding.map {
            try PracticeLedgerSyncReplay.unprojectedRecords(for: $0, includingQuarantined: true, in: db).map(\.entry)
        } ?? []
        let observed = try binding.map { try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: $0, in: db) } ?? [:]
        let bookingChanges = try binding.map { try PracticeSoloAttendanceTypedOutbox.pendingBookingChanges(for: $0, in: db) } ?? []
        let currentPaid = try binding.map { try PracticeSoloPrepaidAttendanceSyncInbox.records(for: $0, in: db) } ?? []

        for row in rows {
            let choice = row.choice
            let visit = choice.visit
            guard let paidOperation = try PracticeSoloPrepaidAttendanceWireEvidence.operation(for: row.paidID, in: db)
            else { throw PracticeBackupError.damaged }
            let paid = try PracticeSoloPrepaidAttendanceSyncWire.decode(paidOperation)
            let noShowOperation = PracticeSyncOperation(id: choice.noShowID, recordType: PracticeSoloAttendanceSyncWire.recordType,
                                                        payloadJSON: row.noShowPayload)
            let noShow = try PracticeSoloAttendanceSyncWire.decode(noShowOperation)
            let (booking, purchase) = try PracticeSoloPrepaidAttendanceWireEvidence.originalRows(for: paid, in: db)
            let ids: Set<UUID> = [choice.id, paid.id, noShow.id]
            let touches: (LedgerEntry) -> Bool = {
                PracticeSoloPrepaidAttendanceWireEvidence.touches($0, visit: visit, purchase: purchase.id)
            }
            let history = ledger.filter(touches)
            guard PracticeDirectPrepaidBaselineMembership.purchase(in: purchase.entry)?.sessions == 1,
                  paid.appointmentID == visit, noShow.appointmentID == visit, paid.clientID == noShow.clientID,
                  noShow.decision.kind == .noShow, noShow.decision.scheduled == paid.decision.scheduled,
                  noShow.proof.bookingCreateID == booking.id, noShow.proof.bookingCreateDigest == paid.proof.bookingCreateDigest,
                  choice.matches(paid: paidOperation, noShow: noShowOperation, paidRecord: paid, noShowRecord: noShow),
                  try PracticeLedgerSyncWire.stored(noShow.id, in: db)?.payload == noShow.ledger.payload,
                  try PracticeLedgerSyncWire.stored(choice.id, in: db)?.payload == choice.ledger.payload,
                  Set(history.map(\.id)) == ids, !otherLedger.contains(where: touches),
                  pending.isDisjoint(with: ids.union([purchase.id])),
                  quarantined.isDisjoint(with: ids.union([booking.id, purchase.id])),
                  bookingHistory[visit] == [booking], bookings.first(where: { $0.id == visit })?.overlappingBookingIDs.isEmpty == true,
                  !bookingChanges.contains(visit), !plans.conflicts.contains(visit),
                  plans.settled[visit]?.dropIns.isEmpty != false, plans.settled[visit]?.away.contains(.client(paid.clientID)) != true
            else { throw PracticeBackupError.damaged }

            let relatedPaid = currentPaid.filter { $0.visit == visit || $0.purchase == purchase.id }
            if liveIDs.contains(choice.id), let binding {
                guard relatedPaid.count == 1, let claim = relatedPaid.first, claim.installed, !claim.quarantined,
                      claim.receipt.operation == paidOperation,
                      try canonicalReceipt(paid.id, type: paidOperation.recordType, for: binding, in: db) == claim.receipt,
                      try PracticeDirectPrepaidBaselineMembership.confirms(purchase, for: binding, in: db),
                      let create = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(booking.id, for: binding, in: db),
                      PracticeSoloPrepaidAttendanceSyncWire.matchesWitnesses(paid, bookingCreate: create, purchase: purchase),
                      try PracticeSoloAttendanceSyncInbox.isReady(booking, in: db),
                      observed[visit] == [noShow.id]
                else { throw PracticeBackupError.damaged }
            } else if !relatedPaid.isEmpty || observed[visit] != nil {
                // Receipt identities from the prior generation stay historical.
                throw PracticeBackupError.damaged
            }

            let projection = LedgerSnapshot([purchase.entry] + history, bookingClients: [visit: paid.clientID], groupBookingRevisions: [:])
            let debit = choice.outcome.chosenOperationID == paid.id ? 1 : 0
            guard let package = projection.credits.records[purchase.id], let outcome = projection.outcomes[visit],
                  outcome.headIDs == [choice.id], outcome.decision == choice.outcome.decision, !outcome.needsResolution,
                  !projection.hasPendingOutcome(visit), projection.soloPackageConflicts.isEmpty,
                  projection.soloPackageClaims[purchase.id, default: 0] == debit,
                  projection.remainingSoloSessions(in: package) == 1 - debit
            else { throw PracticeBackupError.damaged }
        }
    }
}
