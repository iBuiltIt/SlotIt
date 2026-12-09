import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func changingOnlyTheRepeatPatternReviewsAndMovesBookedVisits() throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try fixture.time("2026-12-07")
    let anchor = try fixture.time("2026-12-14")
    let bookedTime = try fixture.time("2026-12-21")
    let skippedTime = try fixture.time("2026-12-28")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    let selected = try #require(slot.visit(on: anchor.start))
    let anchorBooking = try store.lockStandingVisit(selected)
    let booked = try store.bookStandingVisit(slotID: slot.id, on: bookedTime.start)
    try store.confirm(appointmentID: booked.id)
    try store.cancelStandingVisit(slotID: slot.id, on: skippedTime.start, reason: "Skipped for testing")

    let review = try store.previewStandingRevision(from: selected, startingAt: anchor,
                                                   recurrence: .everyOtherWeek, movingBookedVisits: true)
    let alternate = try store.previewStandingRevision(from: selected, startingAt: anchor,
                                                      recurrence: .monthlyDate, movingBookedVisits: true)
    let movedTime = try fixture.time("2026-12-28")
    let moves = review.bookedChanges.filter { $0.originalTime != $0.appointment.time }
    #expect(review.recurrence == .everyOtherWeek)
    #expect(review.firstTime == anchor)
    #expect(review.previousTime == first)
    #expect(moves.map(\.id) == [booked.id])
    #expect(moves.map(\.originalTime) == [bookedTime])
    #expect(moves.map(\.appointment.time) == [movedTime])
    #expect(moves.map(\.wasLocked) == [true])
    #expect(try store.appointments() == [anchorBooking, booked])
    #expect(try store.standingSlots() == [slot])

    let request = UUID()
    var receipt: StandingEditReceipt?
    let saved = try store.saveStandingRevision(review, id: request, capture: { receipt = $0 })
    let reopened = try fixture.open()
    #expect(try reopened.saveStandingRevision(review, id: request) == saved)
    #expect(throws: BookingError.appointmentChanged) {
        try reopened.saveStandingRevision(alternate, id: request)
    }
    let moved = try #require(try reopened.appointments().last)
    #expect(moved.id == booked.id)
    #expect(moved.time == movedTime)
    #expect(try reopened.bookingStates().first { $0.id == booked.id }?.phase == .scheduled)
    #expect(try reopened.bookingStates().first { $0.id == anchorBooking.id }?.phase == .confirmed)
    #expect(try reopened.editableStandingOccurrence(for: moved)?.slot.recurrence == .everyOtherWeek)
    #expect(try reopened.projectedStandingVisits(on: first.start).first?.id == slot.visit(on: first.start)?.id)
    #expect(try reopened.projectedStandingVisits(on: bookedTime.start).isEmpty)
    let movedSkip = try fixture.time("2027-01-11")
    #expect(try reopened.projectedStandingVisits(on: movedSkip.start).isEmpty)
    let nextRepeat = try fixture.time("2027-01-25")
    #expect(try reopened.projectedStandingVisits(on: nextRepeat.start).first?.time == nextRepeat)

    let undone = try store.restoreStandingEdit(#require(receipt), undo: true)
    #expect(try reopened.appointments() == [anchorBooking, booked])
    #expect(try reopened.standingSlots() == [slot])
    _ = try store.restoreStandingEdit(undone, undo: false)
    #expect(try reopened.standingSlots() == saved)
    #expect(try reopened.appointments() == [anchorBooking, moved])
}

@Test(arguments: [StandingRecurrence.monthlyDate, .monthlyWeekday])
func editingAChangedMonthlySeriesKeepsEarlierWeeklyRepeats(recurrence: StandingRecurrence) throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    let client = try store.addClient(name: "Jamie Example")
    let earlier = try fixture.time("2026-12-07")
    let anchor = try fixture.time("2026-12-14")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: earlier)
    let selected = try #require(slot.visit(on: anchor.start))
    let review = try store.previewStandingRevision(from: selected, startingAt: anchor,
                                                   recurrence: recurrence, movingBookedVisits: true)
    _ = try store.saveStandingRevision(review, id: UUID())

    let revised = try #require(try store.projectedStandingVisits(on: anchor.start).first)
    #expect(revised.id == selected.id)
    #expect(revised.slot.recurrence == recurrence)
    let january = try fixture.time(recurrence == .monthlyDate ? "2027-01-14" : "2027-01-11")
    #expect(try store.projectedStandingVisits(on: january.start).first?.time == january)
    let tooEarly = try fixture.time("2026-12-06")
    #expect(throws: BookingError.standingRevisionDate) {
        try store.previewStandingRevision(from: revised, startingAt: tooEarly,
                                          recurrence: .weekly, movingBookedVisits: true)
    }
    let backToWeekly = try store.previewStandingRevision(from: revised, startingAt: anchor,
                                                        recurrence: .weekly, movingBookedVisits: true)
    _ = try store.saveStandingRevision(backToWeekly, id: UUID())
    #expect(try store.projectedStandingVisits(on: earlier.start).first?.slot.id == slot.id)
    let nextWeek = try fixture.time("2026-12-21")
    #expect(try store.projectedStandingVisits(on: nextWeek.start).first?.id == slot.visit(on: nextWeek.start)?.id)
}

