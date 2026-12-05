import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func trainerBlockFlagsEveryOverlappingBookingAndPreservesItsTime() throws {
    let practice = VacancyPractice()
    let date = practice.dates[0]
    let noon = try practice.time(date, at: 720)
    let booked: Appointment
    let otherBooked: Appointment
    let adjacent: Appointment
    let block: TrainerBlock
    do {
        let store = try practice.open()
        let slots = try practice.seed(in: store)
        booked = try store.bookStandingVisit(slotID: slots.vacant.id, on: noon.start)
        otherBooked = try store.book(clientID: slots.moving.client.id, at: practice.time(date, at: 810, duration: 30))
        adjacent = try store.book(clientID: slots.moving.client.id, at: practice.time(date, at: 840, duration: 30))
        block = try store.saveTrainerBlock(civilDate: date, localMinutes: 780..<840)
    }

    let reopened = try practice.open()
    #expect(try reopened.trainerBlocks() == [block])
    #expect(try reopened.appointmentsNeedingTrainerBlockReview() == [booked, otherBooked])
    #expect(try reopened.appointments() == [booked, otherBooked, adjacent])
    let outsideBlock = try practice.time(date, at: 720, duration: 30)
    #expect(throws: ScheduleError.overlap(client: booked.client.name)) {
        try reopened.book(clientID: otherBooked.client.id, at: outsideBlock)
    }
    let moved = try reopened.move(appointmentID: booked.id, to: practice.time(date, at: 660, duration: 60))
    #expect(moved.id == booked.id)
    #expect(try reopened.appointmentsNeedingTrainerBlockReview() == [otherBooked])

    try reopened.withdrawTrainerBlock(id: block.id)
    #expect(try reopened.appointmentsNeedingTrainerBlockReview().isEmpty)
    #expect(try reopened.appointments() == [moved, otherBooked, adjacent])
}

@Test func trainerBlockRejectsNewBookingsAndMovesButAllowsTouchingEndpoints() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let date = practice.dates[0]
    let noon = try practice.time(date, at: 720)
    let clientID = slots.moving.client.id
    let existing = try store.book(clientID: clientID, at: practice.time(date, at: 600))
    let block = try store.saveTrainerBlock(civilDate: date, localMinutes: 780..<800)

    #expect(try store.standingVisitsNeedingNewTime(on: noon.start).map(\.slot.id) == [slots.vacant.id])
    #expect(try store.projectedStandingVisits(on: noon.start).map(\.slot.id) == [slots.moving.id])
    #expect(throws: ScheduleError.trainerBlocked) {
        try store.book(clientID: clientID, at: noon)
    }
    #expect(throws: ScheduleError.trainerBlocked) {
        try store.bookStandingVisit(slotID: slots.vacant.id, on: noon.start)
    }
    #expect(throws: ScheduleError.trainerBlocked) {
        try store.move(appointmentID: existing.id, to: noon)
    }
    #expect(try store.appointments() == [existing])
    #expect(try practice.operationCounts() == [1, 1])

    let before = try store.book(clientID: clientID, at: practice.time(date, at: 770, duration: 10))
    let after = try store.book(clientID: clientID, at: practice.time(date, at: 800, duration: 10))
    #expect(try store.appointments() == [existing, before, after])
    #expect(try store.appointmentsNeedingTrainerBlockReview().isEmpty)

    let otherDate = practice.dates[1]
    let otherNoon = try practice.time(otherDate, at: 720)
    #expect(try store.bookStandingVisit(slotID: slots.vacant.id, on: otherNoon.start).time == otherNoon)

    try store.withdrawTrainerBlock(id: block.id)
    #expect(try store.standingVisitsNeedingNewTime(on: noon.start).isEmpty)
    let visits = try store.projectedStandingVisits(on: noon.start)
    #expect(visits.contains { $0.slot.id == slots.vacant.id })
}

