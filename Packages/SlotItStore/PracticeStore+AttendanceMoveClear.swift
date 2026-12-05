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
    public let canSettle: Bool
}

extension PracticeStore {
    /// Compare a terminal Clear with later booking changes while retaining the saved ledger.
    public func terminalAttendanceClearReview(appointmentID: UUID) throws -> TerminalAttendanceClearReview? {
        try db.read { db in
            try terminalAttendanceClearReview(for: ledgerBooking(appointmentID, in: db), snapshot: ledgerSnapshot(db), in: db)
        }
    }

    /// Keep the visit cleared while acknowledging the exact later moves in this review.
    public func settleTerminalAttendanceClear(_ review: TerminalAttendanceClearReview, id: UUID = UUID()) throws {
        guard review.canSettle else { throw AttendanceError.outcomeChanged }
        let comparison = OutcomeOperation.ReviewedMoveClear(bookingHeads: review.bookingHeads, bookingTime: review.bookingTime,
            competingMoveIDs: Set(review.clears.values.flatMap(\.competingMoveIDs)))
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let booking = try ledgerBooking(review.appointmentID, in: db)
            let outcomes = AttendanceMoveRecords.outcomes(for: booking.id, clientID: booking.clientID, entries: snapshot.entries)
            guard let source = AttendanceMoveClearRecords.ordinaryClear(parents: review.outcomeHeads, in: outcomes)
            else { throw AttendanceError.outcomeChanged }
            let operation = OutcomeOperation(appointmentID: booking.id, decision: nil, predecessors: review.outcomeHeads,
                note: AttendanceMoveClearRecords.terminalChoiceNote, reviewedMoveClear: nil,
                terminalClearChoice: .init(clearIDs: source.clearIDs, comparison: comparison))
            if let prior = snapshot.byID[id] {
                guard prior.clientID == booking.clientID, prior.fact == .outcome(operation)
                else { throw PracticeSyncError.operationIdentityCollision }
                return
            }
            guard try !PracticeBookingSync.areWritesPaused(in: db),
                  try Data.fetchOne(db, sql: "SELECT replay_block FROM practice_sync_engine WHERE id = 1") == nil
            else { throw PracticeSyncError.headChanged }
            guard try terminalAttendanceClearReview(for: booking, snapshot: snapshot, in: db) == review,
                  try PracticeBookingSync.hasReadyBooking(for: booking.id, in: db)
            else { throw AttendanceError.outcomeChanged }
            guard try PracticeBookingSync.variants(for: id, in: db).isEmpty, try !Self.containsBaselineOperationID(id, in: db)
            else { throw PracticeSyncError.operationIdentityCollision }
            let bookings = Dictionary(uniqueKeysWithValues: try BookingRecords.operations(in: db, appointmentID: booking.id)
                .map { ($0.id, $0) })
            let entry = LedgerEntry(id: id, clientID: booking.clientID, recordedAt: now(), fact: .outcome(operation))
            guard AttendanceMoveClearRecords.validTerminalChoice(entry, operation: operation, bookings: bookings, ledger: snapshot.byID)
            else { throw AttendanceError.outcomeChanged }
            try LedgerRecords.append(entry, in: db)
        }
    }

    // Earlier typed Clears use separate portable evidence.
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
            let ordinary = AttendanceMoveClearRecords.ordinaryClear(head: id, in: outcomes)
            let reviewedHeads: Set<UUID>
            let reviewedTime: AppointmentTime
            let previous: AttendanceDecision
            if let ordinary {
                reviewedHeads = Set(ordinary.comparison.bookingHeads)
                reviewedTime = ordinary.comparison.bookingTime
                previous = ordinary.attendance
            } else {
                if let paid = clear.reviewedPaidMove, !paid.keepsAttendance {
                    reviewedHeads = Set(paid.comparison.bookingHeads)
                    reviewedTime = paid.comparison.bookingTime
                } else if let evidence = clear.reviewedMoveClear {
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
                guard let parent = clear.predecessors.first, let decision = outcomes[parent]?.decision
                else { throw AttendanceError.outcomeNeedsReview }
                previous = decision
            }
            let moves = AttendanceMoveCausality.unreviewedMovesForClear(in: booking, history: history, outcomes: outcomes,
                clearID: id, reviewedBookingHeads: reviewedHeads, alsoObservedClearIDs: ordinary?.clearIDs ?? [])
            if !moves.isEmpty {
                comparisons[id] = .init(recordedAttendance: previous, reviewedBookingTime: reviewedTime, competingMoveIDs: moves)
            }
        }
        guard !comparisons.isEmpty else { return nil }
        let source = AttendanceMoveClearRecords.ordinaryClear(parents: outcome.headIDs, in: outcomes)
        let dependencies = booking.headIDs.union(outcome.headIDs).union(source?.clearIDs ?? [])
            .union(comparisons.values.flatMap(\.competingMoveIDs))
        let canSettle = source != nil && snapshot.groupAttendance.reviews[booking.id]?.blocksBookingEdit != true
        let hasQuarantinedDependency = try dependencies.contains { try PracticeBookingSync.isQuarantined($0, in: db) }
        return TerminalAttendanceClearReview(appointmentID: booking.id, bookingTime: time, bookingHeads: booking.headIDs,
                                             outcomeHeads: outcome.headIDs, clears: comparisons,
                                             canSettle: canSettle && !hasQuarantinedDependency)
    }
}

