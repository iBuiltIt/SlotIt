import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func sessionNotesCarryToJustTheNextVisitAcrossUnbookedRepeats() throws {
    let practice = NotePractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try practice.time("2026-11-16")
    let noShowTime = try practice.time("2026-11-19")
    let next = try practice.time("2026-11-23")
    let later = try practice.time("2026-11-30")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    let booking = try store.bookStandingVisit(slotID: slot.id, on: first.start)
    let noShow = try store.book(clientID: client.id, at: noShowTime)
    try store.recordAttendance(AttendanceInput(.noShow), appointmentID: noShow.id)
    let note = "  Elbow pain during presses\nTry a lighter set.  "
    try store.saveSessionNote(note, for: booking.id, expectedRevisionID: nil)
    try store.saveSessionNote("Missed visit", for: noShow.id, expectedRevisionID: nil)
    let nextVisit = try #require(try store.projectedStandingVisits(on: next.start).first)
    let laterVisit = try #require(try store.projectedStandingVisits(on: later.start).first)
    let before = try store.bookingStates()
    let ledger = try store.ledgerHistory()

    let preview = try store.calendarSessionNotes(for: [], proposals: [nextVisit, laterVisit])
    #expect(preview.previous[nextVisit.id]?.text == note)
    #expect(preview.previous[nextVisit.id]?.time == first)
    #expect(preview.previous[laterVisit.id] == nil)
    #expect(try store.bookingStates() == before)
    #expect(try store.ledgerHistory() == ledger)

    try store.cancelStandingVisit(slotID: slot.id, on: next.start, reason: "Skip this visit")
    let afterSkip = try store.calendarSessionNotes(for: [], proposals: [laterVisit])
    #expect(afterSkip.previous[laterVisit.id]?.text == note)

    let last = try store.bookStandingVisit(laterVisit, withSessionNote: "Warm-up adjusted", expectedRevisionID: nil)
    let both = try store.calendarSessionNotes(for: [last], proposals: [])
    #expect(both.current[last.id]?.text == "Warm-up adjusted")
    #expect(both.previous[last.id]?.text == note)
    let afterLast = try #require(try slot.visit(on: practice.time("2026-12-07").start))
    let future = try store.calendarSessionNotes(for: [], proposals: [afterLast])
    #expect(future.previous[afterLast.id]?.text == "Warm-up adjusted")
}

@Test func aOneOffNoteImmediatelyAppearsOnTheFirstBookedRepeat() async throws {
    let practice = NotePractice()
    let store = try practice.open(asOf: "2026-11-16")
    let now = try practice.time("2026-11-16").start
    let reader = try PracticeReader(url: practice.url, now: { now })
    let client = try store.addClient(name: "Jamie Example")
    let first = try store.book(clientID: client.id, at: practice.time("2026-11-16"))
    let repeatVisit = try store.bookRepeatingAppointment(clientID: client.id,
                                                        startingAt: practice.time("2026-11-23")).firstVisit
    let before = try await reader.read { try $0.calendarSessionNotes(for: [repeatVisit], proposals: []) }
    #expect(before.previous[repeatVisit.id] == nil)

    let text = "Ask how the foot feels."
    try store.saveSessionNote(text, for: first.id, expectedRevisionID: nil)
    let after = try await reader.read { try $0.calendarSessionNotes(for: [repeatVisit], proposals: []) }
    #expect(after.previous[repeatVisit.id]?.text == text)
    #expect(after.previous[repeatVisit.id]?.time == first.time)
    #expect(after.current[repeatVisit.id] == nil)
    #expect(try store.attendanceReview(appointmentID: first.id).decision == nil)
}

