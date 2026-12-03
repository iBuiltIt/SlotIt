import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// Closed Store replay for the first zero-effect shape. Ordinary sync
    /// does not dispatch this stream yet.
    func applyReceivedFirstSoloAttendanceSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                        for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
            else { throw PracticeSyncError.headChanged }
            try PracticeSoloAttendanceSyncInbox.remember(operations, for: binding, in: db)
            try PracticeSoloAttendanceSyncInbox.applyReady(for: binding, in: self, db: db)
            try applyStagedBookingSyncOperations(for: binding, in: db)
            _ = try PracticeSoloAttendanceClearSyncInbox.applyReady(for: binding, in: self, db: db)
        }
    }

    /// The standalone trial receives only the unchanged, no-charge shape.
    func applyReceivedUnchangedNoChargeSoloAttendanceSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                                    for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
            else { throw PracticeSyncError.headChanged }
            for entry in operations {
                try PracticeBookingSync.requireAddress(entry, for: binding)
                let record = try PracticeSoloAttendanceSyncWire.decode(entry)
                guard record.decision.kind == .attended, record.decision.noCharge == true
                else { throw PracticeSyncImportError.unsupportedPayload }
            }
            try PracticeSoloAttendanceSyncInbox.remember(operations, for: binding, in: db)
            try PracticeSoloAttendanceSyncInbox.applyReady(for: binding, in: self, db: db, unchangedNoChargeOnly: true)
        }
    }
}

