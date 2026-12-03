import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeLedgerSyncOutboxTests {
    @Test func exactEnrollmentAndLedgerIntentRollBackTogether() throws {
        let fixture = try Fixture()
        let id = UUID()
        try fixture.store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_ledger_enrollment BEFORE INSERT ON practice_sync_ledger_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try fixture.purchase(id: id) }
        #expect(try fixture.store.ledgerHistory().isEmpty)
        #expect(try fixture.store.previewPendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        #expect(try fixture.store.db.read { try PracticeBookingSync.variants(for: id, in: $0) }.isEmpty)
        try fixture.store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_ledger_enrollment") }

        #expect(try fixture.purchase(id: id) == id)
        let enrolled = try #require(try fixture.store.pendingLedgerSyncOperations(for: fixture.binding).first)
        let stored = try #require(try fixture.store.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) })
        #expect(enrolled.address == fixture.binding.address(for: id))
        #expect(stored.payload == Data(enrolled.operation.payloadJSON.utf8))
        #expect(try fixture.store.db.read { try PracticeBookingSync.variants(for: id, in: $0) } == [enrolled])
    }

    @Test func aVerifiedEchoClearsOnlyItsExactImmutableIntent() throws {
        let fixture = try Fixture()
        let first = try fixture.purchase()
        let second = try fixture.purchase()
        let a = try fixture.preview(first)
        let b = try fixture.preview(second)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([a, b], for: fixture.binding)
        let echo = try #require(try fixture.peer.db.read { try PracticeBookingSync.variants(for: first, in: $0).first })
        #expect(echo == a)

        let changed = fixture.changed(b)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.store.acknowledgeLedgerSyncReceipts([echo, changed], for: fixture.binding)
        }
        let anotherZone = PracticeSyncGeneration(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: fixture.baseline)
        let other = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID, generation: anotherZone)
        let wrongScope = PracticeSyncStoredOperation(operation: b.operation, address: other.address(for: second), isBaseline: false)
        let differentAccount = PracticeSyncAccount(containerIdentifier: fixture.binding.account.containerIdentifier,
                                                   environment: .development, userRecordName: "OtherFakeOwner")
        let differentGeneration = PracticeSyncGeneration(number: 1, zone: .init(ownerName: differentAccount.userRecordName), baseline: fixture.baseline)
        let foreignBinding = PracticeSyncBinding(account: differentAccount, practiceID: fixture.binding.practiceID, generation: differentGeneration)
        let wrongOwner = PracticeSyncStoredOperation(operation: b.operation, address: foreignBinding.address(for: second), isBaseline: false)
        let baseline = PracticeSyncStoredOperation(operation: b.operation, address: b.address, isBaseline: true)
        for foreign in [wrongScope, wrongOwner, baseline] {
            #expect(throws: PracticeSyncError.headChanged) {
                try fixture.store.acknowledgeLedgerSyncReceipts([echo, foreign], for: fixture.binding)
            }
        }
        #expect(try fixture.pendingIDs() == [first, second])

        try fixture.store.acknowledgeLedgerSyncReceipts([echo, echo], for: fixture.binding)
        try fixture.store.acknowledgeLedgerSyncReceipts([echo], for: fixture.binding)
        #expect(try fixture.pendingIDs() == [second])
        #expect(try fixture.store.ledgerHistory().count == 2)
        #expect(try fixture.store.sessionBalance(for: fixture.client.id) == fixture.peer.sessionBalance(for: fixture.client.id))
    }

    @Test func failedEnrollmentRollsBackTheBookingAndAttendanceForAStandingVisit() throws {
        let fixture = try Fixture(includesStandingSlot: true)
        let time = try AppointmentTime(civilDate: fixture.date, minuteOfDay: 660, zone: .gmt, duration: 60)
        let selected = try #require(try fixture.store.projectedStandingVisits(on: time.start).first)
        let purchase = try fixture.purchase()
        let id = UUID()
        try fixture.store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_standing_attendance BEFORE INSERT ON practice_sync_ledger_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try fixture.store.recordStandingAttendance(.init(.attended), for: selected, id: id)
        }
        #expect(try fixture.store.appointments().isEmpty)
        #expect(try fixture.store.pendingBookingSyncOperations(for: fixture.binding).isEmpty)
        #expect(try fixture.store.ledgerHistory().map(\.id) == [purchase])
        #expect(try fixture.store.sessionBalance(for: fixture.client.id).usedQuarterUnits == 0)

        try fixture.store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_standing_attendance") }
        _ = try fixture.store.recordStandingAttendance(.init(.attended), for: selected, id: id)
        #expect(try fixture.store.appointments().count == 1)
        #expect(try fixture.store.sessionBalance(for: fixture.client.id).usedQuarterUnits == 4)
        #expect(try fixture.pendingIDs() == [purchase])
    }

    @Test func unsupportedAndUnenrolledIntentsStayLocalAndBlockTheirDescendants() throws {
        let fixture = try Fixture()
        let old = try fixture.purchase()
        try fixture.store.db.write { db in
            // Simulate an older local intent without an assigned transport identity.
            try db.execute(sql: "DELETE FROM practice_sync_ledger_outbox WHERE op_id = ?", arguments: [old])
            try db.execute(sql: "DELETE FROM practice_sync_received WHERE op_id = ?", arguments: [old])
        }
        let refund = try fixture.store.refundPurchase(old, on: fixture.date, sessions: 1, amount: 8_000)
        let pricing = try fixture.store.saveSessionPricing(.init(durations: [60], plans: [.init(name: "Fake plan")]), expectedRevisionID: nil)
        #expect(try fixture.store.pendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        let raw = try fixture.store.previewPendingLedgerSyncOperations(for: fixture.binding)
        #expect(Set(raw.map(\.operation.id)) == [old, refund, pricing])
        try fixture.store.acknowledgeLedgerSyncReceipts(raw, for: fixture.binding)
        #expect(try fixture.store.previewPendingLedgerSyncOperations(for: fixture.binding) == raw)
        #expect(try fixture.store.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM practice_sync_ledger_outbox") } == [refund])
    }

    @Test func soloAttendanceWaitsForTheClientAndVisitRoots() throws {
        let fixture = try Fixture()
        let client = try fixture.store.addClient(name: "Later Example")
        let purchase = try fixture.purchase(clientID: client.id)
        let time = try AppointmentTime(civilDate: fixture.date, minuteOfDay: 600, zone: .gmt, duration: 60)
        let visit = try fixture.store.book(clientID: client.id, at: time)
        let attendance = UUID()
        try fixture.store.recordAttendance(.init(.attended), appointmentID: visit.id, id: attendance)
        #expect(try fixture.pendingIDs().isEmpty)
        let profile = try #require(try fixture.store.pendingProfileSyncOperations(for: fixture.binding).first)
        try fixture.store.acknowledgeProfileSyncOperations([profile.address], for: fixture.binding)
        #expect(try fixture.pendingIDs() == [purchase])
        let booked = try #require(try fixture.store.pendingBookingSyncOperations(for: fixture.binding).first)
        try fixture.store.acknowledgeBookingSyncOperations([booked.address], for: fixture.binding)
        #expect(try fixture.pendingIDs() == [purchase, attendance])
    }

    @Test func aConflictingReceiptHoldsItsIntentAndDependentRefund() throws {
        let fixture = try Fixture()
        let purchase = try fixture.purchase()
        let refund = try fixture.store.refundPurchase(purchase, on: fixture.date, sessions: 1, amount: 8_000)
        let original = try fixture.preview(purchase)
        let divergent = fixture.changed(original)
        try fixture.store.applyReceivedLegacyLedgerSyncOperations([divergent], for: fixture.binding)
        #expect(try fixture.pendingIDs().isEmpty)
        try fixture.store.acknowledgeLedgerSyncReceipts([original, fixture.preview(refund)], for: fixture.binding)
        #expect(try Set(fixture.store.previewPendingLedgerSyncOperations(for: fixture.binding).map(\.operation.id)) == [purchase, refund])
        #expect(try fixture.store.db.read { try PracticeBookingSync.variants(for: purchase, in: $0).count } == 2)
    }

    private struct Fixture {
        let date = "2026-11-25"
        let client: Client
        let baseline: PracticeSyncBaseline
        let binding: PracticeSyncBinding
        let store: PracticeStore
        let peer: PracticeStore

        init(includesStandingSlot: Bool = false) throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            let client = try seed.addClient(name: "Avery Example")
            self.client = client
            if includesStandingSlot {
                let time = try AppointmentTime(civilDate: date, minuteOfDay: 660, zone: .gmt, duration: 60)
                _ = try seed.addStandingSlot(clientID: client.id, startingAt: time)
            }
            let capture = try seed.captureInitialSyncSource()
            baseline = capture.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development, userRecordName: "FakeLedgerOwner")
            binding = PracticeSyncBinding(account: account, practiceID: capture.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: capture.baseline))
            store = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            peer = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            for copy in [store, peer] {
                try copy.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            }
        }

        func purchase(id: UUID = UUID(), clientID: UUID? = nil) throws -> UUID {
            try store.recordPurchase(.init(date: date, sessions: 4, amount: 32_000), clientID: clientID ?? client.id, id: id)
        }

        func preview(_ id: UUID) throws -> PracticeSyncStoredOperation {
            try #require(try store.previewPendingLedgerSyncOperations(for: binding).first { $0.operation.id == id })
        }

        func pendingIDs() throws -> Set<UUID> {
            try Set(store.pendingLedgerSyncOperations(for: binding).map(\.operation.id))
        }

        func changed(_ record: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
            let operation = PracticeSyncOperation(id: record.operation.id, recordType: record.operation.recordType,
                                                  payloadJSON: record.operation.payloadJSON + "\n")
            return .init(operation: operation, address: record.address, isBaseline: false)
        }

        private static func now() -> Date { Date(timeIntervalSince1970: 1_796_300_000) }
    }
}
