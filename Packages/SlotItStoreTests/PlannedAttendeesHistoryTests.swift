import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func plannedAttendeeUndoReversesRecurringCreationEditAndEndWithoutLosingTheGuest() throws {
    let fixture = try AttendeeHistoryFixture()
    defer { fixture.clean() }
    let store = fixture.store
    let target = fixture.target
    let original = try store.reviewPlannedAttendees(for: target)
    let guest = try store.previewScheduledDropIn(slotID: fixture.slot.id, person: .guest,
        startDate: original.time.civilDate, ending: .visits(2), id: UUID())
    let named = PlannedDropIn(person: .client(fixture.dropIn.id))
    let added = try #require(try store.savePlannedAttendees([], oneTimeDropIns: [named], recurringChanges: [guest],
                                                           review: original, id: UUID()))
    let current = try store.reviewPlannedAttendees(for: target)
    let currentGuest = try #require(current.recurringPlans.first)
    let extensionPreview = try store.previewScheduledDropInEdit(currentGuest, from: current.time.civilDate,
                                                                ending: .visits(4), id: UUID())
    let extended = try #require(try store.savePlannedAttendees([], recurringChanges: [extensionPreview],
                                                              review: current, id: UUID()))
    let next = try store.reviewPlannedAttendees(for: target)
    let stopRequest = UUID()
    let ended = try #require(try store.savePlannedAttendees([], endingRecurring: [guest.id],
                                                           review: next, id: stopRequest))
    #expect(try store.reviewPlannedAttendees(for: target).recurringDropIns.isEmpty)

    _ = try store.restorePlannedAttendees(ended.before, ifCurrent: ended.after)
    #expect(try store.savePlannedAttendees([], endingRecurring: [guest.id], review: next, id: stopRequest) == nil)
    #expect(try store.scheduledDropInPlans(for: fixture.slot.seriesID).first?.visits.count == 4)
    _ = try store.restorePlannedAttendees(extended.before, ifCurrent: extended.after)
    #expect(try store.scheduledDropInPlans(for: fixture.slot.seriesID).first?.visits.count == 2)
    _ = try store.restorePlannedAttendees(added.before, ifCurrent: added.after)
    let empty = try store.reviewPlannedAttendees(for: target)
    #expect(empty.dropIns.isEmpty)
    #expect(empty.recurringPlans.isEmpty)

    _ = try store.restorePlannedAttendees(added.after, ifCurrent: added.before)
    _ = try store.restorePlannedAttendees(extended.after, ifCurrent: extended.before)
    let reopened = try fixture.open()
    let restored = try reopened.reviewPlannedAttendees(for: target)
    #expect(restored.oneTimeDropIns == [named])
    #expect(restored.recurringPlans.first?.id == guest.id)
    #expect(restored.recurringPlans.first?.visits.count == 4)
    _ = try store.restorePlannedAttendees(ended.after, ifCurrent: ended.before)
    #expect(try reopened.reviewPlannedAttendees(for: target).recurringDropIns.isEmpty)
}