enum AttendanceMoveClearRecords {
    static let migration = "attendance-move-reviewed-clear"
    static let table = "appointment_attendance_reviewed_clear"
    static let terminalChoiceNote = "Kept attendance cleared after the move"

    struct OrdinaryClear {
        let clearIDs: Set<UUID>
        let comparison: OutcomeOperation.ReviewedMoveClear
        let attendance: AttendanceDecision
    }

    static func ordinaryClear(head id: UUID, in outcomes: [UUID: OutcomeOperation]) -> OrdinaryClear? {
        var current = id
        var visited: Set<UUID> = []
        while visited.insert(current).inserted, let head = outcomes[current], head.decision == nil {
            if let selected = head.chosenOperationID {
                guard head.predecessors.contains(selected) else { return nil }
                current = selected
                continue
            }
            if let choice = head.terminalClearChoice {
                return ordinaryClear(ids: Set(choice.clearIDs), comparison: choice.comparison, in: outcomes)
            }
            if let clear = head.reviewedPaidMove, !clear.keepsAttendance {
                return ordinaryClear(ids: [current], comparison: clear.comparison, in: outcomes)
            }
            return nil
        }
        return nil
    }

    private static func ordinaryClear(ids: Set<UUID>, comparison: OutcomeOperation.ReviewedMoveClear,
                                      in outcomes: [UUID: OutcomeOperation]) -> OrdinaryClear? {
        let prior = ids.compactMap { clearID -> AttendanceDecision? in
            guard let clear = outcomes[clearID], clear.decision == nil, clear.reviewedPaidMove?.keepsAttendance == false,
                  let parent = clear.predecessors.first, let decision = outcomes[parent]?.decision, !decision.kind.isCancellation
            else { return nil }
            return decision
        }
        guard let attendance = prior.first, prior.count == ids.count, prior.allSatisfy({ $0 == attendance }) else { return nil }
        return OrdinaryClear(clearIDs: ids, comparison: comparison, attendance: attendance)
    }

    static func ordinaryClear(parents: Set<UUID>, in outcomes: [UUID: OutcomeOperation])
        -> (clearIDs: Set<UUID>, branches: [UUID: OrdinaryClear])? {
        let branches = Dictionary(uniqueKeysWithValues: parents.compactMap { id in
            ordinaryClear(head: id, in: outcomes).map { (id, $0) }
        })
        guard let first = branches.values.first, branches.count == parents.count,
              branches.values.allSatisfy({ $0.attendance == first.attendance }) else { return nil }
        return (Set(branches.values.flatMap(\.clearIDs)), branches)
    }

