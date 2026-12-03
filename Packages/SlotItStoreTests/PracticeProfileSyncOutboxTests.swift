import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeProfileSyncOutboxTests {
    @Test func profileAndItsExactIntentRollBackTogetherAndSurviveReopen() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = fixture.store
        try store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_profile_enrollment BEFORE INSERT ON practice_sync_profile_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try fixture.rename(to: "Taylor Changed", in: store) }
        #expect(try store.clientProfile(id: fixture.clientID).revisionID == fixture.root.revisionID)
        #expect(try profileIntentIDs(in: store).isEmpty)
        #expect(try store.pendingProfileSyncOperations(for: fixture.binding).isEmpty)
        try store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_profile_enrollment") }

        let saved = try fixture.rename(to: "Taylor Changed", in: store)
        let envelope = try #require(store.pendingProfileSyncOperations(for: fixture.binding).first)
        let wire = try PracticeProfileSyncWire.projectedRevision(envelope, zone: .gmt).wire
        #expect(wire.name == "Taylor Changed")
        #expect(envelope.address == fixture.binding.address(for: saved.revisionID))
        #expect(try profileIntentIDs(in: store) == [saved.revisionID])

        let reopened = try PracticeStore(url: fixture.url)
        #expect(try reopened.pendingProfileSyncOperations(for: fixture.binding) == [envelope])
        #expect(try variants(for: saved.revisionID, in: reopened) == [envelope])
    }

    @Test func staleOrWrongOwnerReceiptsPreserveBothRowsAndExactRetryIsIdempotent() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = fixture.store
        let first = try fixture.rename(to: "Taylor First", in: store)
        let second = try fixture.rename(to: "Taylor Second", in: store)
        let pending = try store.pendingProfileSyncOperations(for: fixture.binding)
        #expect(pending.map(\.operation.id) == [first.revisionID, second.revisionID])

        let other = PracticeSyncAccount(containerIdentifier: fixture.binding.account.containerIdentifier,
                                        environment: .development, userRecordName: "OtherFakeOwner")
        let wrongOwner = PracticeSyncBinding(account: other, practiceID: fixture.binding.practiceID, generation: fixture.binding.generation)
        #expect(throws: PracticeSyncError.wrongAccount) { try store.pendingProfileSyncOperations(for: wrongOwner) }
        #expect(throws: PracticeSyncError.headChanged) {
            try store.acknowledgeProfileSyncOperations([wrongOwner.address(for: first.revisionID)], for: fixture.binding)
        }
        let generation = PracticeSyncGeneration(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName),
                                                baseline: try PracticeSyncBaseline(operations: []))
        let obsolete = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID, generation: generation)
        #expect(throws: PracticeSyncError.headChanged) { try store.pendingProfileSyncOperations(for: obsolete) }
        #expect(throws: PracticeSyncError.headChanged) {
            try store.acknowledgeProfileSyncOperations([fixture.binding.address(for: first.revisionID),
                                                        obsolete.address(for: second.revisionID)], for: fixture.binding)
        }
        #expect(try store.pendingProfileSyncOperations(for: fixture.binding) == pending)

        let receipt = fixture.binding.address(for: first.revisionID)
        try store.acknowledgeProfileSyncOperations([receipt, receipt], for: fixture.binding)
        #expect(try store.pendingProfileSyncOperations(for: fixture.binding) == Array(pending.dropFirst()))
        #expect(try profileIntentIDs(in: store) == [second.revisionID])
        #expect(try variants(for: first.revisionID, in: store) == Array(pending.prefix(1)))
        #expect(try store.clientProfile(id: fixture.clientID).revisionID == second.revisionID)
    }

    @Test func exactEchoAndDivergentReceiptKeepTheOriginalEnvelopeAndHoldDescendants() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let store = fixture.store
        let first = try fixture.rename(to: "Taylor First", in: store)
        let second = try fixture.rename(to: "Taylor Second", in: store)
        let pending = try store.pendingProfileSyncOperations(for: fixture.binding)
        let sent = try #require(pending.first)
        try store.applyReceivedProfileSyncOperations([sent, sent], for: fixture.binding)
        #expect(try variants(for: sent.operation.id, in: store) == [sent])
        #expect(try store.pendingProfileSyncOperations(for: fixture.binding) == pending)

        let changed = PracticeSyncOperation(id: sent.operation.id, recordType: sent.operation.recordType,
                                            payloadJSON: String(sent.operation.payloadJSON.dropLast()) + #", "futureOptional": 1.00000000000001}"#)
        let divergent = PracticeSyncStoredOperation(operation: changed, address: sent.address, isBaseline: false)
        try store.quarantineProfileSyncCollision(local: sent, remote: divergent, for: fixture.binding)
        try store.acknowledgeProfileSyncOperations(pending.map(\.address), for: fixture.binding)
        #expect(try store.pendingProfileSyncOperations(for: fixture.binding).isEmpty)
        #expect(try profileIntentIDs(in: store) == [first.revisionID, second.revisionID])
        let values = try variants(for: sent.operation.id, in: store)
        #expect(values.count == 2 && values.contains(sent) && values.contains(divergent))
        #expect(try store.profileSyncCollisionClientIDs(for: fixture.binding) == [fixture.clientID])
    }

    @Test func upgradingAndPortableRestoreKeepUnenrolledWorkLocal() throws {
        let fixture = try Fixture()
        defer { try? FileManager.default.removeItem(at: fixture.directory) }
        let legacyID = UUID()
        try fixture.store.db.write { db in
            try db.execute(sql: "DROP TABLE practice_sync_profile_outbox")
            try db.execute(sql: "DELETE FROM grdb_migrations WHERE identifier = ?", arguments: [PracticeProfileSyncOutbox.migration])
            try db.execute(sql: """
                INSERT INTO client_profile_op (id, client_id, predecessor_id, name, active_from, inactive_from, details)
                SELECT ?, client_id, id, 'Taylor Earlier', active_from, inactive_from, details FROM client_profile_op WHERE id = ?
                """, arguments: [legacyID, fixture.root.revisionID])
            try db.execute(sql: "INSERT INTO practice_data_outbox (client_op_id) VALUES (?)", arguments: [legacyID])
        }

        let upgraded = try PracticeStore(url: fixture.url)
        #expect(try upgraded.clientProfile(id: fixture.clientID).revisionID == legacyID)
        #expect(try upgraded.previewPendingProfileSyncOperations(for: fixture.binding).map(\.operation.id) == [legacyID])
        #expect(try upgraded.pendingProfileSyncOperations(for: fixture.binding).isEmpty)
        try upgraded.acknowledgeProfileSyncOperations([fixture.binding.address(for: legacyID)], for: fixture.binding)
        #expect(try profileIntentIDs(in: upgraded) == [legacyID])
        let newer = try fixture.rename(to: "Taylor Current", in: upgraded)
        #expect(try enrolledIDs(in: upgraded) == [newer.revisionID])
        #expect(try upgraded.pendingProfileSyncOperations(for: fixture.binding).isEmpty)

        let backup = fixture.directory.appending(path: "practice.json")
        _ = try upgraded.exportBackup(to: backup)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        try restored.restoreBackup(restored.previewRestore(from: backup))
        #expect(try profileIntentIDs(in: restored) == [legacyID, newer.revisionID])
        #expect(try enrolledIDs(in: restored).isEmpty)
        #expect(try variants(for: newer.revisionID, in: restored).isEmpty)
        #expect(try restored.syncInitializationStore.initializationState(for: fixture.binding.account).acceptedBinding == nil)
    }

    private func profileIntentIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in
            try Set(UUID.fetchAll(db, sql: "SELECT client_op_id FROM practice_data_outbox WHERE client_op_id IS NOT NULL"))
        }
    }

    private func enrolledIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { try Set(UUID.fetchAll($0, sql: "SELECT op_id FROM practice_sync_profile_outbox")) }
    }

    private func variants(for id: UUID, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeBookingSync.variants(for: id, in: $0) }
    }

    private struct Fixture {
        let directory: URL
        let url: URL
        let store: PracticeStore
        let root: ClientProfile
        let binding: PracticeSyncBinding

        var clientID: UUID { root.client.id }

        init() throws {
            let source = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
            root = try source.addClientProfile(name: "Taylor Example")
            let baseline = try source.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeOwner")
            let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline.baseline)
            let binding = PracticeSyncBinding(account: account, practiceID: baseline.practiceID, generation: generation)
            self.binding = binding
            let entries = baseline.baseline.operations.map {
                PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
            }
            directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            url = directory.appending(path: "practice.sqlite")
            store = try PracticeStore(url: url, initialTimeZone: .gmt)
            try store.importInitialSyncBaseline(PracticeSyncZoneContents(manifest: .init(binding: binding), operations: entries),
                                              for: binding)
        }

        func rename(to name: String, in store: PracticeStore) throws -> ClientProfile {
            let current = try store.clientProfile(id: clientID)
            return try store.updateClientProfile(clientID: clientID, expectedRevisionID: current.revisionID, name: name, details: current.details)
        }
    }
}
