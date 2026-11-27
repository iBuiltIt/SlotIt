import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func savedBookingUndoRestoresCompoundMovesAtomicallyAndRevalidatesLaterWrites() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let location = directory.appending(path: "Practice.sqlite")
    let store = try PracticeStore(url: location, initialTimeZone: .gmt)
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    func time(_ minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: "2026-11-27", minuteOfDay: minute, zone: .gmt, duration: 60)
    }
    let firstVisit = try store.book(clientID: first.id, at: time(9 * 60))
    let secondVisit = try store.book(clientID: second.id, at: time(10 * 60))
    let movedFirst = try time(9 * 60 + 30)
    let movedSecond = try time(10 * 60 + 30)
    let preview = try store.previewBookingMove(appointmentID: firstVisit.id, to: movedFirst)
    var captured: BookingEditReceipt?
    _ = try store.saveBookingMove(preview, recording: { captured = $0 })
    let receipt = try #require(captured)
    #expect(Set(receipt.before.keys) == [firstVisit.id, secondVisit.id])
    #expect(try store.appointments().map(\.time) == [movedFirst, movedSecond])

    let db = try DatabaseQueue(path: location.path)
    try db.write { db in
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM appointment_outbox") ?? 0
        try db.execute(sql: """
            CREATE TRIGGER fail_second_undo BEFORE INSERT ON appointment_outbox
            WHEN (SELECT COUNT(*) FROM appointment_outbox) = \(count + 1)
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) {
        try store.restoreBookingEdit(receipt.before, ifCurrent: receipt.after)
    }
    #expect(try store.appointments().map(\.time) == [movedFirst, movedSecond])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_second_undo") }
    let undone = try store.restoreBookingEdit(receipt.before, ifCurrent: receipt.after)
    #expect(try store.appointments() == [firstVisit, secondVisit])
    let redone = try store.restoreBookingEdit(receipt.after, ifCurrent: undone)
    #expect(try store.appointments().map(\.time) == [movedFirst, movedSecond])

    let peer = try PracticeStore(url: location)
    try peer.confirm(appointmentID: secondVisit.id)
    #expect(throws: SavedBookingEditError.changed) {
        try store.restoreBookingEdit(receipt.before, ifCurrent: redone)
    }
    #expect(try peer.appointments().map(\.time) == [movedFirst, movedSecond])
}

@Test func savedBookingUndoReturnsAStandingBookingToProposalAndPreservesConcurrentMoves() throws {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    defer { try? FileManager.default.removeItem(at: directory) }
    let clock = try AppointmentTime(civilDate: "2026-11-28", minuteOfDay: 9 * 60, zone: .gmt, duration: 60).start
    let source = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: { clock })
    let client = try source.addClient(name: "Jamie Example")
    let normal = try AppointmentTime(civilDate: "2026-11-27", minuteOfDay: 9 * 60, zone: .gmt, duration: 60)
    let moved = try AppointmentTime(civilDate: normal.civilDate, minuteOfDay: 12 * 60, zone: .gmt, duration: 60)
    let slot = try source.addStandingSlot(clientID: client.id, startingAt: normal)
    let proposal = try #require(slot.visit(on: normal.start))
    var captured: BookingEditReceipt?
    let visit = try source.lockStandingVisit(proposal, recording: { captured = $0 })
    let receipt = try #require(captured)
    #expect(try source.bookingStates().first?.phase == .confirmed)
    let undone = try source.restoreBookingEdit(receipt.before, ifCurrent: receipt.after)
    #expect(try source.bookingStates().isEmpty)
    #expect(try source.previewStandingBooking(proposal).issue == nil)
    #expect(try source.previewStandingBooking(proposal).booking == nil)

    let history = try source.bookingHistory(appointmentID: visit.id)
    let created = try #require(history.first { $0.kind == .create })
    let conflictingMove = BookingOperation(appointmentID: visit.id, clientID: client.id, kind: .move, time: moved,
                                           predecessors: [created.id], standingSlotID: slot.id,
                                           occurrenceDate: normal.civilDate, recordedAt: .now)
    let projection = try #require(BookingSchedule.project(history + [conflictingMove]).first)
    #expect(projection.phase == .conflict)
    #expect(projection.heldTimes.count == 2)
    #expect(projection.heldTimes.contains(normal))
    #expect(projection.heldTimes.contains(moved))
    let competingCancellation = BookingOperation(
        appointmentID: visit.id, clientID: client.id, kind: .cancel, time: normal, predecessors: [created.id],
        standingSlotID: slot.id, occurrenceDate: normal.civilDate, reason: "Removed from calendar", recordedAt: clock
    )
    #expect(BookingSchedule.project(history + [competingCancellation]).first?.phase == .conflict)
    let redone = try source.restoreBookingEdit(receipt.after, ifCurrent: undone)
    #expect(try source.bookingStates().first?.phase == .confirmed)
    #expect(try source.appointments() == [visit])
    try source.recordAttendance(AttendanceInput(.noShow), appointmentID: visit.id)
    #expect(throws: SavedBookingEditError.recordedAttendance(visit.id)) {
        try source.restoreBookingEdit(receipt.before, ifCurrent: redone)
    }
    #expect(try source.appointments() == [visit])

    let followingDay = try AppointmentTime(civilDate: "2026-12-04", minuteOfDay: 9 * 60, zone: .gmt, duration: 60)
    let following = try #require(slot.visit(on: followingDay.start))
    _ = try source.lockStandingVisit(following, recording: { captured = $0 })
    let followingEdit = try #require(captured)
    _ = try source.restoreBookingEdit(followingEdit.before, ifCurrent: followingEdit.after)
    try source.cancelStandingVisit(slotID: slot.id, on: followingDay.start, reason: "Removed from calendar")
    let skipped = try #require(try source.bookingStates().first(where: { $0.id == following.id }))
    #expect(skipped.canRestoreStandingProposal)
    #expect(skipped.heads.first?.kind == .skipProposal)
    try source.restoreSkippedStandingVisit(following, expectedHeads: skipped.headIDs)
    #expect(try source.previewStandingBooking(following).booking == nil)
}