@Test func changingToAMonthlyPatternWithNoDestinationPreservesTheBooking() throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    let client = try store.addClient(name: "Jamie Example")
    let anchor = try fixture.time("2027-01-31")
    let bookedTime = try fixture.time("2027-02-07")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: anchor)
    let booked = try store.bookStandingVisit(slotID: slot.id, on: bookedTime.start)
    let selected = try #require(slot.visit(on: anchor.start))

    #expect(throws: BookingError.standingRevisionMissingDate) {
        try store.previewStandingRevision(from: selected, startingAt: anchor,
                                          recurrence: .monthlyDate, movingBookedVisits: true)
    }
    #expect(try store.appointments() == [booked])
    #expect(try store.standingSlots() == [slot])
}

@Test func changingToWeekdaysReviewsEachBookedMoveAndKeepsRepeatsDistinct() throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    let client = try store.addClient(name: "Casey Example")
    let anchor = try fixture.time("2026-12-07")
    let saturday = try fixture.time("2026-12-12")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: anchor)
    let selected = try #require(slot.visit(on: anchor.start))
    let first = try store.bookStandingVisit(slotID: slot.id, on: fixture.time("2026-12-14").start)
    let second = try store.bookStandingVisit(slotID: slot.id, on: fixture.time("2026-12-21").start)
    try store.confirm(appointmentID: second.id)

    #expect(throws: ScheduleError.invalidTime) {
        try store.previewStandingRevision(from: selected, startingAt: saturday,
                                          recurrence: .weekdays, movingBookedVisits: true)
    }
    #expect(throws: ScheduleError.invalidTime) {
        try store.bookRepeatingAppointment(clientID: client.id, startingAt: saturday, recurrence: .weekdays)
    }
    #expect(throws: ScheduleError.invalidTime) {
        try TrainerBlock(civilDate: anchor.civilDate, localMinutes: 0..<1440, zone: .gmt, recurrence: .weekends)
    }
    let review = try store.previewStandingRevision(from: selected, startingAt: anchor,
                                                   recurrence: .weekdays, movingBookedVisits: true)
    let tuesday = try fixture.time("2026-12-08")
    let wednesday = try fixture.time("2026-12-09")
    #expect(review.bookedChanges.map(\.id) == [first.id, second.id])
    #expect(review.bookedChanges.map(\.originalTime) == [first.time, second.time])
    #expect(review.bookedChanges.map(\.appointment.time) == [tuesday, wednesday])
    #expect(review.bookedChanges.map(\.wasLocked) == [false, true])
    #expect(try store.appointments() == [first, second])

    _ = try store.saveStandingRevision(review, id: UUID())
    let reopened = try fixture.open()
    let revised = try #require(reopened.standingSlots().first(where: { $0.recurrence == .weekdays }))
    let appointments = try reopened.appointments()
    #expect(appointments.map(\.id) == [first.id, second.id])
    #expect(appointments.map(\.time) == [tuesday, wednesday])
    let moved = try #require(appointments.first)
    #expect(try reopened.editableStandingOccurrence(for: moved)?.id == first.id)
    let plan = try reopened.previewScheduledDropIn(slotID: revised.id, person: .guest,
                                                   startDate: anchor.civilDate, ending: .visits(4), id: UUID())
    #expect(plan.visits.map(\.time.civilDate) == ["2026-12-07", "2026-12-08", "2026-12-09", "2026-12-10"])
    #expect(plan.visits.dropFirst().prefix(2).map(\.occurrenceDate) == [first.time.civilDate, second.time.civilDate])
    #expect(plan.visits.dropFirst().prefix(2).map(\.id) == [first.id, second.id])

    let thursday = try fixture.time("2026-12-10")
    try reopened.cancelStandingVisit(slotID: revised.id, on: thursday.start, reason: "Skipped for testing")
    #expect(try reopened.projectedStandingVisits(on: thursday.start).isEmpty)
    let friday = try fixture.time("2026-12-11")
    #expect(try reopened.projectedStandingVisits(on: friday.start).first?.time == friday)
    #expect(try reopened.projectedStandingVisits(on: saturday.start).isEmpty)
}

