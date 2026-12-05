import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Test func acceptingTwoOfFourVacancyMovesKeepsTheStandingSchedule() throws {
    let practice = VacancyPractice()
    let slots: (vacant: StandingSlot, moving: StandingSlot)
    let request: VacancyRequest
    let accepted: [Appointment]
    let days = try practice.dates.map { try practice.time($0, at: 720).start }

    do {
        let store = try practice.open()
        slots = try practice.seed(in: store)
        request = try practice.request(for: slots)

        for day in days {
            #expect(try store.projectedStandingVisits(on: day, during: request.absence).map(\.slot.id) == [slots.moving.id])
        }

        let suggestions = try store.previewVacancyMoves(on: Array(days.reversed()) + [days[0]], for: request)
        #expect(suggestions == (try store.previewVacancyMoves(on: days, for: request)))
        #expect(suggestions.map(\.destination.civilDate) == practice.dates)
        #expect(suggestions.map(\.destination.minuteOfDay) == [720, 720, 720, 720])
        #expect(suggestions.map(\.destination.duration) == [90, 90, 90, 90])
        #expect(suggestions.map(\.original.slot.id) == Array(repeating: slots.moving.id, count: 4))
        #expect(suggestions.map(\.vacantVisit.slot.id) == Array(repeating: slots.vacant.id, count: 4))
        #expect(try practice.operationCounts() == [0, 0])

        let first = try #require(suggestions.first)
        let third = try #require(suggestions.first { $0.destination.civilDate == "2026-12-09" })
        accepted = try store.acceptVacancyMoves([first, third], for: request)
        #expect(accepted.map(\.id) == [first.original.id, third.original.id])
        #expect(try store.acceptVacancyMoves([first, third], for: request) == accepted)
        #expect(try practice.operationCounts() == [2, 2])
    }

    let reopened = try practice.open()
    #expect(try reopened.appointments() == accepted)
    #expect(try reopened.bookStandingVisit(slotID: slots.moving.id, on: days[0]) == accepted.first)
    #expect(try practice.operationCounts() == [2, 2])
    for (index, day) in days.enumerated() {
        let visits = try reopened.projectedStandingVisits(on: day, during: request.absence)
        #expect(visits.compactMap(\.time?.minuteOfDay) == (index.isMultiple(of: 2) ? [] : [900]))
    }
    let following = try practice.time("2026-12-23", at: 720).start
    let resumed = try reopened.projectedStandingVisits(on: following, during: request.absence)
    #expect(resumed.compactMap(\.time?.minuteOfDay).sorted() == [720, 900])
    #expect(try reopened.previewVacancyMoves(on: [following], for: request).isEmpty)

    // Returning early restores the projection while the dated move keeps its time.
    let restored = try reopened.projectedStandingVisits(on: days[0])
    #expect(restored.map(\.slot.id) == [slots.vacant.id])
    #expect(throws: ScheduleError.overlap(client: slots.moving.client.name)) {
        try reopened.bookStandingVisit(slotID: slots.vacant.id, on: days[0])
    }
    #expect(try reopened.appointments() == accepted)
}

@Test func vacancyRequiresTheWholeVisitToFit() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let request = try practice.request(for: slots)
    let day = try practice.time(practice.dates[0], at: 720).start

    #expect(try store.previewVacancyMoves(on: [day], for: practice.request(for: slots, availability: 720..<809)).isEmpty)
    #expect(try store.previewVacancyMoves(on: [day], for: practice.request(for: slots, preference: 720..<809)).isEmpty)

    let other = try store.addClient(name: "Morgan Example")
    let after = try practice.time(practice.dates[0], at: 810)
    try store.book(clientID: other.id, at: after)
    #expect(try store.previewVacancyMoves(on: [day], for: request).count == 1)

    let overlapping = try practice.time(practice.dates[0], at: 809, duration: 1)
    try store.addStandingSlot(clientID: other.id, startingAt: overlapping)
    #expect(try store.previewVacancyMoves(on: [day], for: request).isEmpty)
}

