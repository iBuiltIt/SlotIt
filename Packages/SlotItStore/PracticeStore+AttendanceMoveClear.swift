import Foundation
import GRDB
import SlotItDomain

public struct TerminalAttendanceClearReview: Equatable, Sendable {
    public struct Clear: Equatable, Sendable {
        public let recordedAttendance: AttendanceDecision
        public let reviewedBookingTime: AppointmentTime
        public let competingMoveIDs: Set<UUID>
    }

    public let appointmentID: UUID
    public let bookingTime: AppointmentTime
    public let bookingHeads: Set<UUID>
    public let outcomeHeads: Set<UUID>
    public let clears: [UUID: Clear]
}

extension PracticeStore {
    /// Compare a terminal Clear with later booking changes while the saved
    /// ledger remains intact. The comparison has no settlement action yet.
    public func terminalAttendanceClearReview(appointmentID: UUID) throws -> TerminalAttendanceClearReview? {
        try db.read { db in
            try terminalAttendanceClearReview(for: ledgerBooking(appointmentID, in: db), snapshot: ledgerSnapshot(db), in: db)
        }
    }

    // Internal authoring foundation. A stale terminal Clear still needs a
    // native comparison and a new settlement action before this is exposed.
    func clearRecordedAttendanceAfterMove(_ review: AttendanceMoveReview, note: String, id: UUID) throws {
        let note = note.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.isEmpty, review.outcomeHeads.count == 1 else { throw AttendanceError.invalidEntry }
        let context = OutcomeOperation.ReviewedMoveClear(bookingHeads: review.bookingHeads,
            bookingTime: review.bookingTime, competingMoveIDs: review.competingMoveIDs)
        let operation = OutcomeOperation(appointmentID: review.appointmentID, decision: nil,
            predecessors: review.outcomeHeads, note: note, reviewedMoveClear: context)

        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            if let saved = snapshot.byID[id] {
                guard case .outcome(let prior) = saved.fact, prior == operation,
                      let outcomeID = review.outcomeHeads.first,
                      case .outcome(let previous) = snapshot.byID[outcomeID]?.fact,
                      previous.decision == review.recordedAttendance,
                      try AttendanceMoveClearRecords.contains(id, in: db)
                else { throw AttendanceError.invalidEntry }
                return
            }

            guard try !PracticeBookingSync.areWritesPaused(in: db),
                  try Data.fetchOne(db, sql: "SELECT replay_block FROM practice_sync_engine WHERE id = 1") == nil
            else { throw PracticeSyncError.headChanged }
            let booking = try ledgerBooking(review.appointmentID, in: db)
            guard snapshot.groupAttendance.reviews[booking.id]?.blocksBookingEdit != true,
                  try attendanceMoveReview(for: booking, snapshot: snapshot, in: db) == review,
                  try PracticeBookingSync.hasReadyBooking(for: booking.id, in: db)
            else { throw AttendanceError.outcomeChanged }
            let history = try BookingRecords.operations(in: db, appointmentID: booking.id)
            let knownIDs = Set(history.map(\.id)).union(review.outcomeHeads)
            for dependency in knownIDs where try PracticeBookingSync.isQuarantined(dependency, in: db) {
                throw AttendanceError.outcomeNeedsReview
            }
            guard try PracticeBookingSync.variants(for: id, in: db).isEmpty,
                  try !Self.containsBaselineOperationID(id, in: db)
            else { throw AttendanceError.invalidEntry }
            let impact = try correctionImpact(booking: booking, expectedHeads: review.outcomeHeads,
                                              replacement: nil, snapshot: snapshot)
            guard let previous = impact.previous, AttendanceMoveClearRecords.isZeroEffect(previous),
                  impact.proposed == nil, impact.balanceChangeInQuarterUnits == 0
            else { throw AttendanceError.appointmentNotEligible }
            let entry = LedgerEntry(id: id, clientID: booking.clientID, recordedAt: now(), fact: .outcome(operation))
            try LedgerRecords.append(entry, in: db)
            try AttendanceMoveClearRecords.record(id, in: db)
        }
    }

    func terminalAttendanceClearReview(for booking: BookingState, snapshot: LedgerSnapshot, in db: Database) throws
        -> TerminalAttendanceClearReview? {
        guard booking.canEdit, booking.group == nil, let time = booking.time,
              let outcome = snapshot.outcomes[booking.id], outcome.decision == nil, !outcome.needsResolution,
              !snapshot.hasPendingOutcome(booking.id) else { return nil }
        let outcomes = AttendanceMoveRecords.outcomes(for: booking.id, clientID: booking.clientID, entries: snapshot.entries)
        let terminals = AttendanceMoveClearRecords.terminalClears(from: outcome.headIDs, in: outcomes)
        guard !terminals.isEmpty else { return nil }
        let history = try BookingRecords.operations(in: db, appointmentID: booking.id)
        var comparisons: [UUID: TerminalAttendanceClearReview.Clear] = [:]
        for id in terminals {
            guard let clear = outcomes[id] else { continue }
            let reviewedHeads: Set<UUID>
            let reviewedTime: AppointmentTime
            if let evidence = clear.reviewedMoveClear {
                guard try AttendanceMoveClearRecords.contains(id, in: db) else { throw AttendanceError.outcomeNeedsReview }
                reviewedHeads = Set(evidence.bookingHeads)
                reviewedTime = evidence.bookingTime
            } else if let evidence = try AttendanceSequentialClearRecords.evidence(for: id, in: db) {
                guard let root = history.first(where: { $0.id == evidence.bookingCreateID })
                else { throw AttendanceError.outcomeNeedsReview }
                reviewedHeads = [root.id]
                reviewedTime = root.time
            } else {
                continue
            }
            guard let parent = clear.predecessors.first, let previous = outcomes[parent]?.decision
            else { throw AttendanceError.outcomeNeedsReview }
            let moves = AttendanceMoveCausality.unreviewedMovesForClear(in: booking, history: history, outcomes: outcomes,
                clearID: id, reviewedBookingHeads: reviewedHeads)
            if !moves.isEmpty {
                comparisons[id] = .init(recordedAttendance: previous, reviewedBookingTime: reviewedTime, competingMoveIDs: moves)
            }
        }
        guard !comparisons.isEmpty else { return nil }
        return TerminalAttendanceClearReview(appointmentID: booking.id, bookingTime: time, bookingHeads: booking.headIDs,
                                             outcomeHeads: outcome.headIDs, clears: comparisons)
    }
}

