import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeObsoletePendingInventoryTests {
    @Test func aReplacementWithTheSameIDAndDifferentBytesPreservesTheOriginal() throws {
        let fixture = try Fixture()
        let booking = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: fixture.booking)
        let profile = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: fixture.profile)
        let wrongBooking = PracticeSyncOperation(id: booking.operation.id, recordType: booking.operation.recordType,
                                                 payloadJSON: booking.operation.payloadJSON + "\n")
        let wrongLedger = Inventory.LedgerRow(id: fixture.ledger.id, clientID: fixture.ledger.clientID,
                                               createdAt: fixture.ledger.createdAt, payload: fixture.ledger.payload + Data([0x0A]))
        try fixture.store.db.write { db in
            // Sender filters cannot hide the original pending envelope from capture.
            try db.execute(sql: "UPDATE practice_sync_received SET quarantined = 1 WHERE op_id = ?", arguments: [booking.operation.id])
            for _ in 1...2 {
                try Inventory.capture(from: fixture.source, replacingWith: fixture.next,
                                      replacementOperations: [wrongBooking, profile.operation], replacementLedgerRows: [wrongLedger], in: db)
            }
        }

        #expect(try fixture.items().count == 2)
        #expect(try fixture.items().contains(.init(id: booking.operation.id, record: .bookingEnvelope(fixture.booking))))
        #expect(try fixture.items().contains(.init(id: fixture.ledger.id, record: .ledgerRow(fixture.ledger))))
        #expect(try fixture.store.pendingProfileSyncOperations(for: fixture.source) == [profile])
        #expect(try fixture.store.pendingBookingSyncOperations(for: fixture.source).isEmpty)
    }

    @Test func onlyExactEnvelopesAndLedgerRowsInTheReplacementCanBeOmitted() throws {
        let fixture = try Fixture()
        let booking = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: fixture.booking)
        let profile = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: fixture.profile)
        try fixture.store.db.write { db in
            try Inventory.capture(from: fixture.source, replacingWith: fixture.next,
                                  replacementOperations: [booking.operation, profile.operation],
                                  replacementLedgerRows: [fixture.ledger], in: db)
        }
        #expect(try fixture.items().isEmpty)
        #expect(try fixture.store.pendingBookingSyncOperations(for: fixture.source) == [booking])
    }

    @Test func inventoryRemainsPrivateToTheSelectedAccountPracticeAndExactSource() throws {
        let fixture = try Fixture()
        try fixture.capture()
        let original = try fixture.items()
        #expect(original.count == 3)

        let anotherAccount = PracticeSyncAccount(containerIdentifier: fixture.source.account.containerIdentifier,
                                                 environment: .development, userRecordName: "AnotherFakeAccount")
        let foreign = PracticeSyncBinding(account: anotherAccount, practiceID: fixture.source.practiceID, generation: fixture.next.generation)
        #expect(throws: PracticeSyncError.wrongAccount) {
            try fixture.store.db.read { try Inventory.items(from: fixture.source, accessedFrom: foreign, in: $0) }
        }
        #expect(throws: PracticeSyncError.wrongAccount) {
            try fixture.store.db.write { try Inventory.capture(from: fixture.source, replacingWith: foreign, in: $0) }
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.store.db.read { try Inventory.items(from: fixture.source, accessedFrom: fixture.next, in: $0) }
        }

        // Simulate a later accepted generation so the inventory is exercised
        // through the original scope after the selected binding changes.
        try fixture.store.db.write { db in
            let state = PracticeSyncInitializationState(acceptedBinding: fixture.next)
            try db.execute(sql: "UPDATE practice_sync_state SET state = ? WHERE id = 1", arguments: [try JSONEncoder().encode(state)])
        }
        #expect(try fixture.store.db.read { try Inventory.items(from: fixture.source, accessedFrom: fixture.next, in: $0) } == original)
        #expect(throws: PracticeSyncError.headChanged) { try fixture.items() }
        let wrongPractice = PracticeSyncBinding(account: fixture.source.account, practiceID: UUID(), generation: fixture.source.generation)
        #expect(throws: PracticeSyncError.wrongPractice) {
            try fixture.store.db.read { try Inventory.items(from: wrongPractice, accessedFrom: fixture.next, in: $0) }
        }
        let differentZone = PracticeSyncGeneration(number: 1, zone: PracticeSyncZoneID(ownerName: anotherAccount.userRecordName),
                                                   baseline: fixture.baseline)
        let differentSource = PracticeSyncBinding(account: fixture.source.account, practiceID: fixture.source.practiceID, generation: differentZone)
        #expect(try fixture.store.db.read { try Inventory.items(from: differentSource, accessedFrom: fixture.next, in: $0) }.isEmpty)
    }

    @Test func abortingTheOuterTransactionRestoresLivePendingAndRollsBackCapture() throws {
        enum Interrupted: Error { case beforeReplacement }
        let fixture = try Fixture()
        #expect(throws: Interrupted.beforeReplacement) {
            try fixture.store.db.write { db in
                try Inventory.capture(from: fixture.source, replacingWith: fixture.next, in: db)
                try db.execute(sql: "DELETE FROM ledger_outbox")
                #expect(try Inventory.items(from: fixture.source, accessedFrom: fixture.source, in: db).count == 3)
                throw Interrupted.beforeReplacement
            }
        }
        #expect(try fixture.items().isEmpty)
        #expect(try fixture.store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_outbox") } == 1)
        try fixture.capture()
        #expect(try fixture.items().count == 3)
    }

    private typealias Inventory = PracticeObsoletePendingInventory

    private struct Fixture {
        let store: PracticeStore
        let source: PracticeSyncBinding
        let next: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let booking: Data
        let profile: Data
        let ledger: Inventory.LedgerRow

        init() throws {
            let date = "2026-11-25"
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            let client = try seed.addClient(name: "Avery Example")
            let initial = try seed.captureInitialSyncSource()
            baseline = initial.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeQuarantineAccount")
            let old = PracticeSyncGeneration(number: 1, zone: PracticeSyncZoneID(ownerName: account.userRecordName), baseline: baseline)
            let new = PracticeSyncGeneration(number: 2, zone: PracticeSyncZoneID(ownerName: account.userRecordName), baseline: baseline)
            let source = PracticeSyncBinding(account: account, practiceID: initial.practiceID, generation: old)
            self.source = source
            next = PracticeSyncBinding(account: account, practiceID: initial.practiceID, generation: new)
            let operations = baseline.operations.map {
                PracticeSyncStoredOperation(operation: $0, address: source.address(for: $0.id), isBaseline: true)
            }
            let store = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            try store.importInitialSyncBaseline(.init(manifest: .init(binding: source), operations: operations), for: source)
            _ = try store.book(clientID: client.id, at: AppointmentTime(civilDate: date, minuteOfDay: 600, zone: .gmt, duration: 60))
            _ = try store.addClient(name: "Rowan Example")
            let receipt = try store.recordPurchase(.init(date: date, sessions: 4, amount: 32_000), clientID: client.id)
            self.store = store
            booking = try store.db.read { db in
                try #require(try Data.fetchOne(db, sql: "SELECT envelope FROM practice_sync_booking_outbox"))
            }
            profile = try store.db.read { db in
                try #require(try Data.fetchOne(db, sql: "SELECT envelope FROM practice_sync_profile_outbox"))
            }
            ledger = try store.db.write { db in
                let row = try #require(try Row.fetchOne(db, sql: "SELECT created_at, payload FROM ledger_op WHERE id = ?", arguments: [receipt]))
                let original: Data = row["payload"]
                let exact = Data(original.dropLast()) + Data(",\"optional\":1234567.1234567}".utf8)
                try db.execute(sql: "UPDATE ledger_op SET payload = ? WHERE id = ?", arguments: [exact, receipt])
                return Inventory.LedgerRow(id: receipt, clientID: client.id, createdAt: row["created_at"], payload: exact)
            }
        }

        private static func now() -> Date { Date(timeIntervalSince1970: 1_796_300_000) }

        func capture() throws {
            try store.db.write { try Inventory.capture(from: source, replacingWith: next, in: $0) }
        }

        func items() throws -> [Inventory.Item] {
            try store.db.read { try Inventory.items(from: source, accessedFrom: source, in: $0) }
        }
    }
}
