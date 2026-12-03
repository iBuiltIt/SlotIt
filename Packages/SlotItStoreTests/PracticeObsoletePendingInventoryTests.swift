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

        #expect(try fixture.items().count == 4)
        #expect(try fixture.items().contains(.init(id: booking.operation.id, record: .bookingEnvelope(fixture.booking))))
        #expect(try fixture.items().contains(.init(id: booking.operation.id, record: .receivedEnvelope(fixture.booking, quarantined: true))))
        #expect(try fixture.items().contains(.init(id: fixture.ledger.id, record: .ledgerRow(fixture.ledger))))
        #expect(try fixture.items().contains(.init(id: fixture.ledger.id,
            record: .enrolledEnvelope(table: PracticeLedgerSyncOutbox.table, bytes: fixture.ledgerEnvelope))))
        #expect(try fixture.store.pendingProfileSyncOperations(for: fixture.source) == [profile])
        #expect(try fixture.store.pendingBookingSyncOperations(for: fixture.source).isEmpty)
    }

    @Test func onlyExactEnvelopesAndLedgerRowsInTheReplacementCanBeOmitted() throws {
        let fixture = try Fixture()
        let booking = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: fixture.booking)
        let profile = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: fixture.profile)
        let ledger = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: fixture.ledgerEnvelope)
        try fixture.store.db.write { db in
            try Inventory.capture(from: fixture.source, replacingWith: fixture.next,
                                  replacementOperations: [booking.operation, profile.operation, ledger.operation],
                                  replacementLedgerRows: [fixture.ledger], in: db)
        }
        #expect(try fixture.items().isEmpty)
        #expect(try fixture.store.pendingBookingSyncOperations(for: fixture.source) == [booking])
    }

    @Test func inventoryRemainsPrivateToTheSelectedAccountPracticeAndExactSource() throws {
        let fixture = try Fixture()
        try fixture.capture()
        let original = try fixture.items()
        #expect(original.count == 4)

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
                #expect(try Inventory.items(from: fixture.source, accessedFrom: fixture.source, in: db).count == 4)
                throw Interrupted.beforeReplacement
            }
        }
        #expect(try fixture.items().isEmpty)
        #expect(try fixture.store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_outbox") } == 1)
        try fixture.capture()
        #expect(try fixture.items().count == 4)
    }

    @Test func unenrolledIntentsKeepRawOperationRowsAndTheirRelations() throws {
        let fixture = try Fixture()
        let booking = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: fixture.booking)
        let profile = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: fixture.profile)
        let date = try AppointmentTime(civilDate: "2026-11-26", minuteOfDay: 660, zone: .gmt, duration: 60)
        _ = try fixture.store.move(appointmentID: fixture.visit.id, to: date)
        let pendingBookings = try fixture.store.pendingBookingSyncOperations(for: fixture.source)
        let moveID = try #require(pendingBookings.first { $0.operation.id != booking.operation.id }?.operation.id)

        let plan = SessionPricing.Plan(name: "Example")
        _ = try fixture.store.saveSessionPricing(.init(durations: [60], maximumPeople: 2, plans: [plan]), expectedRevisionID: nil)
        let clients = try fixture.store.clients()
        let group = try fixture.store.createClientGroup(memberIDs: clients.map(\.id), defaults: .init(duration: 60))
        let note = "  Decomposed e\u{301}\nSecond line  "
        try fixture.store.saveSessionNote(note, for: fixture.visit.id, expectedRevisionID: nil)

        let oldDetails = Data(#"{"references":[],"opaque":{"precision":1234567890123456789.987654321}}"#.utf8)
        try fixture.store.db.write { db in
            // Model older outboxes that were never enrolled, without changing their local intents.
            try db.execute(sql: "DELETE FROM practice_sync_booking_outbox WHERE op_id = ?", arguments: [moveID])
            try db.execute(sql: "DELETE FROM practice_sync_profile_outbox WHERE op_id = ?", arguments: [profile.operation.id])
            try db.execute(sql: "DELETE FROM practice_sync_received WHERE op_id IN (?, ?)", arguments: [moveID, profile.operation.id])
            try db.execute(sql: "UPDATE client_profile_op SET details = ? WHERE id = ?", arguments: [oldDetails, profile.operation.id])
        }
        try fixture.capture()
        let archive = try fixture.items()
        let operations = archive.compactMap { item -> (id: UUID, raw: PracticeObsoleteRawPendingRows.Pending)? in
            guard case .localPending(let raw) = item.record else { return nil }
            return (item.id, raw)
        }
        let moved = try #require(operations.first { $0.id == moveID }?.raw)
        #expect(moved.intent.table == "appointment_outbox")
        #expect(moved.operation.columns["minute_of_day"] == .integer(660))
        #expect(moved.relations.map(\.table) == ["appointment_parent"])

        let rawProfile = try #require(operations.first { $0.id == profile.operation.id }?.raw)
        #expect(rawProfile.intent.table == "practice_data_outbox")
        #expect(rawProfile.intent.columns["hours_op_id"] == .null)
        #expect(rawProfile.operation.columns["details"] == .blob(oldDetails))
        #expect(rawProfile.relations.map(\.table) == ["client_revision"])

        let rawGroup = try #require(operations.first { $0.id == group.revisionID }?.raw)
        #expect(rawGroup.intent.table == "client_group_outbox")
        #expect(rawGroup.relations.filter { $0.table == "client_group_revision_member" }.count == 2)
        #expect(rawGroup.relations.contains { $0.table == "client_group" })

        let rawNote = try #require(operations.first { $0.raw.intent.table == "session_note_outbox" }?.raw)
        #expect(rawNote.operation.columns["body"] == .text(Data(note.utf8)))
        #expect(try fixture.store.pendingBookingSyncOperations(for: fixture.source) == [booking])
    }

    @Test func acceptedSameIDWorkCannotEraseOldReceiptCollisionVariants() throws {
        let fixture = try Fixture()
        let local = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: fixture.booking)
        let old = local.operation
        let divergent = PracticeSyncOperation(id: old.id, recordType: old.recordType, payloadJSON: old.payloadJSON + "\n")
        let remote = PracticeSyncStoredOperation(operation: divergent, address: local.address, isBaseline: false)
        try fixture.store.db.write { db in
            try PracticeBookingSync.quarantine(local, and: remote, for: fixture.source, in: db)
            try Inventory.capture(from: fixture.source, replacingWith: fixture.next, replacementOperations: [old], in: db)
        }
        let originalRows = try fixture.store.db.read { db in
            try Data.fetchAll(db, sql: "SELECT envelope FROM practice_sync_received WHERE op_id = ?", arguments: [old.id])
        }
        let variants = try fixture.items().filter { $0.id == old.id }
        #expect(variants.count == 2)
        for envelope in originalRows {
            #expect(variants.contains(.init(id: old.id, record: .receivedEnvelope(envelope, quarantined: true))))
        }
    }

    @Test func exactAdditionalEnvelopeAndUnresolvedReceivedBytesSurviveCapture() throws {
        let fixture = try Fixture()
        let enrollmentID = UUID()
        let stagedID = UUID()
        func bytes(for id: UUID) throws -> Data {
            let operation = PracticeSyncOperation(id: id, recordType: "fake-operation-v1", payloadJSON: "{\"amount\":1234567890123456789.12}")
            let entry = PracticeSyncStoredOperation(operation: operation, address: fixture.source.address(for: id), isBaseline: false)
            return Data(try JSONEncoder().encode(entry).dropLast()) + Data(",\"unknownField\":true}".utf8)
        }
        let enrolled = try bytes(for: enrollmentID)
        let staged = try bytes(for: stagedID)
        try fixture.store.db.write { db in
            try db.execute(sql: "CREATE TABLE practice_sync_fake_outbox (op_id TEXT PRIMARY KEY, envelope BLOB NOT NULL)")
            try db.execute(sql: "INSERT INTO practice_sync_fake_outbox VALUES (?, ?)", arguments: [enrollmentID, enrolled])
            try db.execute(sql: "INSERT INTO practice_sync_received VALUES (?, ?, 0)", arguments: [stagedID, staged])
            try Inventory.capture(from: fixture.source, replacingWith: fixture.next, in: db)
        }
        let archive = try fixture.items()
        #expect(archive.contains(.init(id: enrollmentID, record: .enrolledEnvelope(table: "practice_sync_fake_outbox", bytes: enrolled))))
        #expect(archive.contains(.init(id: stagedID, record: .receivedEnvelope(staged, quarantined: false))))
    }

    private typealias Inventory = PracticeObsoletePendingInventory

    private struct Fixture {
        let store: PracticeStore
        let source: PracticeSyncBinding
        let next: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let booking: Data
        let profile: Data
        let ledgerEnvelope: Data
        let ledger: Inventory.LedgerRow
        let visit: Appointment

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
            visit = try store.book(clientID: client.id, at: AppointmentTime(civilDate: date, minuteOfDay: 600, zone: .gmt, duration: 60))
            _ = try store.addClient(name: "Rowan Example")
            let receipt = try store.recordPurchase(.init(date: date, sessions: 4, amount: 32_000), clientID: client.id)
            self.store = store
            booking = try store.db.read { db in
                try #require(try Data.fetchOne(db, sql: "SELECT envelope FROM practice_sync_booking_outbox"))
            }
            profile = try store.db.read { db in
                try #require(try Data.fetchOne(db, sql: "SELECT envelope FROM practice_sync_profile_outbox"))
            }
            ledgerEnvelope = try store.db.read { db in
                try #require(try Data.fetchOne(db, sql: "SELECT envelope FROM \(PracticeLedgerSyncOutbox.table) WHERE op_id = ?", arguments: [receipt]))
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
