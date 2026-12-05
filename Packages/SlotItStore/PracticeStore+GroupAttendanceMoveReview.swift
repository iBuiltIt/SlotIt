import Foundation
import GRDB
import SlotItDomain

public struct GroupAttendanceMoveReview: Equatable, Sendable {
    public let appointmentID: UUID
    public let bookingTime: AppointmentTime
    public let recordedTime: AppointmentTime
    public let recordedDecision: GroupAttendanceDecision
    public let attendanceAlreadyCleared: Bool
    let bookingHeads: Set<UUID>
    let priorID: UUID
    let attendanceHeads: Set<UUID>
}

extension PracticeStore {
    public func groupAttendanceMoveReview(appointmentID: UUID) throws -> GroupAttendanceMoveReview? {
        try db.read { db in
            try groupAttendanceMoveReview(for: bookingForGroupAttendanceMove(appointmentID, in: db), snapshot: ledgerSnapshot(db), in: db)
        }
    }

    public func settleGroupAttendanceAfterMove(_ review: GroupAttendanceMoveReview, keepingAttendance: Bool,
                                               id: UUID = UUID()) throws {
        try db.write { db in
            guard try !PracticeBookingSync.areWritesPaused(in: db),
                  try Data.fetchOne(db, sql: "SELECT replay_block FROM practice_sync_engine WHERE id = 1") == nil
            else { throw PracticeSyncError.headChanged }
            let snapshot = try ledgerSnapshot(db)
            guard case .groupAttendance(let recorded)? = snapshot.byID[review.priorID]?.fact,
                  recorded.decision == review.recordedDecision,
                  !keepingAttendance || !review.attendanceAlreadyCleared else { throw AttendanceError.outcomeChanged }
            let comparison = GroupAttendanceOperation.ReviewedMove(bookingTime: review.bookingTime, bookingHeads: review.bookingHeads,
                                                                   attendanceSourceID: review.priorID)
            let chosen = GroupAttendanceOperation(appointmentID: review.appointmentID, roster: recorded.roster,
                scheduled: recorded.scheduled, bookingHeads: recorded.bookingHeads, predecessors: review.attendanceHeads,
                decision: keepingAttendance ? recorded.decision : nil, soloHostID: recorded.soloHostID, reviewedMove: comparison)
            if let prior = snapshot.byID[id] {
                guard prior.fact == .groupAttendance(chosen), prior.clientID == nil else { throw AttendanceError.invalidEntry }
                return
            }
            let booking = try bookingForGroupAttendanceMove(review.appointmentID, in: db)
            guard try groupAttendanceMoveReview(for: booking, snapshot: snapshot, in: db) == review,
                  try PracticeBookingSync.hasReadyBooking(for: booking.id, in: db) else { throw AttendanceError.outcomeChanged }
            guard try !Self.containsBaselineOperationID(id, in: db),
                  try PracticeBookingSync.variants(for: id, in: db).isEmpty else { throw PracticeSyncError.operationIdentityCollision }
            let entry = LedgerEntry(id: id, clientID: nil, recordedAt: now(), fact: .groupAttendance(chosen))
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: snapshot.byID)
            try LedgerRecords.append(entry, in: db)
        }
    }

    private func bookingForGroupAttendanceMove(_ id: UUID, in db: Database) throws -> BookingState {
        guard let booking = try bookingStates(in: db).first(where: { $0.id == id })
        else { throw ScheduleError.appointmentUnavailable }
        return booking
    }

    func groupAttendanceMoveReview(for booking: BookingState, snapshot: LedgerSnapshot, in db: Database) throws
        -> GroupAttendanceMoveReview? {
        guard booking.canEdit, booking.overlappingBookingIDs.isEmpty, let bookingTime = booking.time,
              let review = snapshot.groupAttendance.reviews[booking.id],
              !review.hasPendingOperations, !review.hasPackageConflict
        else { return nil }
        let source: UUID
        var earlierClear: GroupAttendanceOperation.ReviewedMove?
        if review.hasAttendanceConflict {
            let choices = review.headIDs.compactMap { id -> GroupAttendanceOperation.ReviewedMove? in
                guard case .groupAttendance(let choice)? = snapshot.byID[id]?.fact else { return nil }
                return choice.reviewedMove
            }
            guard let compared = choices.first, choices.count == review.headIDs.count,
                  choices.allSatisfy({ $0 == compared }), Set(compared.bookingHeads) == booking.headIDs,
                  compared.bookingTime == bookingTime else { return nil }
            source = compared.attendanceSourceID
        } else {
            guard let canonical = review.headIDs.min(by: { $0.uuidString < $1.uuidString }),
                  let current = snapshot.byID[canonical], case .groupAttendance(let settled) = current.fact,
                  review.headIDs.allSatisfy({ snapshot.byID[$0]?.fact == current.fact }) else { return nil }
            earlierClear = settled.decision == nil ? settled.reviewedMove : nil
            source = earlierClear?.attendanceSourceID ?? canonical
        }
        guard case .groupAttendance(let recorded)? = snapshot.byID[source]?.fact,
              GroupAttendanceMoveEvidence.sameSubject(recorded, group: booking.group, clientID: booking.clientID),
              recorded.scheduled != bookingTime, let decision = recorded.decision else { return nil }
        let previousMove = GroupAttendanceMoveEvidence.review(inheritedBy: recorded, entries: snapshot.byID)
        guard previousMove.map({ Set($0.bookingHeads) == booking.headIDs }) != true else { return nil }
        let history = Dictionary(uniqueKeysWithValues: try BookingRecords.operations(in: db, appointmentID: booking.id).map { ($0.id, $0) })
        let evidence = GroupAttendanceOperation.ReviewedMove(bookingTime: bookingTime, bookingHeads: booking.headIDs,
                                                             attendanceSourceID: source)
        let previousHeads = (earlierClear ?? previousMove).map { Set($0.bookingHeads) }
        guard GroupAttendanceMoveEvidence.matches(evidence, recorded: recorded, bookings: history,
                 after: previousHeads),
              try !booking.headIDs.union(recorded.bookingHeads).union(review.headIDs).union([source]).contains(where: {
                  try PracticeBookingSync.isQuarantined($0, in: db)
              }) else { return nil }
        if let earlierClear, !GroupAttendanceMoveEvidence.hasUnreviewedMove(evidence, after: earlierClear,
            clearedBy: review.headIDs, bookings: history, entries: snapshot.byID) { return nil }
        return .init(appointmentID: booking.id, bookingTime: bookingTime, recordedTime: recorded.scheduled,
                     recordedDecision: decision, attendanceAlreadyCleared: earlierClear != nil,
                     bookingHeads: booking.headIDs, priorID: source, attendanceHeads: review.headIDs)
    }
}

