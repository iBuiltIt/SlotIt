import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloPrepaidFundingHoldTests {
    private typealias WireTests = PracticeSoloPrepaidAttendanceSyncWireTests

    @Test func aBackedStagedTransferHoldsFirstPaidAuthoringAndReceive() throws {
        let fixture = try Fixture()
        let author = try fixture.peer(), receiver = try fixture.peer(), paidPeer = try fixture.peer()
        let paid = try fixture.recordPaid(in: paidPeer)
        try fixture.stage(fixture.relatedTransfer, in: author)
        try fixture.stage(fixture.relatedTransfer, in: receiver)
        #expect(try fixture.remainingSessions(in: author) == 1)
        #expect(try fixture.remainingSessions(in: receiver) == 1)

        let proposed = try fixture.preview(in: author)
        #expect(proposed.packagePayment == .prepaid(fixture.purchaseID))
        let id = UUID()
        #expect(throws: AttendanceError.outcomeChanged) {
            try author.recordFirstSoloPrepaidAttendance(appointmentID: fixture.visit.id,
                expectedBookingCreateID: fixture.booking.operation.id, expectedDecision: proposed, binding: fixture.binding, id: id)
        }
        #expect(try author.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) } == nil)
        #expect(try author.pendingFirstSoloPrepaidAttendance(for: fixture.binding).isEmpty)
        #expect(try fixture.remainingSessions(in: author) == 1)
        #expect(try receiver.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([paid], for: fixture.binding) == 0)
        let review = try receiver.attendanceReview(appointmentID: fixture.visit.id)
        #expect(review.decision == nil && review.hasPendingOutcome)
        #expect(try receiver.db.read { try PracticeBookingSync.variants(for: paid.operation.id, in: $0) } == [paid])
    }

    @Test func aBackedStagedTransferHoldsAnExistingExactPaidQueueIntent() throws {
        let fixture = try Fixture()
        let author = try fixture.peer()
        let paid = try fixture.recordPaid(in: author)
        let id = paid.operation.id
        let before = try fixture.record(id, in: author).payload
        #expect(try author.pendingFirstSoloPrepaidAttendance(for: fixture.binding) == [paid])
        try fixture.stage(fixture.relatedTransfer, in: author)
        #expect(try author.pendingFirstSoloPrepaidAttendance(for: fixture.binding).isEmpty)
        #expect(try author.db.read { try PracticeBookingSync.variants(for: id, in: $0) } == [paid])

        try author.acknowledgeFirstSoloPrepaidAttendance([paid], for: fixture.binding)
        #expect(try author.db.read { db in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)", arguments: [id])
        } == true)
        #expect(try fixture.record(id, in: author).payload == before)
        #expect(try fixture.remainingSessions(in: author) == 0)
    }

    @Test func anotherPurchasesStagedTransferLeavesFirstPaidAuthoringSendAndReceiveEligible() throws {
        let fixture = try Fixture()
        let author = try fixture.peer(), receiver = try fixture.peer()
        try fixture.stage(fixture.unrelatedTransfer, in: author)
        try fixture.stage(fixture.unrelatedTransfer, in: receiver)
        let paid = try fixture.recordPaid(in: author)
        #expect(try author.pendingFirstSoloPrepaidAttendance(for: fixture.binding) == [paid])
        #expect(try receiver.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([paid], for: fixture.binding) == 1)
        #expect(try receiver.attendanceReview(appointmentID: fixture.visit.id).decision?.packagePayment == .prepaid(fixture.purchaseID))
        #expect(try fixture.remainingSessions(in: receiver) == 0)
    }

    private struct Fixture {
        let clientID: UUID
        let purchaseID: UUID
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let visit: Appointment
        let booking: PracticeSyncStoredOperation
        let relatedTransfer: PracticeSyncStoredOperation
        let unrelatedTransfer: PracticeSyncStoredOperation
        let package: GroupPackage

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
            let buyer = try seed.addClient(name: "Robin Example")
            let otherBuyer = try seed.addClient(name: "Avery Example")
            let recipient = try seed.addClient(name: "Morgan Example")
            let plan = SessionPricing.Plan(name: "Example session", prices: [.init(duration: 60, people: 1, cents: 8_800)])
            try seed.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
            let package = GroupPackage(duration: 60, people: 1)
            self.package = package
            func addPurchase(for client: Client) throws -> UUID {
                let quote = try #require(try seed.packagePurchaseOffer(for: .personal(client.id))
                    .quote(package, sessions: 1, date: "2026-11-29", planID: plan.id))
                let id = UUID()
                try seed.recordPackagePurchase(quote, for: .personal(client.id), id: id)
                return id
            }
            let purchased = try addPurchase(for: buyer)
            let otherPurchase = try addPurchase(for: otherBuyer)
            clientID = buyer.id
            purchaseID = purchased
            let source = try seed.captureInitialSyncSource()
            let baseline = source.baseline
            self.baseline = baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeFundingEvidenceOwner")
            let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            self.binding = binding
            let origin = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
            try origin.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            visit = try origin.book(clientID: buyer.id, at: WireTests.time(540))
            booking = try #require(try origin.pendingBookingSyncOperations(for: binding).first)

            let transferor = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
            try transferor.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            func exactTransfer(from client: Client, purchase: UUID) throws -> PracticeSyncStoredOperation {
                let id = UUID()
                try transferor.movePackageCredit(from: .personal(client.id), to: recipient.id, package: package,
                                                sessions: 1, expectedBalance: 1, id: id)
                let record = try transferor.db.read { db in try #require(try PracticeLedgerSyncWire.stored(id, in: db)) }
                guard case .packageCreditMove(let transfer) = record.entry.fact else { throw AttendanceError.invalidEntry }
                #expect(transfer.allocations == [purchase: 1])
                return PracticeLedgerSyncWire.envelope(record, for: binding)
            }
            relatedTransfer = try exactTransfer(from: buyer, purchase: purchased)
            unrelatedTransfer = try exactTransfer(from: otherBuyer, purchase: otherPurchase)
        }

        func peer() throws -> PracticeStore {
            let store = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            try store.applyReceivedPracticeSyncOperations([booking], for: binding)
            return store
        }

        func stage(_ transfer: PracticeSyncStoredOperation, in store: PracticeStore) throws {
            try store.applyReceivedLegacyLedgerSyncOperations([transfer], for: binding)
            let id = transfer.operation.id
            #expect(try store.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) } == nil)
            #expect(try store.db.read { try PracticeBookingSync.variants(for: id, in: $0) } == [transfer])
        }

        func preview(in author: PracticeStore) throws -> AttendanceDecision {
            try #require(try author.previewAttendance(.init(.attended), appointmentID: visit.id).proposed)
        }

        func recordPaid(in author: PracticeStore) throws -> PracticeSyncStoredOperation {
            _ = try author.recordFirstSoloPrepaidAttendance(appointmentID: visit.id,
                expectedBookingCreateID: booking.operation.id, expectedDecision: preview(in: author), binding: binding, id: UUID())
            return try #require(try author.pendingFirstSoloPrepaidAttendance(for: binding).first)
        }

        func record(_ id: UUID, in store: PracticeStore) throws -> PracticeLedgerSyncWire.Record {
            try store.db.read { db in try #require(try PracticeLedgerSyncWire.stored(id, in: db)) }
        }

        func remainingSessions(in store: PracticeStore) throws -> Int? {
            try store.soloPackageBalances()[clientID]?[package]
        }
    }
}