@Test func plannedAttendeeUndoRollsBackAndRejectsAChangedVisit() throws {
    let fixture = try AttendeeHistoryFixture()
    defer { fixture.clean() }
    let store = fixture.store
    let target = fixture.target
    let original = try store.reviewPlannedAttendees(for: target)
    let guest = try store.previewScheduledDropIn(slotID: fixture.slot.id, person: .guest,
        startDate: original.time.civilDate, ending: .visits(2), id: UUID())
    let change = try #require(try store.savePlannedAttendees([], recurringChanges: [guest], review: original, id: UUID()))
    let connection = try DatabaseQueue(path: fixture.database.path)
    try connection.write { try $0.execute(sql: """
        CREATE TRIGGER interrupt_attendee_undo BEFORE INSERT ON planned_attendees_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) { try store.restorePlannedAttendees(change.before, ifCurrent: change.after) }
    #expect(try store.reviewPlannedAttendees(for: target).recurringDropIns.count == 1)
    #expect(try connection.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM scheduled_drop_in_history_outbox") } == 0)
    try connection.write { try $0.execute(sql: "DROP TRIGGER interrupt_attendee_undo") }
    _ = try store.restorePlannedAttendees(change.before, ifCurrent: change.after)
    #expect(try store.reviewPlannedAttendees(for: target).recurringPlans.isEmpty)

    let peer = try fixture.open()
    let fresh = try peer.reviewPlannedAttendees(for: target)
    let named = PlannedDropIn(person: .client(fixture.dropIn.id))
    try peer.savePlannedAttendees([], oneTimeDropIns: [named], review: fresh, id: UUID())
    #expect(throws: PlannedAttendeesError.visitChanged) {
        try store.restorePlannedAttendees(change.after, ifCurrent: change.before)
    }
    #expect(try store.reviewPlannedAttendees(for: target).dropIns == [named])
}

@Test func plannedAttendeeUndoKeepsAttendanceRecordedOnAnotherAffectedVisit() throws {
    let fixture = try AttendeeHistoryFixture()
    defer { fixture.clean() }
    let store = fixture.store
    let target = fixture.target
    let later = try AppointmentTime(civilDate: "2027-01-18", minuteOfDay: 540, zone: .gmt, duration: 60)
    let booked = try store.bookStandingVisit(slotID: fixture.slot.id, on: later.start)
    let original = try store.reviewPlannedAttendees(for: target)
    let guest = try store.previewScheduledDropIn(slotID: fixture.slot.id, person: .guest,
        startDate: original.time.civilDate, ending: .visits(2), id: UUID())
    let change = try #require(try store.savePlannedAttendees([], recurringChanges: [guest], review: original, id: UUID()))
    let peer = try PracticeStore(url: fixture.database, now: { later.end })
    let attendance = try peer.groupAttendanceSession(for: booked)
    let recorded = try peer.previewGroupAttendance([booked.client.id], guestCount: 1, in: attendance)
    _ = try peer.saveGroupAttendance(recorded, in: attendance)

    #expect(throws: BookingError.visitHasRecordedOutcome) {
        try store.restorePlannedAttendees(change.before, ifCurrent: change.after)
    }
    #expect(try store.scheduledDropInPlans(for: fixture.slot.seriesID).first?.visits.count == 2)
    #expect(try store.groupAttendanceReviews()[booked.id]?.decision?.guestCount == 1)
}

@Test func aRecurringAttendeeCanBeEndedAgainFromALaterDateAfterUndo() throws {
    let fixture = try AttendeeHistoryFixture()
    defer { fixture.clean() }
    let store = fixture.store
    let first = try #require(fixture.slot.visit(on: fixture.slot.firstTime.start))
    let draft = try store.previewScheduledDropIn(slotID: fixture.slot.id, person: .guest,
        startDate: first.civilDate, ending: .visits(2), id: UUID())
    try store.saveScheduledDropIn(draft)
    let before = try #require(try store.scheduledDropInPlans(for: fixture.slot.seriesID).first)
    let ended = try store.endScheduledDropIn(before)
    #expect(ended.visits.isEmpty)
    let restored = try store.restoreScheduledDropIn(before, ifCurrent: ended)
    #expect(restored.visits.count == 2)

    let later = try AppointmentTime(civilDate: "2027-01-12", minuteOfDay: 540, zone: .gmt, duration: 60)
    let peer = try PracticeStore(url: fixture.database, now: { later.start })
    let endedLater = try peer.endScheduledDropIn(restored)
    #expect(endedLater.schedule.stoppedBefore == "2027-01-12")
    #expect(endedLater.visits.map(\.id) == [first.id])
}

@Test func plannedAttendeeUndoCanFollowAReversedBookingMove() throws {
    let fixture = try AttendeeHistoryFixture()
    defer { fixture.clean() }
    let store = fixture.store
    let booked = try store.bookStandingVisit(slotID: fixture.slot.id, on: fixture.slot.firstTime.start)
    let target = PlannedAttendeesTarget.booking(booked)
    let initial = try store.reviewPlannedAttendees(for: target)
    let guest = PlannedDropIn(person: .guest)
    let planned = try #require(try store.savePlannedAttendees([], oneTimeDropIns: [guest], review: initial, id: UUID()))
    let movedTime = try AppointmentTime(civilDate: "2027-01-12", minuteOfDay: 540, zone: .gmt, duration: 60)
    let preview = try store.previewBookingMove(appointmentID: booked.id, to: movedTime)
    var receipt: BookingEditReceipt?
    _ = try store.saveBookingMove(preview, recording: { receipt = $0 })
    let moved = try #require(receipt)
    #expect(throws: PlannedAttendeesError.visitChanged) {
        try store.restorePlannedAttendees(planned.before, ifCurrent: planned.after)
    }
    _ = try store.restoreBookingEdit(moved.before, ifCurrent: moved.after)
    _ = try store.restorePlannedAttendees(planned.before, ifCurrent: planned.after)
    #expect(try store.reviewPlannedAttendees(for: target).dropIns.isEmpty)
}

private struct AttendeeHistoryFixture {
    let directory: URL
    let database: URL
    let store: PracticeStore
    let slot: StandingSlot
    let dropIn: Client
    let target: PlannedAttendeesTarget
    let now: Date

    init() throws {
        directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        database = directory.appending(path: "Practice.sqlite")
        let clock = try Self.time("2027-01-04").start
        now = clock
        store = try PracticeStore(url: database, initialTimeZone: .gmt, now: { clock })
        let host = try store.addClient(name: "Jamie Example")
        dropIn = try store.addClient(name: "Robin Example")
        let first = try Self.time("2027-01-11")
        slot = try store.addStandingSlot(clientID: host.id, startingAt: first)
        target = .proposal(try #require(slot.visit(on: first.start)))
    }

    func open() throws -> PracticeStore {
        try PracticeStore(url: database, now: { now })
    }

    func clean() { try? FileManager.default.removeItem(at: directory) }

    private static func time(_ date: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
    }
}
