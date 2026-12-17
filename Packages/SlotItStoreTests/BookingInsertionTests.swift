import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func bookingInsertionPreviewsAndSavesOnlyTheDisplacedVisits() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let date = practice.dates[0]
    let jamie = try store.addClient(name: "Jamie Example")
    let robin = try store.addClient(name: "Robin Example")
    let casey = try store.addClient(name: "Casey Example")
    let taylor = try store.addClient(name: "Taylor Example")
    let standing = try store.addStandingSlot(clientID: jamie.id, startingAt: practice.time(date, at: 900))
    let selected = try store.bookStandingVisit(slotID: standing.id, on: standing.firstTime.start)
    let first = try store.book(clientID: robin.id, at: practice.time(date, at: 660, duration: 60))
    let second = try store.book(clientID: casey.id, at: practice.time(date, at: 780, duration: 60))
    let untouched = try store.book(clientID: taylor.id, at: practice.time(date, at: 1020, duration: 60))
    let target = try practice.time(date, at: 660)

    let preview = try store.previewBookingMove(appointmentID: selected.id, to: target)
    #expect(preview.changes.map(\.appointment.id) == [selected.id, first.id, second.id])
    #expect(preview.changes.map { $0.originalTime?.minuteOfDay } == [900, 660, 780])
    #expect(preview.changes.map(\.appointment.time.minuteOfDay) == [660, 750, 810])
    #expect(try practice.operationCounts() == [4, 4])

    let inspection = try DatabaseQueue(path: practice.database.path)
    try inspection.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_insert_move_outbox BEFORE INSERT ON appointment_outbox
            WHEN (SELECT COUNT(*) FROM appointment_outbox) = 5
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.saveBookingMove(preview) }
    #expect(try practice.operationCounts() == [4, 4])
    #expect(try practice.open().appointments() == [first, second, selected, untouched])
    try inspection.write { try $0.execute(sql: "DROP TRIGGER fail_insert_move_outbox") }

    let saved = try store.saveBookingMove(preview)
    #expect(saved == preview.changes.map(\.appointment))
    #expect(try practice.open().appointments() == saved + [untouched])
    #expect(throws: BookingError.appointmentChanged) { try store.saveBookingMove(preview) }
    #expect(try practice.operationCounts() == [7, 7])
    #expect(try store.bookingHistory(appointmentID: selected.id).allSatisfy { $0.occurrenceDate == date })
    let nextWeek = try practice.time(practice.dates[1], at: 900)
    #expect(try store.projectedStandingVisits(on: nextWeek.start).map(\.time) == [nextWeek])
}

@Test func bookingInsertionRejectsLocksAndRevalidatesTheWholePreview() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let date = practice.dates[0]
    let jamie = try store.addClient(name: "Jamie Example")
    let robin = try store.addClient(name: "Robin Example")
    let target = try practice.time(date, at: 660)
    let selected = try store.book(clientID: jamie.id, at: practice.time(date, at: 900))
    let displaced = try store.book(clientID: robin.id, at: practice.time(date, at: 660, duration: 60))
    let preview = try store.previewBookingMove(appointmentID: selected.id, to: target)
    #expect(preview.changes.last?.appointment.time.minuteOfDay == 750)

    let peer = try practice.open()
    let block = try peer.saveTrainerBlock(civilDate: date, localMinutes: 760..<770)
    #expect(throws: ScheduleError.trainerBlocked) { try store.saveBookingMove(preview) }
    #expect(try practice.operationCounts() == [2, 2])
    try peer.withdrawTrainerBlock(id: block.id)

    try peer.confirm(appointmentID: displaced.id)
    #expect(throws: BookingError.confirmedVisitLocked) { try store.saveBookingMove(preview) }
    #expect(throws: BookingError.confirmedVisitLocked) { try store.previewBookingMove(appointmentID: selected.id, to: target) }
    let exactTime = try practice.time(date, at: 840, duration: 60)
    #expect(throws: BookingError.confirmedVisitLocked) {
        try store.previewBookingMove(appointmentID: displaced.id, to: exactTime)
    }
    #expect(try store.appointments() == [displaced, selected])
    #expect(try practice.operationCounts() == [3, 3])

    let inspection = try DatabaseQueue(path: practice.database.path)
    try inspection.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_unconfirm_outbox BEFORE INSERT ON appointment_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try peer.setBookingConfirmation(false, for: displaced) }
    #expect(throws: BookingError.confirmedVisitLocked) {
        try practice.open().previewBookingMove(appointmentID: selected.id, to: target)
    }
    #expect(try practice.operationCounts() == [3, 3])
    try inspection.write { try $0.execute(sql: "DROP TRIGGER fail_unconfirm_outbox") }

    try peer.setBookingConfirmation(false, for: displaced)
    try peer.setBookingConfirmation(false, for: displaced)
    let reopened = try practice.open()
    #expect(try reopened.appointments() == [displaced, selected])
    let unlocked = try reopened.previewBookingMove(appointmentID: selected.id, to: target)
    #expect(unlocked.changes.map(\.appointment.time.minuteOfDay) == [660, 750])
    #expect(try practice.operationCounts() == [4, 4])

    try peer.setBookingConfirmation(true, for: displaced)
    #expect(throws: BookingError.confirmedVisitLocked) { try store.saveBookingMove(unlocked) }
    #expect(try store.appointments() == [displaced, selected])
    #expect(try practice.operationCounts() == [5, 5])
}

