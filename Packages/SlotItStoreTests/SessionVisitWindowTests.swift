import Foundation
import SlotItDomain
import SlotItStore
import Testing

@Test func laterRepeatsIncludeOnlyTheNextUnbookedWindow() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    let cutoff = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 720, zone: zone, duration: 60).start
    let store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: zone, now: { cutoff })
    let weekly = try store.addClient(name: "Avery Example")
    let oneOff = try store.addClient(name: "URL Example")
    let first = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: zone, duration: 60)
    let separate = try AppointmentTime(civilDate: "2026-12-04", minuteOfDay: 540, zone: zone, duration: 60)
    _ = try store.addStandingSlot(clientID: weekly.id, startingAt: first)
    _ = try store.book(clientID: oneOff.id, at: separate)

    let window = try store.sessionVisitList(for: weekly.id, daysAhead: 90, asOf: cutoff)
    #expect(window.visits.contains { $0.time.civilDate == "2027-02-25" })
    #expect(!window.visits.contains { $0.time.civilDate == "2027-03-04" })
    #expect(window.laterRepeats.contains { $0.time.civilDate == "2027-03-04" })
    #expect(!window.laterRepeats.contains { $0.time.civilDate == "2027-02-25" })

    let closed = try store.sessionVisitList(for: weekly.id, daysAhead: 0, asOf: cutoff)
    #expect(closed.laterRepeats.isEmpty)
    #expect(!closed.visits.contains { $0.time.civilDate == "2027-02-25" })

    let bookedOnly = try store.sessionVisitList(for: oneOff.id, daysAhead: 90, asOf: cutoff)
    #expect(bookedOnly.laterRepeats.isEmpty)
    #expect(bookedOnly.visits.contains { $0.time.civilDate == "2026-12-04" })

    let far = try AppointmentTime(civilDate: "2027-12-02", minuteOfDay: 540, zone: zone, duration: 60).start
    let searched = try store.sessionVisitList(for: weekly.id, daysAhead: 90, searchDay: far, asOf: cutoff)
    #expect(searched.visits.contains { $0.time.civilDate == "2027-12-02" })
    #expect(!searched.laterRepeats.contains { $0.time.civilDate == "2027-12-02" })
    #expect(searched.laterRepeats.contains { $0.time.civilDate == "2027-03-04" })
}