@Test func customWeeklyRepeatsKeepTheirCadenceAndSingleDateSkipsAfterRestore() throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    let client = try store.addClient(name: "Casey Example")
    let rule = try #require(CustomWeeklyRepeat(weeks: 3, weekdays: [2, 4]))
    let recurrence = StandingRecurrence.customWeekly(rule)
    let monday = try fixture.time("2026-12-07")
    let wednesday = try fixture.time("2026-12-09")
    let inactiveWeek = try fixture.time("2026-12-16")
    let nextMonday = try fixture.time("2026-12-28")
    let nextWednesday = try fixture.time("2026-12-30")
    let january = try fixture.time("2027-01-18")
    let tuesday = try fixture.time("2026-12-08")
    #expect(throws: ScheduleError.invalidTime) {
        try store.bookRepeatingAppointment(clientID: client.id, startingAt: tuesday, recurrence: recurrence)
    }
    let saved = try store.bookRepeatingAppointment(clientID: client.id, startingAt: wednesday, recurrence: recurrence)
    #expect(saved.slot.visit(on: monday.start) == nil)
    #expect(saved.slot.visit(on: inactiveWeek.start) == nil)
    let mondayRepeat = try #require(saved.slot.visit(on: nextMonday.start))
    let wednesdayRepeat = try #require(saved.slot.visit(on: nextWednesday.start))
    #expect(mondayRepeat.id != wednesdayRepeat.id)
    #expect(try store.appointments() == [saved.firstVisit])
    try store.cancelStandingVisit(slotID: saved.slot.id, on: nextWednesday.start, reason: "Skipped for testing")

    let block = try TrainerBlock(civilDate: monday.civilDate, localMinutes: 660..<720, zone: .gmt,
                                 lastDate: nextWednesday.civilDate, recurrence: recurrence)
    let savedBlock = try store.saveBlackout(store.previewBlackout(block))
    let skippedBlock = try #require(savedBlock.occurrence(on: wednesday.start))
    try store.removeBlackout(skippedBlock)

    let reopened = try fixture.open()
    let backup = fixture.directory.appending(path: "backup.json")
    let exported = try reopened.exportBackup(to: backup)
    let restored = try PracticeStore(url: fixture.directory.appending(path: "Restored.sqlite"))
    let preview = try restored.previewRestore(from: backup)
    #expect(preview.summary.pending == exported.pending)
    try restored.restoreBackup(preview)

    let restoredSlot = try #require(restored.standingSlots().first)
    #expect(restoredSlot.recurrence == recurrence)
    #expect(restoredSlot.visit(on: nextWednesday.start)?.id == wednesdayRepeat.id)
    #expect(try restored.projectedStandingVisits(on: nextWednesday.start).isEmpty)
    #expect(try restored.projectedStandingVisits(on: nextMonday.start).map(\.id) == [mondayRepeat.id])
    #expect(try restored.projectedStandingVisits(on: january.start).first?.time == january)
    #expect(try restored.appointments() == [saved.firstVisit])

    let restoredBlock = try #require(restored.trainerBlocks().first)
    #expect(restoredBlock.recurrence == recurrence)
    #expect(restoredBlock.occurrence(on: monday.start) != nil)
    #expect(restoredBlock.occurrence(on: wednesday.start) == nil)
    #expect(restoredBlock.occurrence(on: inactiveWeek.start) == nil)
    #expect(restoredBlock.occurrence(on: nextMonday.start) != nil)
    #expect(restoredBlock.occurrence(on: nextWednesday.start) != nil)
    #expect(restoredBlock.occurrence(on: january.start) == nil)
}

