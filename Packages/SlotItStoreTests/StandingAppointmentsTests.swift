import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func bookingAndMovingOneWeeklyVisitLeavesTheNextAtItsUsualTime() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appending(path: "Practice.sqlite")
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    let first = try AppointmentTime(civilDate: "2026-11-25", minuteOfDay: 900, zone: zone, duration: 60)
    let following = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 900, zone: zone, duration: 60)
    let otherWeekday = try AppointmentTime(civilDate: "2026-11-26", minuteOfDay: 720, zone: zone, duration: 60)
    let earlierWednesday = try AppointmentTime(civilDate: "2026-11-18", minuteOfDay: 900, zone: zone, duration: 60)
    let slot: StandingSlot
    let nextVisit: StandingVisit
    let moved: Appointment

    do {
        let store = try PracticeStore(url: database, initialTimeZone: zone)
        let client = try store.addClient(name: "Jamie Example")
        slot = try store.addStandingSlot(clientID: client.id, startingAt: first)

        let visit = try #require(slot.visit(on: first.start))
        nextVisit = try #require(slot.visit(on: following.start))
        #expect(visit == slot.visit(on: first.start))
        #expect(nextVisit.id != visit.id)
        #expect(slot.visit(on: otherWeekday.start) == nil)
        #expect(slot.visit(on: earlierWednesday.start) == nil)
        #expect(try store.appointments().isEmpty)

        let booking = try store.bookStandingVisit(slotID: slot.id, on: first.start)
        #expect(booking.id == visit.id)
        #expect(booking.time == first)
        moved = try store.move(appointmentID: booking.id, to: otherWeekday)
        #expect(moved.id == visit.id)
        #expect(moved.time == otherWeekday)
        #expect(try store.bookStandingVisit(slotID: slot.id, on: first.start) == moved)
    }

    let reopened = try PracticeStore(url: database)
    let savedSlot = try #require(try reopened.standingSlots().first)
    #expect(savedSlot == slot)
    #expect(savedSlot.visit(on: following.start) == nextVisit)
    #expect(nextVisit.time == following)
    #expect(try reopened.appointments() == [moved])
}

@Test func weeklyVisitUsesTheSameOverlapChecksAsADirectBooking() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt)
    let jamie = try store.addClient(name: "Jamie Example")
    let robin = try store.addClient(name: "Robin Example")
    let time = try AppointmentTime(civilDate: "2026-11-25", minuteOfDay: 900, zone: store.timeZone, duration: 60)
    let existing = try store.book(clientID: robin.id, at: time)
    let slot = try store.addStandingSlot(clientID: jamie.id, startingAt: time)

    #expect(throws: ScheduleError.overlap(client: robin.name)) {
        try store.bookStandingVisit(slotID: slot.id, on: time.start)
    }
    #expect(try store.appointments() == [existing])
}

@Test func overnightRepeatAppearsOnBothDaysButOnlyOnceInHistory() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    let start = try AppointmentTime(civilDate: "2026-12-24", minuteOfDay: 1410, zone: zone, duration: 60)
    let last = try AppointmentTime(civilDate: "2026-12-31", minuteOfDay: 1410, zone: zone, duration: 60)
    let store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: zone, now: { start.start })
    let client = try store.addClient(name: "Jamie Example")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: start)
    let visit = try #require(slot.visit(on: last.start))
    for date in [last.start, last.end] {
        #expect(try store.previewStandingBookings(intersectingDay: date).map(\.visit) == [visit])
    }
    let rows = try store.sessionVisits(for: client.id, projecting: [last.start, last.end])
    #expect(rows.map(\.id) == [visit.id])
    #expect(try store.appointments().isEmpty)
    _ = try store.bookStandingVisits([visit])
    #expect(try store.previewStandingBookings(intersectingDay: last.end).isEmpty)
    #expect(try store.sessionVisits(for: client.id, projecting: [last.start, last.end]).map(\.id) == [visit.id])
}

