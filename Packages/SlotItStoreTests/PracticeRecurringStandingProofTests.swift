import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeRecurringStandingProofTests {
    @Test func firstDownloadIndexesTheExactOriginalBytesWithNoPlansAndPortableRestoreConveysNoProof() async throws {
        let fixture = try Fixture()
        let directory = try Directory()
        let url = directory.url.appending(path: "Downloaded.sqlite")
        let exact = try fixture.changedBaseline(rawValue: "1.0000000000000000001")
        let accepted = fixture.binding(number: 1, baseline: exact)
        let download = try await fixture.verifiedDownload(baseline: exact, for: accepted)
        let store = try PracticeStore(url: url, initialTimeZone: .gmt, now: Fixture.clock)
        try store.importInitialSyncDownload(download)
        let reopened = try PracticeStore(url: url, now: Fixture.clock)
        let indexed = try #require(try fixture.proof(in: reopened, for: accepted))
        #expect(indexed == (try fixture.expectedProof(in: exact)))
        #expect(indexed.digest != (try fixture.expectedProof(in: reopened.captureInitialSyncSource().baseline)).digest)
        #expect(exact.operations.allSatisfy { $0.recordType != "scheduled-drop-in-v1" })

        let portable = directory.url.appending(path: "Portable.json")
        _ = try reopened.exportBackup(to: portable)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try restored.restoreBackup(restored.previewRestore(from: portable))
        #expect(try restored.standingSlots().map(\.id) == [fixture.slot.id])
        #expect(try fixture.proof(in: restored, for: accepted) == nil)
        #expect(try restored.syncInitializationStore.initializationState(for: accepted.account).acceptedBinding == nil)
        #expect(throws: PracticeSyncError.headChanged) {
            try restored.refreshRecurringBaselineMembership(from: download)
        }
    }

    @Test func firstDownloadRollsBackTheStandingProofWhenItsTailIsRejected() async throws {
        let fixture = try Fixture()
        let accepted = fixture.binding(number: 1, baseline: fixture.baseline)
        let invalid = fixture.unsupported(for: accepted)
        let download = try await fixture.verifiedDownload(baseline: fixture.baseline, for: accepted, tail: [invalid])
        let store = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        #expect(throws: PracticeSyncImportError.unsupportedStream(invalid.operation.recordType)) {
            try store.importInitialSyncDownload(download)
        }
        #expect(try fixture.proof(in: store, for: accepted) == nil)
        #expect(try store.standingSlots().isEmpty)
        #expect(try store.syncInitializationStore.initializationState(for: accepted.account).acceptedBinding == nil)
    }

    @Test func upgradedStoreRefreshKeepsItsExactReplayHoldAndRejectsDifferentEvidence() async throws {
        let fixture = try Fixture()
        let accepted = fixture.binding(number: 1, baseline: fixture.baseline)
        let invalid = fixture.unsupported(for: accepted)
        let store = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        let download = try await fixture.verifiedDownload(baseline: fixture.baseline, for: accepted)
        try store.importInitialSyncDownload(download)
        struct LegacyProof: Encodable {
            let binding: PracticeSyncBinding
            let members: [UUID: PracticeRecurringBaselineMembership.Kind]
        }
        let legacy = try JSONEncoder().encode(LegacyProof(binding: accepted, members: [:]))
        try await store.db.write {
            try $0.execute(sql: "UPDATE practice_sync_state SET recurring_baseline_membership = ? WHERE id = 1",
                           arguments: [legacy])
        }
        #expect(try fixture.proof(in: store, for: accepted) == nil)

        let cursor = Data("Last accepted cursor".utf8)
        try store.saveBookingSyncCheckpoint(cursor, for: accepted)
        let snapshot = try store.captureInitialSyncSource().baseline
        #expect(throws: PracticeSyncImportError.unsupportedStream(invalid.operation.recordType)) {
            try store.applyReceivedPracticeSyncOperations([invalid], for: accepted)
        }
        let changed = try fixture.changedBaseline(rawValue: "1.0000000000000000001")
        await #expect(throws: PracticeSyncError.invalidBaseline) {
            try await store.db.write { try PracticeRecurringBaselineMembership.record(changed, for: accepted, in: $0) }
        }
        await #expect(throws: PracticeSyncError.invalidBaseline) {
            _ = try await fixture.verifiedDownload(baseline: changed, for: accepted)
        }
        await #expect(throws: PracticeSyncError.invalidBaseline) {
            _ = try await fixture.verifiedDownload(baseline: fixture.baseline, for: accepted, includesManifest: false)
        }
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try store.refreshRecurringBaselineMembership(from: .init(binding: accepted, baseline: fixture.baseline,
                                                                       laterOperations: []))
        }
        let next = fixture.binding(number: 2, baseline: fixture.baseline)
        let foreignGeneration = try await fixture.verifiedDownload(baseline: fixture.baseline, for: next)
        #expect(throws: PracticeSyncError.headChanged) { try store.refreshRecurringBaselineMembership(from: foreignGeneration) }
        #expect(try fixture.proof(in: store, for: accepted) == nil)

        let same = try await fixture.verifiedDownload(baseline: fixture.baseline, for: accepted, tail: [invalid])
        try await store.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER interrupt_standing_refresh BEFORE UPDATE OF recurring_baseline_membership ON practice_sync_state
                BEGIN SELECT RAISE(ABORT, 'test interrupted refresh'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try store.refreshRecurringBaselineMembership(from: same) }
        #expect(try fixture.proof(in: store, for: accepted) == nil)
        #expect(try store.bookingSyncCheckpoint(for: accepted) == cursor)
        #expect(try await store.db.read { try PracticeBookingSyncEngineState.readReplayBlock(for: accepted, in: $0) } == [invalid])
        try await store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_standing_refresh") }

        try store.refreshRecurringBaselineMembership(from: same)
        #expect(try fixture.proof(in: store, for: accepted) == fixture.expectedProof(in: fixture.baseline))
        #expect(try store.captureInitialSyncSource().baseline == snapshot)
        #expect(try store.bookingSyncCheckpoint(for: accepted) == cursor)
        #expect(try store.practiceSyncReplayBlockReason(for: accepted) == .unsupportedStream(invalid.operation.recordType))
        #expect(try await store.db.read { try PracticeBookingSyncEngineState.readReplayBlock(for: accepted, in: $0) } == [invalid])
    }

    @Test func replacementSwitchesTheScopeBytesAndRollsBackWithTheRestOfAdoption() async throws {
        let fixture = try Fixture()
        let directory = try Directory()
        let url = directory.url.appending(path: "Replaced.sqlite")
        let accepted = fixture.binding(number: 1, baseline: fixture.baseline)
        let initial = try await fixture.verifiedDownload(baseline: fixture.baseline, for: accepted)
        let store = try PracticeStore(url: url, initialTimeZone: .gmt, now: Fixture.clock)
        try store.importInitialSyncDownload(initial)

        let changed = try fixture.changedBaseline(rawValue: "2.0000000000000000001")
        let replacement = fixture.binding(number: 2, baseline: changed)
        let invalid = fixture.unsupported(for: replacement)
        let rejected = try await fixture.verifiedDownload(baseline: changed, for: replacement, tail: [invalid])
        let head = try #require(rejected.activeHead)
        #expect(throws: PracticeSyncImportError.unsupportedStream(invalid.operation.recordType)) {
            try store.adoptVerifiedReplacement(rejected, from: accepted, authenticatedHead: head)
        }
        #expect(try fixture.proof(in: store, for: accepted) == fixture.expectedProof(in: fixture.baseline))
        #expect(try fixture.proof(in: store, for: replacement) == nil)
        #expect(try store.bookingSyncWriteFence(for: accepted)?.isRestorePending == true)

        let good = try await fixture.verifiedDownload(baseline: changed, for: replacement)
        try store.adoptVerifiedReplacement(good, from: accepted, authenticatedHead: try #require(good.activeHead))
        let reopened = try PracticeStore(url: url, now: Fixture.clock)
        #expect(try fixture.proof(in: reopened, for: accepted) == nil)
        #expect(try fixture.proof(in: reopened, for: replacement) == fixture.expectedProof(in: changed))
    }

    private struct Fixture {
        let slot: StandingSlot
        let owner: ClientProfile
        let practiceID: UUID
        let baseline: PracticeSyncBaseline
        let published = UUID()
        let replaced = UUID()
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                          userRecordName: "FakeStandingProofOwner")

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            owner = try seed.addClientProfile(name: "Taylor Example")
            let first = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: .gmt, duration: 60)
            slot = try seed.addStandingSlot(clientID: owner.client.id, startingAt: first)
            let capture = try seed.captureInitialSyncSource()
            practiceID = capture.practiceID
            baseline = capture.baseline
        }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_796_126_400) }

        func binding(number: Int, baseline: PracticeSyncBaseline) -> PracticeSyncBinding {
            .init(account: account, practiceID: practiceID,
                  generation: .init(number: number, zone: .init(ownerName: account.userRecordName), baseline: baseline))
        }

        func changedBaseline(rawValue: String) throws -> PracticeSyncBaseline {
            try PracticeSyncBaseline(operations: baseline.operations.map { operation in
                guard operation.id == slot.id else { return operation }
                let raw = String(operation.payloadJSON.dropLast()) + #", "futureOptional": "# + rawValue + "}"
                return PracticeSyncOperation(id: operation.id, recordType: operation.recordType, payloadJSON: raw)
            })
        }

        func expectedProof(in baseline: PracticeSyncBaseline) throws -> PracticeRecurringBaselineMembership.SoloStandingProof {
            let exact = baseline.operations.filter { $0.id == slot.id || $0.id == owner.revisionID }
            return try .init(ownerClientID: owner.client.id, ownerRootID: owner.revisionID,
                             digest: PracticeSyncBaseline(operations: exact).digest)
        }

        func proof(in store: PracticeStore, for binding: PracticeSyncBinding)
            throws -> PracticeRecurringBaselineMembership.SoloStandingProof? {
            try store.db.read { db in
                try PracticeRecurringBaselineMembership.read(for: binding, in: db)?.soloStandingProof(for: slot.id)
            }
        }

        func unsupported(for binding: PracticeSyncBinding) -> PracticeSyncStoredOperation {
            let operation = PracticeSyncOperation(id: UUID(), recordType: "future-recurring-proof-v100", payloadJSON: "{}")
            return .init(operation: operation, address: binding.address(for: operation.id), isBaseline: false)
        }

        func verifiedDownload(baseline: PracticeSyncBaseline, for binding: PracticeSyncBinding,
                              tail: [PracticeSyncStoredOperation] = [], includesManifest: Bool = true) async throws -> PracticeSyncDownload {
            let generation = binding.generation.number
            let head = PracticeSyncHead(account: account, practiceID: practiceID, phase: .active(binding.generation),
                highestAllocatedGeneration: generation, latestDisposition: .published(generation == 1 ? published : replaced))
            let contents = PracticeSyncZoneContents(manifest: includesManifest ? .init(binding: binding) : nil,
                                                    operations: baseline.operations.map {
                .init(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
            } + tail)
            let revision = PracticeSyncHeadRevision(head: head, changeTag: "verified fake \(generation)")
            let transport = DownloadTransport(binding: binding, zoneContents: contents, headRevision: revision)
            return try await PracticeSyncDownloader(transport: transport).download(account: account, expectedPracticeID: practiceID)
        }
    }

    private struct DownloadTransport: PracticeSyncInitializationTransport {
        let binding: PracticeSyncBinding
        let zoneContents: PracticeSyncZoneContents
        let headRevision: PracticeSyncHeadRevision

        func verifiedAccount() async throws -> PracticeSyncAccount { binding.account }

        func head(for account: PracticeSyncAccount) async throws -> PracticeSyncHeadRevision? {
            guard account == binding.account else { throw PracticeSyncError.wrongAccount }
            return headRevision
        }

        func contents(of binding: PracticeSyncBinding) async throws -> PracticeSyncZoneContents? {
            guard binding == self.binding else { throw PracticeSyncError.headChanged }
            return zoneContents
        }

        func saveHead(_ head: PracticeSyncHead, replacing revision: PracticeSyncHeadRevision?) async throws { try noWrite() }
        func createStagingZone(_ binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision) async throws { try noWrite() }
        func saveBaseline(_ baseline: PracticeSyncBaseline, in binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision)
            async throws { try noWrite() }
        func saveManifest(_ manifest: PracticeSyncManifest, under staging: PracticeSyncHeadRevision) async throws { try noWrite() }

        private func noWrite() throws {
            Issue.record("The verified download uses no transport writes")
            throw PracticeSyncError.headChanged
        }
    }

    private final class Directory {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)

        init() throws { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        deinit { try? FileManager.default.removeItem(at: url) }
    }
}
