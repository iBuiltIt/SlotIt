import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeScopedRecurringPlanRootEvidenceTests {
    @Test func exactScopedPlanAndRoutingVariantSurvivePortableRestoreAndVerifiedBaseline() throws {
        let fixture = try Fixture()
        try fixture.installEvidence()
        let archive = try fixture.store.prepareBackupExport()
        let document = try fixture.document(for: archive)
        #expect(document["appSchemaVersion"] as? Int == 4)
        let content = try #require(document["content"] as? [String: Any])
        let tables = try #require(content["tables"] as? [String: Any])
        #expect(tables["practice_sync_state"] == nil)
        #expect(tables["practice_sync_received"] == nil)
        let file = fixture.directory.url.appending(path: "ScopedPlan.json")
        try archive.data.write(to: file)

        let portable = try fixture.emptyStore()
        try portable.restoreBackup(portable.previewRestore(from: file))
        #expect(try fixture.stored(in: portable) == fixture.operation)
        #expect(try portable.scheduledDropInPlans(for: fixture.slot.id).map(\.id) == [fixture.operation.id])

        let captured = try fixture.store.captureInitialSyncSource()
        let scoped = try #require(captured.baseline.operations.first { $0.id == fixture.operation.id })
        #expect(scoped.recordType == PracticeScopedRecurringPlanRootEvidence.baselineRecordType)
        let synchronized = try fixture.emptyStore()
        let accepted = try fixture.importBaseline(captured.baseline, in: synchronized)
        #expect(try fixture.stored(in: synchronized) == fixture.operation)
        let installed = try synchronized.captureInitialSyncSource()
        #expect(installed.baseline.operations.first { $0.id == scoped.id } == scoped)
        #expect(try synchronized.db.read {
            try PracticeRecurringBaselineMembership.read(for: accepted, in: $0)?.contains(scoped.id, as: .plan) != true
        })
        #expect(try synchronized.pendingPracticeSyncOperations(for: accepted, includesClientProfiles: true,
                                                                 includesRecurringStopChoices: true).isEmpty)
    }

    @Test func v1WithoutEvidenceUsesThePreviousPortableAndVerifiedBaselineFormats() throws {
        let fixture = try Fixture()
        try fixture.store.db.write { db in try fixture.plan.insert(id: fixture.operation.id, in: db) }
        let archive = try fixture.store.prepareBackupExport()
        let document = try fixture.document(for: archive)
        #expect(document["appSchemaVersion"] as? Int == 1)
        let content = try #require(document["content"] as? [String: Any])
        let tables = try #require(content["tables"] as? [String: Any])
        #expect(tables[PracticeScopedRecurringPlanRootEvidence.table] == nil)
        let file = fixture.directory.url.appending(path: "OriginalPlan.json")
        try archive.data.write(to: file)
        let empty = try fixture.emptyStore()
        try empty.restoreBackup(empty.previewRestore(from: file))
        #expect(try fixture.stored(in: empty) == nil)
        #expect(try empty.scheduledDropInPlans(for: fixture.slot.id).map(\.id) == [fixture.operation.id])
        let baseline = try fixture.store.captureInitialSyncSource().baseline
        #expect(baseline.operations.first { $0.id == fixture.operation.id }?.recordType == PracticeRecurringBaselineMembership.Kind.plan.rawValue)
    }

    enum Mutation: CaseIterable, Sendable { case missingEvidence, v1Marker, wrongBody, wrongWireType }

    @Test(arguments: Mutation.allCases)
    func evenAValidManifestCannotInstallMissingOrMismatchedScopedEvidence(mutation: Mutation) throws {
        let fixture = try Fixture()
        try fixture.installEvidence()
        let original = try fixture.store.captureInitialSyncSource().baseline
        let changed = try PracticeSyncBaseline(operations: original.operations.map { record in
            guard record.id == fixture.operation.id else { return record }
            var payload = try #require(try JSONSerialization.jsonObject(with: Data(record.payloadJSON.utf8)) as? [String: Any])
            var relations = try #require(payload["relations"] as? [String: [[String: Any]]])
            let table = PracticeScopedRecurringPlanRootEvidence.table
            var rows = try #require(relations[table])
            var type = record.recordType
            switch mutation {
            case .missingEvidence:
                relations.removeValue(forKey: table)
            case .v1Marker:
                type = PracticeRecurringBaselineMembership.Kind.plan.rawValue
            case .wrongBody:
                rows[0]["payload_json"] = try fixture.wirePayload(visitCount: 5)
                relations[table] = rows
            case .wrongWireType:
                rows[0]["record_type"] = PracticeRecurringAttendeeWire.planType
                relations[table] = rows
            }
            payload["relations"] = relations
            let bytes = try JSONSerialization.data(withJSONObject: payload, options: .sortedKeys)
            return PracticeSyncOperation(id: record.id, recordType: type, payloadJSON: String(decoding: bytes, as: UTF8.self))
        })
        let empty = try fixture.emptyStore()
        let before = try empty.captureInitialSyncSource()
        #expect(throws: PracticeSyncImportError.unsupportedPayload) { try fixture.importBaseline(changed, in: empty) }
        #expect(try empty.captureInitialSyncSource().baseline == before.baseline)
        #expect(try empty.syncInitializationStore.initializationState(for: fixture.account).acceptedBinding == nil)
    }

    @Test func evidenceIsIdempotentOnlyForTheSameExactBytes() throws {
        let fixture = try Fixture()
        try fixture.installEvidence()
        try fixture.store.db.write {
            try PracticeScopedRecurringPlanRootEvidence.retain(fixture.operation, zone: .gmt, in: $0)
        }
        let alias = PracticeSyncOperation(id: fixture.operation.id, recordType: fixture.operation.recordType,
                                          payloadJSON: try fixture.wirePayload(opaque: "1.0000000000000000002"))
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.store.db.write { try PracticeScopedRecurringPlanRootEvidence.retain(alias, zone: .gmt, in: $0) }
        }
        #expect(try fixture.stored(in: fixture.store) == fixture.operation)
    }

    private struct Fixture {
        let store: PracticeStore
        let directory: Directory
        let owner: ClientProfile
        let slot: StandingSlot
        let plan: PracticeRecurringAttendeeWire.Plan
        let digest: String
        let operation: PracticeSyncOperation
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                          userRecordName: "FakeScopedEvidence")

        init() throws {
            directory = try Directory()
            store = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            owner = try store.addClientProfile(name: "Taylor Example")
            let first = try AppointmentTime(civilDate: "2026-11-26", minuteOfDay: 540, zone: .gmt, duration: 60)
            let series = try store.addStandingSlot(clientID: owner.client.id, startingAt: first)
            slot = series
            plan = Self.plan(seriesID: series.id, hostID: owner.client.id, visitCount: 2)
            let baseline = try store.captureInitialSyncSource().baseline
            let ids = [series.id, owner.revisionID]
            digest = try PracticeSyncBaseline(operations: baseline.operations.filter { ids.contains($0.id) }).digest
            let payload = try Self.encode(plan, ownerRootID: owner.revisionID, digest: digest, opaque: "1.0000000000000000001")
            operation = PracticeSyncOperation(id: UUID(), recordType: PracticeRecurringScopedPlanRootWire.recordType, payloadJSON: payload)
        }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_796_126_400) }

        static func plan(seriesID: UUID, hostID: UUID, visitCount: Int) -> PracticeRecurringAttendeeWire.Plan {
            .init(seriesID: seriesID, groupID: nil, soloHostID: hostID, clientID: nil, startDate: "2026-12-03",
                  visitCount: visitCount, endDate: nil, usesOwnSessions: false)
        }

        static func encode(_ plan: PracticeRecurringAttendeeWire.Plan, ownerRootID: UUID, digest: String, opaque: String) throws -> String {
            struct Body: Encodable {
                let plan: PracticeRecurringAttendeeWire.Plan
                let ownerRootID: UUID
                let scopeDigest: String
            }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let canonical = String(decoding: try encoder.encode(Body(plan: plan, ownerRootID: ownerRootID, scopeDigest: digest)), as: UTF8.self)
            return String(canonical.dropLast()) + #", "futureOptional": "# + opaque + "}"
        }

        func wirePayload(visitCount: Int = 2, opaque: String = "1.0000000000000000001") throws -> String {
            try Self.encode(Self.plan(seriesID: slot.id, hostID: owner.client.id, visitCount: visitCount), ownerRootID: owner.revisionID,
                            digest: digest, opaque: opaque)
        }

        func installEvidence() throws {
            try store.db.write { db in
                try plan.insert(id: operation.id, in: db)
                try PracticeScopedRecurringPlanRootEvidence.retain(operation, zone: .gmt, in: db)
            }
        }

        func emptyStore() throws -> PracticeStore {
            try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        }

        func stored(in store: PracticeStore) throws -> PracticeSyncOperation? {
            try store.db.read { try PracticeScopedRecurringPlanRootEvidence.stored(operation.id, in: $0) }
        }

        @discardableResult
        func importBaseline(_ baseline: PracticeSyncBaseline, in store: PracticeStore) throws -> PracticeSyncBinding {
            let source = try self.store.captureInitialSyncSource()
            let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            let contents = PracticeSyncZoneContents(manifest: .init(binding: binding), operations: baseline.operations.map {
                .init(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
            })
            try store.importInitialSyncBaseline(contents, for: binding)
            return binding
        }

        func document(for archive: PracticeBackupExport) throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: archive.data) as? [String: Any])
        }
    }

    private final class Directory {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }
    }
}