@Test func editingCustomWeeklyFromWednesdayKeepsMondayAndReviewsBookedMoves() throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    let client = try store.addClient(name: "Morgan Example")
    let recurrence = StandingRecurrence.customWeekly(try #require(CustomWeeklyRepeat(weeks: 3, weekdays: [2, 4])))
    let monday = try fixture.time("2026-12-07")
    let wednesday = try fixture.time("2026-12-09")
    let nextMonday = try fixture.time("2026-12-28")
    let nextWednesday = try fixture.time("2026-12-30")
    let saved = try store.bookRepeatingAppointment(clientID: client.id, startingAt: monday, recurrence: recurrence)
    let selected = try #require(saved.slot.visit(on: wednesday.start))
    let laterVisit = try #require(saved.slot.visit(on: nextWednesday.start))
    let locked = try store.lockStandingVisit(laterVisit)

    let newTime = try fixture.time(wednesday.civilDate, minute: 660)
    let movedMonday = try fixture.time(nextMonday.civilDate, minute: 660)
    let movedWednesday = try fixture.time(nextWednesday.civilDate, minute: 660)
    let review = try store.previewStandingRevision(from: selected, startingAt: newTime, movingBookedVisits: true)
    #expect(review.previousTime == monday)
    #expect(review.bookedChanges.map(\.id) == [locked.id])
    #expect(review.bookedChanges.map(\.originalTime) == [nextWednesday])
    #expect(review.bookedChanges.map(\.appointment.time) == [movedWednesday])
    #expect(review.bookedChanges.map(\.wasLocked) == [true])
    #expect(try store.appointments() == [saved.firstVisit, locked])

    var receipt: StandingEditReceipt?
    _ = try store.saveStandingRevision(review, id: UUID(), capture: { receipt = $0 })
    let reopened = try fixture.open()
    #expect(try reopened.appointments().map(\.time) == [monday, movedWednesday])
    #expect(try reopened.appointments().map(\.id) == [saved.firstVisit.id, locked.id])
    #expect(try reopened.projectedStandingVisits(on: nextMonday.start).first?.time == movedMonday)
    let newVisit = try #require(reopened.projectedStandingVisits(on: wednesday.start).first)
    #expect(newVisit.id == selected.id)
    #expect(newVisit.slot.recurrence == recurrence)
    _ = try store.restoreStandingEdit(#require(receipt), undo: true)
    #expect(try reopened.appointments() == [saved.firstVisit, locked])
}

@Test func reschedulingRepeatsMovesBookedOccurrencesAtomicallyAcrossWeeks() throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    let peer = try fixture.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try fixture.time("2026-12-07")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    let dates = ["2026-12-07", "2026-12-14", "2026-12-21"]
    let bookings = try dates.map { try store.bookStandingVisit(slotID: slot.id, on: fixture.time($0).start) }
    try store.confirm(appointmentID: bookings[1].id)
    let selected = try #require(try store.editableStandingOccurrence(for: bookings[1]))
    let proposedFirst = try fixture.time("2026-12-22", minute: 660)
    let laterDate = try fixture.time("2026-12-29", minute: 660)
    let stale = try store.previewStandingRevision(from: selected, startingAt: proposedFirst, movingBookedVisits: true)
    #expect(stale.bookedChanges.map(\.id) == [bookings[1].id, bookings[2].id])
    #expect(stale.bookedChanges.map(\.appointment.time) == [proposedFirst, laterDate])
    #expect(stale.bookedChanges.map(\.wasLocked) == [true, false])

    try peer.confirm(appointmentID: bookings[2].id)
    let request = UUID()
    #expect(throws: BookingError.appointmentChanged) { try store.saveStandingRevision(stale, id: request) }
    let preview = try store.previewStandingRevision(from: selected, startingAt: proposedFirst, movingBookedVisits: true)
    let db = try DatabaseQueue(path: fixture.database.path)
    try db.write {
        try $0.execute(sql: """
            CREATE TRIGGER reject_series_revision BEFORE INSERT ON standing_slot_revision_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.saveStandingRevision(preview, id: request) }
    #expect(try peer.standingSlots() == [slot])
    #expect(try peer.appointments() == bookings)
    try db.write { try $0.execute(sql: "DROP TRIGGER reject_series_revision") }

    var receipt: StandingEditReceipt?
    let saved = try store.saveStandingRevision(preview, id: request, capture: { receipt = $0 })
    #expect(try peer.saveStandingRevision(preview, id: request) == saved)
    #expect(try peer.appointments().map(\.time) == [first, proposedFirst, laterDate])
    #expect(try peer.projectedStandingVisits(on: laterDate.start).isEmpty)
    #expect(try peer.bookingStates().filter { $0.id != bookings[0].id }.allSatisfy { $0.phase == .scheduled })
    for booking in bookings.dropFirst() {
        let history = try peer.bookingHistory(appointmentID: booking.id)
        #expect(history.filter { $0.kind == .move }.count == 1)
        #expect(history.filter { $0.kind == .confirm }.count == 1)
        #expect(history.allSatisfy { $0.occurrenceDate == booking.time.civilDate && $0.standingSlotID == slot.id })
    }
    let moved = try #require(try peer.appointments().last)
    let currentOccurrence = try #require(try peer.editableStandingOccurrence(for: moved))
    #expect(currentOccurrence.id == bookings[2].id)
    #expect(currentOccurrence.time == laterDate)

    let undone = try store.restoreStandingEdit(#require(receipt), undo: true)
    #expect(try peer.standingSlots() == [slot])
    #expect(try peer.appointments() == bookings)
    #expect(try peer.bookingStates().filter { $0.id != bookings[0].id }.allSatisfy { $0.phase == .confirmed })
    _ = try store.restoreStandingEdit(undone, undo: false)
    #expect(try peer.standingSlots() == saved)
    #expect(try peer.appointments().map(\.time) == [first, proposedFirst, laterDate])
}

@Test func endingRepeatsUsesTheSelectedCutoffAndKeepsEarlierBookings() throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    let peer = try fixture.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try fixture.time("2026-11-16")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    let past = try store.bookStandingVisit(slotID: slot.id, on: first.start)
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: past.id)
    let ledger = try store.sessionLog(for: client.id)
    let earlier = try store.bookStandingVisit(slotID: slot.id, on: fixture.time("2026-12-14").start)
    let cutoff = try fixture.time("2026-12-21")
    let locked = try store.bookStandingVisit(slotID: slot.id, on: cutoff.start)
    try store.confirm(appointmentID: locked.id)
    let moved = try store.bookStandingVisit(slotID: slot.id, on: fixture.time("2026-12-28").start)
    let keepMoved = try store.move(appointmentID: moved.id, to: fixture.time("2026-12-16"))
    let later = try fixture.time("2027-01-04")
    let future = try store.bookStandingVisit(slotID: slot.id, on: later.start)

    let review = try store.previewStandingSeriesEnd(slotID: slot.id, from: cutoff.start)
    #expect(review.cancelledIDs == [locked.id, future.id])
    #expect(review.visits.first?.isConfirmed == true)
    let db = try DatabaseQueue(path: fixture.database.path)
    try db.write {
        try $0.execute(sql: """
            CREATE TRIGGER reject_series_end BEFORE INSERT ON standing_slot_end_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    let request = UUID()
    #expect(throws: DatabaseError.self) { try store.saveStandingDeletion(review, id: request) }
    #expect(try peer.previewStandingSeriesEnd(slotID: slot.id, from: cutoff.start) == review)
    try db.write { try $0.execute(sql: "DROP TRIGGER reject_series_end") }

    var receipt: StandingEditReceipt?
    let saved = try store.saveStandingDeletion(review, id: request, capture: { receipt = $0 })
    #expect(saved.first?.endsBefore == cutoff.civilDate)
    #expect(saved.first?.deletedOn == nil)
    #expect(try peer.saveStandingDeletion(review, id: request) == saved)
    #expect(try peer.appointments() == [past, earlier, keepMoved])
    #expect(try peer.sessionLog(for: client.id) == ledger)
    #expect(try peer.projectedStandingVisits(on: fixture.time("2026-12-07").start).count == 1)
    #expect(try peer.projectedStandingVisits(on: fixture.time("2027-01-11").start).isEmpty)
    guard case .noCancellation = try peer.previewStandingReinstatement(slotID: slot.id, inWeekOf: cutoff.start) else {
        Issue.record("An ended series offered to restore a cancelled visit")
        return
    }
    let action = try #require(receipt)
    let other = try peer.addClient(name: "Robin Example")
    let reserved = try peer.book(clientID: other.id, at: locked.time)
    #expect(throws: ScheduleError.overlap(client: other.name)) { try store.restoreStandingEdit(action, undo: true) }
    #expect(try peer.standingSlots() == saved)
    #expect(try peer.bookingStates().first { $0.id == locked.id }?.phase == .cancelled)
    try peer.cancel(appointmentID: reserved.id, reason: "Test reservation")
    let undone = try store.restoreStandingEdit(action, undo: true)
    #expect(try peer.appointments() == [past, earlier, keepMoved, locked, future])
    #expect(try peer.bookingStates().first { $0.id == locked.id }?.phase == .confirmed)
    _ = try store.restoreStandingEdit(undone, undo: false)
    #expect(try peer.appointments() == [past, earlier, keepMoved])
}

@Test func endingRevisedFortnightAtCutoverKeepsBothEditsReversible() throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try fixture.time("2026-11-27", minute: 19 * 60 + 15)
    var creation: StandingEditReceipt?
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: first, recurrence: .everyOtherWeek,
                                        capture: { creation = $0 })
    let added = try #require(creation)
    let undone = try store.restoreStandingEdit(added, undo: true)
    #expect(try store.standingSlots().isEmpty)
    _ = try store.restoreStandingEdit(undone, undo: false)
    #expect(try store.standingSlots() == [slot])

    let booked = try store.lockStandingVisit(#require(slot.visit(on: first.start)))
    #expect(throws: SavedBookingEditError.changed) { try store.restoreStandingEdit(added, undo: true) }
    let selected = try #require(try store.editableStandingOccurrence(for: booked))
    let target = try fixture.time(first.civilDate, minute: 19 * 60 + 30)
    let revision = try store.previewStandingRevision(from: selected, startingAt: target, movingBookedVisits: true)
    _ = try store.saveStandingRevision(revision, id: UUID())
    #expect(try store.appointments().map(\.time) == [target])

    let end = try store.previewStandingSeriesEnd(slotID: slot.id, from: target.start)
    #expect(end.cancelledIDs == [booked.id])
    var ending: StandingEditReceipt?
    _ = try store.saveStandingDeletion(end, id: UUID(), capture: { ending = $0 })
    #expect(try store.appointments().isEmpty)
    let nextRepeat = try fixture.time("2026-12-11")
    #expect(try store.projectedStandingVisits(on: nextRepeat.start).isEmpty)

    let restored = try store.restoreStandingEdit(#require(ending), undo: true)
    #expect(try store.appointments().map(\.time) == [target])
    #expect(try store.projectedStandingVisits(on: nextRepeat.start).count == 1)
    _ = try store.restoreStandingEdit(restored, undo: false)
    #expect(try store.appointments().isEmpty)
    #expect(try store.projectedStandingVisits(on: nextRepeat.start).isEmpty)
}

@Test(arguments: [false, true])
func editingRepeatsFromAnElapsedBookingMovesFutureBookingsOnly(recordedAttendance: Bool) throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    let client = try store.addClient(name: "Jamie Example")
    let dayBefore = try fixture.time("2026-11-26")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: dayBefore)
    let elapsed = try store.bookStandingVisit(slotID: slot.id, on: dayBefore.start)
    if recordedAttendance { try store.recordAttendance(AttendanceInput(.attended), appointmentID: elapsed.id) }
    let history = try store.bookingHistory(appointmentID: elapsed.id)
    let log = try store.sessionLog(for: client.id)
    let next = try fixture.time("2026-12-03")
    let upcoming = try store.bookStandingVisit(slotID: slot.id, on: next.start)
    try store.confirm(appointmentID: upcoming.id)

    let selected = try #require(try store.editableStandingOccurrence(for: elapsed))
    let first = try fixture.time(dayBefore.civilDate, minute: 660)
    let target = try fixture.time(next.civilDate, minute: 660)
    let review = try store.previewStandingRevision(from: selected, startingAt: first, movingBookedVisits: true)
    #expect(review.bookedChanges.map(\.id) == [upcoming.id])
    _ = try store.saveStandingRevision(review, id: UUID())

    #expect(try store.appointments().map(\.time) == [elapsed.time, target])
    #expect(try store.bookingHistory(appointmentID: elapsed.id) == history)
    #expect(try store.sessionLog(for: client.id) == log)
}