enum GroupAttendanceMoveEvidence {
    static func sameSubject(_ outcome: GroupAttendanceOperation, group: GroupRoster?, clientID: UUID) -> Bool {
        if let host = outcome.soloHostID { return group == nil && clientID == host }
        return group == outcome.roster
    }

    static func review(inheritedBy recorded: GroupAttendanceOperation, entries: [UUID: LedgerEntry])
        -> GroupAttendanceOperation.ReviewedMove? {
        if let direct = recorded.reviewedMove { return direct }
        // A correction saved against the historical booking still observes the
        // move if every parent traces back to the same reviewed time and heads.
        var waiting = Array(recorded.predecessors)
        var visited: Set<UUID> = []
        var inherited: GroupAttendanceOperation.ReviewedMove?
        while let id = waiting.popLast() {
            guard visited.insert(id).inserted else { continue }
            guard case .groupAttendance(let previous)? = entries[id]?.fact, previous.decision != nil,
                  previous.appointmentID == recorded.appointmentID, previous.roster == recorded.roster,
                  previous.scheduled == recorded.scheduled, previous.bookingHeads == recorded.bookingHeads else { return nil }
            if let review = previous.reviewedMove {
                if let inherited, inherited != review { return nil }
                inherited = review
            } else {
                guard !previous.predecessors.isEmpty else { return nil }
                waiting.append(contentsOf: previous.predecessors)
            }
        }
        return inherited
    }

    static func matches(_ review: GroupAttendanceOperation.ReviewedMove, recorded: GroupAttendanceOperation,
                        bookings: [UUID: BookingOperation], after previouslyReviewed: Set<UUID>? = nil) -> Bool {
        let compared = Set(review.bookingHeads)
        guard recorded.scheduled != review.bookingTime,
              !recorded.bookingHeads.isEmpty,
              !compared.isEmpty, review.bookingHeads == compared.sorted(by: { $0.uuidString < $1.uuidString }),
              recorded.bookingHeads.allSatisfy({ bookings[$0].map(recorded.matchesBooking) == true }) else { return false }
        let parents = bookings.mapValues(\.predecessors)
        guard let known = AttendanceMoveCausality.ancestry(of: compared, in: parents),
              let previous = AttendanceMoveCausality.ancestry(of: previouslyReviewed ?? recorded.bookingHeads, in: parents),
              recorded.bookingHeads.isSubset(of: known), previous.isSubset(of: known),
              let projection = BookingSchedule.project(known.compactMap { bookings[$0] }).first,
              known.allSatisfy({ id in
                  guard let operation = bookings[id] else { return false }
                  return operation.appointmentID == recorded.appointmentID &&
                      sameSubject(recorded, group: operation.group, clientID: operation.clientID)
              }),
              projection.canEdit, projection.headIDs == compared, projection.time == review.bookingTime else { return false }
        return AttendanceMoveCausality.activeMoves(from: compared, in: bookings).contains {
            !previous.contains($0.id) && $0.time != recorded.scheduled
        }
    }

