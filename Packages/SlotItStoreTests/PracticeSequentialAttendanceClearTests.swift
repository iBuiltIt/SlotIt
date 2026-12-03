import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSequentialAttendanceClearTests {
    @Test func bothOrdersKeepTheMoveAndUseAnExactReviewForTheClear() throws {
        let fixture = try Fixture()
        let movedFirst = try fixture.peerWithFirst()
        let clearFirst = try fixture.peerWithFirst()
        let move = try fixture.moveAfterFirst()

        try fixture.deliver(move, to: movedFirst)
        #expect(throws: AttendanceError.outcomeChanged) { try fixture.installClear(in: movedFirst) }
        #expect(try movedFirst.attendanceReview(appointmentID: fixture.visit.id).decision?.kind == .noShow)
        #expect(try movedFirst.db.read { try AttendanceSequentialClearRecords.evidence(for: fixture.clearID, in: $0) } == nil)
        #expect(try movedFirst.appointments().first?.time == fixture.moved)

        try fixture.installClear(in: clearFirst)
        #expect(try clearFirst.attendanceReview(appointmentID: fixture.visit.id).decision == nil)
        #expect(try clearFirst.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == nil)
        try fixture.deliver(move, to: clearFirst)
        let review = try #require(try clearFirst.terminalAttendanceClearReview(appointmentID: fixture.visit.id))
        #expect(review.bookingTime == fixture.moved)
        #expect(review.bookingHeads == [move.operation.id])
        #expect(review.outcomeHeads == [fixture.clearID])
        #expect(review.clears[fixture.clearID]?.reviewedBookingTime == fixture.visit.time)
        #expect(review.clears[fixture.clearID]?.recordedAttendance.kind == .noShow)
        #expect(review.clears[fixture.clearID]?.competingMoveIDs == [move.operation.id])
        #expect(try clearFirst.appointments().first?.time == fixture.moved)
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try clearFirst.previewAttendance(.init(.attended), appointmentID: fixture.visit.id)
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try clearFirst.recordAttendance(.init(.attended), appointmentID: fixture.visit.id)
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try clearFirst.reconcileAttendance([fixture.visit.id: .init(.noShow)])
        }
        #expect(try clearFirst.sessionBalance(for: fixture.visit.client.id).usedQuarterUnits == 0)
        #expect(try clearFirst.db.read { try PracticeLedgerSyncWire.stored(fixture.clearID, in: $0)?.payload } == fixture.rawClear)
        try fixture.installClear(in: clearFirst)
        #expect(try clearFirst.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == review)
    }

    @Test(arguments: [false, true])
    func aMoveThatProvesItSawTheClearIsSequential(moveFirst: Bool) throws {
        let fixture = try Fixture()
        let peer = try fixture.peerWithFirst()
        let mover = try fixture.peerWithFirst()
        try fixture.installClear(in: mover)
        let move = try fixture.move(in: mover)
        #expect(try PracticeBookingSyncWire.booking(move).observedOutcomeHeads == [fixture.clearID])
        if moveFirst {
            try fixture.deliver(move, to: peer)
            #expect(try peer.appointments().first?.time == fixture.visit.time)
        }
        try fixture.installClear(in: peer)
        if !moveFirst { try fixture.deliver(move, to: peer) }
        #expect(try peer.appointments().first?.time == fixture.moved)
        #expect(try peer.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == nil)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).decision == nil)
        #expect(try peer.previewAttendance(.init(.attended), appointmentID: fixture.visit.id).proposed != nil)
    }

    @Test func aSettledPaidSuccessorKeepsItsChargeAfterTheMove() throws {
        let fixture = try Fixture()
        let peer = try fixture.peerWithFirst()
        try fixture.installClear(in: peer)
        let successor = UUID()
        try peer.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, id: successor)
        try fixture.deliver(fixture.moveAfterFirst(), to: peer)
        #expect(try peer.attendanceMoveReview(appointmentID: fixture.visit.id)?.outcomeHeads == [successor])
        #expect(try peer.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == nil)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).decision?.kind == .attended)
        #expect(try peer.sessionBalance(for: fixture.visit.client.id).usedQuarterUnits == 4)
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(fixture.clearID, in: $0)?.payload } == fixture.rawClear)
    }

    @Test func aNewPortableAndBaselineReaderRequiresAndRestoresExactEvidence() throws {
        let fixture = try Fixture()
        let peer = try fixture.peerWithFirst()
        try fixture.installClear(in: peer)
        try fixture.deliver(fixture.moveAfterFirst(), to: peer)
        let review = try #require(try peer.terminalAttendanceClearReview(appointmentID: fixture.visit.id))
        let evidence = try #require(try peer.db.read { try AttendanceSequentialClearRecords.evidence(for: fixture.clearID, in: $0) })
        let file = fixture.directory.appending(path: "SequentialClear.json")
        _ = try peer.exportBackup(to: file)
        var archive = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(archive["appSchemaVersion"] as? Int == 3)

        let portable = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try portable.restoreBackup(portable.previewRestore(from: file))
        #expect(try portable.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == review)
        #expect(try portable.db.read { try AttendanceSequentialClearRecords.evidence(for: fixture.clearID, in: $0) } == evidence)
        #expect(try portable.db.read { try PracticeLedgerSyncWire.stored(fixture.clearID, in: $0)?.payload } == fixture.rawClear)

        archive["appSchemaVersion"] = 2
        try JSONSerialization.data(withJSONObject: archive).write(to: file)
        let empty = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        #expect(throws: PracticeBackupError.damaged) { try empty.previewRestore(from: file) }

        let baseline = try peer.captureInitialSyncSource().baseline
        let synced = try fixture.peer(baseline: baseline)
        #expect(try synced.terminalAttendanceClearReview(appointmentID: fixture.visit.id) == review)
        #expect(try synced.db.read { try AttendanceSequentialClearRecords.evidence(for: fixture.clearID, in: $0) } == evidence)
        let stripped = try PracticeSyncBaseline(operations: baseline.operations.map { operation in
            guard operation.id == fixture.clearID else { return operation }
            #expect(operation.recordType == AttendanceSequentialClearRecords.baselineRecordType)
            var payload = try #require(try JSONSerialization.jsonObject(with: Data(operation.payloadJSON.utf8)) as? [String: Any])
            var relations = try #require(payload["relations"] as? [String: Any])
            #expect(relations.removeValue(forKey: AttendanceSequentialClearRecords.table) != nil)
            payload["relations"] = relations
            let bytes = try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)
            return PracticeSyncOperation(id: operation.id, recordType: operation.recordType,
                                         payloadJSON: String(decoding: bytes, as: UTF8.self))
        })
        #expect(throws: PracticeSyncImportError.unsupportedPayload) { try fixture.peer(baseline: stripped) }
    }

    @Test func theAdditiveMigrationPreservesAnExistingPracticeAndEvidenceIsAtomic() throws {
        let fixture = try Fixture()
        let file = fixture.directory.appending(path: "Existing.sqlite")
        do {
            let older = try fixture.peerWithFirst(at: file)
            try older.db.write { db in
                try db.execute(sql: "DROP TABLE \(AttendanceSequentialClearRecords.table)")
                try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?",
                               arguments: [AttendanceSequentialClearRecords.migration])
            }
        }
        let reopened = try PracticeStore(url: file, initialTimeZone: .gmt, now: Fixture.clock)
        #expect(try reopened.appointments() == [fixture.visit])
        #expect(try reopened.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.firstID])
        try reopened.db.write { try $0.execute(sql: """
            CREATE TRIGGER interrupt_sequential_clear BEFORE INSERT ON \(AttendanceSequentialClearRecords.table)
            BEGIN SELECT RAISE(ABORT, 'fake interruption'); END
            """) }
        #expect(throws: DatabaseError.self) { try fixture.installClear(in: reopened) }
        #expect(try reopened.db.read { try PracticeLedgerSyncWire.stored(fixture.clearID, in: $0) } == nil)
        #expect(try reopened.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.firstID])
        try reopened.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_sequential_clear") }
        try fixture.installClear(in: reopened)
        try fixture.installClear(in: reopened)
        #expect(throws: AttendanceError.invalidEntry) {
            try reopened.installVerifiedSequentialAttendanceClear(id: fixture.clearID,
                ledgerPayload: fixture.rawClear + Data("\n".utf8), firstOutcomeID: fixture.firstID, binding: fixture.binding)
        }
        #expect(try reopened.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.clearID])
    }

    @Test func baselineHistoryAloneCannotAuthorizeTheClosedInstall() throws {
        let fixture = try Fixture()
        let fromFirst = try fixture.peerWithFirst()
        let baseline = try fromFirst.captureInitialSyncSource().baseline
        let peer = try fixture.peer(baseline: baseline)
        let bound = try #require(try peer.syncInitializationStore.initializationState(for: fixture.binding.account).acceptedBinding)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.firstID])
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try peer.installVerifiedSequentialAttendanceClear(id: fixture.clearID, ledgerPayload: fixture.rawClear,
                                                              firstOutcomeID: fixture.firstID, binding: bound)
        }
        #expect(try peer.db.read { try PracticeLedgerSyncWire.stored(fixture.clearID, in: $0) } == nil)
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let firstID = UUID()
        let clearID = UUID()
        let visit: Appointment
        let moved: AppointmentTime
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let root: PracticeSyncStoredOperation
        let first: PracticeSyncStoredOperation
        let rawClear: Data

        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let client = try seed.addClient(name: "Taylor Example")
            try seed.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 15000), clientID: client.id)
            let captured = try seed.captureInitialSyncSource()
            baseline = captured.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakeSequentialClearOwner")
            binding = .init(account: account, practiceID: captured.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            let author = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            try author.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            visit = try author.book(clientID: client.id, at: Self.time("2026-12-03"))
            moved = try Self.time("2026-12-10")
            root = try #require(try author.pendingBookingSyncOperations(for: binding).first)
            let outcomeID = firstID
            try author.recordAttendance(.init(.noShow), appointmentID: visit.id, id: outcomeID)
            let encoded = try #require(try author.db.read { try PracticeLedgerSyncWire.stored(outcomeID, in: $0)?.payload })
            let proof = PracticeSoloAttendanceSyncWire.Payload(bookingCreateID: root.operation.id,
                bookingCreateDigest: PracticeSoloAttendanceSyncWire.bookingCreateDigest(root),
                ledgerPayload: String(decoding: encoded, as: UTF8.self))
            let operation = PracticeSyncOperation(id: firstID, recordType: PracticeSoloAttendanceSyncWire.recordType,
                payloadJSON: String(decoding: try JSONEncoder().encode(proof), as: UTF8.self))
            first = .init(operation: operation, address: binding.address(for: firstID), isBaseline: false)
            let correctionID = clearID
            try author.correctAttendance(appointmentID: visit.id, expectedHeads: [firstID], replacement: nil,
                                         note: "Fake unchanged visit", id: correctionID)
            let correction = try #require(try author.db.read { try PracticeLedgerSyncWire.stored(correctionID, in: $0)?.payload })
            rawClear = correction + Data("\n".utf8)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        static func time(_ date: String) throws -> AppointmentTime {
            try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        }

        func successorBinding(for digest: PracticeSyncBaseline) -> PracticeSyncBinding {
            .init(account: binding.account, practiceID: binding.practiceID, generation: .init(number: 2,
                  zone: .init(ownerName: binding.account.userRecordName), baseline: digest))
        }

        func peer(baseline successor: PracticeSyncBaseline? = nil, at file: URL? = nil) throws -> PracticeStore {
            let store = try file.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: Self.clock) }
                ?? PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let accepted = successor.map(successorBinding) ?? binding
            try store.importInitialSyncDownload(.init(binding: accepted, baseline: successor ?? baseline, laterOperations: []))
            return store
        }

        func peerWithFirst(at file: URL? = nil) throws -> PracticeStore {
            let store = try peer(at: file)
            try deliver(root, to: store)
            try store.applyReceivedFirstSoloAttendanceSyncOperations([first], for: binding)
            return store
        }

        func installClear(in store: PracticeStore) throws {
            try store.installVerifiedSequentialAttendanceClear(id: clearID, ledgerPayload: rawClear,
                                                              firstOutcomeID: firstID, binding: binding)
        }

        func deliver(_ receipt: PracticeSyncStoredOperation, to store: PracticeStore) throws {
            try store.applyReceivedPracticeSyncOperations([receipt], for: binding)
        }

        func moveAfterFirst() throws -> PracticeSyncStoredOperation {
            try move(in: peerWithFirst())
        }

        func move(in store: PracticeStore) throws -> PracticeSyncStoredOperation {
            _ = try store.move(appointmentID: visit.id, to: moved)
            let changed = try #require(try store.bookingHistory(appointmentID: visit.id).first { $0.kind == .move })
            return try #require(try store.db.read { try PracticeBookingSync.pendingEntry(changed.id, in: $0) })
        }
    }
}