@Test func occupiedVacancyRejectsAStaleSelectionAndRollsBackTheWholeBatch() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let request = try practice.request(for: slots)
    let days = try practice.dates.prefix(2).map { try practice.time($0, at: 720).start }
    let suggestions = try store.previewVacancyMoves(on: days, for: request)
    try #require(suggestions.count == 2)

    let otherStore = try practice.open()
    // The request's preview-only absence has not been saved in the other connection.
    let booking = try otherStore.bookStandingVisit(slotID: slots.vacant.id, on: days[1])
    #expect(try store.previewVacancyMoves(on: days, for: request) == Array(suggestions.prefix(1)))
    #expect(throws: VacancyError.suggestionUnavailable) {
        try store.acceptVacancyMoves(suggestions, for: request)
    }
    #expect(try store.appointments() == [booking])
    #expect(try practice.operationCounts() == [1, 1])
}

@Test func failureBetweenBookingAndOutboxRollsBackAndAllowsRetry() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let request = try practice.request(for: slots)
    let day = try practice.time(practice.dates[0], at: 720).start
    let suggestions = try store.previewVacancyMoves(on: [day], for: request)
    try #require(suggestions.count == 1)

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_outbox BEFORE INSERT ON appointment_outbox
            BEGIN SELECT RAISE(FAIL, 'Simulated interrupted save'); END;
            """)
    }
    #expect(throws: DatabaseError.self) {
        try store.acceptVacancyMoves(suggestions, for: request)
    }
    #expect(try practice.operationCounts() == [0, 0])

    try db.write { try $0.execute(sql: "DROP TRIGGER fail_outbox") }
    let reopened = try practice.open()
    #expect(try reopened.acceptVacancyMoves(suggestions, for: request).map(\.id) == suggestions.map(\.original.id))
    #expect(try practice.operationCounts() == [1, 1])
}

@Test func outboxMigrationPreservesExistingAppointmentHistory() throws {
    let practice = VacancyPractice()
    let booked: Appointment
    do {
        let store = try practice.open()
        let slots = try practice.seed(in: store)
        let usual = try practice.time(practice.dates[0], at: 900)
        let initial = try store.bookStandingVisit(slotID: slots.moving.id, on: usual.start)
        booked = try store.move(appointmentID: initial.id, to: practice.time(practice.dates[0], at: 600))
    }
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { db in
        try stripClientProfilesAndHoursSchema(from: db)
        try db.execute(sql: "DROP TABLE \(PracticeBlackoutSync.table)")
        try db.execute(sql: "DROP TABLE trainer_block_outbox; DROP TABLE trainer_block_op")
        try db.execute(sql: "DROP TABLE client_schedule_outbox; DROP TABLE client_schedule_op")
        try db.execute(sql: "DROP TABLE appointment_outbox")
        try db.execute(sql: """
            DELETE FROM grdb_migrations
            WHERE identifier IN ('appointment-outbox', 'client-schedule-records', 'trainer-block-records', 'trainer-block-rules', ?, ?)
            """, arguments: [PracticeBlackoutSync.migration, PracticeBlackoutSync.commandMigration])
    }

    let reopened = try practice.open()
    #expect(try reopened.appointments() == [booked])
    #expect(try reopened.standingSlots().count == 2)
    let history = try reopened.bookingHistory(appointmentID: booked.id)
    #expect(Set(history.map(\.kind)) == [.create, .move])
    #expect(history.allSatisfy { $0.standingSlotID != nil && $0.occurrenceDate == practice.dates[0] })
    #expect(try reopened.bookingStates().first?.phase == .scheduled)
    #expect(try practice.operationCounts() == [2, 2])
    #expect(try reopened.trainerBlocks().isEmpty)
}

@Test func reopenedPracticeUsesSavedAbsencesAndWeeklyWindows() throws {
    let practice = VacancyPractice()
    let days = try practice.dates.map { try practice.time($0, at: 720).start }
    let slots: (vacant: StandingSlot, moving: StandingSlot)
    let absence: ClientAbsenceRecord
    let weekly = try WeeklyAvailability(weekday: 4, window: 720..<990, preference: 720..<810)
    do {
        let store = try practice.open()
        slots = try practice.seed(in: store)
        absence = try practice.saveAbsence(for: slots.vacant, in: store)
        try store.setWeeklyAvailability(weekly, for: slots.moving.client.id)
        try store.setWeeklyAvailability(weekly, for: slots.moving.client.id)
        #expect(try store.saveClientAbsence(clientID: slots.vacant.client.id, firstDate: absence.firstDate,
                                           lastDate: absence.lastDate, id: absence.id) == absence)
    }

    let store = try practice.open()
    #expect(try store.clientAbsences(for: slots.vacant.client.id) == [absence])
    #expect(try store.weeklyAvailability(for: slots.moving.client.id) == [weekly])
    let following = try practice.time("2026-12-23", at: 720).start
    let suggestions = try store.previewVacancyMoves(on: days + [following], movingSlotID: slots.moving.id)
    #expect(suggestions.map(\.destination.civilDate) == practice.dates)
    #expect(suggestions.map(\.destination.minuteOfDay) == [720, 720, 720, 720])
    #expect(try store.previewVacancyMoves(on: days, movingSlotID: slots.moving.id) == suggestions)
    #expect(try practice.operationCounts() == [0, 0])
    #expect(try practice.schedulingCounts() == [2, 2])
    try #require(suggestions.count == 4)
    let selected = [suggestions[0], suggestions[2]]
    let accepted = try store.acceptVacancyMoves(selected, movingSlotID: slots.moving.id)
    #expect(accepted.map(\.id) == selected.map(\.original.id))
    #expect(try practice.open().appointments() == accepted)
    for (index, day) in days.enumerated() {
        let visits = try store.projectedStandingVisits(on: day)
        #expect(visits.compactMap(\.time?.minuteOfDay) == (index.isMultiple(of: 2) ? [] : [900]))
    }

    try store.withdrawClientAbsence(id: absence.id)
    try store.withdrawClientAbsence(id: absence.id)
    #expect(try practice.open().clientAbsences(for: slots.vacant.client.id).isEmpty)
    #expect(try practice.schedulingCounts() == [3, 3])
    #expect(try store.projectedStandingVisits(on: days[1]).compactMap(\.time?.minuteOfDay).sorted() == [720, 900])
    #expect(try store.appointments() == accepted)
}

@Test func savedChangesOnAnotherConnectionInvalidateVacancySuggestions() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let absence = try practice.saveAbsence(for: slots.vacant, in: store)
    let day = try practice.time(practice.dates[0], at: 720).start
    let clientID = slots.moving.client.id
    let slotID = slots.moving.id
    #expect(try store.previewVacancyMoves(on: [day], movingSlotID: slotID).isEmpty)

    let broad = try WeeklyAvailability(weekday: 4, window: 720..<990)
    try store.setWeeklyAvailability(broad, for: clientID)
    let suggestions = try store.previewVacancyMoves(on: [day], movingSlotID: slotID)
    try #require(suggestions.count == 1)

    let other = try practice.open()
    try other.setWeeklyAvailability(WeeklyAvailability(weekday: 4, window: 720..<809), for: clientID)
    #expect(try store.previewVacancyMoves(on: [day], movingSlotID: slotID).isEmpty)
    #expect(throws: VacancyError.suggestionUnavailable) {
        try store.acceptVacancyMoves(suggestions, movingSlotID: slotID)
    }

    try other.setWeeklyAvailability(broad, for: clientID)
    #expect(try store.previewVacancyMoves(on: [day], movingSlotID: slotID) == suggestions)
    try other.withdrawClientAbsence(id: absence.id)
    #expect(throws: VacancyError.suggestionUnavailable) {
        try store.acceptVacancyMoves(suggestions, movingSlotID: slotID)
    }
    #expect(try practice.operationCounts() == [0, 0])
}

@Test func absenceReviewKeepsCommittedTimeOccupiedAndClearsOnWithdrawal() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let noon = try practice.time(practice.dates[0], at: 720)
    let second = try practice.time(practice.dates[1], at: 720)
    let booking = try store.bookStandingVisit(slotID: slots.vacant.id, on: noon.start)
    let absence = try practice.saveAbsence(for: slots.vacant, in: store)

    let reopened = try practice.open()
    #expect(try reopened.appointmentsNeedingAbsenceReview() == [booking])
    #expect(try reopened.appointments() == [booking])
    #expect(throws: ScheduleError.overlap(client: slots.vacant.client.name)) {
        try reopened.book(clientID: slots.moving.client.id, at: noon)
    }
    #expect(throws: ScheduleError.standingVisitUnavailable) {
        try reopened.bookStandingVisit(slotID: slots.vacant.id, on: second.start)
    }

    try reopened.withdrawClientAbsence(id: absence.id)
    #expect(try reopened.appointmentsNeedingAbsenceReview().isEmpty)
    #expect(try reopened.appointments() == [booking])
    #expect(try reopened.projectedStandingVisits(on: second.start).count == 2)
}

@Test func clientScheduleOutboxFailureRollsBackTheEditAndAllowsRetry() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let day = try practice.time(practice.dates[0], at: 720)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_schedule_outbox BEFORE INSERT ON client_schedule_outbox
            BEGIN SELECT RAISE(FAIL, 'Simulated interrupted save'); END;
            """)
    }

    #expect(throws: DatabaseError.self) {
        try practice.saveAbsence(for: slots.vacant, in: store)
    }
    #expect(try practice.schedulingCounts() == [0, 0])
    #expect(try store.projectedStandingVisits(on: day.start).count == 2)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_schedule_outbox") }
    _ = try practice.saveAbsence(for: slots.vacant, in: store)
    #expect(try practice.schedulingCounts() == [1, 1])
    #expect(try store.projectedStandingVisits(on: day.start).map(\.slot.id) == [slots.moving.id])
}

