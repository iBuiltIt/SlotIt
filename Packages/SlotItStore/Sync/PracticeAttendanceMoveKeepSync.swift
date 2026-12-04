import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    public func keepConnectedRecordedAttendanceAfterMove(_ review: AttendanceMoveReview,
                                                           for binding: PracticeSyncBinding,
                                                           id: UUID = UUID()) throws {
        try db.write { db in
            try requireSoloAttendanceTrialBinding(binding, in: db)
            try PracticeAttendanceMoveKeepSync.save(review, id: id, for: binding, in: self, db: db)
        }
    }

    @discardableResult
    func applyReceivedAttendanceMoveKeepSyncOperations(_ operations: [PracticeSyncStoredOperation],
                                                        for binding: PracticeSyncBinding) throws -> Int {
        try db.write { db in
            try requireSoloAttendanceTrialBinding(binding, in: db)
            try PracticeAttendanceMoveKeepSync.remember(operations, for: binding, in: db)
            return try PracticeAttendanceMoveKeepSync.applyReady(for: binding, in: self, db: db)
        }
    }
}

enum PracticeAttendanceMoveKeepSync {
    static let recordType = "dated-solo-attendance-move-keep-v1"
    static let migration = "practice-attendance-move-keep-sync"
    static let table = "practice_sync_attendance_move_keep"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES \(AttendanceMoveRecords.keepTable)(id) ON DELETE CASCADE,
                envelope BLOB NOT NULL,
                pending INTEGER NOT NULL CHECK(pending IN (0, 1))
            );
            """)
    }

    struct Payload: Codable {
        let bookingCreateID: UUID
        let moveID: UUID
        let noShowID: UUID
        let bookingCreateDigest: String
        let moveDigest: String
        let noShowDigest: String
    }

    struct Record {
        let operation: PracticeSyncOperation
        let payload: Payload
        let keep: AttendanceMoveRecords.Keep

        var id: UUID { operation.id }
        var dependencyIDs: [UUID] { [payload.bookingCreateID, payload.moveID, payload.noShowID] }
    }

    struct Dependencies {
        let bookingCreate: PracticeSyncStoredOperation
        let move: PracticeSyncStoredOperation
        let noShow: PracticeSyncStoredOperation
    }

    struct VerifiedPair {
        let bookingCreate: BookingOperation
        let move: BookingOperation
        let noShow: PracticeSoloAttendanceSyncWire.Record

        var review: AttendanceMoveReview {
            AttendanceMoveReview(appointmentID: move.appointmentID, bookingTime: move.time,
                recordedAttendance: noShow.decision, bookingHeads: [move.id], outcomeHeads: [noShow.id], competingMoveIDs: [move.id])
        }
    }

    static func decode(_ receipt: PracticeSyncStoredOperation) throws -> Record {
        try decode(receipt.operation)
    }

    static func decode(_ operation: PracticeSyncOperation) throws -> Record {
        guard operation.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
        guard let payload = try? JSONDecoder().decode(Payload.self, from: Data(operation.payloadJSON.utf8)),
              Set([operation.id, payload.bookingCreateID, payload.moveID, payload.noShowID]).count == 4,
              [payload.bookingCreateDigest, payload.moveDigest, payload.noShowDigest].allSatisfy({
                  $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
              })
        else { throw PracticeSyncImportError.unsupportedPayload }
        let keep = try AttendanceMoveRecords.Keep(moveID: payload.moveID, noShowID: payload.noShowID)
        return Record(operation: operation, payload: payload, keep: keep)
    }

    @discardableResult
    static func validate(_ record: Record, bookingCreate: PracticeSyncOperation, move: PracticeSyncOperation,
                         noShow: PracticeSyncOperation) throws -> VerifiedPair {
        let payload = record.payload
        guard bookingCreate.id == payload.bookingCreateID, move.id == payload.moveID, noShow.id == payload.noShowID,
              digest(bookingCreate) == payload.bookingCreateDigest, digest(move) == payload.moveDigest,
              digest(noShow) == payload.noShowDigest else { throw PracticeSyncImportError.unsupportedPayload }
        let root = try PracticeBookingSyncWire.booking(bookingCreate)
        let moved = try PracticeBookingSyncWire.booking(move)
        let outcome = try PracticeSoloAttendanceSyncWire.decode(noShow)
        guard root.kind == .create, root.predecessors.isEmpty, root.group == nil, root.standingSlotID == nil, root.occurrenceDate == nil,
              moved.kind == .move, moved.predecessors == [root.id], moved.group == nil, moved.standingSlotID == nil, moved.occurrenceDate == nil,
              moved.observedOutcomeHeads == [], root.time != moved.time,
              root.appointmentID == moved.appointmentID, root.appointmentID == outcome.appointmentID,
              root.clientID == moved.clientID, root.clientID == outcome.clientID,
              outcome.proof.bookingCreateID == root.id, outcome.proof.bookingCreateDigest == payload.bookingCreateDigest,
              outcome.decision.kind == .noShow, outcome.decision.scheduled == root.time
        else { throw PracticeSyncImportError.unsupportedPayload }
        return VerifiedPair(bookingCreate: root, move: moved, noShow: outcome)
    }

    private static func digest(_ operation: PracticeSyncOperation) -> String {
        PracticeSoloAttendanceSyncWire.bookingCreateDigest(operation)
    }

    static func save(_ review: AttendanceMoveReview, id: UUID, for binding: PracticeSyncBinding,
                     in store: PracticeStore, db: Database) throws {
        if let prior = try installedReceipt(id, in: db) {
            try PracticeBookingSync.requireAddress(prior, for: binding)
            let record = try decode(prior)
            guard try PracticeBookingSync.variants(for: id, in: db) == [prior],
                  try !PracticeBookingSync.isQuarantined(id, in: db),
                  try AttendanceMoveRecords.keep(id: id, in: db) == record.keep,
                  let evidence = try acknowledgedDependencies(for: record, binding: binding, in: db),
                  try verify(record, evidence).review == review
            else { throw PracticeSyncError.operationIdentityCollision }
            return
        }
        guard id != binding.practiceID, try AttendanceMoveRecords.keep(id: id, in: db) == nil,
              try !PracticeStore.containsBaselineOperationID(id, in: db),
              try PracticeBookingSync.variants(for: id, in: db).isEmpty
        else { throw PracticeSyncError.operationIdentityCollision }

        let booking = try store.ledgerBooking(review.appointmentID, in: db)
        let snapshot = try store.ledgerSnapshot(db)
        guard try store.attendanceMoveReview(for: booking, snapshot: snapshot, in: db) == review,
              review.bookingHeads.count == 1, let moveID = review.bookingHeads.first,
              review.competingMoveIDs == [moveID], review.outcomeHeads.count == 1, let noShowID = review.outcomeHeads.first,
              let noShow = try exactNoShow(noShowID, binding: binding, in: db),
              let bookingCreate = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(
                PracticeSoloAttendanceSyncWire.decode(noShow).proof.bookingCreateID, for: binding, in: db),
              let move = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(moveID, for: binding, in: db)
        else { throw AttendanceError.outcomeChanged }
        let payload = Payload(bookingCreateID: bookingCreate.operation.id, moveID: moveID, noShowID: noShowID,
                              bookingCreateDigest: digest(bookingCreate.operation), moveDigest: digest(move.operation),
                              noShowDigest: digest(noShow.operation))
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let operation = PracticeSyncOperation(id: id, recordType: recordType,
                                             payloadJSON: String(decoding: try encoder.encode(payload), as: UTF8.self))
        let receipt = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
        let record = try decode(operation)
        guard let evidence = try acknowledgedDependencies(for: record, binding: binding, in: db) else {
            throw AttendanceError.outcomeChanged
        }
        let pair = try verify(record, evidence)
        guard pair.review == review, try isCurrent(pair, booking: booking, snapshot: snapshot, for: binding, in: db)
        else { throw AttendanceError.outcomeChanged }
        try PracticeBookingSync.remember(receipt, asQuarantined: false, in: db)
        try install(record, receipt: receipt, pending: true, in: db)
    }

    static func remember(_ operations: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                         in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        for receipt in operations {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let operation = receipt.operation
            guard operation.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
            let known = try PracticeBookingSync.variants(for: operation.id, in: db)
            if known.contains(receipt) { continue }
            for prior in known { try PracticeBookingSync.requireAddress(prior, for: binding, allowBaseline: true) }
            if try !known.isEmpty || operation.id == binding.practiceID || AttendanceMoveRecords.keep(id: operation.id, in: db) != nil
                || PracticeStore.containsBaselineOperationID(operation.id, in: db) {
                try quarantine(receipt, in: db)
            } else {
                try PracticeBookingSync.remember(receipt, asQuarantined: (try? decode(receipt)) == nil, in: db)
            }
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Int {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return 0 }
        let candidates = try journal(in: db).filter { !$0.quarantined && !$0.installed }
        guard !candidates.isEmpty else { return 0 }
        let bookings = Dictionary(uniqueKeysWithValues: try store.bookingStates(in: db).map { ($0.id, $0) })
        let snapshot = try store.ledgerSnapshot(db)
        var inserted = 0
        for candidate in candidates {
            let receipt = candidate.receipt
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try decode(receipt)
            do {
                if try reservesOperationID(record.id, in: db) || PracticeStore.containsBaselineOperationID(record.id, in: db) {
                    try quarantine(receipt, in: db)
                    continue
                }
                guard try PracticeBookingSync.variants(for: record.id, in: db) == [receipt],
                      let evidence = try acknowledgedDependencies(for: record, binding: binding, in: db)
                else { continue }
                let pair = try verify(record, evidence)
                guard let booking = bookings[pair.move.appointmentID], let outcome = snapshot.outcomes[booking.id] else { continue }
                if booking.headIDs == [pair.move.id], outcome.headIDs == [pair.noShow.id] {
                    guard try isCurrent(pair, booking: booking, snapshot: snapshot, for: binding, in: db),
                          try store.attendanceMoveReview(for: booking, snapshot: snapshot, includingKept: true, in: db) == pair.review
                    else { continue }
                }
                // A verified earlier pair can be kept as history. Its row is meaningful only for that earlier frontier.
                try install(record, receipt: receipt, pending: false, in: db)
                inserted += 1
            } catch PracticeSyncImportError.unsupportedPayload {
                try quarantine(receipt, in: db)
            }
        }
        return inserted
    }

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return [] }
        return try Data.fetchAll(db, sql: "SELECT envelope FROM \(table) WHERE pending ORDER BY op_id").compactMap { data in
            let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: data)
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try decode(receipt)
            guard try !PracticeBookingSync.isQuarantined(record.id, in: db),
                  try PracticeBookingSync.variants(for: record.id, in: db) == [receipt],
                  try AttendanceMoveRecords.keep(id: record.id, in: db) == record.keep,
                  try acknowledgedDependencies(for: record, binding: binding, in: db) != nil
            else { return nil }
            return receipt
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                            in db: Database) throws {
        let eligible = try pending(for: binding, in: db)
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let id = try decode(receipt).id
            if let installed = try installedReceipt(id, in: db) {
                guard installed == receipt else { throw PracticeSyncError.operationIdentityCollision }
            }
            if eligible.contains(receipt) {
                try db.execute(sql: "UPDATE \(table) SET pending = 0 WHERE op_id = ?", arguments: [id])
            }
        }
    }

    static func acknowledgedChoices(for binding: PracticeSyncBinding, in db: Database) throws -> [Record] {
        try PracticeBookingSync.requireBinding(binding, in: db)
        let records = try journal(in: db).map { row in
            guard !row.quarantined, row.installed, !row.pending else { throw PracticeBackupError.attendanceChangesHeld }
            let receipt = row.receipt
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try decode(receipt)
            guard try installedReceipt(record.id, in: db) == receipt,
                  try PracticeBookingSync.variants(for: record.id, in: db) == [receipt],
                  try AttendanceMoveRecords.keep(id: record.id, in: db) == record.keep,
                  try acknowledgedDependencies(for: record, binding: binding, in: db) != nil
            else { throw PracticeBackupError.attendanceChangesHeld }
            return record
        }
        guard try Int.fetchOne(db, sql: "SELECT count(*) FROM \(table)") == records.count
        else { throw PracticeBackupError.attendanceChangesHeld }
        return records
    }

    static func acknowledgedDependencies(for record: Record, binding: PracticeSyncBinding,
                                         in db: Database) throws -> Dependencies? {
        let payload = record.payload
        guard let root = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(payload.bookingCreateID, for: binding, in: db),
              let move = try PracticeSoloAttendanceSyncInbox.exactBookingReceipt(payload.moveID, for: binding, in: db),
              let noShow = try exactNoShow(payload.noShowID, binding: binding, in: db)
        else { return nil }
        let evidence = Dependencies(bookingCreate: root, move: move, noShow: noShow)
        let pair = try verify(record, evidence)
        let history = try BookingRecords.operations(in: db, appointmentID: pair.move.appointmentID)
        guard history.contains(pair.bookingCreate), history.contains(pair.move),
              try PracticeLedgerSyncWire.stored(payload.noShowID, in: db)?.payload == pair.noShow.ledger.payload,
              try Bool.fetchOne(db, sql: """
                  SELECT NOT EXISTS(SELECT 1 FROM appointment_outbox WHERE op_id IN (?, ?))
                     AND NOT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)
                  """, arguments: [payload.bookingCreateID, payload.moveID, payload.noShowID]) == true
        else { return nil }
        return evidence
    }

    static func permitsSuppression(_ id: UUID, in db: Database) throws -> Bool {
        let operation = try installedReceipt(id, in: db)?.operation ?? PracticeAttendanceMoveKeepWireEvidence.operation(for: id, in: db)
        guard let operation else { return true }
        let ids = try decode(operation).dependencyIDs + [id]
        return try !ids.contains { try PracticeBookingSync.isQuarantined($0, in: db) }
    }

    static func reservesOperationID(_ id: UUID, in db: Database) throws -> Bool {
        try AttendanceMoveRecords.keep(id: id, in: db) != nil
    }

    private static func exactNoShow(_ id: UUID, binding: PracticeSyncBinding, in db: Database) throws -> PracticeSyncStoredOperation? {
        let known = try PracticeBookingSync.variants(for: id, in: db)
        guard known.count == 1, let receipt = known.first, receipt.operation.recordType == PracticeSoloAttendanceSyncWire.recordType,
              try !PracticeBookingSync.isQuarantined(id, in: db) else { return nil }
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        return receipt
    }

    private static func verify(_ record: Record, _ evidence: Dependencies) throws -> VerifiedPair {
        try validate(record, bookingCreate: evidence.bookingCreate.operation, move: evidence.move.operation, noShow: evidence.noShow.operation)
    }

    private static func isCurrent(_ pair: VerifiedPair, booking: BookingState, snapshot: LedgerSnapshot,
                                  for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        let visit = booking.id
        let outcomes = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)
        let ledger = PracticeSoloAttendanceConflictSync.outcomeHistory(for: visit, in: snapshot.entries)
        guard outcomes[visit] == [pair.noShow.id], ledger.map(\.id) == [pair.noShow.id],
              try !PracticeSoloAttendanceTypedOutbox.pendingBookingChanges(for: binding, in: db).contains(visit)
        else { return false }
        return try PracticeSoloAttendanceConflictSync.permitsConcurrentStandaloneMove(pair.noShow, booking: booking,
            entries: snapshot.entries, for: binding, in: db)
    }

    private struct JournalRow {
        let receipt: PracticeSyncStoredOperation
        let installed: Bool
        let pending: Bool
        let quarantined: Bool
    }

    private static func journal(in db: Database) throws -> [JournalRow] {
        try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined, installed.op_id IS NOT NULL AS installed,
                   coalesce(installed.pending, 0) AS pending
            FROM practice_sync_received received LEFT JOIN \(table) installed ON installed.op_id = received.op_id
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
            ORDER BY received.op_id, received.envelope
            """, arguments: [recordType]).map { row in
                try JournalRow(receipt: JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope")),
                               installed: row.decode(forColumn: "installed"), pending: row.decode(forColumn: "pending"),
                               quarantined: row.decode(forColumn: "quarantined"))
            }
    }

    private static func installedReceipt(_ id: UUID, in db: Database) throws -> PracticeSyncStoredOperation? {
        try Data.fetchOne(db, sql: "SELECT envelope FROM \(table) WHERE op_id = ?", arguments: [id])
            .map { try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: $0) }
    }

    private static func install(_ record: Record, receipt: PracticeSyncStoredOperation, pending: Bool, in db: Database) throws {
        try AttendanceMoveRecords.record(record.keep, id: record.id, in: db)
        let envelope = try JSONEncoder().encode(receipt)
        try db.execute(sql: "INSERT INTO \(table) VALUES (?, ?, ?)", arguments: [record.id, envelope, pending])
        guard try installedReceipt(record.id, in: db) == receipt else { throw PracticeSyncError.operationIdentityCollision }
    }

    private static func quarantine(_ receipt: PracticeSyncStoredOperation, in db: Database) throws {
        try PracticeBookingSync.remember(receipt, asQuarantined: true, in: db)
        try db.execute(sql: "UPDATE practice_sync_received SET quarantined = 1 WHERE op_id = ?", arguments: [receipt.operation.id])
    }
}
