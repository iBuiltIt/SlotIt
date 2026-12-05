import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentPaidBookingUndoSyncTests {
    @Test func clearedPaidVisitAllowsExactMoveUndoRedoAndAnotherMoveAfterRestore() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let originalTime = try Self.time(540)
        let movedTime = try Self.time(660)
        let original = try author.store.book(clientID: fixture.clientID, at: originalTime)
        let create = try PracticeBookingSyncWire.booking(#require(try await fixture.upload(author).first))
        let created = create.id
        try await fixture.fetch([created], on: peer)

        let debit = UUID()
        let input = AttendanceInput(.attended)
        let payment = try #require(try author.store.previewAttendance(input, appointmentID: original.id).proposed)
        #expect(payment.packagePayment == .prepaid(fixture.purchaseID))
        try author.store.recordAttendance(input, appointmentID: original.id, expectedBookingHeads: [created],
                                          expectedDecision: payment, id: debit)
        #expect(try await fixture.upload(author).map(\.operation.id) == [debit])
        try await fixture.fetch([debit, debit], on: peer)
        for store in [author.store, peer.store] {
            try check(store, visit: original, time: originalTime, attendanceHead: debit, decision: payment,
                      originalDebit: debit, purchaseID: fixture.purchaseID)
            #expect(throws: BookingError.visitHasRecordedOutcome) {
                try store.previewBookingMove(appointmentID: original.id, to: movedTime)
            }
        }

        let clear = UUID()
        let corrections = try author.store.previewAttendanceCorrections(for: original, replacements: [nil])
        let removal = try #require(corrections.first)
        #expect(corrections.count == 1 && removal.replacement == nil && removal.impact.previous == payment)
        try author.store.correctAttendance(appointmentID: original.id, expectedHeads: removal.outcomeHeads,
            replacement: removal.replacement, note: "Cleared attendance", expectedBookingHeads: removal.bookingHeads,
            expectedImpact: removal.impact, id: clear)
        let removalBatch = try await fixture.pending(author)
        let removalReceipt = try #require(removalBatch.first)
        #expect(removalBatch.count == 1 && removalReceipt.operation.id == clear)
        #expect(removalReceipt.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        guard case .outcome(let cleared) = try PracticeLedgerSyncWire.decode(removalReceipt).entry.fact else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        #expect(cleared.predecessors == [debit] && cleared.decision == nil && cleared.note == "Cleared attendance")

        let preview = try author.store.previewBookingMove(appointmentID: original.id, to: movedTime)
        var captured: BookingEditReceipt?
        _ = try author.store.saveBookingMove(preview, recording: { captured = $0 })
        let receipt = try #require(captured)
        let move = try pendingMove(original.id, time: movedTime, parent: created, clear: clear, in: author.store)
        let undone = try author.store.restoreBookingEdit(receipt.before, ifCurrent: receipt.after)
        let undo = try pendingMove(original.id, time: originalTime, parent: move.id, clear: clear, in: author.store)
        let pendingUndo = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 2)
        try check(pendingUndo, visit: original, time: originalTime, attendanceHead: clear, decision: nil,
                  originalDebit: debit, purchaseID: fixture.purchaseID)
        #expect(try pendingIDs(pendingUndo, table: "appointment_outbox") == [move.id, undo.id])
        #expect(try pendingIDs(pendingUndo, table: "ledger_outbox") == [clear])
        _ = try author.store.restoreBookingEdit(receipt.after, ifCurrent: undone)
        let redo = try pendingMove(original.id, time: movedTime, parent: undo.id, clear: clear, in: author.store)
        #expect(try author.store.localHeldAttendanceMoveCount(for: fixture.binding) == 3)
        #expect(try await fixture.pending(author) == removalBatch)
        #expect(try await fixture.upload(author, acknowledge: false) == removalBatch)
        #expect(try await fixture.pending(author) == removalBatch)
        #expect(try await fixture.upload(author) == removalBatch)
        #expect(try author.store.localHeldAttendanceMoveCount(for: fixture.binding) == 0)

        let pendingRedo = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 2)
        try check(pendingRedo, visit: original, time: movedTime, attendanceHead: clear, decision: nil,
                  originalDebit: debit, purchaseID: fixture.purchaseID)
        #expect(try pendingIDs(pendingRedo, table: "appointment_outbox") == [move.id, undo.id, redo.id])
        #expect(try pendingIDs(pendingRedo, table: "ledger_outbox").isEmpty)
        #expect(try byID(pendingRedo.bookingHistory(appointmentID: original.id)) == byID([create, move, undo, redo]))

        let movement = try await fixture.upload(author)
        try #require(Set(movement.map(\.operation.id)) == [move.id, undo.id, redo.id])
        #expect(try byID(movement.map(PracticeBookingSyncWire.booking)) == byID([move, undo, redo]))
        try await fixture.fetch([redo.id, undo.id, move.id, redo.id], on: peer)
        try check(peer.store, visit: original, time: originalTime, attendanceHead: debit, decision: payment,
                  originalDebit: debit, purchaseID: fixture.purchaseID)
        #expect(try peer.store.bookingHistory(appointmentID: original.id).map(\.id) == [created])
        try fixture.checkRetained(movement, on: peer)
        try await fixture.fetch([clear, clear], on: peer)
        for device in [author, peer] {
            try check(device.store, visit: original, time: movedTime, attendanceHead: clear, decision: nil,
                      originalDebit: debit, purchaseID: fixture.purchaseID)
            #expect(try device.store.bookingStates().first?.headIDs == [redo.id])
            try fixture.checkRetained(movement + removalBatch, on: device)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pendingRedo)
        let laterTime = try Self.time(780)
        let later = try recovered.second.store.previewBookingMove(appointmentID: original.id, to: laterTime)
        _ = try recovered.second.store.saveBookingMove(later)
        let followUp = try pendingMove(original.id, time: laterTime, parent: redo.id, clear: clear, in: recovered.second.store)
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [followUp.id])
        try await recovered.fetch([followUp.id, followUp.id], on: recovered.first)
        for device in [recovered.first, recovered.second] {
            try check(device.store, visit: original, time: laterTime, attendanceHead: clear, decision: nil,
                      originalDebit: debit, purchaseID: fixture.purchaseID)
            #expect(try device.store.bookingStates().first?.headIDs == [followUp.id])
        }
        try await recovered.checkCaughtUp()
    }

    private static func time(_ minute: Int) throws -> AppointmentTime {
        try .init(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
    }

    private func byID(_ operations: [BookingOperation]) -> [UUID: BookingOperation] {
        Dictionary(uniqueKeysWithValues: operations.map { ($0.id, $0) })
    }

    private func pendingMove(_ visit: UUID, time: AppointmentTime, parent: UUID, clear: UUID,
                             in store: PracticeStore) throws -> BookingOperation {
        let operation = try #require(try store.bookingHistory(appointmentID: visit).first { $0.predecessors == [parent] })
        let receipt = try #require(try store.db.read { try PracticeBookingSync.pendingEntry(operation.id, in: $0) })
        #expect(try PracticeBookingSyncWire.booking(receipt) == operation)
        #expect(operation.kind == .move && operation.time == time && operation.observedOutcomeHeads == [clear])
        return operation
    }

    private func pendingIDs(_ store: PracticeStore, table: String) throws -> Set<UUID> {
        let name = PracticeObsoleteRawPendingRows.quoted(table)
        return try store.db.read { try Set(UUID.fetchAll($0, sql: "SELECT op_id FROM \(name)")) }
    }

    private func check(_ store: PracticeStore, visit: Appointment, time: AppointmentTime, attendanceHead: UUID,
                       decision: AttendanceDecision?, originalDebit: UUID, purchaseID: UUID) throws {
        #expect(try store.appointments() == [.init(id: visit.id, client: visit.client, time: time)])
        #expect(try store.bookingStates().first?.heldTimes.isEmpty == true)
        #expect(try store.attendanceMoveReview(appointmentID: visit.id) == nil)
        #expect(try store.terminalAttendanceClearReview(appointmentID: visit.id) == nil)
        let attendance = try store.attendanceReview(appointmentID: visit.id)
        #expect(attendance.headIDs == [attendanceHead] && attendance.decision == decision)
        #expect(!attendance.hasLedgerConflict && !attendance.hasPendingOutcome)
        let ledger = try store.ledgerHistory(for: visit.client.id)
        let originalEntries = ledger.filter { $0.id == originalDebit }
        #expect(originalEntries.count == 1)
        guard case .outcome(let recorded)? = originalEntries.first?.fact else {
            Issue.record("Expected the original attendance debit in history")
            return
        }
        #expect(recorded.decision?.scheduled == visit.time && recorded.decision?.packagePayment == .prepaid(purchaseID))
        let remaining = try store.db.read { db -> Int? in
            let snapshot = try store.ledgerSnapshot(db)
            return snapshot.soloPurchases[visit.client.id, default: []].first { $0.id == purchaseID }
                .map { snapshot.remainingSoloSessions(in: $0) }
        }
        #expect(remaining == (decision == nil ? 2 : 1))
        let charges = try store.sessionLog(for: visit.client.id, includingCharges: true)
            .filter { $0.id == .payment(visit.id, isGroupPayer: false) }
        #expect(charges.count == (decision == nil ? 0 : 1))
        if let charge = charges.first {
            guard case .sessionCharge(_, _, .prepaid(purchaseID), needsReview: false) = charge.activity else {
                Issue.record("Expected the original prepaid debit")
                return
            }
        }
    }
}
