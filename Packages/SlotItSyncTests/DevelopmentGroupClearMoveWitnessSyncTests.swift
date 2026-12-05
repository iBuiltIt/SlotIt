import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupClearMoveWitnessSyncTests {
    @Test func groupMoveWaitsForTheExactObservedClearAndRestoresPendingWork() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let author = fixture.first, peer = fixture.second
        let group = try author.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                       defaults: .init(duration: 60))
        let original = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: Self.time(540))
        let setup = try await fixture.upload(author)
        try await fixture.fetch(setup.map(\.operation.id), on: peer)
        let created = try PracticeBookingSyncWire.booking(#require(setup.first {
            $0.operation.recordType == PracticeBookingSyncWire.groupRecordType
        }))
        #expect(created.appointmentID == original.id && created.observedOutcomeHeads == nil)

        let attendedSession = try author.store.groupAttendanceSession(for: original)
        let attendance = try author.store.previewGroupAttendance([fixture.clientID], in: attendedSession)
        let paid = UUID()
        #expect(attendance.operation.decision?.purchaseID == fixture.purchaseID)
        _ = try author.store.saveGroupAttendance(attendance, in: attendedSession, id: paid)
        let paidBatch = try await fixture.upload(author)
        let debit = try PracticeLedgerSyncWire.decode(#require(paidBatch.first)).entry
        #expect(paidBatch.map(\.operation.id) == [paid] && debit.fact == .groupAttendance(attendance.operation))
        try await fixture.fetch([paid], on: peer)

        let clear = UUID()
        let clearSession = try author.store.groupAttendanceSession(for: original)
        let clearPreview = try author.store.previewGroupAttendance(nil, in: clearSession)
        _ = try author.store.saveGroupAttendance(clearPreview, in: clearSession, id: clear)
        let clearBatch = try await fixture.pending(author)
        let clearReceipt = try #require(clearBatch.first)
        let cleared = try PracticeLedgerSyncWire.decode(clearReceipt).entry
        #expect(clearBatch.map(\.operation.id) == [clear] && cleared.fact == .groupAttendance(clearPreview.operation))
        #expect(clearPreview.operation.predecessors == [paid] && clearPreview.operation.decision == nil)

        let movedTime = try Self.time(660)
        var captured: BookingEditReceipt?
        _ = try author.store.saveBookingMove(author.store.previewBookingMove(appointmentID: original.id, to: movedTime),
                                             recording: { captured = $0 })
        let authored = try #require(captured)
        let move = try #require(try author.store.bookingHistory(appointmentID: original.id).first { $0.kind == .move })
        #expect(move.predecessors == [created.id] && move.observedOutcomeHeads == [clear] && move.time == movedTime)
        #expect(try await fixture.pending(author) == clearBatch)

        func check(_ store: PracticeStore, time: AppointmentTime, bookingHead: UUID, clearedAttendance: Bool) throws {
            let booking = try #require(try store.bookingStates().first { $0.id == original.id })
            #expect(booking.group == group.roster && booking.time == time && booking.headIDs == [bookingHead])
            let review = try #require(try store.groupAttendanceReviews()[original.id])
            #expect(!review.needsReview && review.headIDs == (clearedAttendance ? [clear] : [paid]))
            #expect(review.decision == (clearedAttendance ? nil : attendance.operation.decision))
            #expect(try store.soloPackages(clientID: fixture.clientID).balances[DevelopmentProfileCloudFixture.package] ==
                (clearedAttendance ? 2 : 1))
            let history = try store.ledgerHistory()
            #expect(history.filter { $0.id == paid } == [debit])
            #expect(history.filter { $0.id == clear } == (clearedAttendance ? [cleared] : []))
        }

        let undone = try author.store.restoreBookingEdit(authored.before, ifCurrent: authored.after)
        let undo = try #require(try author.store.bookingHistory(appointmentID: original.id).first { $0.predecessors == [move.id] })
        #expect(undo.kind == .move && undo.time == original.time && undo.observedOutcomeHeads == [clear])
        let pendingUndo = try fixture.restoreLocal(from: author.store)
        #expect(try pendingUndo.prepareBackupExport().summary.pending == 3)
        try check(pendingUndo, time: original.time, bookingHead: undo.id, clearedAttendance: true)
        _ = try author.store.restoreBookingEdit(authored.after, ifCurrent: undone)
        let redo = try #require(try author.store.bookingHistory(appointmentID: original.id).first { $0.predecessors == [undo.id] })
        #expect(redo.kind == .move && redo.time == movedTime && redo.observedOutcomeHeads == [clear])
        let moves = [move, undo, redo]
        let movement = try await author.store.db.read { db in
            try moves.map { operation in try #require(try PracticeBookingSync.pendingEntry(operation.id, in: db)) }
        }
        #expect(try movement.map(PracticeBookingSyncWire.booking) == moves)
        #expect(try author.store.localHeldAttendanceMoveCount(for: fixture.binding) == 3)
        let pending = try fixture.restoreLocal(from: author.store)
        #expect(try pending.prepareBackupExport().summary.pending == 4)
        let pendingHistory = try pending.bookingHistory(appointmentID: original.id)
        #expect(pendingHistory.count == 4 && ([created] + moves).allSatisfy { pendingHistory.contains($0) })
        try check(pending, time: movedTime, bookingHead: redo.id, clearedAttendance: true)

        #expect(try await fixture.upload(author, acknowledge: false) == clearBatch)
        #expect(try await fixture.pending(author) == clearBatch)
        #expect(try await fixture.upload(author) == clearBatch)
        #expect(try author.store.localHeldAttendanceMoveCount(for: fixture.binding) == 0)
        let uploaded = try await fixture.upload(author)
        #expect(uploaded.count == movement.count && movement.allSatisfy { uploaded.contains($0) })
        try await fixture.fetch([redo.id, undo.id, move.id, redo.id], on: peer)
        try check(peer.store, time: original.time, bookingHead: created.id, clearedAttendance: false)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try peer.store.prepareBackupExport() }
        try fixture.checkRetained(movement, on: peer)
        try await fixture.fetch([clear, clear], on: peer)
        for device in [author, peer] {
            try check(device.store, time: movedTime, bookingHead: redo.id, clearedAttendance: true)
            try fixture.checkRetained(movement + clearBatch, on: device)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pending)
        let laterTime = try Self.time(780)
        let later = try recovered.second.store.previewBookingMove(appointmentID: original.id, to: laterTime)
        _ = try recovered.second.store.saveBookingMove(later)
        let laterBatch = try await recovered.upload(recovered.second)
        let followUp = try PracticeBookingSyncWire.booking(#require(laterBatch.first))
        #expect(laterBatch.count == 1 && followUp.predecessors == [redo.id] && followUp.observedOutcomeHeads == [clear])
        try await recovered.fetch([followUp.id, followUp.id], on: recovered.first)
        for device in [recovered.first, recovered.second] {
            try check(device.store, time: laterTime, bookingHead: followUp.id, clearedAttendance: true)
        }
        try await recovered.checkCaughtUp()

        let observer = try await fixture.anotherPeer()
        let wrongWitness = BookingOperation(appointmentID: original.id, clientID: original.client.id, kind: .move,
            time: laterTime, predecessors: [redo.id], recordedAt: move.recordedAt, group: group.roster,
            observedOutcomeHeads: [paid])
        let wrongReceipt = try PracticeBookingSyncWire.entry(for: wrongWitness, binding: fixture.binding)
        await #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try await observer.adapter.applyReceivedOperations([wrongReceipt], for: fixture.binding)
        }
        try check(observer.store, time: movedTime, bookingHead: redo.id, clearedAttendance: true)
    }

    private static func time(_ minute: Int) throws -> AppointmentTime {
        try .init(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
    }
}
