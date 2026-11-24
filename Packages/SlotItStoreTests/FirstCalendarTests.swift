import Foundation
import SlotItDomain
import SlotItStore
import Testing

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

@Test func wallTimeRejectsSpringGapAndUsesFirstOccurrenceInFall() throws {
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    #expect(throws: ScheduleError.invalidTime) {
        try AppointmentTime(civilDate: "2026-03-08", minuteOfDay: 150, zone: zone, duration: 60)
    }
    let repeated = try AppointmentTime(civilDate: "2026-11-01", minuteOfDay: 90, zone: zone, duration: 60)
    #expect(zone.secondsFromGMT(for: repeated.start) == -7 * 3600)
}