    static func validTerminalChoiceShape(_ operation: OutcomeOperation, id: UUID) -> Bool {
        guard let choice = operation.terminalClearChoice else { return false }
        let clears = Set(choice.clearIDs), comparison = choice.comparison
        let heads = Set(comparison.bookingHeads), moves = Set(comparison.competingMoveIDs)
        return operation.decision == nil && operation.note == terminalChoiceNote && operation.chosenOperationID == nil &&
            operation.reviewedMoveClear == nil && operation.reviewedPaidMove == nil && operation.observedBookingHeads == nil &&
            operation.personalTransferSettlementID == nil && operation.directPrepaidSettlementID == nil &&
            operation.ordinaryDirectPrepaidRelease == nil && operation.refundContext == nil &&
            !operation.predecessors.isEmpty && !operation.predecessors.contains(id) &&
            !clears.isEmpty && !heads.isEmpty && !moves.isEmpty && !clears.union(heads).union(moves).contains(id) &&
            choice == .init(clearIDs: clears, comparison: .init(bookingHeads: heads, bookingTime: comparison.bookingTime,
                                                               competingMoveIDs: moves))
    }

    static func validTerminalChoice(_ entry: LedgerEntry, operation: OutcomeOperation, bookings: [UUID: BookingOperation],
                                    ledger: [UUID: LedgerEntry]) -> Bool {
        guard validTerminalChoiceShape(operation, id: entry.id), let choice = operation.terminalClearChoice,
              let clientID = entry.clientID else { return false }
        let heads = Set(choice.comparison.bookingHeads)
        let bookingsByParent = bookings.mapValues(\.predecessors)
        guard let ancestry = AttendanceMoveCausality.ancestry(of: heads, in: bookingsByParent) else { return false }
        let history = ancestry.compactMap { bookings[$0] }
        guard history.allSatisfy({ $0.appointmentID == operation.appointmentID && $0.clientID == clientID && $0.group == nil }),
              let booking = BookingSchedule.project(history).first, booking.canEdit, booking.headIDs == heads,
              booking.time == choice.comparison.bookingTime else { return false }
        var outcomes = AttendanceMoveRecords.outcomes(for: booking.id, clientID: clientID, entries: Array(ledger.values))
        guard let prior = ordinaryClear(parents: operation.predecessors, in: outcomes), prior.clearIDs == Set(choice.clearIDs)
        else { return false }
        outcomes[entry.id] = operation
        let outcomeParents = outcomes.mapValues(\.predecessors)
        // A compared move cannot use this decision as evidence that it saw the Clear.
        guard history.allSatisfy({ event in
            guard let observed = event.observedOutcomeHeads else { return true }
            return AttendanceMoveCausality.ancestry(of: observed, in: outcomeParents)?.contains(entry.id) == false
        }) else { return false }
        var unreviewed: Set<UUID> = []
        for (id, branch) in prior.branches {
            let previouslyReviewed = Set(branch.comparison.bookingHeads)
            guard let earlier = AttendanceMoveCausality.ancestry(of: previouslyReviewed, in: bookingsByParent) else { return false }
            let compared = ancestry.union(earlier).compactMap { bookings[$0] }
            unreviewed.formUnion(AttendanceMoveCausality.unreviewedMovesForClear(in: booking, history: compared,
                outcomes: outcomes, clearID: id, reviewedBookingHeads: previouslyReviewed, alsoObservedClearIDs: branch.clearIDs))
        }
        return unreviewed == Set(choice.comparison.competingMoveIDs)
    }

    static func requirePortableTerminalChoices(in db: Database) throws {
        let unprojected = try Data.fetchAll(db, sql: """
            SELECT received.envelope FROM practice_sync_received received
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
              AND (received.quarantined OR NOT EXISTS (SELECT 1 FROM ledger_op WHERE id = received.op_id))
            """, arguments: [PracticeLedgerSyncWire.ordinaryRecordType])
        let decoder = JSONDecoder()
        for encoded in unprojected {
            let envelope = try decoder.decode(PracticeSyncStoredOperation.self, from: encoded)
            if case .outcome(let outcome) = try PracticeLedgerSyncWire.decode(envelope).entry.fact,
               outcome.terminalClearChoice != nil { throw PracticeBackupError.attendanceChangesHeld }
        }
    }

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
            guard case .outcome(let clear) = entry.fact else { continue }
            if clear.reviewedPaidMove != nil {
                guard AttendanceMoveRecords.validOrdinaryChoice(entry, operation: clear, bookings: bookings, ledger: ledger)
                else { throw PracticeBackupError.damaged }
            }
            if clear.terminalClearChoice != nil {
                guard validTerminalChoice(entry, operation: clear, bookings: bookings, ledger: ledger)
                else { throw PracticeBackupError.damaged }
            }
            guard let evidence = clear.reviewedMoveClear else { continue }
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
