import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeAttendanceMoveKeepSyncTests {
    @Test func saveNeedsExactAcknowledgedDependenciesAndRollsBackWithItsIntent() throws {
        let fixture = try Fixture()
        let author = fixture.noShowAuthor, binding = fixture.binding
        let review = try fixture.review(in: author)
        let id = UUID()
        #expect(throws: AttendanceError.outcomeChanged) {
            try author.keepConnectedRecordedAttendanceAfterMove(review, for: binding, id: id)
        }
        let other = PracticeSyncBinding(account: binding.account, practiceID: UUID(), generation: binding.generation)
        #expect(throws: PracticeSyncError.headChanged) {
            try author.keepConnectedRecordedAttendanceAfterMove(review, for: other, id: id)
        }
        try fixture.acknowledgeNoShow()
        let ledger = try author.ledgerHistory()
        let bookings = try author.bookingHistory(appointmentID: fixture.visit.id)
        let balance = try author.sessionBalance(for: fixture.client.id)
        try author.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_keep_intent BEFORE INSERT ON \(PracticeAttendanceMoveKeepSync.table)
                BEGIN SELECT RAISE(ABORT, 'fake interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try author.keepConnectedRecordedAttendanceAfterMove(review, for: binding, id: id)
        }
        #expect(try author.attendanceMoveReview(appointmentID: fixture.visit.id) == review)
        #expect(try author.db.read { try PracticeBookingSync.variants(for: id, in: $0) }.isEmpty)
        try author.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_keep_intent") }

        try author.keepConnectedRecordedAttendanceAfterMove(review, for: binding, id: id)
        let keep = try fixture.pendingKeep(in: author)
        let reopened = try fixture.reopenNoShowAuthor()
        try reopened.keepConnectedRecordedAttendanceAfterMove(review, for: binding, id: id)
        #expect(try fixture.pendingKeep(in: reopened) == keep)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) {
            try reopened.db.read { try PracticeAttendanceMoveKeepSync.acknowledgedChoices(for: binding, in: $0) }
        }
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.acknowledgeKeep([keep, fixture.variant(of: keep)], in: reopened)
        }
        #expect(try fixture.pendingKeep(in: reopened) == keep)
        try fixture.acknowledgeKeep([keep, keep], in: reopened)
        try reopened.keepConnectedRecordedAttendanceAfterMove(review, for: binding, id: id)
        #expect(try reopened.db.read { try PracticeAttendanceMoveKeepSync.pending(for: binding, in: $0) }.isEmpty)
        #expect(try reopened.db.read { try PracticeAttendanceMoveKeepSync.acknowledgedChoices(for: binding, in: $0) }.map(\.operation) == [keep.operation])
        #expect(try reopened.attendanceMoveReview(appointmentID: fixture.visit.id) == nil)
        #expect(try reopened.ledgerHistory() == ledger)
        #expect(try reopened.bookingHistory(appointmentID: fixture.visit.id) == bookings)
        #expect(try reopened.sessionBalance(for: fixture.client.id) == balance)
    }

    @Test func keepBeforeDependenciesSurvivesReopenAndAppliesWithOrdinaryReplay() throws {
        let fixture = try Fixture()
        let keep = try fixture.makeKeep()
        let receiver = try fixture.openReceiver(install: true)
        let binding = fixture.binding
        #expect(try receiver.applyReceivedAttendanceMoveKeepSyncOperations([keep, keep], for: binding) == 0)
        #expect(try receiver.db.read { try PracticeBookingSync.variants(for: keep.operation.id, in: $0) } == [keep])
        let reopened = try fixture.openReceiver()
        #expect(try reopened.applyReceivedAttendanceMoveKeepSyncOperations([], for: binding) == 0)
        try fixture.projectPair(in: reopened)
        #expect(try reopened.attendanceMoveReview(appointmentID: fixture.visit.id) == nil)
        #expect(try reopened.applyReceivedAttendanceMoveKeepSyncOperations([keep], for: binding) == 0)
        #expect(try reopened.db.read { try PracticeAttendanceMoveKeepSync.acknowledgedChoices(for: binding, in: $0) }.map(\.operation) == [keep.operation])
        #expect(try reopened.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.noShow.operation.id])
    }

    @Test func aKeepFirstReceivedAfterALaterMovePreservesTheNewReview() throws {
        let fixture = try Fixture()
        let keep = try fixture.makeKeep()
        let binding = fixture.binding
        let receiver = try fixture.openReceiver(install: true)
        try fixture.projectPair(in: receiver)
        let reopened = try fixture.openReceiver()
        let earlier = try fixture.review(in: reopened)
        let prior = try PracticeBookingSyncWire.booking(fixture.move)
        let later = BookingOperation(appointmentID: prior.appointmentID, clientID: prior.clientID, kind: .move,
            time: try .init(civilDate: "2026-12-03", minuteOfDay: 840, zone: .gmt, duration: 60),
            predecessors: [prior.id], recordedAt: Fixture.clock(), observedOutcomeHeads: [])
        try reopened.applyReceivedBookingSyncOperations([PracticeBookingSyncWire.entry(for: later, binding: binding)], for: binding)
        let current = try fixture.review(in: reopened)
        #expect(current.bookingHeads == [later.id])
        #expect(throws: AttendanceError.outcomeChanged) {
            try reopened.keepConnectedRecordedAttendanceAfterMove(earlier, for: binding)
        }
        #expect(try reopened.applyReceivedAttendanceMoveKeepSyncOperations([keep], for: binding) == 1)
        #expect(try reopened.attendanceMoveReview(appointmentID: fixture.visit.id) == current)
        #expect(try reopened.applyReceivedAttendanceMoveKeepSyncOperations([keep], for: binding) == 0)
        #expect(try reopened.db.read { try PracticeAttendanceMoveKeepSync.acknowledgedChoices(for: binding, in: $0) }.map(\.operation) == [keep.operation])
        #expect(try reopened.attendanceReview(appointmentID: fixture.visit.id).headIDs == [fixture.noShow.operation.id])
    }

    @Test func matchingIndependentKeepsConvergeWithoutAnotherAttendance() throws {
        let fixture = try Fixture()
        let first = try fixture.makeKeep()
        let peer = fixture.moveAuthor
        try fixture.projectPair(in: peer)
        try peer.keepConnectedRecordedAttendanceAfterMove(fixture.review(in: peer), for: fixture.binding)
        let second = try fixture.pendingKeep(in: peer)
        #expect(first.operation.id != second.operation.id)
        let author = fixture.noShowAuthor
        for (store, own, other) in [(author, first, second), (peer, second, first)] {
            let ledger = try store.ledgerHistory()
            #expect(try store.applyReceivedAttendanceMoveKeepSyncOperations([other], for: fixture.binding) == 1)
            try fixture.acknowledgeKeep([own], in: store)
            let choices = try store.db.read { try PracticeAttendanceMoveKeepSync.acknowledgedChoices(for: fixture.binding, in: $0) }
            #expect(Set(choices.map(\.id)) == [first.operation.id, second.operation.id])
            #expect(try store.attendanceMoveReview(appointmentID: fixture.visit.id) == nil)
            #expect(try store.ledgerHistory() == ledger)
        }
    }

    @Test(arguments: [false, true])
    func anAppliedKeepStopsSuppressingReviewAfterExactIdentityDiverges(dependencyCollision: Bool) throws {
        let fixture = try Fixture()
        let keep = try fixture.makeKeep()
        let store = fixture.moveAuthor
        try fixture.projectPair(in: store)
        let review = try fixture.review(in: store)
        let binding = fixture.binding
        #expect(try store.applyReceivedAttendanceMoveKeepSyncOperations([keep], for: binding) == 1)
        #expect(try store.attendanceMoveReview(appointmentID: fixture.visit.id) == nil)
        let rival = fixture.variant(of: dependencyCollision ? fixture.noShow : keep)
        if dependencyCollision {
            try store.applyReceivedPracticeSyncOperations([rival], for: binding, includesSoloAttendanceChoices: true,
                                                           allowsNoShowOnConcurrentStandaloneMove: true)
        } else {
            #expect(try store.applyReceivedAttendanceMoveKeepSyncOperations([rival], for: binding) == 0)
        }
        #expect(try store.attendanceMoveReview(appointmentID: fixture.visit.id) == review)
        #expect(try store.db.read { try PracticeBookingSync.variants(for: rival.operation.id, in: $0) }.count == 2)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) {
            try store.db.read { try PracticeAttendanceMoveKeepSync.acknowledgedChoices(for: binding, in: $0) }
        }
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let client: Client
        let visit: Appointment
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let noShowAuthor: PracticeStore
        let moveAuthor: PracticeStore
        let booking: PracticeSyncStoredOperation
        let noShow: PracticeSyncStoredOperation
        let move: PracticeSyncStoredOperation

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let client = try seed.addClientProfile(name: "Taylor Example", details: .init(noCharge: true)).client
            self.client = client
            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "Fake Moved Visit Owner")
            let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
            self.binding = binding
            let noShowAuthor = try PracticeStore(url: directory.appending(path: "NoShow.sqlite"), initialTimeZone: .gmt, now: Self.clock)
            let moveAuthor = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            self.noShowAuthor = noShowAuthor
            self.moveAuthor = moveAuthor
            for store in [noShowAuthor, moveAuthor] {
                try store.importInitialSyncDownload(.init(binding: binding, baseline: source.baseline, laterOperations: []))
            }
            let first = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 600, zone: .gmt, duration: 60)
            let visit = try noShowAuthor.book(clientID: client.id, at: first)
            self.visit = visit
            let booking = try #require(try noShowAuthor.pendingBookingSyncOperations(for: binding).first)
            self.booking = booking
            try noShowAuthor.applyReceivedBookingSyncOperations([booking], for: binding)
            try moveAuthor.applyReceivedBookingSyncOperations([booking], for: binding)
            try noShowAuthor.recordAttendance(.init(.noShow), appointmentID: visit.id,
                expectedBookingHeads: [booking.operation.id], soloAttendanceTrialBinding: binding)
            noShow = try #require(try noShowAuthor.pendingTypedSoloAttendanceSyncOperations(for: binding).first)
            let next = try AppointmentTime(civilDate: first.civilDate, minuteOfDay: 720, zone: .gmt, duration: 60)
            _ = try moveAuthor.move(appointmentID: visit.id, to: next)
            let move = try #require(try moveAuthor.pendingBookingSyncOperations(for: binding).first)
            self.move = move
            try moveAuthor.applyReceivedBookingSyncOperations([move], for: binding)
            try noShowAuthor.applyReceivedBookingSyncOperations([move], for: binding)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        func review(in store: PracticeStore) throws -> AttendanceMoveReview {
            try #require(try store.attendanceMoveReview(appointmentID: visit.id))
        }

        func reopenNoShowAuthor() throws -> PracticeStore {
            try PracticeStore(url: directory.appending(path: "NoShow.sqlite"), initialTimeZone: .gmt, now: Self.clock)
        }

        func openReceiver(install: Bool = false) throws -> PracticeStore {
            let store = try PracticeStore(url: directory.appending(path: "Receiver.sqlite"), initialTimeZone: .gmt, now: Self.clock)
            if install { try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: [])) }
            return store
        }

        func projectPair(in store: PracticeStore) throws {
            try store.applyReceivedPracticeSyncOperations([move, noShow, booking], for: binding, includesSoloAttendanceChoices: true,
                                                          allowsNoShowOnConcurrentStandaloneMove: true)
        }

        func acknowledgeNoShow() throws {
            try noShowAuthor.acknowledgeVerifiedPracticeSyncOperations([noShow], for: binding, includesSessionNotes: false,
                includesSoloAttendanceChoices: true, allowsNoShowOnConcurrentStandaloneMove: true)
        }

        func makeKeep() throws -> PracticeSyncStoredOperation {
            try acknowledgeNoShow()
            try noShowAuthor.keepConnectedRecordedAttendanceAfterMove(review(in: noShowAuthor), for: binding)
            return try pendingKeep(in: noShowAuthor)
        }

        func pendingKeep(in store: PracticeStore) throws -> PracticeSyncStoredOperation {
            try #require(try store.db.read { try PracticeAttendanceMoveKeepSync.pending(for: binding, in: $0) }.first)
        }

        func acknowledgeKeep(_ receipts: [PracticeSyncStoredOperation], in store: PracticeStore) throws {
            try store.db.write { try PracticeAttendanceMoveKeepSync.acknowledge(receipts, for: binding, in: $0) }
        }

        func variant(of receipt: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
            let operation = receipt.operation
            return .init(operation: .init(id: operation.id, recordType: operation.recordType, payloadJSON: operation.payloadJSON + "\n"),
                         address: receipt.address, isBaseline: false)
        }
    }
}