@Test(arguments: [false, true])
func crossDateMoveRequiresAcceptanceOfTheCurrentStandingVisit(bookedSource: Bool) throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let peer = try practice.open()
    let client = try store.addClient(name: "Avery Example")
    let original = try practice.time("2026-12-02", at: 900, duration: 60)
    let morning = try practice.time("2026-12-03", at: 540, duration: 60)
    let evening = try practice.time(morning.civilDate, at: 1080, duration: 60)
    let sourceSlot = try store.addStandingSlot(clientID: client.id, startingAt: original)
    let source = try #require(sourceSlot.visit(on: original.start))
    let otherSlot = try store.addStandingSlot(clientID: client.id, startingAt: morning)
    let other = try #require(otherSlot.visit(on: morning.start))
    if bookedSource { _ = try store.bookStandingVisit(slotID: sourceSlot.id, on: original.start) }
    let before = try practice.operationCounts()

    func preview(_ time: AppointmentTime) throws -> BookingMovePreview {
        if bookedSource { return try store.previewBookingMove(appointmentID: source.id, to: time) }
        return try store.previewStandingVisitMove(source, to: time)
    }

    let touching = try preview(practice.time(morning.civilDate, at: 600, duration: 60))
    #expect(touching.needsReview && touching.otherVisits.map(\.id) == [other.id])
    #expect(throws: ScheduleError.standingOverlap(client: client.name)) {
        try preview(practice.time(morning.civilDate, at: 599, duration: 60))
    }
    let reviewed = try preview(evening)
    #expect(reviewed.otherVisits.map(\.time) == [morning])
    #expect(reviewed.otherVisits.first?.isBooked == false)
    #expect(throws: BookingError.sameDayVisitNeedsReview) { try store.saveBookingMove(reviewed) }
    #expect(try practice.operationCounts() == before)
    #expect(try store.appointments().map(\.time) == (bookedSource ? [original] : []))

    let earlier = try practice.time(morning.civilDate, at: 480, duration: 60)
    let changed = try peer.moveStandingVisit(slotID: otherSlot.id, on: morning.start, to: earlier)
    let afterPeerEdit = try practice.operationCounts()
    #expect(throws: BookingError.appointmentChanged) {
        try store.saveBookingMove(reviewed, acceptingSameDayVisits: true)
    }
    #expect(try practice.operationCounts() == afterPeerEdit)
    let refreshed = try preview(evening)
    #expect(refreshed.otherVisits.map(\.id) == [changed.id])
    #expect(refreshed.otherVisits.map(\.time) == [earlier])
    #expect(refreshed.otherVisits.first?.isBooked == true)
    let saved = try #require(store.saveBookingMove(refreshed, acceptingSameDayVisits: true).first)
    #expect(saved.id == source.id && saved.time == evening)
    #expect(try peer.appointments() == [changed, saved])
    #expect(try peer.projectedStandingVisits(on: original.start).isEmpty)
    #expect(try practice.operationCounts() == afterPeerEdit.map { $0 + 1 })
}

@Test func crossDateMoveReviewsTheSharedGroupMemberAndSavesAtTheEndpoint() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    try store.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 2), expectedRevisionID: nil)
    let owner = try store.addClient(name: "Avery Example")
    let partner = try store.addClient(name: "Blair Example")
    let group = try store.createClientGroup(memberIDs: [owner.id, partner.id], defaults: .init(duration: 60, name: "Demo Pair"))
    let morning = try practice.time("2026-12-03", at: 540, duration: 60)
    let edge = try practice.time(morning.civilDate, at: 600, duration: 60)
    let booking = try store.book(clientID: partner.id, at: practice.time("2026-12-02", at: 900, duration: 60))
    let initial = try store.previewBookingMove(appointmentID: booking.id, to: edge)
    #expect(!initial.needsReview)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: morning)
    #expect(throws: BookingError.appointmentChanged) { try store.saveBookingMove(initial) }
    let refreshed = try store.previewBookingMove(appointmentID: booking.id, to: edge)
    let other = try #require(refreshed.otherVisits.first)
    #expect(other.id == slot.visit(on: morning.start)?.id && other.name == "Demo Pair")
    #expect(other.sharedMembers.map(\.id) == [partner.id])
    #expect(try store.saveBookingMove(refreshed, acceptingSameDayVisits: true).first?.time == edge)
    #expect(try store.projectedStandingVisits(on: edge.start).map(\.id) == [other.id])
    #expect(try practice.operationCounts() == [2, 2])
}