enum AttendanceMoveClearRecords {
    static let migration = "attendance-move-reviewed-clear"
    static let table = "appointment_attendance_reviewed_clear"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                ledger_op_id TEXT PRIMARY KEY NOT NULL REFERENCES ledger_op(id) ON DELETE CASCADE
            )
            """)
    }

    static func contains(_ id: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE ledger_op_id = ?)", arguments: [id]) == true
    }

    static func record(_ id: UUID, in db: Database) throws {
        try db.execute(sql: "INSERT INTO \(table) (ledger_op_id) VALUES (?)", arguments: [id])
    }

    static func terminalClears(from heads: Set<UUID>, in outcomes: [UUID: OutcomeOperation]) -> Set<UUID> {
        var pending = Array(heads)
        var visited: Set<UUID> = []
        var clears: Set<UUID> = []
        while let id = pending.popLast() {
            guard visited.insert(id).inserted, let operation = outcomes[id] else { continue }
            if let selected = operation.chosenOperationID {
                pending.append(selected)
            } else if operation.decision == nil {
                clears.insert(id)
            }
        }
        return clears
    }

    static func isZeroEffect(_ decision: AttendanceDecision) -> Bool {
        (decision.kind == .noShow || (decision.kind == .attended && decision.noCharge == true))
            && decision.quarterUnits == 0 && decision.value == 0 && decision.packagePayment == nil
            && !decision.chargedMissedVisit
    }

    static func validateRestoredContext(bookings: [UUID: BookingOperation], ledger: [UUID: LedgerEntry], in db: Database) throws {
        var coverage = try Set(UUID.fetchAll(db, sql: "SELECT ledger_op_id FROM \(table)"))
        let bookingParents = bookings.mapValues(\.predecessors)
        for entry in ledger.values {
            guard case .outcome(let clear) = entry.fact, let evidence = clear.reviewedMoveClear else { continue }
            let heads = Set(evidence.bookingHeads)
            let moves = Set(evidence.competingMoveIDs)
            let expected = OutcomeOperation.ReviewedMoveClear(bookingHeads: heads, bookingTime: evidence.bookingTime,
                                                              competingMoveIDs: moves)
            guard coverage.remove(entry.id) != nil, clear.decision == nil, clear.chosenOperationID == nil,
                  clear.refundContext == nil, clear.personalTransferSettlementID == nil, clear.observedBookingHeads == nil,
                  clear.predecessors.count == 1, let parent = clear.predecessors.first, let previous = ledger[parent],
                  previous.clientID == entry.clientID, let clientID = entry.clientID, case .outcome(let recorded) = previous.fact,
                  recorded.appointmentID == clear.appointmentID, let decision = recorded.decision, isZeroEffect(decision),
                  evidence == expected, !heads.isEmpty, !moves.isEmpty,
                  let ancestry = AttendanceMoveCausality.ancestry(of: heads, in: bookingParents)
            else { throw PracticeBackupError.damaged }
            let history = ancestry.compactMap { bookings[$0] }
            guard history.allSatisfy({ $0.appointmentID == clear.appointmentID && $0.clientID == clientID
                && $0.group == nil && $0.standingSlotID == nil }),
                  let booking = BookingSchedule.project(history).first, booking.canEdit, booking.headIDs == heads,
                  booking.time == evidence.bookingTime
            else { throw PracticeBackupError.damaged }
            let outcomes = AttendanceMoveRecords.outcomes(for: clear.appointmentID, clientID: clientID,
                                                          entries: Array(ledger.values))
            let competing = AttendanceMoveCausality.competingMoves(in: booking, history: history, outcomes: outcomes,
                                                                  outcomeHeads: [parent], decision: decision)
            guard competing == moves else { throw PracticeBackupError.damaged }
        }
        guard coverage.isEmpty else { throw PracticeBackupError.damaged }
    }
}
