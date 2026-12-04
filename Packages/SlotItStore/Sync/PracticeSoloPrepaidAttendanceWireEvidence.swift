import Foundation
import GRDB
import SlotItDomain

/// Historical evidence for a visit's first paid result. The operation and its exact
/// booking witness carry no old account, zone, or delivery state.
enum PracticeSoloPrepaidAttendanceWireEvidence {
    static let table = "ledger_paid_attendance_wire_evidence"
    static let migration = "dated-solo-paid-wire-evidence"
    static let baselineRecordType = "ledger-with-paid-attendance-wire-v2"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                ledger_op_id TEXT PRIMARY KEY NOT NULL REFERENCES ledger_op(id) ON DELETE CASCADE,
                payload_json TEXT NOT NULL
            )
            """)
    }

    static func record(_ receipt: PracticeSyncStoredOperation, for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        let decoded = try PracticeSoloPrepaidAttendanceSyncWire.decode(receipt)
        guard try !PracticeBookingSync.isQuarantined(decoded.id, in: db),
              try PracticeBookingSync.variants(for: decoded.id, in: db) == [receipt],
              let create = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(decoded.proof.bookingCreateID, for: binding, in: db)
        else { throw PracticeSyncImportError.unsupportedPayload }
        try PracticeBookingWireEvidence.retain(create.operation, in: db)
        _ = try originalRows(for: decoded, in: db)
        if let prior = try storedPayload(for: decoded.id, in: db) {
            guard prior.utf8.elementsEqual(receipt.operation.payloadJSON.utf8) else {
                throw PracticeSyncError.operationIdentityCollision
            }
            return
        }
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?)", arguments: [decoded.id, receipt.operation.payloadJSON])
    }

    static func matches(_ receipt: PracticeSyncStoredOperation, in db: Database) throws -> Bool {
        try storedPayload(for: receipt.operation.id, in: db)?.utf8.elementsEqual(receipt.operation.payloadJSON.utf8) == true
    }

    static func containsVisit(_ visit: UUID, in db: Database) throws -> Bool {
        try records(in: db).contains { $0.appointmentID == visit }
    }

    static func validateForExport(currentReceiptIDs: Set<UUID>, binding: PracticeSyncBinding?,
                                  verifiedSettledPaidIDs: Set<UUID>, in db: Database) throws {
        do {
            try validate(currentReceiptIDs: currentReceiptIDs, binding: binding, verifiedSettledPaidIDs: verifiedSettledPaidIDs, in: db)
        } catch PracticeBackupError.damaged {
            throw PracticeBackupError.attendanceChangesHeld
        }
    }

    static func validateRestored(verifiedSettledPaidIDs: Set<UUID>, in db: Database) throws {
        try validate(currentReceiptIDs: [], binding: nil, verifiedSettledPaidIDs: verifiedSettledPaidIDs, in: db)
    }

    private static func validate(currentReceiptIDs: Set<UUID>, binding: PracticeSyncBinding?,
                                 verifiedSettledPaidIDs: Set<UUID>, in db: Database) throws {
        let originals = try records(in: db)
        guard Set(originals.map(\.appointmentID)).count == originals.count else { throw PracticeBackupError.damaged }
        // The separate settlement validators account for the original outcomes,
        // exact choice evidence, and every effect on their purchases.
        let receipts = originals.filter { !verifiedSettledPaidIDs.contains($0.id) }
        guard !receipts.isEmpty else { return }
        let receiptsByPurchase = Dictionary(grouping: receipts, by: \.proof.purchaseID)

        let entries = try LedgerRecords.entries(in: db)
        let bookingOperations = try BookingRecords.operations(in: db)
        let bookingHistory = Dictionary(grouping: bookingOperations, by: \.appointmentID)
        let bookingStates = Dictionary(uniqueKeysWithValues: BookingSchedule.project(bookingOperations).map { ($0.id, $0) })
        let plans = try PlannedAttendeeRecords.plans(in: db)
        let pending = try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox"))
        let quarantined = try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM practice_sync_received WHERE quarantined = 1"))
        let bookingChanges = try binding.map { try PracticeSoloAttendanceTypedOutbox.pendingBookingChanges(for: $0, in: db) } ?? []
        let otherVisits = try binding.map { try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: $0, in: db) } ?? [:]
        let otherLedger = try binding.map {
            try PracticeLedgerSyncReplay.unprojectedRecords(for: $0, includingQuarantined: true, in: db)
        } ?? []
        for receipt in receipts {
            let (booking, purchase) = try originalRows(for: receipt, in: db)
            guard let related = receiptsByPurchase[purchase.id],
                  let terms = PracticeDirectPrepaidBaselineMembership.purchase(in: purchase.entry),
                  related.count <= terms.sessions
            else { throw PracticeBackupError.damaged }
            let siblingVisits = Set(related.map(\.appointmentID)).subtracting([receipt.appointmentID])
            let historical = entries.filter {
                guard Self.touches($0, visit: receipt.appointmentID, purchase: purchase.id) else { return false }
                // Each of these visits validates its own original bytes and successors.
                if case .outcome(let outcome) = $0.fact, siblingVisits.contains(outcome.appointmentID) { return false }
                return true
            }
            let requiresCurrent = currentReceiptIDs.contains(receipt.id)
            if requiresCurrent {
                guard historical.map(\.id) == [receipt.id],
                      bookingHistory[booking.appointmentID] == [booking],
                      try PracticeSoloAttendanceSyncInbox.isReady(booking, in: db)
                else { throw PracticeBackupError.damaged }
            }
            guard !pending.contains(receipt.id),
                  binding == nil || pending.isDisjoint(with: historical.map(\.id)),
                  quarantined.isDisjoint(with: [receipt.id, booking.id, purchase.id]),
                  bookingStates[receipt.appointmentID]?.overlappingBookingIDs.isEmpty == true,
                  !plans.conflicts.contains(receipt.appointmentID),
                  plans.settled[receipt.appointmentID]?.dropIns.isEmpty != false,
                  plans.settled[receipt.appointmentID]?.away.contains(.client(receipt.clientID)) != true,
                  !bookingChanges.contains(receipt.appointmentID),
                  otherVisits[receipt.appointmentID, default: []].isEmpty,
                  !otherLedger.contains(where: {
                      touches($0.entry, visit: receipt.appointmentID, purchase: purchase.id)
                  }),
                  historical.allSatisfy({ entry in
                      if entry.id == receipt.id { return true }
                      guard case .outcome(let outcome) = entry.fact else { return false }
                      let paymentPurchase = outcome.decision?.packagePayment?.purchaseID
                      return entry.clientID == receipt.clientID && outcome.appointmentID == receipt.appointmentID &&
                          outcome.predecessors.count == 1 && outcome.reviewedMoveClear == nil &&
                          outcome.personalTransferSettlementID == nil && outcome.directPrepaidSettlementID == nil &&
                          (paymentPurchase == nil || paymentPurchase == purchase.id)
                  })
            else { throw PracticeBackupError.damaged }

            let bookingClients = [receipt.appointmentID: receipt.clientID]
            let original = LedgerSnapshot([purchase.entry, receipt.ledger.entry], bookingClients: bookingClients, groupBookingRevisions: [:])
            guard let package = original.credits.records[purchase.id],
                  original.outcomes[receipt.appointmentID]?.headIDs == [receipt.id],
                  original.outcomes[receipt.appointmentID]?.decision == receipt.decision,
                  original.soloPackageClaims[purchase.id] == 1,
                  original.soloPackageConflicts.isEmpty,
                  original.remainingSoloSessions(in: package) == package.purchase.sessions - 1
            else { throw PracticeBackupError.damaged }

            if historical.count > 1 {
                // An unbound restored copy may have made ordinary same-visit
                // successors. Preserve the original evidence and validate the
                // current linear history without reinterpreting it as a receipt.
                let current = LedgerSnapshot([purchase.entry] + historical, bookingClients: bookingClients, groupBookingRevisions: [:])
                guard current.outcomes[receipt.appointmentID]?.headIDs.count == 1,
                      current.outcomes[receipt.appointmentID]?.needsResolution == false,
                      !current.hasPendingOutcome(receipt.appointmentID),
                      current.soloPackageClaims[purchase.id, default: 0] <= 1,
                      current.soloPackageConflicts.isEmpty
                else { throw PracticeBackupError.damaged }
            }
        }
    }

    static func touches(_ entry: LedgerEntry, visit: UUID, purchase: UUID) -> Bool {
        switch entry.fact {
        case .outcome(let outcome) where outcome.appointmentID == visit: return true
        case .groupAttendance(let outcome) where outcome.appointmentID == visit: return true
        case .billing(let revision):
            if case .visit(let id, _) = revision.change, id == visit { return true }
        default: break
        }
        return PracticeLedgerSyncReplay.dependencies(entry, predecessors: []).contains(purchase)
    }

    static func originalRows(for receipt: PracticeSoloPrepaidAttendanceSyncWire.Record, in db: Database) throws
        -> (BookingOperation, PracticeLedgerSyncWire.Record) {
        let proof = receipt.proof
        guard try PracticeLedgerSyncWire.stored(receipt.id, in: db)?.payload == receipt.ledger.payload,
              let bookingPayload = try PracticeBookingWireEvidence.installedPayload(for: proof.bookingCreateID, in: db),
              let purchase = try PracticeLedgerSyncWire.stored(proof.purchaseID, in: db),
              purchase.entry.clientID == receipt.clientID,
              let terms = PracticeDirectPrepaidBaselineMembership.purchase(in: purchase.entry),
              terms.package.duration == receipt.decision.scheduled.duration
        else { throw PracticeBackupError.damaged }
        let create = PracticeSyncOperation(id: proof.bookingCreateID, recordType: PracticeBookingSyncWire.recordType,
                                           payloadJSON: bookingPayload)
        let booking = try PracticeBookingSyncWire.booking(create)
        guard PracticeSoloPrepaidAttendanceSyncWire.matchesWitnesses(receipt, bookingCreate: create, purchase: purchase),
              booking.kind == .create, booking.predecessors.isEmpty, booking.group == nil,
              booking.standingSlotID == nil, booking.occurrenceDate == nil,
              booking.appointmentID == receipt.appointmentID, booking.clientID == receipt.clientID,
              booking.time == receipt.decision.scheduled,
              try BookingRecords.operations(in: db, appointmentID: booking.appointmentID).contains(booking)
        else { throw PracticeBackupError.damaged }
        return (booking, purchase)
    }

    private static func records(in db: Database) throws -> [PracticeSoloPrepaidAttendanceSyncWire.Record] {
        try Row.fetchAll(db, sql: "SELECT ledger_op_id, payload_json FROM \(table)").map { row in
            let operation = PracticeSyncOperation(id: row["ledger_op_id"], recordType: PracticeSoloPrepaidAttendanceSyncWire.recordType,
                                                  payloadJSON: row["payload_json"])
            return try PracticeSoloPrepaidAttendanceSyncWire.decode(operation)
        }
    }

    static func operation(for id: UUID, in db: Database) throws -> PracticeSyncOperation? {
        try storedPayload(for: id, in: db).map {
            PracticeSyncOperation(id: id, recordType: PracticeSoloPrepaidAttendanceSyncWire.recordType, payloadJSON: $0)
        }
    }

    private static func storedPayload(for id: UUID, in db: Database) throws -> String? {
        try String.fetchOne(db, sql: "SELECT payload_json FROM \(table) WHERE ledger_op_id = ?", arguments: [id])
    }
}
