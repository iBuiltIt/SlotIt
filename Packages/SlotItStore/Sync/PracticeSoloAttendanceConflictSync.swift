import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// Closed replay for standalone first outcomes from the exact same unchanged
    /// booking. The ordinary receiver and the move/Clear paths remain separate.
    func applyReceivedUnchangedSoloAttendanceConflictOperations(_ operations: [PracticeSyncStoredOperation],
                                                               for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil
            else { throw PracticeSyncError.headChanged }
            try PracticeSoloAttendanceSyncInbox.remember(operations, for: binding, in: db)
            try PracticeSoloAttendanceConflictSync.applyReady(for: binding, in: self, db: db)
        }
    }
}

enum PracticeSoloAttendanceConflictSync {
    struct Witness {
        let receipt: PracticeSyncStoredOperation
        let record: PracticeSoloAttendanceSyncWire.Record
        let quarantined: Bool
        let installed: Bool

        var id: UUID { record.id }
    }

    static func witnesses(for binding: PracticeSyncBinding, in db: Database) throws -> [UUID: [Witness]] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined, ledger.id IS NOT NULL AS installed
            FROM practice_sync_received received LEFT JOIN ledger_op ledger ON ledger.id = received.op_id
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
            ORDER BY received.op_id, received.envelope
            """, arguments: [PracticeSoloAttendanceSyncWire.recordType])
        let witnesses = try rows.map { row in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            return try Witness(receipt: receipt, record: PracticeSoloAttendanceSyncWire.decode(receipt),
                               quarantined: row.decode(forColumn: "quarantined"), installed: row.decode(forColumn: "installed"))
        }
        return Dictionary(grouping: witnesses, by: { $0.record.appointmentID })
    }

    static func outcomeHistory(for visit: UUID, in entries: [LedgerEntry]) -> [LedgerEntry] {
        entries.filter { entry in
            switch entry.fact {
            case .outcome(let outcome): outcome.appointmentID == visit
            case .groupAttendance(let outcome): outcome.appointmentID == visit
            default: false
            }
        }
    }

    /// A root's journal entry is only proof for a matching immutable ledger row.
    /// An unapplied receipt can join the pair, but a ledger-only row cannot.
    static func hasExactEvidence(_ roots: [Witness], for binding: PracticeSyncBinding,
                                 state: BookingState?, in db: Database) throws -> Bool {
        guard let first = roots.first, roots.count == 1 || isPair(roots) else { return false }
        for root in roots {
            guard !root.quarantined, try PracticeBookingSync.variants(for: root.id, in: db) == [root.receipt]
            else { return false }
            if root.installed {
                guard try PracticeLedgerSyncWire.stored(root.id, in: db)?.payload == root.record.ledger.payload
                else { return false }
            }
        }
        return try PracticeSoloAttendanceSyncInbox.hasReadyBooking(for: first.record, state: state, binding: binding,
                                                                   in: db, allowsMovedBooking: false)
    }

    static func isPair(_ roots: [Witness]) -> Bool {
        guard roots.count == 2 else { return false }
        let first = roots[0].record, second = roots[1].record
        return first.id != second.id && Set([first.decision.kind, second.decision.kind]) == [.attended, .noShow] &&
            first.clientID == second.clientID && first.appointmentID == second.appointmentID &&
            first.decision.scheduled == second.decision.scheduled &&
            first.proof.bookingCreateID == second.proof.bookingCreateID &&
            first.proof.bookingCreateDigest == second.proof.bookingCreateDigest
    }

    /// The originating peer can still send and acknowledge its exact immutable
    /// root after the matching rival or their explicit decision reaches this copy.
    static func permitsDelivery(of receipt: PracticeSyncStoredOperation, with roots: [Witness],
                                observed: Set<UUID>, history: [LedgerEntry], outcome: OutcomeState,
                                booking: BookingState, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let rootIDs = Set(roots.map(\.id))
        guard isPair(roots), roots.allSatisfy(\.installed), roots.contains(where: { $0.receipt == receipt }),
              try hasExactEvidence(roots, for: binding, state: booking, in: db),
              try !hasSequentialClear(for: booking.id, binding: binding, in: db)
        else { return false }
        let successors = history.filter { !rootIDs.contains($0.id) }
        if successors.isEmpty {
            return observed == rootIDs && outcome.headIDs == rootIDs && outcome.needsResolution
        }
        guard successors.count == 1, let successor = successors.first,
              observed == rootIDs.union([successor.id]), outcome.headIDs == [successor.id], !outcome.needsResolution,
              case .outcome(let operation) = successor.fact, operation.predecessors == rootIDs, operation.note == nil,
              operation.refundContext == nil, operation.personalTransferSettlementID == nil, operation.reviewedMoveClear == nil,
              let selection = roots.first(where: { $0.id == operation.chosenOperationID }),
              successor.clientID == selection.record.clientID, operation.decision == selection.record.decision,
              operation.observedBookingHeads == [selection.record.proof.bookingCreateID],
              let exact = try PracticeLedgerSyncWire.stored(successor.id, in: db),
              try !PracticeBookingSync.isQuarantined(successor.id, in: db)
        else { return false }
        return try PracticeBookingSync.variants(for: successor.id, in: db) == [PracticeLedgerSyncWire.envelope(exact, for: binding)]
    }

    private static func hasSequentialClear(for visit: UUID, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let rows = try Data.fetchAll(db, sql: """
            SELECT envelope FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?
            """, arguments: [PracticeSoloAttendanceClearSyncWire.recordType])
        return try rows.contains { bytes in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            return try PracticeSoloAttendanceClearSyncWire.decode(receipt).appointmentID == visit
        }
    }

    static func hasUnreviewedEvidence(for visit: UUID, heads: Set<UUID>, in db: Database) throws -> Bool {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding,
              let roots = try witnesses(for: binding, in: db)[visit],
              roots.contains(where: { heads.contains($0.id) })
        else { return false }
        return roots.contains { !$0.installed || $0.quarantined }
    }

    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws {
        let candidates = try witnesses(for: binding, in: db).filter { $0.value.contains { !$0.installed } }
        guard !candidates.isEmpty else { return }
        let entries = try LedgerRecords.entries(in: db)
        let held = try PracticeSoloAttendanceTypedOutbox.pendingBookingChanges(for: binding, in: db)
        let observed = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)
        let states = Dictionary(uniqueKeysWithValues: try store.bookingStates(in: db).map { ($0.id, $0) })
        for (visit, roots) in candidates {
            let history = outcomeHistory(for: visit, in: entries)
            guard !held.contains(visit), observed[visit] == Set(roots.map(\.id)),
                  Set(history.map(\.id)) == Set(roots.filter(\.installed).map(\.id)),
                  try !hasSequentialClear(for: visit, binding: binding, in: db),
                  try hasExactEvidence(roots, for: binding, state: states[visit], in: db)
            else { continue }
            for root in roots where !root.installed {
                guard try !PracticeStore.containsBaselineOperationID(root.id, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                try store.validateLedgerEntry(root.record.ledger.entry, in: db)
                try PracticeLedgerSyncWire.insert(root.record.ledger, in: db)
            }
        }
    }
}