@Test func sessionNotesPersistAcrossMovesAndStaleSavesKeepTheNewerNote() throws {
    let practice = NotePractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try store.book(clientID: client.id, at: practice.time("2026-11-17"))
    let moved = try practice.time("2026-11-18")
    let contents = "First line\n\nSecond paragraph"
    try store.saveSessionNote(contents, for: first.id, expectedRevisionID: nil)
    let peer = try practice.open()
    let original = try #require(try peer.sessionVisits(for: client.id, projecting: []).first?.note)
    #expect(original.text == contents)
    let saved = try peer.move(appointmentID: first.id, to: moved)
    try peer.recordAttendance(AttendanceInput(.attended), appointmentID: first.id)
    let history = try #require(try store.sessionVisits(for: client.id, projecting: []).first)
    #expect(history.attended)
    #expect(history.time == moved)
    #expect(history.note == original)
    let bookingHistory = try store.bookingHistory(appointmentID: first.id)
    let ledger = try store.ledgerHistory()

    try peer.saveSessionNote("Updated note", for: saved.id, expectedRevisionID: original.revisionID)
    #expect(throws: SessionNoteError.changed) {
        try store.saveSessionNote("Competing draft", for: first.id, expectedRevisionID: original.revisionID)
    }
    let updated = try #require(try store.sessionVisits(for: client.id, projecting: []).first?.note)
    #expect(updated.text == "Updated note")
    try store.saveSessionNote("\n  ", for: first.id, expectedRevisionID: updated.revisionID)
    #expect(try peer.sessionVisits(for: client.id, projecting: []).first?.note?.text == nil)
    #expect(try store.bookingHistory(appointmentID: first.id) == bookingHistory)
    #expect(try store.ledgerHistory() == ledger)
}

@Test func sessionNotesAreSharedWithinTheGroupAndFollowTheGroup() throws {
    let practice = NotePractice()
    let store = try practice.open()
    let plan = SessionPricing.Plan(name: "Example")
    try store.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 3, plans: [plan]), expectedRevisionID: nil)
    let jamie = try store.addClient(name: "Jamie Example")
    let robin = try store.addClient(name: "Robin Example")
    let group = try store.createClientGroup(memberIDs: [jamie.id, robin.id], defaults: GroupDefaults(duration: 60))
    let groupVisit = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                    at: practice.time("2026-11-16"))
    let solo = try store.book(clientID: jamie.id, at: practice.time("2026-11-18"))
    let nextGroup = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                    at: practice.time("2026-11-23"))
    try store.saveSessionNote("Group warm-up", for: groupVisit.id, expectedRevisionID: nil)
    try store.saveSessionNote("Solo warm-up", for: solo.id, expectedRevisionID: nil)

    let preview = try store.calendarSessionNotes(for: [groupVisit, solo, nextGroup], proposals: [])
    #expect(preview.previous[solo.id] == nil)
    #expect(preview.previous[nextGroup.id]?.text == "Group warm-up")
    let jamieRows = try store.sessionVisits(for: jamie.id, projecting: [])
    let robinRows = try store.sessionVisits(for: robin.id, projecting: [])
    #expect(jamieRows.first { $0.id == groupVisit.id }?.note?.text == "Group warm-up")
    #expect(robinRows.first { $0.id == groupVisit.id }?.note == jamieRows.first { $0.id == groupVisit.id }?.note)
    #expect(robinRows.allSatisfy { $0.id != solo.id })
}

@Test func sessionNoteBookingAndOutboxesRollBackTogetherAndRetryOnce() throws {
    let practice = NotePractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try practice.time("2026-11-30")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    let visit = try #require(slot.visit(on: first.start))
    let db = try DatabaseQueue(path: practice.url.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER interrupt_session_note BEFORE INSERT ON session_note_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.bookStandingVisit(visit, withSessionNote: "Try a lighter set", expectedRevisionID: nil)
    }
    #expect(try store.bookingStates().isEmpty)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM session_note_op") } == 0)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_outbox") } == 0)

    try db.write { try $0.execute(sql: "DROP TRIGGER interrupt_session_note") }
    let saved = try store.bookStandingVisit(visit, withSessionNote: "Try a lighter set", expectedRevisionID: nil)
    #expect(try store.bookStandingVisit(visit, withSessionNote: "Try a lighter set", expectedRevisionID: nil) == saved)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM session_note_outbox") } == 1)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM appointment_outbox") } == 1)
    #expect(try store.ledgerHistory().isEmpty)
}

private final class NotePractice {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    var url: URL { directory.appending(path: "Practice.sqlite") }
    deinit { try? FileManager.default.removeItem(at: directory) }

    func open(asOf date: String = "2026-11-27") throws -> PracticeStore {
        let cutoff = try time(date).start
        return try PracticeStore(url: url, initialTimeZone: .gmt, now: { cutoff })
    }

    func time(_ date: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: 900, zone: .gmt, duration: 60)
    }
}
