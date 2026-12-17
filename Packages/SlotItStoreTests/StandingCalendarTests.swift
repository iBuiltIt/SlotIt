import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Test func standingCalendarSeparatesBlackoutsAndOmitsAbsentSkippedAndBookedRepeats() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let days = try practice.dates.map { try practice.time($0, at: 720).start }
    let block = try store.saveTrainerBlock(civilDate: practice.dates[0], localMinutes: 780..<800)
    try store.saveClientAbsence(clientID: slots.vacant.client.id, firstDate: practice.dates[1], lastDate: practice.dates[1])
    try store.cancelStandingVisit(slotID: slots.vacant.id, on: days[2], reason: "Skip")
    let booking = try store.bookStandingVisit(slotID: slots.vacant.id, on: days[3])

    let paused = try #require(slots.vacant.visit(on: days[0]))
    let result = try store.standingCalendar(on: days)
    #expect(result.trainerBlocks == [block])
    #expect(result.bookingStates == (try store.bookingStates()))
    #expect(result.repeatingBookingIDs.contains(booking.id))
    #expect(result.blocked == [paused])
    #expect(result.unblocked == days.compactMap { slots.moving.visit(on: $0) })
    #expect(result.unblocked == (try store.projectedStandingVisits(on: days).flatMap { $0 }))
    #expect(result.blocked == (try days.flatMap { try store.standingVisitsNeedingNewTime(on: $0) }))
    #expect(try store.appointments() == [booking])

    try store.withdrawTrainerBlock(id: block.id)
    let resumed = try store.standingCalendar(on: days)
    #expect(resumed.trainerBlocks.isEmpty)
    #expect(resumed.blocked.isEmpty)
    #expect(resumed.unblocked == (try store.projectedStandingVisits(on: days).flatMap { $0 }))
}

@Test func standingCalendarDoesNotRepeatDatabaseQueriesForEachDate() throws {
    let practice = VacancyPractice()
    let writer = try practice.open()
    _ = try practice.seed(in: writer)
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = practice.zone
    let first = try practice.time("2026-12-01", at: 0).start
    let days = try (-1..<31).map { offset in
        try #require(calendar.date(byAdding: .day, value: offset, to: first))
    }
    let store = try PracticeStore(reading: practice.database, now: { first })
    _ = try store.standingCalendar(on: days)

    func statementCount(_ dates: [Date]) throws -> Int {
        var count = 0
        store.db.inDatabase { db in db.trace { _ in count += 1 } }
        defer { store.db.inDatabase { $0.trace(nil) } }
        _ = try store.standingCalendar(on: dates)
        return count
    }

    let single = try statementCount([first])
    #expect(single > 0)
    #expect(try statementCount(days) == single)
}
