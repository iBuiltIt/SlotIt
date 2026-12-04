import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloPrepaidSequentialMoveTests {
    private typealias WireTests = PracticeSoloPrepaidAttendanceSyncWireTests

    @Test func aProvenDependentMoveAndFirstPaidAttendanceConvergeInEitherOrder() throws {
        let fixture = try Fixture()
        try fixture.seed.author.acknowledgeFirstSoloPrepaidAttendance([fixture.paid], for: fixture.binding)
        let movement = try fixture.move(on: fixture.seed.author)
        let move = try PracticeBookingSyncWire.booking(movement)
        #expect(move.observedOutcomeHeads == [fixture.paid.operation.id])
        #expect(try fixture.seed.author.pendingBookingSyncOperations(for: fixture.binding).isEmpty)

        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Fake paid receiver.sqlite")
        let first = try fixture.peer(at: file)
        try first.applyReceivedPracticeSyncOperations([movement], for: fixture.binding)
        #expect(try first.appointments().first?.time == fixture.visit.time)
        #expect(try first.db.read { try PracticeBookingSync.stagedOperations(for: fixture.binding, in: $0) } == [move])
        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        #expect(try cold.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([fixture.paid], for: fixture.binding) == 1)

        let paidFirst = try fixture.peer(), reservedTogether = try fixture.peer()
        #expect(try paidFirst.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([fixture.paid], for: fixture.binding) == 1)
        try paidFirst.applyReceivedPracticeSyncOperations([movement], for: fixture.binding)
        let togetherCount = try reservedTogether.db.write { db in
            try PracticeSoloPrepaidAttendanceSyncInbox.remember([fixture.paid], for: fixture.binding, in: db)
            try reservedTogether.applyReceivedPracticeSyncOperations([movement], for: fixture.binding, in: db)
            return try PracticeSoloPrepaidAttendanceSyncInbox.applyReady(for: fixture.binding, in: reservedTogether, db: db)
        }
        #expect(togetherCount == 1)
        let expected = try paidFirst.attendanceReview(appointmentID: fixture.visit.id)
        let exactRaw = try fixture.seed.raw(fixture.paid.operation.id, in: fixture.seed.author).payload
        let reopened = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        for store in [reopened, paidFirst, reservedTogether] {
            #expect(try store.appointments().first?.time == move.time)
            #expect(try store.attendanceReview(appointmentID: fixture.visit.id) == expected)
            #expect(try store.attendanceMoveReview(appointmentID: fixture.visit.id) == nil)
            #expect(try store.soloPackageBalances()[fixture.seed.clientID]?[fixture.seed.package] == 0)
            #expect(try fixture.seed.raw(fixture.paid.operation.id, in: store).payload == exactRaw)
            #expect(try store.db.read { try PracticeBookingSync.stagedOperations(for: fixture.binding, in: $0) }.isEmpty)
            #expect(try store.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([fixture.paid], for: fixture.binding) == 0)
        }
    }

    @Test func localPostPaidMoveKeepsTheExactFirstReceiptInTheClosedQueue() throws {
        let directory = Self.directory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Fake paid author.sqlite")
        let fixture = try Fixture(authorAt: file)
        let author = fixture.author
        let movement = try fixture.move(on: author)
        let move = try PracticeBookingSyncWire.booking(movement)
        #expect(move.observedOutcomeHeads == [fixture.paid.operation.id])
        #expect(try author.localHeldAttendanceMoveCount(for: fixture.binding) == 1)
        let cold = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        #expect(try cold.pendingFirstSoloPrepaidAttendance(for: fixture.binding) == [fixture.paid])
        #expect(try cold.pendingBookingSyncOperations(for: fixture.binding).isEmpty)
        #expect(try cold.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
                                                       includesSoloAttendanceChoices: true).isEmpty)
        let raw = try fixture.seed.raw(fixture.paid.operation.id, in: cold)
        let legacy = PracticeLedgerSyncWire.envelope(raw, for: fixture.binding)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try cold.acknowledgeFirstSoloPrepaidAttendance([fixture.paid, legacy], for: fixture.binding)
        }
        #expect(try cold.pendingFirstSoloPrepaidAttendance(for: fixture.binding) == [fixture.paid])
        try cold.acknowledgeFirstSoloPrepaidAttendance([fixture.paid, fixture.paid], for: fixture.binding)
        #expect(try cold.pendingFirstSoloPrepaidAttendance(for: fixture.binding).isEmpty)
        #expect(try cold.db.read { try PracticeBookingSync.pendingEntry(move.id, in: $0) } == movement)
        #expect(try cold.localHeldAttendanceMoveCount(for: fixture.binding) == 1)
        #expect(try cold.soloPackageBalances()[fixture.seed.clientID]?[fixture.seed.package] == 0)
        #expect(try fixture.seed.raw(fixture.paid.operation.id, in: cold).payload == raw.payload)
    }

    @Test func aSequentialReplayFailureRollsBackThePaidRowAndRetainsThePreviouslyStagedMove() throws {
        let fixture = try Fixture()
        let movement = try fixture.move(on: fixture.author)
        let move = try PracticeBookingSyncWire.booking(movement)
        let peer = try fixture.peer()
        try peer.applyReceivedPracticeSyncOperations([movement], for: fixture.binding)
        try peer.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_paid_dependent_move BEFORE INSERT ON appointment_op
                WHEN NEW.kind = 'move'
                BEGIN SELECT RAISE(ABORT, 'fake interruption'); END;
                """)
        }
        #expect(throws: DatabaseError.self) {
            try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([fixture.paid], for: fixture.binding)
        }
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: move.id, in: $0) } == [movement])
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: fixture.paid.operation.id, in: $0) }.isEmpty)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).decision == nil)
        #expect(try peer.soloPackageBalances()[fixture.seed.clientID]?[fixture.seed.package] == 1)
        try peer.db.write { try $0.execute(sql: "DROP TRIGGER fail_paid_dependent_move") }
        #expect(try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([fixture.paid], for: fixture.binding) == 1)
        #expect(try peer.appointments().first?.time == move.time)
        #expect(try peer.soloPackageBalances()[fixture.seed.clientID]?[fixture.seed.package] == 0)
    }

    @Test func anUnobservedMoveStaysOutsideTheSequentialAdmission() throws {
        let fixture = try Fixture()
        let mover = try fixture.peer(), peer = try fixture.peer()
        let movement = try fixture.move(on: mover)
        let move = try PracticeBookingSyncWire.booking(movement)
        #expect(move.observedOutcomeHeads == [])
        try peer.applyReceivedPracticeSyncOperations([movement], for: fixture.binding)
        #expect(try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([fixture.paid], for: fixture.binding) == 0)
        #expect(try peer.attendanceReview(appointmentID: fixture.visit.id).hasPendingOutcome)
        #expect(try peer.soloPackageBalances()[fixture.seed.clientID]?[fixture.seed.package] == 1)
    }

    private static func directory() -> URL {
        FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    }

    private struct Fixture {
        let seed: WireTests.Fixture
        let author: PracticeStore
        let visit: Appointment
        let booking: PracticeSyncStoredOperation
        let paid: PracticeSyncStoredOperation

        var binding: PracticeSyncBinding { seed.binding }

        init(authorAt file: URL? = nil) throws {
            let seed = try WireTests.Fixture()
            self.seed = seed
            let author = try file.map { try seed.openPeer(at: $0) } ?? seed.author
            self.author = author
            let visit = try author.book(clientID: seed.clientID, at: WireTests.time(540))
            self.visit = visit
            let booking = try #require(try author.pendingBookingSyncOperations(for: seed.binding).first)
            self.booking = booking
            try author.acknowledgeVerifiedPracticeSyncOperations([booking], for: seed.binding, includesSessionNotes: false)
            let decision = try #require(try author.previewAttendance(.init(.attended), appointmentID: visit.id).proposed)
            _ = try author.recordFirstSoloPrepaidAttendance(appointmentID: visit.id, expectedBookingCreateID: booking.operation.id,
                                                            expectedDecision: decision, binding: seed.binding, id: UUID())
            paid = try #require(try author.pendingFirstSoloPrepaidAttendance(for: seed.binding).first)
        }

        func peer(at file: URL? = nil) throws -> PracticeStore {
            let peer = try seed.openPeer(at: file)
            try peer.applyReceivedPracticeSyncOperations([booking], for: binding)
            return peer
        }

        func move(on store: PracticeStore) throws -> PracticeSyncStoredOperation {
            _ = try store.move(appointmentID: visit.id, to: WireTests.time(660))
            let id = visit.id
            let moveID = try #require(try store.bookingStates().first(where: { $0.id == id })?.headIDs.first)
            return try store.db.read { db in try #require(try PracticeBookingSync.pendingEntry(moveID, in: db)) }
        }
    }
}
