import Foundation
import GRDB
import SlotItDomain

public struct GroupAttendanceSession: Equatable, Identifiable, Sendable {
    public let appointment: Appointment
    public let bookingHeads: Set<UUID>
    public let review: GroupAttendanceReview?
    public let scheduledDropIns: [PlannedDropIn]
    public let plannedAway: Set<PlannedAttendeeID>
    public fileprivate(set) var standingVisit: StandingVisit?

    public var id: UUID { appointment.id }
}

public struct GroupAttendancePreview: Equatable, Sendable {
    public let operation: GroupAttendanceOperation
    public let previousPackage: GroupPackage?
    public let selectedPackage: GroupPackage?
    public let smallerPackage: GroupPackage?
    fileprivate let appliesPrepaidSession: Bool
    fileprivate let useSmallerPackage: Bool?
}

public enum GroupAttendanceSaveResult: Equatable, Sendable {
    case recorded(GroupAttendanceReview)
    case review(GroupAttendancePreview)
}

extension PracticeStore {
    public func groupAttendanceReviews() throws -> [UUID: GroupAttendanceReview] {
        try db.read { try ledgerSnapshot($0).groupAttendance.reviews }
    }

    public func groupAttendanceSession(for appointment: Appointment) throws -> GroupAttendanceSession {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let session = try groupAttendanceSession(for: appointment, snapshot: snapshot, in: db)
            guard session.review?.hasPendingOperations != true else { throw AttendanceError.outcomeNeedsReview }
            return session
        }
    }

    public func groupAttendanceSession(for visit: StandingVisit) throws -> GroupAttendanceSession {
        try db.read { try standingGroupAttendanceSession(for: visit, in: $0) }
    }

    public func previewGroupAttendance(_ attendeeIDs: Set<UUID>?, guestCount: Int = 0, useSmallerPackage: Bool? = nil,
                                       in session: GroupAttendanceSession) throws
        -> GroupAttendancePreview {
        try previewGroupAttendance(in: session, attendeeIDs: attendeeIDs, guestCount: guestCount,
                                   useSmallerPackage: useSmallerPackage, appliesPrepaidSession: false)
    }

    public func previewGroupPrepaidSession(in session: GroupAttendanceSession) throws -> GroupAttendancePreview {
        try previewGroupAttendance(in: session, attendeeIDs: session.review?.decision?.attendeeIDs,
                                   guestCount: session.review?.decision?.guestCount ?? 0, useSmallerPackage: nil,
                                   appliesPrepaidSession: true)
    }

    private func previewGroupAttendance(in session: GroupAttendanceSession, attendeeIDs: Set<UUID>?,
                                        guestCount: Int, useSmallerPackage: Bool?,
                                        appliesPrepaidSession: Bool) throws -> GroupAttendancePreview {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let live = try liveGroupAttendanceSession(session, snapshot: snapshot, in: db)
            guard live == session else { throw AttendanceError.outcomeChanged }
            return try groupAttendancePreview(attendeeIDs, guestCount: guestCount, useSmallerPackage: useSmallerPackage,
                                              in: live, snapshot: snapshot, appliesPrepaidSession: appliesPrepaidSession,
                                              db: db)
        }
    }

    public func saveGroupAttendance(_ preview: GroupAttendancePreview, in session: GroupAttendanceSession,
                                    id: UUID = UUID()) throws -> GroupAttendanceSaveResult {
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let operation = preview.operation
            guard operation.appointmentID == session.id else { throw AttendanceError.invalidEntry }
            if let prior = snapshot.byID[id] {
                guard prior.clientID == nil, case .groupAttendance(let saved) = prior.fact,
                      saved == storedGroupOperation(operation, for: session, bookingHeads: saved.bookingHeads),
                      let review = snapshot.groupAttendance.reviews[session.id] else { throw AttendanceError.invalidEntry }
                return .recorded(review)
            }
            let live = try liveGroupAttendanceSession(session, snapshot: snapshot, in: db)
            guard live == session else { throw AttendanceError.outcomeChanged }
            let current = try groupAttendancePreview(operation.decision?.attendeeIDs,
                                                     guestCount: operation.decision?.guestCount ?? 0,
                                                     useSmallerPackage: preview.useSmallerPackage, in: live,
                                                     snapshot: snapshot, appliesPrepaidSession: preview.appliesPrepaidSession,
                                                     db: db)
            guard current == preview, !preview.appliesPrepaidSession || current.selectedPackage != nil
            else { return .review(current) }
            if let review = live.review, !review.needsReview, review.decision == operation.decision {
                return .recorded(review)
            }

            var heads = live.bookingHeads
            if let visit = live.standingVisit {
                _ = try commit(visit, requireSelectedTime: true, in: db)
                guard let booking = try bookingStates(in: db).first(where: { $0.id == visit.id }) else {
                    throw AttendanceError.appointmentNotEligible
                }
                heads = booking.headIDs
            }
            let recorded = storedGroupOperation(operation, for: session, bookingHeads: heads)
            let entry = LedgerEntry(id: id, clientID: nil, recordedAt: now(), fact: .groupAttendance(recorded))
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: snapshot.byID)
            try LedgerRecords.append(entry, in: db)
            guard let saved = try ledgerSnapshot(db).groupAttendance.reviews[session.id]
            else { throw AttendanceError.invalidEntry }
            return .recorded(saved)
        }
    }

    private func storedGroupOperation(_ operation: GroupAttendanceOperation, for session: GroupAttendanceSession,
                                      bookingHeads: Set<UUID>) -> GroupAttendanceOperation {
        guard session.standingVisit != nil else { return operation }
        return GroupAttendanceOperation(appointmentID: operation.appointmentID, roster: operation.roster,
                                        scheduled: operation.scheduled, bookingHeads: bookingHeads,
                                        predecessors: operation.predecessors, decision: operation.decision,
                                        overageResolution: operation.overageResolution)
    }

    private func liveGroupAttendanceSession(_ session: GroupAttendanceSession, snapshot: LedgerSnapshot, in db: Database)
        throws -> GroupAttendanceSession {
        if let visit = session.standingVisit { return try standingGroupAttendanceSession(for: visit, snapshot: snapshot, in: db) }
        return try groupAttendanceSession(for: session.appointment, snapshot: snapshot, in: db)
    }

    private func standingGroupAttendanceSession(for selected: StandingVisit, snapshot: LedgerSnapshot? = nil,
                                                in db: Database) throws -> GroupAttendanceSession {
        guard let time = selected.time, time.end <= now(), let roster = selected.slot.group?.roster else {
            throw AttendanceError.appointmentNotEligible
        }
        let plan = try plannedAttendeesReview(for: .proposal(selected), ledger: snapshot, in: db)
        let appointment = Appointment(id: selected.id, client: selected.slot.client, time: time, group: roster)
        return GroupAttendanceSession(appointment: appointment, bookingHeads: [], review: nil,
                                      scheduledDropIns: plan.dropIns, plannedAway: plan.away, standingVisit: selected)
    }

    private func groupAttendanceSession(for appointment: Appointment, snapshot: LedgerSnapshot, in db: Database) throws
        -> GroupAttendanceSession {
        let bookings = try bookingStates(in: db)
        guard let roster = appointment.group,
              let booking = bookings.first(where: { $0.id == appointment.id }),
              booking.canEdit, booking.overlappingBookingIDs.isEmpty,
              let time = booking.time, time.end <= now() else { throw AttendanceError.appointmentNotEligible }
        guard time == appointment.time, booking.group == roster else { throw AttendanceError.outcomeChanged }
        let review = snapshot.groupAttendance.reviews[booking.id]
        if let settled = review?.settled, settled.decision != nil,
           settled.scheduled != time || settled.roster != roster { throw AttendanceError.outcomeNeedsReview }
        let recurring = try standingSeriesID(for: booking, in: db).map {
            try recurringDropIns(in: db, bookingStates: bookings, seriesID: $0)[booking.id, default: []]
        } ?? []
        let saved = try PlannedAttendeeRecords.current(for: booking.id, in: db)
        let dropIns = PlannedDropIn.attendees(oneTime: saved.dropIns,
                                             recurring: recurring.filter { !saved.removedRecurring.contains($0.id) }, roster: roster)
        let attendees = Set(roster.members.map { PlannedAttendeeID.client($0.id) } + dropIns.map(\.attendeeID))
        return GroupAttendanceSession(appointment: appointment, bookingHeads: booking.headIDs, review: review,
                                      scheduledDropIns: dropIns, plannedAway: saved.away.intersection(attendees))
    }

    private func groupAttendancePreview(_ attendees: Set<UUID>?, guestCount: Int, useSmallerPackage: Bool?,
                                        in session: GroupAttendanceSession, snapshot: LedgerSnapshot,
                                        appliesPrepaidSession: Bool, db: Database) throws
        -> GroupAttendancePreview {
        guard let roster = session.appointment.group else { throw AttendanceError.invalidEntry }
        guard session.review?.hasPendingOperations != true else { throw AttendanceError.outcomeNeedsReview }
        let previous = session.review?.decision
        if appliesPrepaidSession {
            guard let previous, previous.needsPayment, previous.attendeeIDs == attendees,
                  previous.guestCount ?? 0 == guestCount,
                  session.review?.needsReview == false else { throw AttendanceError.outcomeChanged }
        }
        guard (0...1_000_000).contains(guestCount) else { throw AttendanceError.invalidEntry }
        if let attendees {
            for id in attendees.subtracting(roster.members.map(\.id)) {
                _ = try Self.client(withID: id, in: db)
            }
        } else {
            guard previous != nil || session.review?.hasAttendanceConflict == true else { throw AttendanceError.invalidEntry }
        }
        let duration = session.appointment.time.duration
        let headcount = attendees.map { $0.count + guestCount } ?? 0
        let record = snapshot.groupAttendance.eligiblePurchase(in: snapshot.groupPurchases, groupID: roster.id,
                                                               duration: duration, headcount: headcount, excluding: session.id)
        let smaller = record == nil && !appliesPrepaidSession
            ? GroupPurchaseRecord.smallerPurchase(in: snapshot.groupPurchases, ownerID: roster.id,
                                                  duration: duration, headcount: headcount) {
                snapshot.groupAttendance.remaining(in: $0, excluding: session.id)
            }
            : nil
        let proposed = attendees.map { attendees in
            if !appliesPrepaidSession, useSmallerPackage == nil, let previous,
               attendees == previous.attendeeIDs, (previous.guestCount ?? 0) == guestCount,
               session.review?.needsReview != true { return previous }
            if useSmallerPackage == true, let smaller {
                return GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: smaller.id, guestCount: guestCount,
                                               overage: .open(coveredPeople: smaller.purchase.package.people))
            }
            return GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: record?.id, guestCount: guestCount)
        }
        let operation = GroupAttendanceOperation(appointmentID: session.id, roster: roster, scheduled: session.appointment.time,
                                                bookingHeads: session.bookingHeads, predecessors: session.review?.headIDs ?? [],
                                                decision: proposed)
        return GroupAttendancePreview(operation: operation,
                                      previousPackage: package(for: previous, snapshot: snapshot),
                                      selectedPackage: package(for: proposed, snapshot: snapshot),
                                      smallerPackage: smaller?.purchase.package,
                                      appliesPrepaidSession: appliesPrepaidSession, useSmallerPackage: useSmallerPackage)
    }

    private func package(for decision: GroupAttendanceDecision?, snapshot: LedgerSnapshot) -> GroupPackage? {
        guard let id = decision?.purchaseID,
              case .groupPurchase(let purchase) = snapshot.byID[id]?.fact else { return nil }
        return purchase.package
    }
}
