import Foundation
import GRDB
import SlotItDomain

public struct OverlappingBookingReview: Equatable, Sendable {
    public struct Booking: Equatable, Identifiable, Sendable {
        public let state: BookingState
        public let client: Client
        public let hasAttendance: Bool

        public var id: UUID { state.id }
        public var displayName: String { state.group?.name ?? client.name }
    }

    public let bookingID: UUID
    public let bookings: [Booking]
}

public struct OverlappingBookingMovePreview: Equatable, Sendable {
    public let review: OverlappingBookingReview
    public let appointment: Appointment
    public let originalTime: AppointmentTime
    public let otherVisits: [BookingMovePreview.OtherVisit]
}

extension PracticeStore {
    public func reviewOverlappingBookings(around bookingID: UUID) throws -> OverlappingBookingReview? {
        try db.read { try overlappingBookingReview(around: bookingID, in: $0) }
    }

    public func previewOverlappingBookingMove(appointmentID: UUID, to time: AppointmentTime,
                                               in review: OverlappingBookingReview) throws -> OverlappingBookingMovePreview {
        try db.read { try overlappingBookingMove(appointmentID: appointmentID, to: time, review: review, in: $0) }
    }

    @discardableResult
    public func resolveOverlappingBookingMove(_ preview: OverlappingBookingMovePreview,
                                               acceptingSameDayVisits: Bool = false) throws -> Appointment {
        try db.write { db in
            let current = try overlappingBookingMove(appointmentID: preview.appointment.id, to: preview.appointment.time,
                                                     review: preview.review, in: db)
            guard current == preview, let selected = current.review.bookings.first(where: { $0.id == current.appointment.id })
            else { throw BookingError.appointmentChanged }
            guard current.otherVisits.isEmpty || acceptingSameDayVisits else { throw BookingError.sameDayVisitNeedsReview }
            try appendBooking(current.appointment, kind: .move, after: selected.state.headIDs,
                              inheriting: selected.state.heads.first, in: db)
            return current.appointment
        }
    }

    public func resolveOverlappingBookingCancellation(appointmentID: UUID, reason: String,
                                                      in review: OverlappingBookingReview) throws {
        let reason = try cancellationReason(reason)
        try db.write { db in
            let selected = try reviewedOverlappingBooking(appointmentID, in: review, db: db)
            let ledger = try ledgerSnapshot(db)
            try requireUnrecordedOutcome(selected.id, ledger: ledger)
            try cancel(selected.state, reason: reason, checkedLedger: ledger, observingSharedClear: true, in: db)
        }
    }

    func overlappingBookingReview(around bookingID: UUID, in db: Database) throws -> OverlappingBookingReview? {
        let states = Dictionary(uniqueKeysWithValues: try bookingStates(in: db).map { ($0.id, $0) })
        guard let root = states[bookingID], !root.overlappingBookingIDs.isEmpty else { return nil }
        var included: Set<UUID> = [bookingID]
        var remaining = Array(root.overlappingBookingIDs)
        while let candidate = remaining.popLast() {
            guard included.insert(candidate).inserted, let state = states[candidate] else { continue }
            remaining.append(contentsOf: state.overlappingBookingIDs.subtracting(included))
        }
        let ledger = try ledgerSnapshot(db)
        let bookings = try included.compactMap { states[$0] }.map { state in
            try OverlappingBookingReview.Booking(state: state, client: Self.client(withID: state.clientID, in: db),
                hasAttendance: !hasUnrecordedOutcome(state.id, ledger: ledger))
        }.sorted {
            let firstTime = $0.state.occupiedTimes.map(\.start).min() ?? .distantFuture
            let secondTime = $1.state.occupiedTimes.map(\.start).min() ?? .distantFuture
            return (firstTime, $0.id.uuidString) < (secondTime, $1.id.uuidString)
        }
        return OverlappingBookingReview(bookingID: bookingID, bookings: bookings)
    }

    private func reviewedOverlappingBooking(_ appointmentID: UUID, in review: OverlappingBookingReview,
                                           db: Database) throws -> OverlappingBookingReview.Booking {
        guard let latest = try overlappingBookingReview(around: review.bookingID, in: db), latest == review,
              let selected = latest.bookings.first(where: { $0.id == appointmentID })
        else { throw BookingError.appointmentChanged }
        guard selected.state.canEdit, !selected.state.overlappingBookingIDs.isEmpty
        else { throw BookingError.unresolvedConflict }
        guard !selected.hasAttendance else { throw BookingError.visitHasRecordedOutcome }
        return selected
    }

    private func overlappingBookingMove(appointmentID: UUID, to time: AppointmentTime, review: OverlappingBookingReview,
                                        in db: Database) throws -> OverlappingBookingMovePreview {
        let selected = try reviewedOverlappingBooking(appointmentID, in: review, db: db)
        guard selected.state.phase != .confirmed else { throw BookingError.confirmedVisitLocked }
        guard let original = selected.state.time, time != original else { throw ScheduleError.invalidTime }
        let appointment = Appointment(id: appointmentID, client: selected.client, time: time, group: selected.state.group)
        try validateDestination(appointment, in: db)
        let others = original.civilDate == time.civilDate ? [] : try otherStandingVisits(
            from: original.civilDate, to: appointment, using: bookingValidation(in: db), in: db
        )
        return OverlappingBookingMovePreview(review: review, appointment: appointment, originalTime: original, otherVisits: others)
    }
}
