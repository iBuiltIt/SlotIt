import Foundation
import GRDB
import SlotItDomain

public struct AttendanceMoveReview: Equatable, Sendable {
    public let appointmentID: UUID
    public let bookingTime: AppointmentTime
    public let recordedAttendance: AttendanceDecision
    public let bookingHeads: Set<UUID>
    public let outcomeHeads: Set<UUID>
    public let competingMoveIDs: Set<UUID>
}

extension PracticeStore {
    public func attendanceMoveReview(appointmentID: UUID) throws -> AttendanceMoveReview? {
        try db.read { db in
            try attendanceMoveReview(for: ledgerBooking(appointmentID, in: db), snapshot: ledgerSnapshot(db), in: db)
        }
    }

    /// Preserve the booked time and recorded outcome while settling these exact heads.
    public func keepRecordedAttendanceAfterMove(_ review: AttendanceMoveReview, id: UUID = UUID()) throws {
        try db.write { db in
            let keep = try AttendanceMoveRecords.Keep(review)
            if let saved = try AttendanceMoveRecords.keep(id: id, in: db) {
                guard saved == keep else { throw AttendanceError.outcomeChanged }
                return
            }
            guard try !PracticeBookingSync.areWritesPaused(in: db) else { throw PracticeSyncError.headChanged }
            let booking = try ledgerBooking(review.appointmentID, in: db)
            guard try attendanceMoveReview(for: booking, snapshot: ledgerSnapshot(db), in: db) == review
            else { throw AttendanceError.outcomeChanged }
            try AttendanceMoveRecords.record(keep, id: id, in: db)
        }
    }

    func requireReviewedAttendanceMove(for booking: BookingState, snapshot: LedgerSnapshot, in db: Database) throws {
        guard try attendanceMoveReview(for: booking, snapshot: snapshot, in: db) == nil,
              try terminalAttendanceClearReview(for: booking, snapshot: snapshot, in: db) == nil
        else { throw AttendanceError.outcomeNeedsReview }
    }

    func observedBookingHeads(for decision: AttendanceDecision?, booking: BookingState) -> Set<UUID>? {
        guard decision?.kind.isCancellation == false, booking.group == nil, booking.canEdit,
              booking.heads.allSatisfy({ $0.standingSlotID == nil }) else { return nil }
        return booking.headIDs
    }

    func attendanceMoveReview(for booking: BookingState, snapshot: LedgerSnapshot, includingKept: Bool = false,
                              in db: Database) throws
        -> AttendanceMoveReview? {
        guard booking.group == nil, booking.canEdit, let time = booking.time,
              let outcome = snapshot.outcomes[booking.id], !outcome.needsResolution, !snapshot.hasPendingOutcome(booking.id),
              let decision = outcome.decision, decision.scheduled != time, !decision.kind.isCancellation else { return nil }
        let outcomes = AttendanceMoveRecords.outcomes(for: booking.id, clientID: booking.clientID, entries: snapshot.entries)
        // A paired payment release changes how the visit is paid. The original
        // attendance still determines whether a later move saw that attendance.
        let attendanceHeads = Set(outcome.headIDs.flatMap { id -> Set<UUID> in
            guard let operation = outcomes[id], operation.directPrepaidSettlementID != nil else { return [id] }
            return operation.predecessors
        })
        guard attendanceHeads.contains(where: { outcomes[$0]?.observedBookingHeads != nil }) else { return nil }
        let history = try BookingRecords.operations(in: db, appointmentID: booking.id)
        let moves = AttendanceMoveCausality.competingMoves(in: booking, history: history, outcomes: outcomes,
                                                           outcomeHeads: attendanceHeads, decision: decision)
        guard !moves.isEmpty else { return nil }
        let review = AttendanceMoveReview(appointmentID: booking.id, bookingTime: time, recordedAttendance: decision,
                                          bookingHeads: booking.headIDs, outcomeHeads: outcome.headIDs, competingMoveIDs: moves)
        if !includingKept, try AttendanceMoveRecords.contains(AttendanceMoveRecords.Keep(review), in: db) { return nil }
        return review
    }
}

enum AttendanceMoveRecords {
    static let migration = "attendance-move-causality"
    static let contextTable = "appointment_move_outcome_context"
    static let keepTable = "appointment_attendance_keep"

    struct Keep: Equatable {
        let bookingOperationID: UUID
        let bookingHeads: Data
        let outcomeHeads: Data

        init(_ review: AttendanceMoveReview) throws {
            guard let anchor = review.bookingHeads.min(by: { $0.uuidString < $1.uuidString }) else {
                throw AttendanceError.outcomeChanged
            }
            bookingOperationID = anchor
            bookingHeads = try AttendanceMoveRecords.encode(review.bookingHeads)
            outcomeHeads = try AttendanceMoveRecords.encode(review.outcomeHeads)
        }