@Test func wholeDayAbsencesUseCivilBoundariesAcrossDaylightSaving() throws {
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    let absence = try ClientAbsenceRecord(id: UUID(), clientID: UUID(), firstDate: "2026-03-08",
                                          lastDate: "2026-03-08", zone: zone)
    #expect(absence.absence.interval.upperBound.timeIntervalSince(absence.absence.interval.lowerBound) == 23 * 3600)
    let nextMidnight = try AppointmentTime(civilDate: "2026-03-09", minuteOfDay: 0, zone: zone, duration: 60)
    #expect(absence.absence.interval.upperBound == nextMidnight.start)
    #expect(!absence.absence.overlaps(clientID: absence.absence.clientID, time: nextMidnight))
}

@Test func partialDayAbsenceRestoresOnlyTheVacatedVisitWhenWithdrawn() throws {
    let practice = VacancyPractice()
    let date = practice.dates[0]
    let day = try practice.time(date, at: 720).start
    let following = try practice.time(practice.dates[1], at: 720).start
    let slots: (vacant: StandingSlot, moving: StandingSlot)
    let adjacent: StandingSlot
    let absence: ClientAbsenceRecord
    do {
        let store = try practice.open()
        slots = try practice.seed(in: store)
        let robinID = slots.vacant.client.id
        adjacent = try store.addStandingSlot(clientID: robinID, startingAt: practice.time(date, at: 870, duration: 30))
        try store.setWeeklyAvailability(WeeklyAvailability(weekday: 4, window: 720..<990), for: slots.moving.client.id)
        // The absence starts during the noon visit and ends at the next visit's start.
        absence = try store.saveClientAbsence(clientID: robinID, civilDate: date, localMinutes: 780..<870)
        #expect(try store.saveClientAbsence(clientID: robinID, civilDate: date,
                                           localMinutes: 780..<870, id: absence.id) == absence)
    }

    let reopened = try practice.open()
    #expect(try reopened.clientAbsences(for: slots.vacant.client.id) == [absence])
    #expect(try reopened.projectedStandingVisits(on: day).map(\.slot.id).contains(adjacent.id))
    #expect(try reopened.projectedStandingVisits(on: day).count == 2)
    #expect(try reopened.projectedStandingVisits(on: following).count == 3)
    let suggestions = try reopened.previewVacancyMoves(on: [day, following], movingSlotID: slots.moving.id)
    #expect(suggestions.map(\.destination.minuteOfDay) == [720])
    #expect(suggestions.map(\.vacantVisit.slot.id) == [slots.vacant.id])
    #expect(try practice.operationCounts() == [0, 0])
    #expect(try practice.schedulingCounts() == [2, 2])

    try practice.open().withdrawClientAbsence(id: absence.id)
    #expect(throws: VacancyError.suggestionUnavailable) {
        try reopened.acceptVacancyMoves(suggestions, movingSlotID: slots.moving.id)
    }
    #expect(try reopened.projectedStandingVisits(on: day).count == 3)
    #expect(try practice.operationCounts() == [0, 0])
    #expect(try practice.schedulingCounts() == [3, 3])
}

