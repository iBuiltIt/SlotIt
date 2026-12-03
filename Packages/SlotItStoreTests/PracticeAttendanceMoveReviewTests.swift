import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeAttendanceMoveReviewTests {
    @Test(arguments: [AttendanceKind.attended, .noShow])
    func bothArrivalOrdersKeepTheMoveAndTheRecordedOutcomeVisible(kind: AttendanceKind) throws {
        let fixture = try Fixture()
        let attendanceDevice = try fixture.peer()
        let moveDevice = try fixture.peer()
        let id = UUID()
        let input = AttendanceInput(kind)
        let recorded = try attendanceDevice.recordAttendance(input, for: fixture.visit, id: id)
        let moved = try moveDevice.move(appointmentID: fixture.visit.id, to: fixture.movedTime)
        let receipt = try #require(try moveDevice.pendingBookingSyncOperations(for: fixture.binding).first)
        #expect(try PracticeBookingSyncWire.booking(receipt).observedOutcomeHeads == [])
        let entry = try #require(try attendanceDevice.ledgerHistory().first { $0.id == id })
        guard case .outcome(let outcome) = entry.fact else { Issue.record("Expected attendance"); return }
        #expect(outcome.observedBookingHeads == fixture.bookingHeads)
        try attendanceDevice.applyReceivedPracticeSyncOperations([receipt], for: fixture.binding)
        try moveDevice.replayLedgerEntries([entry])

        let review = try #require(try attendanceDevice.attendanceMoveReview(appointmentID: moved.id))
        #expect(try moveDevice.attendanceMoveReview(appointmentID: moved.id) == review)
        #expect(review.bookingTime == moved.time)
        #expect(review.recordedAttendance == recorded)
        #expect(review.outcomeHeads == [id])
        #expect(review.competingMoveIDs == [receipt.operation.id])
        for store in [attendanceDevice, moveDevice] {
            #expect(try store.appointments() == [moved])
            #expect(try store.attendanceReview(appointmentID: moved.id).decision == recorded)
            let charged = try store.sessionBalance(for: fixture.client.id)
            #expect(charged.usedQuarterUnits == (kind == .attended ? 4 : 0))
            #expect(throws: AttendanceError.outcomeNeedsReview) {
                try store.recordAttendance(input, for: moved)
            }
            #expect(throws: AttendanceError.outcomeNeedsReview) {
                try store.previewAttendanceCorrection(appointmentID: moved.id, expectedHeads: [id], replacement: nil)
            }
            #expect(try store.recordAttendance(input, for: fixture.visit, id: id) == recorded)
            #expect(try store.sessionBalance(for: fixture.client.id) == charged)
        }
    }

    @Test func aSequentialMoveAndANormalActualTimeCorrectionDoNotNeedReview() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let id = UUID()
        let first = try store.recordAttendance(.init(.attended), for: fixture.visit, id: id)
        _ = try store.move(appointmentID: fixture.visit.id, to: fixture.movedTime)
        let move = try #require(try store.bookingHistory(appointmentID: fixture.visit.id).first { $0.kind == .move })
        #expect(move.observedOutcomeHeads == [id])
        #expect(try store.attendanceMoveReview(appointmentID: fixture.visit.id) == nil)

        let actual = try Fixture.time("2026-12-03", at: 620)
        let replacement = AttendanceInput(.attended, actual: actual)
        let correction = try store.previewAttendanceCorrection(appointmentID: fixture.visit.id, expectedHeads: [id],
                                                               replacement: replacement)
        try store.correctAttendance(appointmentID: fixture.visit.id, expectedHeads: [id], replacement: replacement,
                                    note: "Fake actual time", expectedImpact: correction)
        #expect(correction.proposed?.scheduled == first.scheduled)
        #expect(correction.proposed?.actual == actual)
        #expect(try store.attendanceMoveReview(appointmentID: fixture.visit.id) == nil)
        #expect(try store.sessionBalance(for: fixture.client.id).usedQuarterUnits == 4)
    }

    @Test(arguments: [false, true])
    func anOlderRowWithoutEitherWitnessDoesNotEstablishConcurrency(oldAttendance: Bool) throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let decision = try #require(try store.previewAttendance(.init(.attended), appointmentID: fixture.visit.id).proposed)
        let outcome = OutcomeOperation(appointmentID: fixture.visit.id, decision: decision,
                                       observedBookingHeads: oldAttendance ? nil : fixture.bookingHeads)
        let move = fixture.unseenMove(observed: oldAttendance ? [] : nil)
        try store.replayBookingOperations([move])
        try store.replayLedgerEntries([LedgerEntry(clientID: fixture.client.id, recordedAt: Fixture.clock(), fact: .outcome(outcome))])
        #expect(try store.appointments().first?.time == fixture.movedTime)
        #expect(try store.attendanceReview(appointmentID: fixture.visit.id).decision == decision)
        #expect(try store.attendanceMoveReview(appointmentID: fixture.visit.id) == nil)
    }

    @Test func keepIsAtomicAndPortableAndANewHeadReopensReview() throws {
        let fixture = try Fixture()
        let file = fixture.directory.appending(path: "Review.sqlite")
        let store = try fixture.peer(at: file)
        let recorded = try store.recordAttendance(.init(.attended), for: fixture.visit)
        let move = fixture.unseenMove(observed: [])
        try store.replayBookingOperations([move])
        let review = try #require(try store.attendanceMoveReview(appointmentID: fixture.visit.id))
        let ledger = try store.ledgerHistory()
        let bookings = try store.bookingHistory(appointmentID: fixture.visit.id)
        let keepID = UUID()

        try store.db.write { try $0.execute(sql: """
            CREATE TRIGGER interrupt_keep BEFORE INSERT ON \(AttendanceMoveRecords.keepTable)
            BEGIN SELECT RAISE(ABORT, 'fake interruption'); END
            """) }
        #expect(throws: DatabaseError.self) { try store.keepRecordedAttendanceAfterMove(review, id: keepID) }
        #expect(try store.attendanceMoveReview(appointmentID: fixture.visit.id) == review)
        try store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_keep") }
        try store.keepRecordedAttendanceAfterMove(review, id: keepID)

        let reopened = try PracticeStore(url: file, now: Fixture.clock)
        try reopened.keepRecordedAttendanceAfterMove(review, id: keepID)
        #expect(try reopened.attendanceMoveReview(appointmentID: fixture.visit.id) == nil)
        #expect(try reopened.ledgerHistory() == ledger)
        #expect(try reopened.bookingHistory(appointmentID: fixture.visit.id) == bookings)
        #expect(try reopened.sessionBalance(for: fixture.client.id).usedQuarterUnits == 4)

        let portable = fixture.directory.appending(path: "Reviewed.json")
        _ = try reopened.exportBackup(to: portable)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try restored.restoreBackup(restored.previewRestore(from: portable))
        #expect(try restored.attendanceMoveReview(appointmentID: fixture.visit.id) == nil)
        #expect(try restored.attendanceReview(appointmentID: fixture.visit.id).decision == recorded)

        let successor = try reopened.captureInitialSyncSource()
        let downloaded = try fixture.peer(baseline: successor.baseline)
        #expect(try downloaded.attendanceMoveReview(appointmentID: fixture.visit.id) == nil)
        let rival = fixture.unseenMove(observed: [])
        try downloaded.replayBookingOperations([rival])
        let newReview = try #require(try downloaded.attendanceMoveReview(appointmentID: fixture.visit.id))
        #expect(newReview.bookingHeads == [move.id, rival.id])
        #expect(newReview.recordedAttendance == recorded)
        #expect(throws: AttendanceError.outcomeChanged) { try downloaded.keepRecordedAttendanceAfterMove(review) }
        try downloaded.keepRecordedAttendanceAfterMove(review, id: keepID)
        #expect(try downloaded.attendanceMoveReview(appointmentID: fixture.visit.id) == newReview)
        #expect(try downloaded.sessionBalance(for: fixture.client.id).usedQuarterUnits == 4)
    }

    @Test func aPausedRestoreCannotSettleAReview() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        try store.recordAttendance(.init(.noShow), for: fixture.visit)
        try store.replayBookingOperations([fixture.unseenMove(observed: [])])
        let review = try #require(try store.attendanceMoveReview(appointmentID: fixture.visit.id))
        let binding = fixture.binding
        let target = PracticeSyncGeneration(number: 2, zone: .init(ownerName: binding.account.userRecordName),
                                            baseline: fixture.baseline)
        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: target, prior: binding.generation)
        let head = PracticeSyncHead(account: binding.account, practiceID: binding.practiceID, phase: .staging(attempt),
                                    highestAllocatedGeneration: 2)
        #expect(try store.observeBookingSyncHead(.init(head: head, changeTag: "Fake staged restore"), for: binding,
                                                verifiedAccount: binding.account) == .restoring)
        #expect(throws: PracticeSyncError.headChanged) { try store.keepRecordedAttendanceAfterMove(review) }
        #expect(try store.attendanceMoveReview(appointmentID: fixture.visit.id) == review)
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let visit: Appointment
        let client: Client
        let movedTime: AppointmentTime
        let bookingHeads: Set<UUID>
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline

        init() throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            client = try seed.addClient(name: "Taylor Example")
            visit = try seed.book(clientID: client.id, at: Self.time("2026-12-03"))
            movedTime = try Self.time("2026-12-10")
            bookingHeads = Set(try seed.bookingHistory(appointmentID: visit.id).map(\.id))
            try seed.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 15000), clientID: client.id)
            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakeAttendanceOwner")
            binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        static func time(_ date: String, at minute: Int = 540) throws -> AppointmentTime {
            try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60)
        }

        func peer(at file: URL? = nil, baseline successor: PracticeSyncBaseline? = nil) throws -> PracticeStore {
            let store = try file.map { try PracticeStore(url: $0, initialTimeZone: .gmt, now: Self.clock) } ??
                PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let accepted = successor.map {
                PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID,
                    generation: .init(number: 2, zone: .init(ownerName: binding.account.userRecordName), baseline: $0))
            } ?? binding
            try store.importInitialSyncDownload(.init(binding: accepted, baseline: successor ?? baseline, laterOperations: []))
            return store
        }

        func unseenMove(observed: Set<UUID>?) -> BookingOperation {
            BookingOperation(appointmentID: visit.id, clientID: client.id, kind: .move, time: movedTime,
                predecessors: bookingHeads, recordedAt: Self.clock(), observedOutcomeHeads: observed)
        }
    }
}