@Test func clockGapSkipSurvivesBackupWithoutReservingTheDate() throws {
    let source = VacancyPractice()
    let target = VacancyPractice()
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    let store = try PracticeStore(url: source.database, initialTimeZone: zone)
    let first = try AppointmentTime(civilDate: "2026-03-01", minuteOfDay: 150, zone: zone, duration: 60)
    let noon = try AppointmentTime(civilDate: "2026-03-08", minuteOfDay: 720, zone: zone, duration: 60)
    let client = try store.addClient(name: "Robin Example")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    let gap = try #require(slot.visit(on: noon.start))
    try store.cancelStandingVisit(slotID: slot.id, on: noon.start, reason: "Skip", expectedProposal: gap)
    let booked = try store.book(clientID: client.id, at: noon)
    let file = source.directory.appending(path: "Practice.json")
    _ = try store.exportBackup(to: file)
    let restored = try PracticeStore(url: target.database, initialTimeZone: zone)
    try restored.restoreBackup(restored.previewRestore(from: file))
    #expect(try restored.appointments() == [booked])
    let skip = try #require(restored.bookingStates().first { $0.id == gap.id })
    #expect(skip.skippedMissingTime && skip.canRestoreStandingProposal && skip.occupiedTimes.isEmpty)
    try restored.restoreSkippedStandingVisit(gap, expectedHeads: skip.headIDs)
    #expect(try restored.projectedStandingVisits(on: noon.start) == [gap])
    let calendar = try restored.standingCalendar(on: [noon.start])
    #expect(calendar.unblocked == [gap])
    #expect(calendar.blocked.isEmpty)
}

@Test func weeklyVisitKeepsWallTimeAcrossDaylightSaving() throws {
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    let client = Client(id: UUID(), name: "Jamie Example")
    let first = try AppointmentTime(civilDate: "2026-03-01", minuteOfDay: 150, zone: zone, duration: 60)
    let slot = StandingSlot(id: UUID(), client: client, firstTime: first)
    let gap = try AppointmentTime(civilDate: "2026-03-08", minuteOfDay: 720, zone: zone, duration: 60)
    let following = try AppointmentTime(civilDate: "2026-03-15", minuteOfDay: 150, zone: zone, duration: 60)

    let unavailable = try #require(slot.visit(on: gap.start))
    #expect(unavailable.time == nil)
    #expect(slot.visit(on: following.start)?.time == following)
}

@Test func fortnightlyAndMonthlySchedulesKeepTheirPracticeDatesAndSkipMissingMonths() throws {
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    let client = Client(id: UUID(), name: "Jamie Example")
    func time(_ day: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: day, minuteOfDay: 540, zone: zone, duration: 60)
    }
    func visit(_ date: String, in slot: StandingSlot) throws -> StandingVisit? {
        slot.visit(on: try time(date).start)
    }
    let alternate = StandingSlot(id: UUID(), client: client, firstTime: try time("2026-03-01"),
                                 recurrence: .everyOtherWeek)
    #expect(try visit("2026-03-08", in: alternate) == nil)
    #expect(try visit("2026-03-15", in: alternate)?.time == time("2026-03-15"))

    let monthlyDate = StandingSlot(id: UUID(), client: client, firstTime: try time("2027-01-31"),
                                   recurrence: .monthlyDate)
    #expect(try visit("2027-02-28", in: monthlyDate) == nil)
    #expect(try visit("2027-03-31", in: monthlyDate)?.time == time("2027-03-31"))
    let following = try #require(monthlyDate.nextOccurrence(onOrAfter: time("2027-02-01").start))
    #expect(try monthlyDate.visit(on: following)?.time == time("2027-03-31"))
    let previous = try #require(monthlyDate.previousOccurrence(before: time("2027-03-31").start))
    #expect(try monthlyDate.visit(on: previous)?.time == time("2027-01-31"))

    let ordinal = StandingSlot(id: UUID(), client: client, firstTime: try time("2026-11-30"),
                               recurrence: .monthlyWeekday)
    #expect(try visit("2026-12-28", in: ordinal) == nil)
    #expect(try visit("2027-03-29", in: ordinal)?.time == time("2027-03-29"))
    let movedFirst = try time("2026-12-29")
    let revision = StandingSlot(id: UUID(), client: client, firstTime: movedFirst,
                                series: ordinal.seriesForRevision(from: ordinal.firstTime.start),
                                recurrence: .monthlyWeekday)
    #expect(revision.visit(on: movedFirst.start)?.id == ordinal.visit(on: ordinal.firstTime.start)?.id)
}