        init(moveID: UUID, noShowID: UUID) throws {
            bookingOperationID = moveID
            bookingHeads = try AttendanceMoveRecords.encode([moveID])
            outcomeHeads = try AttendanceMoveRecords.encode([noShowID])
        }

        init(row: Row) {
            bookingOperationID = row["booking_op_id"]
            bookingHeads = row["booking_heads"]
            outcomeHeads = row["outcome_heads"]
        }
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(contextTable) (
                booking_op_id TEXT PRIMARY KEY NOT NULL REFERENCES appointment_op(id) ON DELETE CASCADE,
                outcome_heads BLOB NOT NULL
            );
            CREATE TABLE \(keepTable) (
                id TEXT PRIMARY KEY NOT NULL,
                booking_op_id TEXT NOT NULL REFERENCES appointment_op(id) ON DELETE CASCADE,
                booking_heads BLOB NOT NULL,
                outcome_heads BLOB NOT NULL
            );
            CREATE INDEX appointment_attendance_keep_booking ON \(keepTable)(booking_op_id);
            """)
    }

    static func encode(_ heads: Set<UUID>) throws -> Data {
        try JSONEncoder().encode(heads.sorted { $0.uuidString < $1.uuidString })
    }

    static func decode(_ data: Data) throws -> Set<UUID> {
        let heads = try JSONDecoder().decode([UUID].self, from: data)
        let result = Set(heads)
        guard result.count == heads.count else { throw AttendanceError.invalidEntry }
        return result
    }

    static func outcomes(for visitID: UUID, clientID: UUID, entries: [LedgerEntry]) -> [UUID: OutcomeOperation] {
        Dictionary(uniqueKeysWithValues: entries.compactMap { entry in
            guard entry.clientID == clientID, case .outcome(let operation) = entry.fact,
                  operation.appointmentID == visitID else { return nil }
            return (entry.id, operation)
        })
    }

    static func contains(_ keep: Keep, in db: Database) throws -> Bool {
        let ids = try UUID.fetchAll(db, sql: """
            SELECT id FROM \(keepTable) WHERE booking_op_id = ? AND booking_heads = ? AND outcome_heads = ?
            """, arguments: [keep.bookingOperationID, keep.bookingHeads, keep.outcomeHeads])
        return try ids.contains { try PracticeAttendanceMoveKeepSync.permitsSuppression($0, in: db) }
    }

    static func keep(id: UUID, in db: Database) throws -> Keep? {
        try Row.fetchOne(db, sql: "SELECT * FROM \(keepTable) WHERE id = ?", arguments: [id]).map(Keep.init(row:))
    }

    static func record(_ keep: Keep, id: UUID, in db: Database) throws {
        try db.execute(sql: "INSERT INTO \(keepTable) VALUES (?, ?, ?, ?)",
                       arguments: [id, keep.bookingOperationID, keep.bookingHeads, keep.outcomeHeads])
    }

    static func validateRestoredContext(bookings: [UUID: BookingOperation], ledger: [UUID: LedgerEntry], in db: Database) throws {
        func matchesOutcome(_ id: UUID, booking: BookingOperation) -> Bool {
            guard let entry = ledger[id], entry.clientID == booking.clientID, case .outcome(let outcome) = entry.fact
            else { return false }
            return outcome.appointmentID == booking.appointmentID
        }
        for booking in bookings.values {
            guard let observed = booking.observedOutcomeHeads else { continue }
            guard booking.kind == .move, booking.group == nil, booking.standingSlotID == nil,
                  observed.allSatisfy({ matchesOutcome($0, booking: booking) }) else { throw PracticeBackupError.damaged }
        }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM \(keepTable)") {
            let keep = Keep(row: row)
            let bookingHeads = try decode(keep.bookingHeads)
            let outcomeHeads = try decode(keep.outcomeHeads)
            guard let booking = bookings[keep.bookingOperationID], booking.group == nil, booking.standingSlotID == nil,
                  keep.bookingOperationID == bookingHeads.min(by: { $0.uuidString < $1.uuidString }),
                  try keep.bookingHeads == encode(bookingHeads), try keep.outcomeHeads == encode(outcomeHeads),
                  bookingHeads.allSatisfy({ bookings[$0]?.appointmentID == booking.appointmentID }),
                  !outcomeHeads.isEmpty, outcomeHeads.allSatisfy({ matchesOutcome($0, booking: booking) })
            else { throw PracticeBackupError.damaged }
        }
    }
}