@Test func editingRepeatsRechecksRecordedAttendanceOnlyForVisitsThatMove() throws {
    let fixture = try SeriesChangeFixture()
    let laterClock = try fixture.open(asOf: fixture.time("2026-12-08").start)
    let client = try laterClock.addClient(name: "Jamie Example")
    let first = try fixture.time("2026-12-07")
    let slot = try laterClock.addStandingSlot(clientID: client.id, startingAt: first)
    let attended = try laterClock.bookStandingVisit(slotID: slot.id, on: first.start)
    try laterClock.recordAttendance(AttendanceInput(.attended), appointmentID: attended.id)
    let laterDate = try fixture.time("2026-12-14")
    let later = try laterClock.bookStandingVisit(slotID: slot.id, on: laterDate.start)
    _ = try laterClock.move(appointmentID: later.id, to: fixture.time("2026-12-15"))
    let originalLog = try laterClock.sessionLog(for: client.id)
    let originalHistory = try laterClock.bookingHistory(appointmentID: attended.id)

    // An installation with a clock set earlier may see the recorded outcome before the booked date.
    let store = try fixture.open()
    let selected = try #require(try store.editableStandingOccurrence(for: attended))
    let changed = try fixture.time(first.civilDate, minute: 660)
    #expect(throws: BookingError.visitHasRecordedOutcome) {
        try store.previewStandingRevision(from: selected, startingAt: changed, movingBookedVisits: true)
    }
    let review = try store.previewStandingRevision(from: selected, startingAt: first, movingBookedVisits: true)
    _ = try store.saveStandingRevision(review, id: UUID())
    #expect(try store.appointments().map(\.time) == [first, laterDate])
    #expect(try store.bookingHistory(appointmentID: attended.id) == originalHistory)
    #expect(try store.sessionLog(for: client.id) == originalLog)
}

