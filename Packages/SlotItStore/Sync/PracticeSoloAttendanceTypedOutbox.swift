import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// The ordinary dispatcher does not query this closed queue.
    public func pendingTypedSoloAttendanceSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeSoloAttendanceTypedOutbox.pending(for: binding, in: self, db: $0) }
    }

    public func acknowledgeExactTypedSoloAttendanceSyncOperations(_ receipts: [PracticeSyncStoredOperation],
                                                                 for binding: PracticeSyncBinding) throws {
        _ = try db.write { try PracticeSoloAttendanceTypedOutbox.acknowledge(receipts, for: binding, in: self, db: $0) }
    }
}

enum PracticeSoloAttendanceTypedOutbox {
    static let table = "practice_sync_first_solo_attendance_outbox"
    static let migration = "practice-first-solo-attendance-outbox"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES ledger_outbox(op_id) ON DELETE CASCADE,
                envelope BLOB NOT NULL
            )
            """)
    }

    /// New eligible saves have one ordinary identity. The ledger keeps its
    /// original row, and the legacy enrollment remains available for other saves.
    static func enroll(_ entry: LedgerEntry, payload: Data, in db: Database) throws -> Bool {
        guard case .outcome(let outcome) = entry.fact, let decision = outcome.decision,
              decision.kind == .noShow || (decision.kind == .attended && decision.noCharge == true),
              let witnessed = outcome.observedBookingHeads, witnessed.count == 1, let rootID = witnessed.first,
              let clientID = entry.clientID,
              let state = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: state).acceptedBinding
        else { return false }
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil,
              try !pendingBookingChanges(for: binding, in: db).contains(outcome.appointmentID),
              let booking = try unchangedBookingReceipt(appointmentID: outcome.appointmentID, clientID: clientID,
                  time: decision.scheduled, rootID: rootID, binding: binding, in: db)
        else { return false }
        let receipt = try PracticeSoloAttendanceSyncWire.envelope(id: entry.id, ledgerPayload: payload, bookingCreate: booking, for: binding)
        // The closed codec can reject a shape that is still a valid local edit.
        guard (try? PracticeSoloAttendanceSyncWire.decode(receipt)) != nil else { return false }
        guard entry.id != binding.practiceID, try PracticeBookingSync.variants(for: entry.id, in: db).isEmpty
        else { throw PracticeSyncError.operationIdentityCollision }
        try insert(receipt, in: db)
        return true
    }

    static func insert(_ receipt: PracticeSyncStoredOperation, in db: Database) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?)", arguments: [receipt.operation.id, try encoder.encode(receipt)])
        try PracticeBookingSync.remember(receipt, asQuarantined: false, in: db)
    }

    static func pending(for binding: PracticeSyncBinding, includesMixedConflict: Bool = false,
                        allowsNoShowOnConcurrentStandaloneMove: Bool = false,
                        in store: PracticeStore, db: Database) throws -> [PracticeSyncStoredOperation] {
        let state = try PracticeBookingSyncEngineState.read(for: binding, in: db)
        guard (state?["replay_block"] as Data?) == nil, try !PracticeBookingSync.areWritesPaused(in: db) else { return [] }
        return try eligible(enrolled(for: binding, in: db), for: binding, includesMixedConflict: includesMixedConflict,
                            allowsNoShowOnConcurrentStandaloneMove: allowsNoShowOnConcurrentStandaloneMove, in: store, db: db)
    }

    @discardableResult
    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                            includesMixedConflict: Bool = false, allowsNoShowOnConcurrentStandaloneMove: Bool = false,
                            in store: PracticeStore, db: Database) throws -> Int {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let queued = Dictionary(uniqueKeysWithValues: try enrolled(for: binding, in: db).map { ($0.operation.id, $0) })
        var confirmed: [UUID: PracticeSyncStoredOperation] = [:]
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try PracticeSoloAttendanceSyncWire.decode(receipt)
            guard let original = queued[record.id] else {
                let known = try PracticeBookingSync.variants(for: record.id, in: db)
                guard known.isEmpty || known.contains(receipt) else { throw PracticeSyncError.operationIdentityCollision }
                continue
            }
            guard original == receipt else { throw PracticeSyncError.operationIdentityCollision }
            confirmed[record.id] = original
        }
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return 0 }
        var acknowledged = 0
        for receipt in try eligible(Array(confirmed.values), for: binding, includesMixedConflict: includesMixedConflict,
                                    allowsNoShowOnConcurrentStandaloneMove: allowsNoShowOnConcurrentStandaloneMove, in: store, db: db) {
            try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [receipt.operation.id])
            acknowledged += db.changesCount
        }
        return acknowledged
    }

    private static func enrolled(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try Row.fetchAll(db, sql: """
            SELECT enrolled.op_id, enrolled.envelope, ledger.payload FROM \(table) enrolled
            JOIN ledger_op ledger ON ledger.id = enrolled.op_id
            WHERE json_extract(CAST(enrolled.envelope AS TEXT), '$.operation.recordType') = ?
            ORDER BY ledger.created_at, ledger.id
            """, arguments: [PracticeSoloAttendanceSyncWire.recordType]).map { row in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let decoded = try PracticeSoloAttendanceSyncWire.decode(receipt)
            guard decoded.id == (try row.decode(forColumn: "op_id") as UUID),
                  decoded.ledger.payload == (try row.decode(forColumn: "payload") as Data)
            else { throw PracticeSyncError.operationIdentityCollision }
            return receipt
        }
    }

    private static func eligible(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                                 includesMixedConflict: Bool, allowsNoShowOnConcurrentStandaloneMove: Bool,
                                 in store: PracticeStore, db: Database) throws -> [PracticeSyncStoredOperation] {
        guard !receipts.isEmpty else { return [] }
        let snapshot = try store.ledgerSnapshot(db)
        let bookings = Dictionary(uniqueKeysWithValues: try store.bookingStates(in: db).map { ($0.id, $0) })
        let attendance = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)
        let pendingChanges = try pendingBookingChanges(for: binding, in: db)
        let witnesses = attendance.values.contains { $0.count > 1 }
            ? try PracticeSoloAttendanceConflictSync.witnesses(for: binding, in: db) : [:]
        return try receipts.filter { receipt in
            let record = try PracticeSoloAttendanceSyncWire.decode(receipt)
            let visit = record.appointmentID
            guard let booking = bookings[visit], booking.phase == .scheduled, booking.overlappingBookingIDs.isEmpty,
                  let outcome = snapshot.outcomes[visit],
                  snapshot.groupAttendance.reviews[visit] == nil,
                  !pendingChanges.contains(visit),
                  try !PracticeBookingSync.isQuarantined(record.id, in: db),
                  try PracticeBookingSync.variants(for: record.id, in: db) == [receipt]
            else { return false }
            let observed = attendance[visit, default: []]
            guard let create = try unchangedBookingReceipt(appointmentID: visit, clientID: record.clientID,
                time: record.decision.scheduled, rootID: record.proof.bookingCreateID, binding: binding, in: db) else {
                guard allowsNoShowOnConcurrentStandaloneMove, observed == [record.id], !snapshot.hasPendingOutcome(visit),
                      !outcome.needsResolution, outcome.headIDs == [record.id], outcome.decision == record.decision,
                      PracticeSoloAttendanceConflictSync.outcomeHistory(for: visit, in: snapshot.entries).map(\.id) == [record.id]
                else { return false }
                return try PracticeSoloAttendanceConflictSync.permitsConcurrentStandaloneMove(record,
                    booking: booking, entries: snapshot.entries, for: binding, in: db)
            }
            guard PracticeSoloAttendanceSyncWire.bookingCreateDigest(create) == record.proof.bookingCreateDigest
            else { return false }
            if includesMixedConflict, snapshot.heldAttendanceReviewPurchasesByVisit[visit] != nil {
                return try PracticeSoloMixedAttendanceConflictSync.exactOpenPair(for: visit, binding: binding,
                    snapshot: snapshot, allowingHeldChoice: true, in: store, db: db)?.noShow.receipt == receipt
            }
            guard !snapshot.hasPendingOutcome(visit) else { return false }
            if observed == [record.id], outcome.headIDs == [record.id], !outcome.needsResolution {
                return outcome.decision == record.decision
            }
            return try PracticeSoloAttendanceConflictSync.permitsDelivery(of: receipt, with: witnesses[visit, default: []],
                observed: observed, history: PracticeSoloAttendanceConflictSync.outcomeHistory(for: visit, in: snapshot.entries),
                outcome: outcome, booking: booking, binding: binding, in: db)
        }
    }

    static func pendingBookingChanges(for binding: PracticeSyncBinding, in db: Database) throws -> Set<UUID> {
        let waiting = try PracticeBookingSync.stagedOperations(for: binding, in: db)
        let held = try PracticeBookingSync.heldOperations(in: db)
        return Set((waiting + held).map(\.appointmentID))
    }

    static func unchangedBookingReceipt(appointmentID: UUID, clientID: UUID, time: AppointmentTime, rootID: UUID,
                                        binding: PracticeSyncBinding, in db: Database) throws -> PracticeSyncStoredOperation? {
        let history = try BookingRecords.operations(in: db, appointmentID: appointmentID)
        guard history.count == 1, let root = history.first, root.id == rootID, root.kind == .create,
              root.predecessors.isEmpty, root.group == nil, root.standingSlotID == nil, root.occurrenceDate == nil,
              root.clientID == clientID, root.time == time,
              let receipt = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(rootID, for: binding, in: db),
              try PracticeBookingSyncWire.booking(receipt) == root,
              try PracticeSoloAttendanceSyncInbox.isReady(root, in: db)
        else { return nil }
        return receipt
    }
}