@Test func partialDayAbsenceFlagsOnlyAnOverlappingBooking() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let date = practice.dates[0]
    let noon = try practice.time(date, at: 720)
    let adjacent = try practice.time(date, at: 870, duration: 30)
    let robinID = slots.vacant.client.id
    let booked = try store.bookStandingVisit(slotID: slots.vacant.id, on: noon.start)
    let unaffected = try store.book(clientID: robinID, at: adjacent)
    let absence = try store.saveClientAbsence(clientID: robinID, civilDate: date, localMinutes: 780..<870)

    #expect(try store.appointmentsNeedingAbsenceReview() == [booked])
    #expect(throws: ScheduleError.overlap(client: slots.vacant.client.name)) {
        try store.book(clientID: slots.moving.client.id, at: noon)
    }
    try store.withdrawClientAbsence(id: absence.id)
    #expect(try store.appointmentsNeedingAbsenceReview().isEmpty)
    #expect(try store.appointments() == [booked, unaffected])
}

@Test func partialDayAbsencesResolvePracticeLocalClockChanges() throws {
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    let id = UUID()
    let clientID = UUID()
    #expect(throws: ScheduleError.invalidTime) {
        try ClientAbsenceRecord(id: id, clientID: clientID, civilDate: "2026-03-08", localMinutes: 90..<150, zone: zone)
    }
    #expect(throws: ScheduleError.invalidTime) {
        try ClientAbsenceRecord(id: id, clientID: clientID, civilDate: "2026-03-08", localMinutes: 150..<210, zone: zone)
    }
    let repeatedHour = try ClientAbsenceRecord(id: id, clientID: clientID, civilDate: "2025-11-02",
                                               localMinutes: 90..<150, zone: zone)
    #expect(repeatedHour.absence.interval.upperBound.timeIntervalSince(repeatedHour.absence.interval.lowerBound) == 7200)
    let untilMidnight = try ClientAbsenceRecord(id: id, clientID: clientID, civilDate: "2026-03-08",
                                                localMinutes: 1380..<1440, zone: zone)
    let nextDay = try AppointmentTime(civilDate: "2026-03-09", minuteOfDay: 0, zone: zone, duration: 1)
    #expect(untilMidnight.absence.interval.upperBound == nextDay.start)
}