@Test(arguments: [false, true])
func repeatConversionKeepsTheOriginalBookingAndItsDatedDetails(groupVisit: Bool) throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    try store.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 3, plans: []), expectedRevisionID: nil)
    let client = try store.addClient(name: "Jamie Example")
    let start = try fixture.time("2026-12-08")
    let booking: Appointment
    if groupVisit {
        let partner = try store.addClient(name: "Taylor Example")
        let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: .init(duration: 60))
        booking = try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: start)
    } else {
        booking = try store.book(clientID: client.id, at: start)
    }
    try store.confirm(appointmentID: booking.id)
    try store.saveSessionNote("Bring the practice log.", for: booking.id, expectedRevisionID: nil)
    let planned = try store.reviewPlannedAttendees(for: .booking(booking))
    let guest = PlannedDropIn(person: .guest)
    _ = try store.savePlannedAttendees([], oneTimeDropIns: [guest], review: planned, id: UUID())
    let originalHistory = try store.bookingHistory(appointmentID: booking.id)
    let ledger = try store.ledgerHistory()

    var conversion: StandingEditReceipt?
    try store.startRepeating(booking, recurrence: .weekly) { conversion = $0 }
    try store.startRepeating(booking, recurrence: .weekly)
    let reopened = try fixture.open()
    let next = try #require(try reopened.firstContinuation(for: booking))
    #expect(next.civilDate == "2026-12-15")
    #expect(try reopened.standingSlots().count == 1)
    #expect(try reopened.appointments() == [booking])
    #expect(try reopened.repeatingBookingIDs(for: reopened.bookingStates()) == [booking.id])
    let nextTime = try #require(next.time)
    let scheduled = try reopened.sessionVisits(for: client.id, projecting: [nextTime.start])
    #expect(scheduled.first { $0.id == booking.id }?.isRepeating == true)
    #expect(scheduled.first { $0.id == next.id }?.isRepeating == true)
    #expect(try reopened.projectedStandingVisits(on: start.start).isEmpty)
    #expect(try reopened.bookingHistory(appointmentID: booking.id) == originalHistory)
    #expect(try reopened.bookingStates().first?.phase == .confirmed)
    #expect(try reopened.reviewPlannedAttendees(for: .booking(booking)).dropIns == [guest])
    #expect(try reopened.reviewPlannedAttendees(for: .proposal(next)).dropIns.isEmpty)

    let review = try reopened.previewKeepingOnly(.booking(booking), from: next)
    #expect(review.keptTime == start && review.cancelledIDs.isEmpty)
    _ = try reopened.saveStandingDeletion(review, id: UUID())
    #expect(try store.firstContinuation(for: booking) == nil)
    #expect(try store.repeatingBookingIDs(for: store.bookingStates()).isEmpty)
    #expect(try store.sessionVisits(for: client.id, projecting: []).first { $0.id == booking.id }?.isRepeating == false)
    #expect(try store.calendarSessionNotes(for: [booking], proposals: []).current[booking.id]?.text == "Bring the practice log.")
    #expect(try store.appointments() == [booking])
    #expect(try store.ledgerHistory() == ledger)
    #expect(conversion != nil)
}

