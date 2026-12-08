import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test(arguments: [
    ("8", 480), ("10", 600), ("11", 660), ("12", 720), ("1", 780), ("7", 1140),
    ("7 a", 420), ("7 am", 420), (" 7AM ", 420), ("7p", 1140), ("1:30 pm", 810),
    ("7:30", 1170), ("07:30", 450), ("7:30a", 450), ("20", 1200), ("20:00", 1200),
    ("12 am", 0), ("12 pm", 720), ("0", 0), ("00:00", 0), ("23:59", 1439),
])
func appointmentClockEntryResolvesShorthand(_ input: String, expectedMinute: Int) {
    #expect(AppointmentTime.parseClockMinute(input) == expectedMinute)
}

@Test(arguments: ["", "13 am", "20 pm", "0 am", "24", "24:00", "7:60", "7:3", "7:", "-1", "7 am pm"])
func appointmentClockEntryRejectsInvalidInput(_ input: String) {
    #expect(AppointmentTime.parseClockMinute(input) == nil)
}

@Test(arguments: [
    ("6", 1080), ("7", 420), ("7:30", 450), ("8", 480), ("9", 540),
    ("7a", 420), ("7p", 1140), ("7pm", 1140), ("19", 1140),
    ("6 am", 360), ("06:30", 390), ("20:00", 1200), ("0", 0), ("10", 600), ("12", 720),
])
func appointmentClockEntryUsesPracticeHours(_ input: String, expectedMinute: Int) {
    #expect(AppointmentTime.resolveClockEntry(input, practiceWindows: [420..<1200]) == .minute(expectedMinute))
}

@Test func appointmentClockEntryChecksSplitAndEmptyPracticeHours() {
    let splitHours = [420..<480, 540..<600, 1140..<1200, 1230..<1320]
    #expect(AppointmentTime.resolveClockEntry("7:30", practiceWindows: splitHours) == .minute(450))
    #expect(AppointmentTime.resolveClockEntry("8:30", practiceWindows: splitHours) == .minute(1230))
    #expect(AppointmentTime.resolveClockEntry("8", practiceWindows: splitHours) == .needsPeriod)
    #expect(AppointmentTime.resolveClockEntry("7:30", practiceWindows: []) == .needsPeriod)
    #expect(AppointmentTime.resolveClockEntry("7:30 am", practiceWindows: []) == .minute(450))
    #expect(AppointmentTime.resolveClockEntry("7:60", practiceWindows: []) == .invalid)
}

@Test func bookingAndClientSurviveReopeningAfterMove() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appending(path: "Practice.sqlite")
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    let otherZone = try #require(TimeZone(identifier: "America/Toronto"))
    let original = try AppointmentTime(civilDate: "2026-11-24", minuteOfDay: 9 * 60, zone: zone, duration: 60)
    let moved = try AppointmentTime(civilDate: "2026-11-25", minuteOfDay: 11 * 60, zone: zone, duration: 90)
    let booking: Appointment
    let client: Client

    do {
        let store = try PracticeStore(url: database, initialTimeZone: zone)
        client = try store.addClient(name: "  Jamie Example  ")
        #expect(client.name == "Jamie Example")
        booking = try store.book(clientID: client.id, at: original)
        let updated = try store.move(appointmentID: booking.id, to: moved)
        #expect(updated.id == booking.id)
    }

    let reopened = try PracticeStore(url: database, initialTimeZone: otherZone)
    #expect(reopened.timeZone == zone)
    #expect(try reopened.clients() == [client])
    #expect(try reopened.appointments() == [Appointment(id: booking.id, client: client, time: moved)])
}

@Test func rejectsOverlapsAndKeepsBothBookingsAfterFailedMove() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt)
    let jamie = try store.addClient(name: "Jamie Example")
    let robin = try store.addClient(name: "Robin Example")

    func time(_ minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: "2026-11-24", minuteOfDay: minute, zone: store.timeZone, duration: 60)
    }

    let first = try store.book(clientID: jamie.id, at: time(540))
    let second = try store.book(clientID: robin.id, at: time(600))
    #expect(throws: ScheduleError.overlap(client: "Jamie Example")) {
        try store.book(clientID: robin.id, at: time(555))
    }
    #expect(throws: ScheduleError.overlap(client: "Jamie Example")) {
        try store.move(appointmentID: second.id, to: time(555))
    }
    #expect(try store.appointments() == [first, second])
}

@Test func oneOffBookingRetriesAfterAnInterruptedOutboxWrite() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let database = directory.appending(path: "practice.sqlite")
    let store = try PracticeStore(url: database, initialTimeZone: .gmt)
    let client = try store.addClient(name: "Avery Example")
    let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: .gmt, duration: 60)
    let inspection = try DatabaseQueue(path: database.path)

    try inspection.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_booking_outbox BEFORE INSERT ON appointment_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.book(clientID: client.id, at: time) }
    #expect(try store.appointments().isEmpty)
    #expect(try inspection.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_op") } == 0)
    #expect(try inspection.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_outbox") } == 0)

    try inspection.write { try $0.execute(sql: "DROP TRIGGER fail_booking_outbox") }
    let booked = try store.book(clientID: client.id, at: time)
    #expect(throws: ScheduleError.overlap(client: client.name)) { try store.book(clientID: client.id, at: time) }
    let reopened = try PracticeStore(url: database)
    #expect(try reopened.appointments() == [booked])
    #expect(try inspection.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_op") } == 1)
    #expect(try inspection.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_outbox") } == 1)
}

@Test func wallTimeRejectsSpringGapAndUsesFirstOccurrenceInFall() throws {
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    #expect(throws: ScheduleError.invalidTime) {
        try AppointmentTime(civilDate: "2026-03-08", minuteOfDay: 150, zone: zone, duration: 60)
    }
    let repeated = try AppointmentTime(civilDate: "2026-11-01", minuteOfDay: 90, zone: zone, duration: 60)
    #expect(zone.secondsFromGMT(for: repeated.start) == -7 * 3600)
}
