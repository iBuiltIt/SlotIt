import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func resolvingOverlappingBookingsRechecksEveryVisibleHoldAndTheNewDestination() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let a = try store.addClient(name: "Avery Example")
    let b = try store.addClient(name: "Morgan Example")
    let c = try store.addClient(name: "Quinn Example")
    let d = try store.addClient(name: "Robin Example")
    let occupied = try practice.time(practice.dates[0], at: 540)
    let destination = try practice.time(practice.dates[0], at: 720)
    let original = try store.book(clientID: a.id, at: occupied)
    let offline = BookingOperation(appointmentID: UUID(), clientID: b.id, kind: .create,
                                   time: occupied, recordedAt: occupied.start)
    try store.replayBookingOperations([offline])

    let first = try #require(try store.reviewOverlappingBookings(around: original.id))
    #expect(Set(first.bookings.map(\.id)) == [original.id, offline.appointmentID])
    #expect(first.bookings.allSatisfy { $0.state.occupiedTimes == [occupied] })
    #expect(throws: ScheduleError.self) {
        _ = try store.book(clientID: c.id, at: occupied)
    }

    let laterArrival = BookingOperation(appointmentID: UUID(), clientID: c.id, kind: .create,
                                        time: occupied, recordedAt: occupied.start)
    try store.replayBookingOperations([laterArrival])
    #expect(throws: BookingError.appointmentChanged) {
        try store.resolveOverlappingBookingCancellation(appointmentID: offline.appointmentID, reason: "Keep Avery’s time", in: first)
    }

    let updated = try #require(try store.reviewOverlappingBookings(around: original.id))
    #expect(Set(updated.bookings.map(\.id)) == [original.id, offline.appointmentID, laterArrival.appointmentID])
    let preview = try store.previewOverlappingBookingMove(appointmentID: offline.appointmentID, to: destination, in: updated)
    let competingDestination = try store.book(clientID: d.id, at: destination)
    #expect(throws: ScheduleError.overlap(client: d.name)) {
        _ = try store.resolveOverlappingBookingMove(preview)
    }
    try store.cancel(appointmentID: competingDestination.id, reason: "Release review fixture")

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER interrupt_overlap_review BEFORE INSERT ON appointment_outbox
            BEGIN SELECT RAISE(ABORT, 'interrupted'); END;
            """)
    }
    #expect(throws: DatabaseError.self) { _ = try store.resolveOverlappingBookingMove(preview) }
    #expect(try store.reviewOverlappingBookings(around: original.id) == updated)
    try db.write { try $0.execute(sql: "DROP TRIGGER interrupt_overlap_review") }

    let moved = try store.resolveOverlappingBookingMove(preview)
    #expect(moved.id == offline.appointmentID)
    #expect(moved.time == destination)
    #expect(throws: BookingError.appointmentChanged) { _ = try store.resolveOverlappingBookingMove(preview) }
    let remainder = try #require(try store.reviewOverlappingBookings(around: original.id))
    #expect(Set(remainder.bookings.map(\.id)) == [original.id, laterArrival.appointmentID])
    try store.resolveOverlappingBookingCancellation(appointmentID: laterArrival.appointmentID,
                                                     reason: "Keep Avery’s booking", in: remainder)
    #expect(try store.reviewOverlappingBookings(around: original.id) == nil)
    #expect(try store.appointments().map(\.id).contains(original.id))
    #expect(try store.ledgerHistory().isEmpty)
}

@Test func overlapResolutionPreservesAttendanceAndRequiresAnExplicitActionForLockedTime() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let time = try AppointmentTime(civilDate: "2026-12-01", minuteOfDay: 600, zone: .gmt, duration: 60)
    let target = try AppointmentTime(civilDate: time.civilDate, minuteOfDay: 720, zone: .gmt, duration: 60)
    let store = try PracticeStore(url: directory.appending(path: "practice.sqlite"), initialTimeZone: .gmt, now: { target.end })
    let a = try store.addClient(name: "Avery Example")
    let b = try store.addClient(name: "Robin Example")
    let settled = try store.book(clientID: a.id, at: time)
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: settled.id)
    let ledger = try store.ledgerHistory()
    let remote = BookingOperation(appointmentID: UUID(), clientID: b.id, kind: .create,
                                  time: time, recordedAt: time.start)
    let lock = BookingOperation(appointmentID: remote.appointmentID, clientID: b.id, kind: .confirm,
                                time: time, predecessors: [remote.id], recordedAt: time.start)
    try store.replayBookingOperations([lock, remote])
    let review = try #require(try store.reviewOverlappingBookings(around: settled.id))
    #expect(review.bookings.first { $0.id == settled.id }?.hasAttendance == true)
    #expect(throws: BookingError.visitHasRecordedOutcome) {
        try store.resolveOverlappingBookingCancellation(appointmentID: settled.id, reason: "Moved elsewhere", in: review)
    }
    #expect(throws: BookingError.confirmedVisitLocked) {
        _ = try store.previewOverlappingBookingMove(appointmentID: remote.appointmentID, to: target, in: review)
    }
    try store.resolveOverlappingBookingCancellation(appointmentID: remote.appointmentID, reason: "Keep the completed visit", in: review)
    #expect(try store.ledgerHistory() == ledger)
    #expect(try store.appointments() == [settled])
}

@Test func overlapMoveRechecksOtherStandingVisitsOnTheDestinationDate() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let a = try store.addClient(name: "Avery Example")
    let b = try store.addClient(name: "Robin Example")
    let original = try practice.time("2026-11-25", at: 540)
    let destination = try practice.time("2026-11-26", at: 720)
    let standingTime = try practice.time("2026-11-26", at: 900)
    let selected = try store.book(clientID: a.id, at: original)
    let standing = try store.addStandingSlot(clientID: a.id, startingAt: standingTime)
    let remote = BookingOperation(appointmentID: UUID(), clientID: b.id, kind: .create,
                                  time: original, recordedAt: original.start)
    try store.replayBookingOperations([remote])

    let review = try #require(try store.reviewOverlappingBookings(around: selected.id))
    let preview = try store.previewOverlappingBookingMove(appointmentID: selected.id, to: destination, in: review)
    #expect(preview.otherVisits.map(\.time) == [standingTime])
    #expect(throws: BookingError.sameDayVisitNeedsReview) { _ = try store.resolveOverlappingBookingMove(preview) }

    try store.cancelStandingVisit(slotID: standing.id, on: standingTime.start, reason: "Client is away")
    #expect(throws: BookingError.appointmentChanged) {
        _ = try store.resolveOverlappingBookingMove(preview, acceptingSameDayVisits: true)
    }
    let updated = try store.previewOverlappingBookingMove(appointmentID: selected.id, to: destination, in: review)
    #expect(updated.otherVisits.isEmpty)
    #expect(try store.resolveOverlappingBookingMove(updated).time == destination)
}