    static func valid(_ operation: GroupAttendanceOperation, entries: [UUID: LedgerEntry],
                      bookings: [UUID: BookingOperation]) -> Bool {
        guard let review = operation.reviewedMove,
              case .groupAttendance(let prior)? = entries[review.attendanceSourceID]?.fact,
              retainsRecordedOutcome(operation, from: prior),
              observesMoveChoices(operation, in: entries) else { return false }
        if let earlierClear = precedingClear(for: operation, in: entries) {
            return operation.decision == nil && matches(review, recorded: prior, bookings: bookings, after: Set(earlierClear.bookingHeads)) &&
                hasUnreviewedMove(review, after: earlierClear, clearedBy: operation.predecessors, bookings: bookings, entries: entries)
        }
        return matches(review, recorded: prior, bookings: bookings,
                       after: self.review(inheritedBy: prior, entries: entries).map { Set($0.bookingHeads) })
    }

    static func observesMoveChoices(_ operation: GroupAttendanceOperation, in entries: [UUID: LedgerEntry]) -> Bool {
        guard let review = operation.reviewedMove, !operation.predecessors.isEmpty else { return false }
        if precedingClear(for: operation, in: entries) != nil { return operation.decision == nil }
        let source = entries[review.attendanceSourceID]
        if operation.predecessors.contains(review.attendanceSourceID) {
            return operation.predecessors.allSatisfy { id in
                guard let prior = entries[id], let source else { return true }
                return prior.fact == source.fact
            }
        }
        guard operation.predecessors.count > 1 else { return false }
        return operation.predecessors.allSatisfy { id in
            guard let entry = entries[id] else { return true }
            guard case .groupAttendance(let other) = entry.fact else { return false }
            return other.appointmentID == operation.appointmentID && other.reviewedMove == review
        }
    }

    private static func precedingClear(for operation: GroupAttendanceOperation, in entries: [UUID: LedgerEntry])
        -> GroupAttendanceOperation.ReviewedMove? {
        guard let review = operation.reviewedMove else { return nil }
        let candidates = operation.predecessors.compactMap { id -> GroupAttendanceOperation.ReviewedMove? in
            guard case .groupAttendance(let earlier)? = entries[id]?.fact, earlier.appointmentID == operation.appointmentID,
                  earlier.decision == nil, let checked = earlier.reviewedMove, checked.attendanceSourceID == review.attendanceSourceID,
                  checked != review else { return nil }
            return checked
        }
        guard let first = candidates.first, candidates.count == operation.predecessors.count,
              candidates.allSatisfy({ $0 == first }) else { return nil }
        return first
    }

    static func hasUnreviewedMove(_ review: GroupAttendanceOperation.ReviewedMove,
                                 after prior: GroupAttendanceOperation.ReviewedMove, clearedBy: Set<UUID>,
                                 bookings: [UUID: BookingOperation], entries: [UUID: LedgerEntry]) -> Bool {
        guard let reviewed = AttendanceMoveCausality.ancestry(of: Set(prior.bookingHeads), in: bookings.mapValues(\.predecessors))
        else { return false }
        let outcomeParents: [UUID: Set<UUID>] = entries.compactMapValues { entry in
            if case .groupAttendance(let outcome) = entry.fact { return outcome.predecessors }
            return nil
        }
        return AttendanceMoveCausality.activeMoves(from: Set(review.bookingHeads), in: bookings).contains { move in
            guard !reviewed.contains(move.id) else { return false }
            return move.observedOutcomeHeads.flatMap { AttendanceMoveCausality.ancestry(of: $0, in: outcomeParents) }
                .map { $0.isDisjoint(with: clearedBy) } ?? true
        }
    }

    static func retainsRecordedOutcome(_ operation: GroupAttendanceOperation, from prior: GroupAttendanceOperation) -> Bool {
        guard let decision = prior.decision,
              operation.appointmentID == prior.appointmentID, operation.roster == prior.roster,
              operation.scheduled == prior.scheduled, operation.bookingHeads == prior.bookingHeads,
              operation.soloHostID == prior.soloHostID, operation.reassignedPayer == nil, operation.dropInPaymentResolution == nil,
              operation.overageResolution == nil, operation.keptDropInPaymentID == nil,
              operation.decision == nil || operation.decision == decision else { return false }
        return true
    }

    static func requirePortableReceipts(in db: Database) throws {
        let unprojected = try Data.fetchAll(db, sql: """
            SELECT received.envelope FROM practice_sync_received received
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
              AND (received.quarantined OR NOT EXISTS (SELECT 1 FROM ledger_op WHERE id = received.op_id))
            """, arguments: [PracticeLedgerSyncWire.ordinaryRecordType])
        let decoder = JSONDecoder()
        for encoded in unprojected {
            let envelope = try decoder.decode(PracticeSyncStoredOperation.self, from: encoded)
            if case .groupAttendance(let outcome) = try PracticeLedgerSyncWire.decode(envelope).entry.fact,
               outcome.reviewedMove != nil { throw PracticeBackupError.attendanceChangesHeld }
        }
    }
}