func stripClientProfilesAndHoursSchema(from db: Database) throws {
    try db.execute(sql: "ALTER TABLE client_schedule_op DROP COLUMN weekly_wire")
    try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?",
                   arguments: [PracticeWeeklyScheduleSyncRevision.migration])
    try db.execute(sql: """
        DROP TABLE ledger_outbox;
        DROP TABLE ledger_op;
        DELETE FROM grdb_migrations WHERE identifier = 'attendance-and-prepaid-ledger';
        UPDATE appointment_op SET predecessor_id = (
            SELECT parent_id FROM appointment_parent WHERE child_id = appointment_op.id
        );
        UPDATE appointment_op SET standing_id = NULL, occurrence_date = NULL WHERE predecessor_id IS NOT NULL;
        DROP TABLE appointment_parent;
        ALTER TABLE appointment_op DROP COLUMN kind;
        ALTER TABLE appointment_op DROP COLUMN reason;
        ALTER TABLE appointment_op DROP COLUMN chosen_operation_id;
        DROP INDEX standing_occurrence;
        CREATE UNIQUE INDEX standing_occurrence ON appointment_op(standing_id, occurrence_date);
        DELETE FROM grdb_migrations WHERE identifier = 'booking-lifecycle';
        DROP VIEW current_client;
        DROP VIEW client_profile_dispute;
        DROP VIEW client_profile_state;
        DROP VIEW client_profile_head;
        DROP VIEW planned_attendees_head;
        DROP TABLE client_profile_parent;
        DROP TABLE planned_attendees_parent;
        DROP INDEX planned_attendees_revision_predecessor;
        DELETE FROM grdb_migrations WHERE identifier = 'profile-and-attendee-heads';
        DROP TABLE client_file_location;
        DELETE FROM grdb_migrations WHERE identifier = 'client-file-bookmarks';
        DROP TABLE practice_data_outbox;
        DROP TABLE practice_hours_op;
        DROP TABLE client_profile_op;
        DELETE FROM grdb_migrations WHERE identifier = 'client-profiles-and-practice-hours';
        """)
}

