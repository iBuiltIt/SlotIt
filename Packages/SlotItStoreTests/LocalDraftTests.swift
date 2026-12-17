import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Test func profileDraftDoesNotCreateAClientUntilItCommitsAndIsConsumedOnce() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appending(path: "practice.sqlite")
    let draft = LocalPracticeDraft(id: UUID(), kind: .clientProfile, payload: Data("Avery Example".utf8))
    do {
        let store = try PracticeStore(url: url)
        try store.saveLocalDraft(draft)
        #expect(try store.clients().isEmpty)
    }
    let reopened = try PracticeStore(url: url)
    #expect(try reopened.localDraft() == draft)
    let client = try reopened.addClientProfile(name: "Avery Example", completingDraft: draft.id)
    #expect(try reopened.localDraft() == nil)
    #expect(throws: LocalPracticeDraftError.changed) {
        try reopened.addClientProfile(name: "Avery Example", completingDraft: draft.id)
    }
    #expect(try reopened.clients() == [client.client])
    #expect(try reopened.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM practice_data_outbox") } == 1)
}

@Test func noteDraftSurvivesAFailedWriteAndClearsWithTheSavedNote() throws {
    let store = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
    let client = try store.addClient(name: "Sam Example")
    let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: .gmt, duration: 60)
    let appointment = try store.book(clientID: client.id, at: time)
    let draft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data("Follow up at the next visit.".utf8))
    try store.saveLocalDraft(draft)
    try store.db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER interrupt_note BEFORE INSERT ON session_note_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) {
        try store.saveSessionNote("Follow up at the next visit.", for: appointment.id, expectedRevisionID: nil,
                                  completingDraft: draft.id)
    }
    #expect(try store.localDraft() == draft)
    #expect(try store.calendarSessionNotes(for: [appointment], proposals: []).current.isEmpty)
    try store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_note") }

    try store.saveSessionNote("Follow up at the next visit.", for: appointment.id, expectedRevisionID: nil,
                              completingDraft: draft.id)
    #expect(try store.localDraft() == nil)
    #expect(try store.calendarSessionNotes(for: [appointment], proposals: []).current[appointment.id]?.text ==
        "Follow up at the next visit.")
}

@Test func noteDraftNeverAttachesToAChangedRepeatOrOverwritesANewerNote() throws {
    let store = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
    let client = try store.addClient(name: "Sam Example")
    let time = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: .gmt, duration: 60)
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: time)
    let proposal = try #require(slot.visit(on: time.start))
    let draft = LocalPracticeDraft(id: UUID(), kind: .sessionNote, payload: Data("Draft".utf8))
    try store.saveLocalDraft(draft)

    func recover(_ slotID: UUID?, offset: TimeInterval = 0, duration: Int = 60) throws -> SessionNoteDraftVisit? {
        try store.sessionNoteDraftVisit(visitID: proposal.id, slotID: slotID, start: time.start + offset,
                                        duration: duration, expectedRevisionID: nil)
    }
    #expect(try recover(UUID()) == nil)
    #expect(try recover(slot.id, offset: 3600) == nil)
    #expect(try recover(slot.id, duration: 30) == nil)
    #expect(try store.appointments().isEmpty)
    let visit = try store.bookStandingVisit(slotID: slot.id, on: time.start)
    #expect(try recover(slot.id) == nil)
    #expect(try recover(nil) == .booking(visit))
    try store.saveSessionNote("Newer note", for: visit.id, expectedRevisionID: nil)
    #expect(try recover(nil) == nil)
    #expect(try store.localDraft() == draft)
    try store.discardLocalDraft(id: draft.id)
    let profile = LocalPracticeDraft(id: UUID(), kind: .clientProfile, payload: Data("Taylor Example".utf8))
    try store.saveLocalDraft(profile)
    _ = try store.addClientProfile(name: "Taylor Example", completingDraft: profile.id)
    #expect(try store.localDraft() == nil)
    #expect(try store.calendarSessionNotes(for: [visit], proposals: []).current[visit.id]?.text == "Newer note")
}
