import Foundation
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