enum PracticeSoloAttendanceSyncInbox {
    static func remember(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                         in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        for receipt in operations {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try PracticeSoloAttendanceSyncWire.decode(receipt)
            let known = try PracticeBookingSync.variants(for: record.id, in: db)
            if known.contains(receipt) { continue }
            if let prior = known.first {
                try PracticeBookingSync.quarantine(prior, and: receipt, for: binding, in: db)
            } else {
                guard record.id != binding.practiceID, try !PracticeStore.containsBaselineOperationID(record.id, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                try PracticeBookingSync.remember(receipt, asQuarantined: false, in: db)
            }
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database,
                           unchangedNoChargeOnly: Bool = false) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let pending = try staged(for: binding, in: db)
        guard !pending.isEmpty else { return }
        let blockedVisits = try existingLedgerVisits(for: binding, in: db)
        let states = Dictionary(uniqueKeysWithValues: try store.bookingStates(in: db).map { ($0.id, $0) })
        let heldBookings = try unchangedNoChargeOnly
            ? PracticeSoloAttendanceTypedOutbox.pendingBookingChanges(for: binding, in: db)
            : Set(PracticeBookingSync.heldOperations(in: db).map(\.appointmentID))
        for (visit, candidates) in Dictionary(grouping: pending, by: { $0.record.appointmentID }) {
            guard candidates.count == 1, let candidate = candidates.first, !candidate.quarantined,
                  !blockedVisits.contains(visit), !heldBookings.contains(visit),
                  !unchangedNoChargeOnly || (candidate.record.decision.kind == .attended && candidate.record.decision.noCharge == true),
                  try hasReadyBooking(for: candidate.record, state: states[visit], binding: binding, in: db,
                                      allowsMovedBooking: !unchangedNoChargeOnly)
            else { continue }
            guard try !PracticeStore.containsBaselineOperationID(candidate.record.id, in: db)
            else { throw PracticeSyncError.operationIdentityCollision }
            let ledger = candidate.record.ledger
            try store.validateLedgerEntry(ledger.entry, in: db)
            try PracticeLedgerSyncWire.insert(ledger, in: db)
        }
    }

    private static func staged(for binding: PracticeSyncBinding, in db: Database) throws
        -> [(record: PracticeSoloAttendanceSyncWire.Record, quarantined: Bool)] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT envelope, quarantined FROM practice_sync_received received
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
              AND NOT EXISTS(SELECT 1 FROM ledger_op WHERE id = received.op_id)
            ORDER BY op_id, envelope
            """, arguments: [PracticeSoloAttendanceSyncWire.recordType])
        return try rows.map { row in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            return try (PracticeSoloAttendanceSyncWire.decode(receipt), row.decode(forColumn: "quarantined"))
        }
    }

    private static func existingLedgerVisits(for binding: PracticeSyncBinding, in db: Database) throws -> Set<UUID> {
        func visit(for entry: LedgerEntry) -> UUID? {
            switch entry.fact {
            case .outcome(let outcome): outcome.appointmentID
            case .groupAttendance(let outcome): outcome.appointmentID
            default: nil
            }
        }
        var visits = try Set(LedgerRecords.entries(in: db).compactMap(visit))
        let stagedLedger = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received received
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
              AND NOT EXISTS(SELECT 1 FROM ledger_op WHERE id = received.op_id)
            """, arguments: [PracticeLedgerSyncWire.recordType])
        for bytes in stagedLedger {
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            try PracticeBookingSync.requireAddress(receipt, for: binding, allowBaseline: true)
            if let visit = try visit(for: PracticeLedgerSyncWire.decode(receipt).entry) { visits.insert(visit) }
        }
        return visits
    }

    private static func hasReadyBooking(for record: PracticeSoloAttendanceSyncWire.Record, state: BookingState?,
                                        binding: PracticeSyncBinding, in db: Database, allowsMovedBooking: Bool) throws -> Bool {
        let rootID = record.proof.bookingCreateID
        guard let receipt = try exactBookingReceipt(rootID, for: binding, in: db) else { return false }
        let root = try PracticeBookingSyncWire.booking(receipt)
        guard root.kind == .create, root.predecessors.isEmpty, root.group == nil, root.standingSlotID == nil,
              root.occurrenceDate == nil, root.appointmentID == record.appointmentID, root.clientID == record.clientID,
              root.time == record.decision.scheduled,
              PracticeSoloAttendanceSyncWire.bookingCreateDigest(receipt) == record.proof.bookingCreateDigest
        else { throw PracticeSyncImportError.unsupportedPayload }

        let history = try BookingRecords.operations(in: db, appointmentID: record.appointmentID)
        guard history.contains(root), let state, state.phase == .scheduled, state.overlappingBookingIDs.isEmpty,
              try isReady(root, in: db)
        else { return false }
        if history.count == 1 { return state.headIDs == [root.id] }

        // The directly competing move can already be saved locally or fetched
        // from the peer. It must carry positive evidence about what it saw.
        guard allowsMovedBooking, history.count == 2, state.heads.count == 1, let move = state.heads.first,
              move.kind == .move, move.predecessors == [root.id], move.time != root.time,
              let observed = move.observedOutcomeHeads, observed.isEmpty || observed == [record.id],
              let moveReceipt = try exactBookingReceipt(move.id, for: binding, in: db)
        else { return false }
        return try PracticeBookingSyncWire.booking(moveReceipt) == move
    }

    static func exactBookingReceipt(_ id: UUID, for binding: PracticeSyncBinding, in db: Database) throws
        -> PracticeSyncStoredOperation? {
        guard try !PracticeBookingSync.isQuarantined(id, in: db) else { return nil }
        let receipts = try PracticeBookingSync.variants(for: id, in: db)
        guard receipts.count == 1, let receipt = receipts.first, receipt.operation.id == id,
              receipt.operation.recordType == PracticeBookingSyncWire.recordType, !receipt.isBaseline else { return nil }
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        return receipt
    }

    static func isReady(_ root: BookingOperation, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT NOT EXISTS(SELECT 1 FROM appointment_outbox WHERE op_id = ?) AND EXISTS(
                SELECT 1 FROM current_client client JOIN client_profile_op profile ON profile.client_id = client.client_id
                WHERE client.client_id = ? AND client.has_profile_conflict = 0 AND profile.predecessor_id IS NULL
                  AND NOT EXISTS(SELECT 1 FROM practice_data_outbox WHERE client_op_id = profile.id)
                  AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = profile.id AND quarantined)
            )
            """, arguments: [root.id, root.clientID]) == true
    }
}
