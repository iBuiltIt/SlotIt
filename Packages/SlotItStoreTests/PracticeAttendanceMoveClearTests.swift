import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeAttendanceMoveClearTests {
    @Test(arguments: [false, true])
    func anUnseenLaterMoveHoldsEveryNewAttendancePath(legacyMove: Bool) throws {
        let fixture = try Fixture()
        let reviewed = try fixture.initialReview()
        let id = try fixture.clear(reviewed)
        let attendance = try fixture.store.previewAttendance(.init(.attended), appointmentID: fixture.visit.id)
        #expect(attendance.proposed != nil)
        let selected = try #require(try fixture.store.appointments().first)
        let groupSession = try fixture.store.groupAttendanceSession(for: selected)
        let groupPreview = try fixture.store.previewGroupAttendance([fixture.client.id], in: groupSession)
        let moved = try fixture.deliverLaterMove(after: reviewed, observed: legacyMove ? nil : reviewed.outcomeHeads)
        let comparison = try #require(try fixture.store.terminalAttendanceClearReview(appointmentID: fixture.visit.id))
        #expect(comparison.bookingHeads == [moved.id])
        #expect(comparison.bookingTime == moved.time)
        #expect(comparison.outcomeHeads == [id])
        #expect(comparison.clears[id]?.recordedAttendance == reviewed.recordedAttendance)
        #expect(comparison.clears[id]?.reviewedBookingTime == reviewed.bookingTime)
        #expect(comparison.clears[id]?.competingMoveIDs == [moved.id])
        let booked = try #require(try fixture.store.appointments().first)
        #expect(booked.time == moved.time)
        #expect(try fixture.store.attendanceReview(appointmentID: fixture.visit.id).decision == nil)
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try fixture.store.previewAttendance(.init(.attended), appointmentID: fixture.visit.id)
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try fixture.store.recordAttendance(.init(.attended), appointmentID: fixture.visit.id)
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try fixture.store.reconcileAttendance([fixture.visit.id: .init(.attended)])
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try fixture.store.groupAttendanceSession(for: booked)
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try fixture.store.previewAttendance(.init(.professionalCancellation), appointmentID: fixture.visit.id,
                                                cancellingBooking: true)
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try fixture.store.cancelBookingRecordingOutcome(appointmentID: fixture.visit.id, reason: "Fake cancellation",
                                                             outcome: .init(.professionalCancellation))
        }
        #expect(try fixture.store.appointments().first == booked)
        #expect(throws: AttendanceError.outcomeChanged) {
            try fixture.store.saveGroupAttendance(groupPreview, in: groupSession)
        }
        try fixture.store.clearRecordedAttendanceAfterMove(reviewed, note: "Fake reviewed clear", id: id)
        #expect(try fixture.store.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == comparison)
    }

    @Test func provenSequentialMoveDoesNotHoldAndAPaidSuccessorRemainsCharged() throws {
        let sequential = try Fixture()
        let reviewed = try sequential.initialReview()
        let clearID = try sequential.clear(reviewed)
        _ = try sequential.deliverLaterMove(after: reviewed, observed: [clearID])
        #expect(try sequential.store.terminalAttendanceClearReview(appointmentID: sequential.visit.id) == nil)
        #expect(try sequential.store.previewAttendance(.init(.attended), appointmentID: sequential.visit.id).proposed != nil)

        let paid = try Fixture()
        let firstReview = try paid.initialReview()
        _ = try paid.clear(firstReview)
        let recordedID = UUID()
        try paid.store.recordAttendance(.init(.attended), appointmentID: paid.visit.id, id: recordedID)
        _ = try paid.deliverLaterMove(after: firstReview, observed: firstReview.outcomeHeads)
        #expect(try paid.store.terminalAttendanceClearReview(appointmentID: paid.visit.id) == nil)
        #expect(try paid.store.attendanceMoveReview(appointmentID: paid.visit.id)?.outcomeHeads == [recordedID])
        #expect(try paid.store.attendanceReview(appointmentID: paid.visit.id).decision?.kind == .attended)
        #expect(try paid.store.sessionBalance(for: paid.client.id).usedQuarterUnits == 4)
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try paid.store.recordAttendance(.init(.noShow), appointmentID: paid.visit.id)
        }
    }

    @Test(arguments: [false, true])
    func choosingAClearDuringOutcomeResolutionCannotDiscardItsReview(laterMoveFirst: Bool) throws {
        let fixture = try Fixture()
        let review = try fixture.initialReview()
        let clearID = try fixture.clear(review)
        let rival = OutcomeOperation(appointmentID: fixture.visit.id,
            decision: AttendanceDecision(input: .init(.attended), scheduled: fixture.visit.time,
                                         regularValue: 0, guestValue: 0, guestUsage: .none, policyRevision: nil, noCharge: true),
            predecessors: review.outcomeHeads, note: "Fake other correction")
        let entry = LedgerEntry(clientID: fixture.client.id, recordedAt: Fixture.clock(), fact: .outcome(rival))
        try fixture.store.replayLedgerEntries([entry])
        let heads: Set<UUID> = [clearID, entry.id]
        let conflict = try fixture.store.attendanceReview(appointmentID: fixture.visit.id)
        #expect(conflict.hasLedgerConflict)
        #expect(conflict.headIDs == heads)

        if laterMoveFirst {
            _ = try fixture.deliverLaterMove(after: review, observed: review.outcomeHeads)
            let history = try fixture.store.ledgerHistory()
            #expect(throws: AttendanceError.outcomeNeedsReview) {
                try fixture.store.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: clearID)
            }
            #expect(try fixture.store.ledgerHistory() == history)
        } else {
            try fixture.store.resolveAttendance(appointmentID: fixture.visit.id, expectedHeads: heads, choosing: clearID)
            let resolved = try fixture.store.attendanceReview(appointmentID: fixture.visit.id)
            #expect(resolved.decision == nil)
            #expect(resolved.headIDs.count == 1 && resolved.headIDs != [clearID])
            _ = try fixture.deliverLaterMove(after: review, observed: review.outcomeHeads)
            #expect(try fixture.store.terminalAttendanceClearReview(appointmentID: fixture.visit.id)?.clears[clearID] != nil)
        }
    }

    @Test func staleChargedAndPausedAuthoringFailAtomically() throws {
        let stale = try Fixture()
        let review = try stale.initialReview()
        _ = try stale.deliverLaterMove(after: review, observed: review.outcomeHeads)
        let afterMove = try stale.store.ledgerHistory()
        #expect(throws: AttendanceError.outcomeChanged) { try stale.clear(review) }
        #expect(try stale.store.ledgerHistory() == afterMove)

        let charged = try Fixture()
        let chargedReview = try charged.initialReview(kind: .attended)
        #expect(throws: AttendanceError.appointmentNotEligible) { try charged.clear(chargedReview) }
        #expect(try charged.store.sessionBalance(for: charged.client.id).usedQuarterUnits == 4)

        let held = try Fixture()
        let heldReview = try held.initialReview()
        try held.store.db.write { db in
            try db.execute(sql: "INSERT INTO practice_sync_engine (id, binding, restore_pending) VALUES (1, ?, 1)",
                           arguments: [try JSONEncoder().encode(held.binding)])
        }
        #expect(throws: PracticeSyncError.headChanged) { try held.clear(heldReview) }
        try held.store.db.write { db in
            try db.execute(sql: "UPDATE practice_sync_engine SET restore_pending = 0, replay_block = X'01' WHERE id = 1")
        }
        #expect(throws: PracticeSyncError.headChanged) { try held.clear(heldReview) }
        #expect(try held.store.attendanceMoveReview(appointmentID: held.visit.id) == heldReview)
    }

    @Test func rollbackExactRetryAndTheOrdinaryWireBoundary() throws {
        let fixture = try Fixture()
        let review = try fixture.initialReview()
        let id = UUID()
        try fixture.store.db.write { try $0.execute(sql: """
            CREATE TRIGGER interrupt_clear BEFORE INSERT ON \(AttendanceMoveClearRecords.table)
            BEGIN SELECT RAISE(ABORT, 'fake interruption'); END
            """) }
        #expect(throws: DatabaseError.self) {
            try fixture.store.clearRecordedAttendanceAfterMove(review, note: "Fake reviewed clear", id: id)
        }
        #expect(try fixture.store.ledgerHistory().contains { $0.id == id } == false)
        #expect(try fixture.store.attendanceMoveReview(appointmentID: fixture.visit.id) == review)
        try fixture.store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_clear") }

        try fixture.store.clearRecordedAttendanceAfterMove(review, note: " Fake reviewed clear ", id: id)
        try fixture.store.clearRecordedAttendanceAfterMove(review, note: "Fake reviewed clear", id: id)
        #expect(throws: AttendanceError.invalidEntry) {
            try fixture.store.clearRecordedAttendanceAfterMove(review, note: "Different fake note", id: id)
        }
        #expect(throws: AttendanceError.invalidEntry) {
            try fixture.store.correctAttendance(appointmentID: fixture.visit.id, expectedHeads: review.outcomeHeads,
                replacement: nil, note: "Fake reviewed clear", id: id)
        }
        #expect(try fixture.store.previewPendingLedgerSyncOperations(for: fixture.binding).contains { $0.operation.id == id } == false)
        #expect(try fixture.store.pendingLedgerSyncOperations(for: fixture.binding).contains { $0.operation.id == id } == false)
        #expect(try fixture.store.db.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)", arguments: [id])
        } == true)
        let entry = try #require(try fixture.store.ledgerHistory().first { $0.id == id })
        let forged = PracticeLedgerSyncWire.envelope(.init(entry: entry, payload: try JSONEncoder().encode(entry)), for: fixture.binding)
        let peer = try fixture.peer()
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try peer.applyReceivedLegacyLedgerSyncOperations([forged], for: fixture.binding)
        }
        #expect(throws: AttendanceError.invalidEntry) { try peer.replayLedgerEntries([entry]) }
    }

    @Test func portableAndVerifiedBaselineRestoreRequireExactClearCoverage() throws {
        let fixture = try Fixture()
        let review = try fixture.initialReview()
        let id = try fixture.clear(review)
        _ = try fixture.deliverLaterMove(after: review, observed: review.outcomeHeads)
        let held = try #require(try fixture.store.terminalAttendanceClearReview(appointmentID: fixture.visit.id))
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString + ".json")
        defer { try? FileManager.default.removeItem(at: url) }
        _ = try fixture.store.exportBackup(to: url)
        let data = try Data(contentsOf: url)
        var document = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(document["appSchemaVersion"] as? Int == 2)
        let store = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try store.restoreBackup(store.previewRestore(from: url))
        #expect(try store.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == held)
        try store.clearRecordedAttendanceAfterMove(review, note: "Fake reviewed clear", id: id)
        document["appSchemaVersion"] = 1
        try JSONSerialization.data(withJSONObject: document).write(to: url)
        let empty = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        #expect(throws: PracticeBackupError.damaged) { try empty.previewRestore(from: url) }

        let source = try fixture.store.captureInitialSyncSource()
        let accepted = try fixture.peer(baseline: source.baseline)
        #expect(try accepted.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == held)
        let stripped = try PracticeSyncBaseline(operations: source.baseline.operations.map { operation in
            guard operation.id == id else { return operation }
            var payload = try #require(try JSONSerialization.jsonObject(with: Data(operation.payloadJSON.utf8)) as? [String: Any])
            var relations = try #require(payload["relations"] as? [String: Any])
            #expect(relations.removeValue(forKey: AttendanceMoveClearRecords.table) != nil)
            payload["relations"] = relations
            let encoded = try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)
            return PracticeSyncOperation(id: operation.id, recordType: operation.recordType,
                                         payloadJSON: String(decoding: encoded, as: UTF8.self))
        })
        #expect(throws: PracticeBackupError.damaged) { try fixture.peer(baseline: stripped) }
    }

    private struct Fixture {
        let store: PracticeStore
        let client: Client
        let visit: Appointment
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            client = try seed.addClient(name: "Taylor Example")
            visit = try seed.book(clientID: client.id, at: Self.time("2026-12-03"))
            try seed.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 15000), clientID: client.id)
            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakeAttendanceOwner")
            binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            store = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
        }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        static func time(_ date: String) throws -> AppointmentTime {
            try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        }

        func peer(baseline replacement: PracticeSyncBaseline? = nil) throws -> PracticeStore {
            let store = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let accepted = replacement.map {
                PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID,
                    generation: .init(number: 2, zone: .init(ownerName: binding.account.userRecordName), baseline: $0))
            } ?? binding
            try store.importInitialSyncDownload(.init(binding: accepted, baseline: replacement ?? baseline, laterOperations: []))
            return store
        }

        func initialReview(kind: AttendanceKind = .noShow) throws -> AttendanceMoveReview {
            let roots = Set(try store.bookingHistory(appointmentID: visit.id).map(\.id))
            try store.recordAttendance(.init(kind), appointmentID: visit.id)
            let first = BookingOperation(appointmentID: visit.id, clientID: client.id, kind: .move,
                time: try Self.time("2026-12-10"), predecessors: roots, recordedAt: Self.clock(), observedOutcomeHeads: [])
            try store.applyReceivedPracticeSyncOperations([PracticeBookingSyncWire.entry(for: first, binding: binding)], for: binding)
            return try #require(try store.attendanceMoveReview(appointmentID: visit.id))
        }

        @discardableResult
        func clear(_ review: AttendanceMoveReview) throws -> UUID {
            let id = UUID()
            try store.clearRecordedAttendanceAfterMove(review, note: "Fake reviewed clear", id: id)
            return id
        }

        func deliverLaterMove(after proof: AttendanceMoveReview, observed: Set<UUID>?) throws -> BookingOperation {
            let moved = BookingOperation(appointmentID: visit.id, clientID: client.id, kind: .move,
                time: try Self.time("2026-12-17"), predecessors: proof.bookingHeads, recordedAt: Self.clock(),
                observedOutcomeHeads: observed)
            try store.applyReceivedPracticeSyncOperations([PracticeBookingSyncWire.entry(for: moved, binding: binding)], for: binding)
            return moved
        }
    }
}