@Test func monthlyStandingAppointmentsReopenAndCountOnlyActualRepeatsForDropIns() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appending(path: "Practice.sqlite")
    let store = try PracticeStore(url: database, initialTimeZone: .gmt)
    let client = try store.addClient(name: "Jamie Example")
    func time(_ day: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: day, minuteOfDay: 540, zone: store.timeZone, duration: 60)
    }
    let first = try time("2027-01-31")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: first, recurrence: .monthlyDate)
    let march = try time("2027-03-31")
    let booked = try store.bookStandingVisit(slotID: slot.id, on: march.start)
    let moved = try store.move(appointmentID: booked.id, to: time("2027-04-01"))
    let december = try time("2027-12-31")
    let dropIn = try store.previewScheduledDropIn(slotID: slot.id, person: .guest,
        startDate: first.civilDate, ending: .visits(3), id: UUID())
    #expect(dropIn.visits.map(\.occurrenceDate) == ["2027-01-31", "2027-03-31", "2027-05-31"])
    #expect(dropIn.visits[1].time == moved.time)
    try store.saveScheduledDropIn(dropIn)

    let reopened = try PracticeStore(url: database)
    let saved = try #require(try reopened.standingSlots().first)
    #expect(saved.recurrence == .monthlyDate)
    #expect(saved.visit(on: march.start)?.id == moved.id)
    #expect(saved.visit(on: december.start)?.time == december)
    #expect(try reopened.scheduledDropInPlans(for: slot.seriesID).first?.visits == dropIn.visits)
}

@Test(arguments: [
    RepeatPresetExample(.daily, first: "2027-03-13", next: "2027-03-14", absent: "2027-03-12"),
    RepeatPresetExample(.weekdays, first: "2027-03-12", next: "2027-03-15", absent: "2027-03-14"),
    RepeatPresetExample(.weekends, first: "2027-03-14", next: "2027-03-20", absent: "2027-03-15"),
    RepeatPresetExample(.everyThreeMonths, first: "2027-01-31", next: "2027-07-31", absent: "2027-04-30"),
    RepeatPresetExample(.everySixMonths, first: "2027-03-31", next: "2028-03-31", absent: "2027-09-30"),
    RepeatPresetExample(.yearly, first: "2096-02-29", next: "2104-02-29", absent: "2100-02-28"),
])
private func repeatPresetsProjectAppointmentsAndTimedBlackouts(example: RepeatPresetExample) throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appending(path: "Practice.sqlite")
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = zone
    func time(_ day: String, minute: Int = 540) throws -> AppointmentTime {
        try AppointmentTime(civilDate: day, minuteOfDay: minute, zone: zone, duration: 60)
    }
    let now = try time("2027-01-01").start
    let store = try PracticeStore(url: database, initialTimeZone: zone, now: { now })
    let client = try store.addClient(name: "Casey Example")
    let first = try time(example.first)
    let next = try time(example.next)
    let absent = try time(example.absent)
    let saved = try store.bookRepeatingAppointment(clientID: client.id, startingAt: first,
                                                   recurrence: example.recurrence)
    let block = try TrainerBlock(civilDate: first.civilDate, localMinutes: 660..<720, zone: zone,
                                 lastDate: next.civilDate, recurrence: example.recurrence)
    _ = try store.saveBlackout(store.previewBlackout(block))

    let reopened = try PracticeStore(url: database, now: { now })
    let slot = try #require(reopened.standingSlots().first)
    let storedBlock = try #require(reopened.trainerBlocks().first)
    #expect(slot.recurrence == example.recurrence)
    #expect(storedBlock.recurrence == example.recurrence)
    let followingDay = try #require(calendar.date(byAdding: .day, value: 1, to: first.start))
    #expect(slot.nextOccurrence(onOrAfter: followingDay) == calendar.startOfDay(for: next.start))
    #expect(slot.previousOccurrence(before: next.start) == calendar.startOfDay(for: first.start))
    #expect(try reopened.projectedStandingVisits(on: next.start).first?.time == next)
    #expect(try reopened.projectedStandingVisits(on: absent.start).isEmpty)
    #expect(storedBlock.occurrence(on: next.start)?.interval.lowerBound == (try time(next.civilDate, minute: 660)).start)
    #expect(storedBlock.occurrence(on: absent.start) == nil)
    let dayAfterEnd = try #require(calendar.date(byAdding: .day, value: 1, to: next.start))
    let afterEnd = try #require(slot.nextOccurrence(onOrAfter: dayAfterEnd))
    #expect(storedBlock.occurrence(on: afterEnd) == nil)
    #expect(try reopened.appointments() == [saved.firstVisit])
}