@Test func trainerBlockInvalidatesStaleVacancyAndRollsBackTheBatch() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    try practice.saveAbsence(for: slots.vacant, in: store)
    try store.setWeeklyAvailability(WeeklyAvailability(weekday: 4, window: 720..<990), for: slots.moving.client.id)
    let days = try practice.dates.prefix(2).map { try practice.time($0, at: 720).start }
    let suggestions = try store.previewVacancyMoves(on: days, movingSlotID: slots.moving.id)
    try #require(suggestions.count == 2)

    let other = try practice.open()
    let block = try other.saveTrainerBlock(civilDate: practice.dates[1], localMinutes: 809..<810)
    #expect(try store.previewVacancyMoves(on: days, movingSlotID: slots.moving.id) == Array(suggestions.prefix(1)))
    #expect(throws: VacancyError.suggestionUnavailable) {
        try store.acceptVacancyMoves(suggestions, movingSlotID: slots.moving.id)
    }
    #expect(try store.appointments().isEmpty)
    #expect(try practice.operationCounts() == [0, 0])

    try other.withdrawTrainerBlock(id: block.id)
    #expect(try store.acceptVacancyMoves(suggestions, movingSlotID: slots.moving.id).map(\.id) == suggestions.map(\.original.id))
}

@Test func trainerBlockEditsAndOutboxRollBackTogether() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let db = try DatabaseQueue(path: practice.database.path)
    let date = practice.dates[0]
    let blockID = UUID()
    func rejectOutboxWrites() throws {
        try db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_trainer_outbox BEFORE INSERT ON trainer_block_outbox
                BEGIN SELECT RAISE(FAIL, 'Simulated interrupted save'); END;
                """)
        }
    }
    func saveBlock() throws -> TrainerBlock {
        try store.saveTrainerBlock(civilDate: date, localMinutes: 780..<800, id: blockID)
    }

    try rejectOutboxWrites()
    #expect(throws: DatabaseError.self) { try saveBlock() }
    #expect(try store.trainerBlocks().isEmpty)
    #expect(try practice.trainerBlockCounts() == [0, 0])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_trainer_outbox") }
    let block = try saveBlock()
    #expect(try saveBlock() == block)
    #expect(try practice.trainerBlockCounts() == [1, 1])

    try rejectOutboxWrites()
    #expect(throws: DatabaseError.self) { try store.withdrawTrainerBlock(id: blockID) }
    #expect(try store.trainerBlocks() == [block])
    #expect(try practice.trainerBlockCounts() == [1, 1])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_trainer_outbox") }
    try store.withdrawTrainerBlock(id: blockID)
    try store.withdrawTrainerBlock(id: blockID)
    #expect(try practice.open().trainerBlocks().isEmpty)
    #expect(try practice.trainerBlockCounts() == [2, 2])
}

@Test func trainerBlockKeepsAConfirmedBookingPausedWithoutAttendanceFollowUp() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Avery Example")
    let day = practice.dates[0]
    let original = try practice.time(day, at: 720, duration: 60)
    let booked = try store.book(clientID: client.id, at: original)
    try store.confirm(appointmentID: booked.id)
    let block = try TrainerBlock(civilDate: day, localMinutes: 779..<840, zone: practice.zone, title: "Class")
    let preview = try store.previewBlackout(block)
    #expect(preview.impact.bookings == [booked])
    let saved = try store.saveBlackout(preview)
    #expect(try store.saveBlackout(preview) == saved)
    #expect(try store.bookingStates().first?.phase == .confirmed)

    let later = try PracticeStore(url: practice.database, now: { original.end })
    #expect(try later.sessionAttentionSummary().clientIDs.isEmpty)
    let row = try #require(try later.sessionVisits(for: client.id, projecting: []).first)
    #expect(row.attentionIssues(at: original.end).isEmpty)
    #expect(row.blackouts.map(\.title) == ["Class"])
    #expect(throws: ScheduleError.trainerBlocked) {
        try later.recordAttendance(AttendanceInput(.attended), appointmentID: booked.id)
    }
    let beforeBlackout = try practice.time(day, at: 720, duration: 30)
    #expect(throws: ScheduleError.overlap(client: client.name)) {
        try later.book(clientID: client.id, at: beforeBlackout)
    }
    let openTime = try practice.time(day, at: 840, duration: 60)
    let move = try later.previewBookingMove(appointmentID: booked.id, to: openTime, resolvingBlackout: true)
    #expect(try later.saveBookingMove(move).first?.id == booked.id)
    #expect(try later.bookingStates().first?.phase == .scheduled)
    #expect(try later.appointmentsNeedingTrainerBlockReview().isEmpty)
    #expect(try later.sessionAttentionSummary().clientIDs.isEmpty)
}

@Test func shorteningAndRemovingAHolidayResumesTheSameVisitsWithoutChangingCredit() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Avery Example")
    let firstDay = practice.dates[0]
    let secondDay = practice.dates[1]
    let firstTime = try practice.time(firstDay, at: 720)
    let secondTime = try practice.time(secondDay, at: 720)
    let recurring = try store.addStandingSlot(clientID: client.id, startingAt: firstTime)
    let skipped = try store.addStandingSlot(clientID: client.id, startingAt: practice.time(firstDay, at: 900))
    try store.cancelStandingVisit(slotID: skipped.id, on: secondTime.start, reason: "Client away")
    let earlyBooking = try store.book(clientID: client.id, at: practice.time(firstDay, at: 1020, duration: 60))
    let lateBooking = try store.book(clientID: client.id, at: practice.time(secondDay, at: 1020, duration: 60))
    try store.confirm(appointmentID: lateBooking.id)
    try store.recordPurchase(SessionPurchase(date: "2026-11-24", sessions: 2, amount: 18_000), clientID: client.id)

    let originalStates = try store.bookingStates()
    let originalBalances = try store.sessionBalances()
    let dates = [firstTime.start, secondTime.start]
    let originalRows = try store.sessionVisits(for: client.id, projecting: dates)
    let lateRepeat = try #require(recurring.visit(on: secondTime.start))
    let originalOneOff = try #require(originalRows.first { $0.id == lateBooking.id })
    #expect(!originalOneOff.expectedCharges.isEmpty)

    let holiday = try TrainerBlock(civilDate: firstDay, localMinutes: 0..<1440, zone: practice.zone,
                                   title: "Holiday", lastDate: "2026-12-08")
    let preview = try store.previewBlackout(holiday)
    #expect(preview.impact.bookings == [earlyBooking, lateBooking])
    #expect(preview.impact.proposals.contains(lateRepeat))
    let saved = try store.saveBlackout(preview)
    let secondBlock = try TrainerBlock(civilDate: firstDay, localMinutes: 1020..<1080, zone: practice.zone, title: "Closed")
    let overlapping = try store.saveBlackout(store.previewBlackout(secondBlock))
    let paused = try store.sessionVisits(for: client.id, projecting: dates)
    for id in [earlyBooking.id, lateBooking.id, lateRepeat.id] {
        let row = try #require(paused.first { $0.id == id })
        #expect(!row.blackouts.isEmpty)
        #expect(row.expectedCharges.isEmpty)
        #expect(row.charges.isEmpty)
        #expect(!row.wasRemoved)
    }
    #expect(try store.sessionAttentionSummary().clientIDs.isEmpty)
    let holidayPeriod = DateInterval(start: firstTime.start, end: secondTime.start.addingTimeInterval(86_400))
    let overview = try store.practiceOverview(in: holidayPeriod)
    #expect(overview.visits.first { $0.id == lateBooking.id }?.status == .paused)
    #expect(overview.totals.remaining == 0)
    #expect(overview.totals.expected.isEmpty)
    #expect(overview.issueCounts.isEmpty)

    let shortened = try TrainerBlock(civilDate: firstDay, localMinutes: 0..<1440, zone: practice.zone,
                                     title: "Holiday", lastDate: "2026-11-26")
    let occurrence = try #require(saved.occurrence(on: firstTime.start))
    let edited = try store.saveBlackout(store.previewBlackout(shortened, replacing: occurrence))
    #expect(try store.appointmentsNeedingTrainerBlockReview() == [earlyBooking])
    #expect(try store.projectedStandingVisits(on: secondTime.start) == [lateRepeat])
    let rows = try store.sessionVisits(for: client.id, projecting: dates)
    #expect(rows.first { $0.id == lateBooking.id } == originalOneOff)

    try store.removeBlackout(try #require(edited.occurrence(on: firstTime.start)))
    #expect(try store.appointmentsNeedingTrainerBlockReview() == [earlyBooking])
    try store.removeBlackout(try #require(overlapping.occurrence(on: firstTime.start)))
    let reopened = try practice.open()
    #expect(try reopened.appointmentsNeedingTrainerBlockReview().isEmpty)
    #expect(try reopened.bookingStates() == originalStates)
    let resumedRows = try reopened.sessionVisits(for: client.id, projecting: dates)
    #expect(resumedRows.sorted { $0.id.uuidString < $1.id.uuidString } ==
            originalRows.sorted { $0.id.uuidString < $1.id.uuidString })
    #expect(try reopened.sessionBalances() == originalBalances)
}

@Test func trainerBlockEditsAndSkipsRepeatsFromTheSelectedDate() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let days = try practice.dates.map { try practice.time($0, at: 720).start }
    let weekly = try TrainerBlock(civilDate: practice.dates[0], localMinutes: 720..<780,
                                  zone: practice.zone, recurrence: .weekly)
    let original = try store.saveBlackout(store.previewBlackout(weekly))
    let skip = try #require(original.occurrence(on: days[2]))
    try store.removeBlackout(skip)
    let skipped = try #require(try store.trainerBlocks().first)
    #expect(skipped.occurrence(on: days[2]) == nil)

    let shift = try #require(skipped.occurrence(on: days[1]))
    let moved = try TrainerBlock(civilDate: practice.dates[1], localMinutes: 780..<840,
                                 zone: practice.zone, recurrence: .weekly)
    let review = try store.previewBlackout(moved, replacing: shift)
    let saved = try store.saveBlackout(review)
    #expect(try store.saveBlackout(review) == saved)
    let peer = try practice.open()
    let after = try peer.trainerBlocks()
    #expect(after.compactMap { $0.occurrence(on: days[0]) }.map(\.block.localMinutes) == [720..<780])
    #expect(after.compactMap { $0.occurrence(on: days[1]) }.map(\.block.localMinutes) == [780..<840])
    #expect(after.compactMap { $0.occurrence(on: days[2]) }.isEmpty)
    #expect(after.compactMap { $0.occurrence(on: days[3]) }.map(\.block.localMinutes) == [780..<840])

    let first = try #require(after.compactMap { $0.occurrence(on: days[0]) }.first)
    let bothWeeks = try TrainerBlock(civilDate: practice.dates[0], localMinutes: 840..<900,
                                     zone: practice.zone, recurrence: .everyOtherWeek)
    _ = try peer.saveBlackout(peer.previewBlackout(bothWeeks, replacing: first))
    #expect(try store.trainerBlocks().count == 1)
    #expect(try store.trainerBlocks().compactMap { $0.occurrence(on: days[1]) }.isEmpty)
}

@Test func trainerBlockRejectsStaleReviewAndRollsBackAnInterruptedRepeatEdit() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Parker Example")
    let first = practice.dates[0]
    let second = practice.dates[1]
    let block = try TrainerBlock(civilDate: first, localMinutes: 780..<840, zone: practice.zone, recurrence: .weekly)
    let preview = try store.previewBlackout(block)
    let peer = try practice.open()
    let booked = try peer.book(clientID: client.id, at: practice.time(second, at: 780, duration: 30))
    #expect(throws: BlackoutError.changed) { try store.saveBlackout(preview) }
    let updated = try store.previewBlackout(block)
    #expect(updated.impact.bookings == [booked])
    let saved = try store.saveBlackout(updated)
    let replacement = try TrainerBlock(civilDate: second, localMinutes: 900..<960, zone: practice.zone, recurrence: .weekly)
    let selected = try #require(saved.occurrence(on: booked.time.start))
    let edit = try store.previewBlackout(replacement, replacing: selected)
    let connection = try DatabaseQueue(path: practice.database.path)
    try connection.write { try $0.execute(sql: """
        CREATE TRIGGER interrupt_blackout_edit BEFORE INSERT ON trainer_block_outbox
        WHEN (SELECT COUNT(*) FROM trainer_block_outbox) = 2
        BEGIN SELECT RAISE(FAIL, 'test interruption during replacement'); END
        """) }
    #expect(throws: DatabaseError.self) { try store.saveBlackout(edit) }
    #expect(try peer.trainerBlocks() == [saved])
    #expect(try practice.trainerBlockCounts() == [1, 1])
    try connection.write { try $0.execute(sql: "DROP TRIGGER interrupt_blackout_edit") }
    _ = try store.saveBlackout(edit)
    #expect(try peer.appointments() == [booked])
    #expect(try peer.appointmentsNeedingTrainerBlockReview().isEmpty)
}

@Test func trainerBlockCoversCivilDaysAndUsesTheExistingMonthlyPatterns() throws {
    let zone = try #require(TimeZone(identifier: "America/New_York"))
    func date(_ day: String) throws -> Date {
        try AppointmentTime(civilDate: day, minuteOfDay: 720, zone: zone, duration: 1).start
    }
    let trip = try TrainerBlock(civilDate: "2027-03-13", localMinutes: 0..<1440, zone: zone, lastDate: "2027-03-15")
    let transition = try #require(trip.occurrence(on: date("2027-03-14")))
    #expect(transition.interval.upperBound.timeIntervalSince(transition.interval.lowerBound) == 23 * 3600)
    #expect(try trip.occurrence(on: date("2027-03-15")) != nil)
    #expect(try trip.occurrence(on: date("2027-03-16")) == nil)
    let midnightShiftZone = try #require(TimeZone(identifier: "America/Sao_Paulo"))
    let midnightShift = try TrainerBlock(civilDate: "2018-11-04", localMinutes: 0..<1440, zone: midnightShiftZone)
    #expect(midnightShift.interval.upperBound.timeIntervalSince(midnightShift.interval.lowerBound) == 23 * 3600)
    let timed = try TrainerBlock(civilDate: "2027-03-07", localMinutes: 150..<240, zone: zone, recurrence: .weekly)
    let shifted = try #require(timed.occurrence(on: date("2027-03-14")))
    #expect(shifted.interval.upperBound.timeIntervalSince(shifted.interval.lowerBound) == 3600)

    let monthlyDate = try TrainerBlock(civilDate: "2027-01-31", localMinutes: 540..<600, zone: zone,
                                       lastDate: "2027-03-31", recurrence: .monthlyDate)
    #expect(try monthlyDate.occurrence(on: date("2027-02-28")) == nil)
    #expect(try monthlyDate.occurrence(on: date("2027-03-31")) != nil)
    let monthlyWeekday = try TrainerBlock(civilDate: "2027-01-04", localMinutes: 540..<600, zone: zone,
                                          recurrence: .monthlyWeekday)
    #expect(try monthlyWeekday.occurrence(on: date("2027-02-01")) != nil)
    #expect(try monthlyWeekday.occurrence(on: date("2027-02-08")) == nil)
}

@Test func trainerBlockPausesTheGroupWithoutRemindersAndCancellationKeepsCredit() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let owner = try store.addClient(name: "Avery Example")
    let member = try store.addClient(name: "Parker Example")
    let dropIn = try store.addClient(name: "Quinn Example")
    let plan = SessionPricing.Plan(name: "Standard", prices: [.init(duration: 60, people: 2, cents: 9_000)])
    _ = try store.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 3, plans: [plan]), expectedRevisionID: nil)
    let group = try store.createClientGroup(memberIDs: [owner.id, member.id],
                                            defaults: GroupDefaults(planID: plan.id, duration: 60))
    let first = try practice.time(practice.dates[0], at: 720, duration: 60)
    let booked = try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: first)
    let planning = try store.reviewPlannedAttendees(for: .booking(booked))
    _ = try store.savePlannedAttendees([], oneTimeDropIns: [PlannedDropIn(person: .client(dropIn.id))],
                                       review: planning, id: UUID())
    try store.recordPurchase(SessionPurchase(date: "2026-11-24", sessions: 2, amount: 18_000), clientID: owner.id)
    let ledger = try store.sessionBalances()
    let block = try TrainerBlock(civilDate: first.civilDate, localMinutes: 720..<780, zone: practice.zone, recurrence: .weekly)
    _ = try store.saveBlackout(store.previewBlackout(block))
    #expect(try store.sessionAttentionSummary().clientIDs.isEmpty)
    let second = try store.saveTrainerBlock(civilDate: first.civilDate, localMinutes: 730..<740)
    let recurring = try #require(try store.trainerBlocks().first(where: { $0.id == block.id }))
    try store.removeBlackout(try #require(recurring.occurrence(on: first.start)))
    #expect(try store.appointmentsNeedingTrainerBlockReview() == [booked])
    #expect(try store.sessionVisits(for: dropIn.id, projecting: []).first?.blackouts == [second])
    let state = try #require(try store.bookingStates().first)
    try store.cancelUnrecordedBooking(booked, expectedRevisionIDs: state.headIDs.union(state.confirmationIDs),
                                      reason: "Time blocked", requiringBlackout: true)
    #expect(try store.sessionAttentionSummary().clientIDs.isEmpty)
    #expect(try store.sessionBalances() == ledger)
    #expect(try store.bookingStates().first?.phase == .cancelled)
}
