import Foundation
import GRDB
import SlotItDomain

public struct GroupAttendanceSession: Equatable, Identifiable, Sendable {
    public let appointment: Appointment
    public let bookingHeads: Set<UUID>
    public let review: GroupAttendanceReview?

    public var id: UUID { appointment.id }
}

public struct GroupAttendancePreview: Equatable, Sendable {
    public let operation: GroupAttendanceOperation
    public let previousPackage: GroupPackage?
    public let selectedPackage: GroupPackage?
    fileprivate let appliesPrepaidSession: Bool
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

    public func previewGroupAttendance(_ attendeeIDs: Set<UUID>?, in session: GroupAttendanceSession) throws
        -> GroupAttendancePreview {
        try previewGroupAttendance(in: session, attendeeIDs: attendeeIDs, appliesPrepaidSession: false)
    }

    public func previewGroupPrepaidSession(in session: GroupAttendanceSession) throws -> GroupAttendancePreview {
        try previewGroupAttendance(in: session, attendeeIDs: session.review?.decision?.attendeeIDs,
                                   appliesPrepaidSession: true)
    }

    private func previewGroupAttendance(in session: GroupAttendanceSession, attendeeIDs: Set<UUID>?,
                                        appliesPrepaidSession: Bool) throws -> GroupAttendancePreview {
        try db.read { db in
            let snapshot = try ledgerSnapshot(db)
            let live = try groupAttendanceSession(for: session.appointment, snapshot: snapshot, in: db)
            guard live == session else { throw AttendanceError.outcomeChanged }
            return try groupAttendancePreview(attendeeIDs, in: live, snapshot: snapshot,
                                              appliesPrepaidSession: appliesPrepaidSession)
        }
    }

    public func saveGroupAttendance(_ preview: GroupAttendancePreview, in session: GroupAttendanceSession,
                                    id: UUID = UUID()) throws -> GroupAttendanceSaveResult {
        try db.write { db in
            let snapshot = try ledgerSnapshot(db)
            let operation = preview.operation
            guard operation.appointmentID == session.id else { throw AttendanceError.invalidEntry }
            if let prior = snapshot.byID[id] {
                guard prior.clientID == nil, prior.fact == .groupAttendance(operation),
                      let review = snapshot.groupAttendance.reviews[session.id] else { throw AttendanceError.invalidEntry }
                return .recorded(review)
            }
            let live = try groupAttendanceSession(for: session.appointment, snapshot: snapshot, in: db)
            guard live == session else { throw AttendanceError.outcomeChanged }
            let current = try groupAttendancePreview(operation.decision?.attendeeIDs, in: live, snapshot: snapshot,
                                                     appliesPrepaidSession: preview.appliesPrepaidSession)
            guard current == preview, !preview.appliesPrepaidSession || current.selectedPackage != nil
            else { return .review(current) }
            if let review = live.review, !review.needsReview, review.decision == operation.decision {
                return .recorded(review)
            }

            let entry = LedgerEntry(id: id, clientID: nil, recordedAt: now(), fact: .groupAttendance(operation))
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: snapshot.byID)
            try LedgerRecords.append(entry, in: db)
            guard let saved = try ledgerSnapshot(db).groupAttendance.reviews[session.id]
            else { throw AttendanceError.invalidEntry }
            return .recorded(saved)
        }
    }

    private func groupAttendanceSession(for appointment: Appointment, snapshot: LedgerSnapshot, in db: Database) throws
        -> GroupAttendanceSession {
        guard let roster = appointment.group,
              let booking = try bookingStates(in: db).first(where: { $0.id == appointment.id }),
              booking.canEdit, booking.overlappingBookingIDs.isEmpty,
              let time = booking.time, time.end <= now() else { throw AttendanceError.appointmentNotEligible }
        guard time == appointment.time, booking.group == roster else { throw AttendanceError.outcomeChanged }
        let review = snapshot.groupAttendance.reviews[booking.id]
        if let settled = review?.settled, settled.decision != nil,
           settled.scheduled != time || settled.roster != roster { throw AttendanceError.outcomeNeedsReview }
        return GroupAttendanceSession(appointment: appointment, bookingHeads: booking.headIDs, review: review)
    }

    private func groupAttendancePreview(_ attendees: Set<UUID>?, in session: GroupAttendanceSession,
                                        snapshot: LedgerSnapshot, appliesPrepaidSession: Bool) throws
        -> GroupAttendancePreview {
        guard let roster = session.appointment.group else { throw AttendanceError.invalidEntry }
        guard session.review?.hasPendingOperations != true else { throw AttendanceError.outcomeNeedsReview }
        let previous = session.review?.decision
        if appliesPrepaidSession {
            guard let previous, previous.needsPayment, previous.attendeeIDs == attendees,
                  session.review?.needsReview == false else { throw AttendanceError.outcomeChanged }
        }
        if let attendees {
            guard attendees.isSubset(of: Set(roster.members.map(\.id))) else { throw AttendanceError.invalidEntry }
        } else {
            guard previous != nil || session.review?.hasAttendanceConflict == true else { throw AttendanceError.invalidEntry }
        }
        let proposed = attendees.map { attendees in
            if !appliesPrepaidSession, let previous, attendees == previous.attendeeIDs,
               session.review?.needsReview != true { return previous }
            let record = snapshot.groupAttendance.eligiblePurchase(
                in: snapshot.groupPurchases, groupID: roster.id, duration: session.appointment.time.duration,
                headcount: attendees.count, excluding: session.id
            )
            return GroupAttendanceDecision(attendeeIDs: attendees, purchaseID: record?.id)
        }
        let operation = GroupAttendanceOperation(appointmentID: session.id, roster: roster, scheduled: session.appointment.time,
                                                bookingHeads: session.bookingHeads, predecessors: session.review?.headIDs ?? [],
                                                decision: proposed)
        return GroupAttendancePreview(operation: operation,
                                      previousPackage: package(for: previous, snapshot: snapshot),
                                      selectedPackage: package(for: proposed, snapshot: snapshot),
                                      appliesPrepaidSession: appliesPrepaidSession)
    }

    private func package(for decision: GroupAttendanceDecision?, snapshot: LedgerSnapshot) -> GroupPackage? {
        guard let id = decision?.purchaseID,
              case .groupPurchase(let purchase) = snapshot.byID[id]?.fact else { return nil }
        return purchase.package
    }
}