@Test func customWeeklyRepeatsUseSundayFirstWeeksAcrossDaylightSaving() throws {
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    func time(_ date: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: zone, duration: 60)
    }
    let client = Client(id: UUID(), name: "Casey Example")
    let rule = try #require(CustomWeeklyRepeat(weeks: 2, weekdays: [1, 7]))
    let slot = StandingSlot(id: UUID(), client: client, firstTime: try time("2027-03-13"),
                            recurrence: .customWeekly(rule))
    let inactiveSunday = try time("2027-03-14")
    let activeSunday = try time("2027-03-21")
    let activeSaturday = try time("2027-03-27")
    #expect(slot.visit(on: inactiveSunday.start) == nil)
    #expect(slot.visit(on: activeSunday.start)?.time == activeSunday)
    #expect(slot.visit(on: activeSaturday.start)?.time == activeSaturday)
    #expect(slot.cycleIndex(on: activeSunday.start) == 1)
    #expect(slot.cycleIndex(on: activeSaturday.start) == 2)
}

private struct RepeatPresetExample: Sendable {
    let recurrence: StandingRecurrence
    let first: String
    let next: String
    let absent: String

    init(_ recurrence: StandingRecurrence, first: String, next: String, absent: String) {
        self.recurrence = recurrence
        self.first = first
        self.next = next
        self.absent = absent
    }
}

@Test func personalRecurrenceAndItsOutboxEntrySaveTogether() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appending(path: "Practice.sqlite")
    let store = try PracticeStore(url: database, initialTimeZone: .gmt)
    let client = try store.addClient(name: "Jamie Example")
    let first = try AppointmentTime(civilDate: "2027-01-04", minuteOfDay: 540, zone: .gmt, duration: 60)
    let connection = try DatabaseQueue(path: database.path)
    try connection.write {
        try $0.execute(sql: """
            CREATE TRIGGER interrupt_personal_repeat BEFORE INSERT ON personal_standing_slot_outbox
            BEGIN SELECT RAISE(ABORT, 'interrupted repeat'); END
            """)
    }
    #expect(throws: DatabaseError.self) {
        try store.addStandingSlot(clientID: client.id, startingAt: first, recurrence: .everyOtherWeek)
    }
    #expect(try store.standingSlots().isEmpty)
    try connection.write { try $0.execute(sql: "DROP TRIGGER interrupt_personal_repeat") }
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: first, recurrence: .everyOtherWeek)
    #expect(try connection.read {
        try UUID.fetchAll($0, sql: "SELECT standing_id FROM personal_standing_slot_outbox")
    } == [slot.id])
}

@Test func recurringDropInsCountInSeriesOrderAfterALaterStart() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    func time(_ day: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: day, minuteOfDay: 540, zone: .gmt, duration: 60)
    }
    let now = try time("2027-01-01")
    let store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt,
                                  now: { now.start })
    let client = try store.addClient(name: "Jamie Example")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: time("2027-01-15"),
                                         recurrence: .monthlyDate)
    let march = try time("2027-03-15")
    let selected = try #require(slot.visit(on: march.start))
    let firstBooked = try store.bookStandingVisit(slotID: slot.id, on: march.start)
    _ = try store.bookStandingVisit(slotID: slot.id, on: time("2027-05-15").start)
    let guest = try store.previewScheduledDropIn(slotID: slot.id, person: .guest,
        startDate: march.civilDate, ending: .visits(2), id: UUID())
    try store.saveScheduledDropIn(guest)

    let later = try store.previewStandingRevision(from: selected, startingAt: time("2027-05-20"),
                                                  movingBookedVisits: true)
    _ = try store.saveStandingRevision(later, id: UUID())
    let plan = try #require(try store.scheduledDropInPlans(for: slot.seriesID).first)
    #expect(plan.visits.first?.id == firstBooked.id)
    #expect(plan.visits.map(\.time.civilDate) == ["2027-05-20", "2027-06-20"])
}
