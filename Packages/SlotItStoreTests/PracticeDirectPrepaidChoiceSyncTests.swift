import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeDirectPrepaidChoiceSyncTests {
    @Test(arguments: [false, true])
    func anExactChoiceCanArriveBeforeThePaidClaimsWithoutLosingEitherAttendance(keepingFirst: Bool) throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let winner = keepingFirst ? fixture.first : fixture.second
        let loser = keepingFirst ? fixture.second : fixture.first
        let review = try #require(try fixture.left.reviewTypedDirectPrepaidConflict(for: winner.id, binding: binding))
        let id = UUID()
        let choice = try fixture.left.settleTypedDirectPrepaidConflict(review, keeping: winner.id, id: id)
        #expect(try fixture.left.settleTypedDirectPrepaidConflict(review, keeping: winner.id, id: id) == choice)
        let queued = try fixture.left.pendingDirectPrepaidChoiceSyncOperations(for: binding)
        let receipt = try #require(queued.first)
        #expect(queued.count == 1)
        #expect(try fixture.rawPending(in: fixture.left) == [id, choice.releaseID])

        let changed = Self.withOptionalField(receipt)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.left.acknowledgeDirectPrepaidChoiceSyncOperations([receipt, changed], for: binding)
        }
        #expect(try fixture.rawPending(in: fixture.left) == [id, choice.releaseID])

        let receiver = try fixture.wire.openPeer()
        try receiver.applyReceivedPracticeSyncOperations([receipt, receipt], for: binding,
                                                          includesFirstSoloPrepaidAttendance: true)
        #expect(try receiver.db.read { try PracticeDirectPrepaidChoiceSync.heldVisits(for: binding, in: $0).isEmpty })
        try receiver.applyReceivedPracticeSyncOperations(fixture.bookings, for: binding,
                                                          includesFirstSoloPrepaidAttendance: true)
        let reorderedClaims = Array(fixture.attendances.reversed())
        let decoded = try PracticeDirectPrepaidChoiceSync.decode(receipt)
        try receiver.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_direct_prepaid_release BEFORE INSERT ON ledger_op
                WHEN json_type(CAST(NEW.payload AS TEXT), '$.fact.outcome._0.directPrepaidSettlementID') IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
                """)
        }
        #expect(throws: DatabaseError.self) {
            try receiver.applyReceivedPracticeSyncOperations(reorderedClaims, for: binding,
                                                              includesFirstSoloPrepaidAttendance: true)
        }
        try receiver.db.read { db throws -> Void in
            #expect(try PracticeBookingSync.variants(for: id, in: db) == [receipt])
            #expect(try PracticeLedgerSyncWire.stored(id, in: db) == nil)
            #expect(try PracticeLedgerSyncWire.stored(choice.releaseID, in: db) == nil)
        }
        try receiver.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_direct_prepaid_release") }
        try receiver.applyReceivedPracticeSyncOperations(reorderedClaims, for: binding, includesFirstSoloPrepaidAttendance: true)
        #expect(try receiver.applyReceivedDirectPrepaidChoiceSyncOperations([receipt], for: binding) == 0)
        try fixture.left.acknowledgeDirectPrepaidChoiceSyncOperations([receipt, receipt], for: binding)

        for store in [fixture.left, receiver] {
            let paid = try store.attendanceReview(appointmentID: winner.id)
            let released = try store.attendanceReview(appointmentID: loser.id)
            #expect(paid.decision?.kind == .attended && paid.decision?.packagePayment == .prepaid(fixture.wire.purchaseID))
            #expect(released.decision?.kind == .attended && released.decision?.packagePayment == .needsPayment)
            #expect(paid.headIDs == [choice.kept.attendanceID] && released.headIDs == [choice.releaseID])
            #expect(try store.soloPackageBalances()[fixture.wire.clientID]?[fixture.wire.package] == 0)
            #expect(try !store.reviewVisitPayment(for: loser).isEmpty)
            #expect(try fixture.rawPending(in: store).isEmpty)
            try store.db.read { db throws -> Void in
                #expect(try PracticeLedgerSyncWire.stored(id, in: db)?.payload == decoded.audit.payload)
                #expect(try PracticeLedgerSyncWire.stored(choice.releaseID, in: db)?.payload == decoded.release.payload)
                #expect(try PracticeDirectPrepaidChoiceSync.acknowledgedChoices(for: binding, in: db).map(\.operation) ==
                        [receipt.operation])
                for attendance in fixture.attendances {
                    #expect(try PracticeBookingSync.variants(for: attendance.operation.id, in: db) == [attendance])
                }
            }
        }
    }

    @Test func competingChoicesStayHeldWithBothExactCandidatesAndNeitherRelease() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let one = try #require(try fixture.left.reviewTypedDirectPrepaidConflict(for: fixture.first.id, binding: binding))
        let two = try #require(try fixture.right.reviewTypedDirectPrepaidConflict(for: fixture.second.id, binding: binding))
        try fixture.left.settleTypedDirectPrepaidConflict(one, keeping: fixture.first.id, id: UUID())
        try fixture.right.settleTypedDirectPrepaidConflict(two, keeping: fixture.second.id, id: UUID())
        let first = try #require(try fixture.left.pendingDirectPrepaidChoiceSyncOperations(for: binding).first)
        let second = try #require(try fixture.right.pendingDirectPrepaidChoiceSyncOperations(for: binding).first)
        let receiver = try fixture.wire.openPeer()
        try receiver.applyReceivedPracticeSyncOperations(fixture.bookings + fixture.attendances, for: binding,
                                                          includesFirstSoloPrepaidAttendance: true)
        #expect(try receiver.applyReceivedDirectPrepaidChoiceSyncOperations([second, first], for: binding) == 0)
        #expect(try receiver.reviewTypedDirectPrepaidConflict(for: fixture.first.id, binding: binding) == nil)
        try receiver.db.read { db throws -> Void in
            #expect(try PracticeDirectPrepaidChoiceSync.heldVisits(for: binding, in: db) == [fixture.first.id, fixture.second.id])
            #expect(throws: PracticeBackupError.attendanceChangesHeld) {
                try PracticeDirectPrepaidChoiceSync.acknowledgedChoices(for: binding, in: db)
            }
            for receipt in [first, second] {
                let record = try PracticeDirectPrepaidChoiceSync.decode(receipt)
                #expect(try PracticeBookingSync.variants(for: record.id, in: db) == [receipt])
                #expect(try PracticeLedgerSyncWire.stored(record.id, in: db) == nil)
                #expect(try PracticeLedgerSyncWire.stored(record.release.id, in: db) == nil)
            }
        }
        #expect(try fixture.left.applyReceivedDirectPrepaidChoiceSyncOperations([second], for: binding) == 0)
        #expect(try fixture.left.pendingDirectPrepaidChoiceSyncOperations(for: binding).isEmpty)
    }

    @Test func theDerivedReleaseMayNotReuseAnotherReceivedIdentity() throws {
        let fixture = try Fixture()
        let binding = fixture.binding
        let review = try #require(try fixture.left.reviewTypedDirectPrepaidConflict(for: fixture.first.id, binding: binding))
        let choice = try fixture.left.settleTypedDirectPrepaidConflict(review, keeping: fixture.first.id, id: UUID())
        let receipt = try #require(try fixture.left.pendingDirectPrepaidChoiceSyncOperations(for: binding).first)
        let collision = PracticeSyncOperation(id: choice.releaseID, recordType: PracticeBookingSyncWire.recordType,
                                              payloadJSON: fixture.bookings[0].operation.payloadJSON)
        try fixture.right.db.write { db in
            try PracticeBookingSync.remember(.init(operation: collision, address: binding.address(for: collision.id),
                                                  isBaseline: false), asQuarantined: false, in: db)
        }
        #expect(try fixture.right.applyReceivedDirectPrepaidChoiceSyncOperations([receipt], for: binding) == 0)
        try fixture.right.db.read { db throws -> Void in
            #expect(try PracticeBookingSync.isQuarantined(receipt.operation.id, in: db))
            #expect(try PracticeLedgerSyncWire.stored(receipt.operation.id, in: db) == nil)
            #expect(try PracticeLedgerSyncWire.stored(choice.releaseID, in: db) == nil)
        }
    }

    private static func withOptionalField(_ receipt: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
        let op = receipt.operation
        return .init(operation: .init(id: op.id, recordType: op.recordType,
                                      payloadJSON: String(op.payloadJSON.dropLast()) + ",\"future\":2.125}"),
                     address: receipt.address, isBaseline: false)
    }

    private typealias WireTests = PracticeSoloPrepaidAttendanceSyncWireTests

    private struct Fixture {
        let wire: WireTests.Fixture
        let left: PracticeStore
        let right: PracticeStore
        let first: Appointment
        let second: Appointment
        let bookings: [PracticeSyncStoredOperation]
        let attendances: [PracticeSyncStoredOperation]

        var binding: PracticeSyncBinding { wire.binding }

        init() throws {
            let wire = try WireTests.Fixture()
            let binding = wire.binding
            let left = wire.author
            let right = try wire.openPeer()
            let first = try left.book(clientID: wire.clientID, at: WireTests.time(540))
            let second = try right.book(clientID: wire.clientID, at: WireTests.time(660))
            let createA = try #require(try left.pendingBookingSyncOperations(for: binding).first)
            let createB = try #require(try right.pendingBookingSyncOperations(for: binding).first)
            let bookings = [createA, createB]
            try left.applyReceivedPracticeSyncOperations(bookings, for: binding, includesFirstSoloPrepaidAttendance: true)
            try right.applyReceivedPracticeSyncOperations(bookings, for: binding, includesFirstSoloPrepaidAttendance: true)
            for (copy, visit, create) in [(left, first, createA), (right, second, createB)] {
                let proposed = try #require(try copy.previewAttendance(.init(.attended), appointmentID: visit.id,
                    soloAttendanceTrialBinding: binding, includesFirstSoloPrepaidAttendance: true).proposed)
                try copy.recordAttendance(.init(.attended), appointmentID: visit.id, expectedBookingHeads: [create.operation.id],
                    expectedDecision: proposed, soloAttendanceTrialBinding: binding,
                    includesFirstSoloPrepaidAttendance: true)
            }
            let paidLeft = try #require(try Self.pendingClaims(in: left, binding: binding).first)
            let paidRight = try #require(try Self.pendingClaims(in: right, binding: binding).first)
            try right.acknowledgeVerifiedPracticeSyncOperations([paidRight], for: binding, includesSessionNotes: false,
                                                               includesFirstSoloPrepaidAttendance: true)
            try left.applyReceivedPracticeSyncOperations([paidRight], for: binding, includesFirstSoloPrepaidAttendance: true)
            #expect(try left.reviewTypedDirectPrepaidConflict(for: first.id, binding: binding) == nil)
            #expect(try Self.pendingClaims(in: left, binding: binding) == [paidLeft])
            try right.applyReceivedPracticeSyncOperations([paidLeft], for: binding, includesFirstSoloPrepaidAttendance: true)
            let refresh = try left.acknowledgeVerifiedPracticeSyncOperations([paidLeft], for: binding,
                includesSessionNotes: false, includesFirstSoloPrepaidAttendance: true)
            #expect(refresh == 1)
            #expect(try left.reviewTypedDirectPrepaidConflict(for: first.id, binding: binding) != nil)
            self.wire = wire
            self.left = left
            self.right = right
            self.first = first
            self.second = second
            self.bookings = bookings
            attendances = [paidLeft, paidRight]
        }

        func rawPending(in store: PracticeStore) throws -> Set<UUID> {
            try store.db.read { Set(try UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox")) }
        }

        private static func pendingClaims(in store: PracticeStore, binding: PracticeSyncBinding)
            throws -> [PracticeSyncStoredOperation] {
            try store.pendingPracticeSyncOperations(for: binding, includesClientProfiles: false,
                                                    includesFirstSoloPrepaidAttendance: true)
        }
    }
}
