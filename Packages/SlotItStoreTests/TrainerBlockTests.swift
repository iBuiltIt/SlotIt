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