@Test func repeatConversionReviewsLaterMovesAndRechecksNotesBeforeCancelling() throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    try store.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 2, plans: []), expectedRevisionID: nil)
    let peer = try fixture.open()
    let client = try store.addClient(name: "Jamie Example")
    let pastTime = try fixture.time("2026-11-24")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: pastTime)
    let past = try store.bookStandingVisit(slotID: slot.id, on: pastTime.start)
    try store.recordAttendance(.init(.attended), appointmentID: past.id)
    let earlier = try store.bookStandingVisit(slotID: slot.id, on: fixture.time("2026-12-01").start)
    let keepTime = try fixture.time("2026-12-08")
    let kept = try #require(try store.projectedStandingVisits(on: keepTime.start).first)
    let later = try store.bookStandingVisit(slotID: slot.id, on: fixture.time("2026-12-15").start)
    let moved = try store.move(appointmentID: later.id, to: fixture.time("2026-12-04"))
    try store.confirm(appointmentID: moved.id)
    let planned = try store.reviewPlannedAttendees(for: .booking(moved))
    _ = try store.savePlannedAttendees([], oneTimeDropIns: [.init(person: .guest)], review: planned, id: UUID())
    let outcome = try store.ledgerHistory()

    let review = try store.previewKeepingOnly(.proposal(kept), from: kept)
    #expect(review.cancelledIDs == [moved.id])
    #expect(review.visits.first?.isConfirmed == true)
    #expect(review.visits.first?.wasMoved == true)
    #expect(review.visits.first?.hasAttendeeChanges == true)
    #expect(try store.appointments() == [past, earlier, moved])
    try peer.saveSessionNote("Ask about the change of time.", for: moved.id, expectedRevisionID: nil)
    #expect(throws: BookingError.appointmentChanged) { try store.saveStandingDeletion(review, id: UUID()) }
    #expect(try store.appointments() == [past, earlier, moved])

    let updated = try store.previewKeepingOnly(.proposal(kept), from: kept)
    #expect(updated.visits.first?.hasNote == true)
    let operationID = UUID()
    let connection = try DatabaseQueue(path: fixture.database.path)
    try connection.write {
        try $0.execute(sql: """
            CREATE TRIGGER interrupt_keep_visit BEFORE INSERT ON standing_slot_end_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.saveStandingDeletion(updated, id: operationID) }
    #expect(try peer.appointments() == [past, earlier, moved])
    #expect(try peer.previewKeepingOnly(.proposal(kept), from: kept) == updated)
    try connection.write { try $0.execute(sql: "DROP TRIGGER interrupt_keep_visit") }
    var receipt: StandingEditReceipt?
    _ = try store.saveStandingDeletion(updated, id: operationID) { receipt = $0 }
    _ = try store.saveStandingDeletion(updated, id: operationID)
    let keptBooking = try #require(try peer.appointments().first { $0.id == kept.id })
    #expect(try peer.appointments() == [past, earlier, keptBooking])
    #expect(try peer.editableStandingOccurrence(for: keptBooking) == nil)
    #expect(try !peer.repeatingBookingIDs(for: peer.bookingStates()).contains(keptBooking.id))
    #expect(try peer.sessionVisits(for: client.id, projecting: []).first { $0.id == keptBooking.id }?.isRepeating == false)
    #expect(try peer.bookingStates().first { $0.id == moved.id }?.phase == .cancelled)
    #expect(try peer.sessionVisits(for: client.id, projecting: []).first { $0.id == moved.id }?.note?.text ==
            "Ask about the change of time.")
    #expect(try peer.ledgerHistory() == outcome)

    let edit = try #require(receipt)
    let undone = try store.restoreStandingEdit(edit, undo: true)
    #expect(try store.appointments() == [past, earlier, moved])
    #expect(try store.projectedStandingVisits(on: keepTime.start).first?.id == kept.id)
    _ = try store.restoreStandingEdit(undone, undo: false)
    #expect(try store.appointments() == [past, earlier, keptBooking])
}

@Test func repeatConversionRequiresTheVisitToBeUpcoming() throws {
    let fixture = try SeriesChangeFixture()
    let store = try fixture.open()
    let client = try store.addClient(name: "Jamie Example")
    let booking = try store.book(clientID: client.id, at: fixture.time("2026-11-27", minute: 720))
    #expect(throws: BookingError.repeatConversionAlreadyStarted) {
        try store.startRepeating(booking, recurrence: .weekly)
    }
    #expect(try store.standingSlots().isEmpty)
}

private final class SeriesChangeFixture {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let now: Date
    var database: URL { directory.appending(path: "Practice.sqlite") }

    init() throws {
        now = try AppointmentTime(civilDate: "2026-11-27", minuteOfDay: 720, zone: .gmt, duration: 1).start
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func open(asOf time: Date? = nil) throws -> PracticeStore {
        let clock = time ?? now
        return try PracticeStore(url: database, initialTimeZone: .gmt, now: { clock })
    }

    func time(_ date: String, minute: Int = 540) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60)
    }
}