final class VacancyPractice {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let zone = TimeZone.gmt
    let dates = ["2026-11-25", "2026-12-02", "2026-12-09", "2026-12-16"]
    var database: URL { directory.appending(path: "Practice.sqlite") }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func open() throws -> PracticeStore {
        let now = try time("2026-11-24", at: 600).start
        return try PracticeStore(url: database, initialTimeZone: zone, now: { now })
    }

    func time(_ date: String, at minute: Int, duration: Int = 90) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: zone, duration: duration)
    }

    func seed(in store: PracticeStore) throws -> (vacant: StandingSlot, moving: StandingSlot) {
        let robin = try store.addClient(name: "Robin Example")
        let jamie = try store.addClient(name: "Jamie Example")
        return (
            try store.addStandingSlot(clientID: robin.id, startingAt: time(dates[0], at: 720)),
            try store.addStandingSlot(clientID: jamie.id, startingAt: time(dates[0], at: 900))
        )
    }

    func request(for slots: (vacant: StandingSlot, moving: StandingSlot),
                 availability: Range<Int> = 720..<990, preference: Range<Int> = 720..<810) throws -> VacancyRequest {
        let start = try time(dates[0], at: 0).start
        let end = try time("2026-12-17", at: 0).start
        return VacancyRequest(absence: ClientAbsence(clientID: slots.vacant.client.id, interval: start..<end),
                              movingSlotID: slots.moving.id, availability: availability, preference: preference)
    }

    @discardableResult
    func saveAbsence(for slot: StandingSlot, in store: PracticeStore) throws -> ClientAbsenceRecord {
        try store.saveClientAbsence(clientID: slot.client.id, firstDate: dates[0], lastDate: dates[3])
    }

    func schedulingCounts() throws -> [Int] {
        let db = try DatabaseQueue(path: database.path)
        return try db.read { db in
            try [
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM client_schedule_op") ?? 0,
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM client_schedule_outbox") ?? 0,
            ]
        }
    }

    func operationCounts() throws -> [Int] {
        let db = try DatabaseQueue(path: database.path)
        return try db.read { db in
            try [
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM appointment_op") ?? 0,
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM appointment_outbox") ?? 0,
            ]
        }
    }

    func trainerBlockCounts() throws -> [Int] {
        let db = try DatabaseQueue(path: database.path)
        return try db.read { db in
            try [
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM trainer_block_op") ?? 0,
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM trainer_block_outbox") ?? 0,
            ]
        }
    }
}
