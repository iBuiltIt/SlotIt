import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSyncReplayBlockTests {
    @Test func aRejectedBatchKeepsItsExactEvidenceAndOldCheckpointAcrossReopen() throws {
        let fixture = try Fixture()
        let known = try fixture.booking(at: 780)
        let unsupported = fixture.future("future-example-v1")
        _ = try fixture.store.book(clientID: fixture.client.id, at: Fixture.time(at: 540))
        let local = try fixture.store.pendingBookingSyncOperations(for: fixture.binding)
        #expect(local.count == 1)
        try fixture.store.saveBookingSyncCheckpoint(Data([1]), for: fixture.binding)

        #expect(throws: PracticeSyncImportError.unsupportedStream(unsupported.operation.recordType)) {
            try fixture.store.applyReceivedPracticeSyncOperations([known, unsupported, unsupported], for: fixture.binding)
        }
        let reopened = try fixture.reopen()
        #expect(try reopened.isPracticeSyncReplayBlocked(for: fixture.binding))
        #expect(try reopened.db.read { try PracticeBookingSyncEngineState.readReplayBlock(for: fixture.binding, in: $0) } == [unsupported])
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == Data([1]))
        #expect(try reopened.appointments().count == 1)
        #expect(try reopened.db.read { try PracticeBookingSync.variants(for: known.operation.id, in: $0) }.isEmpty)
        #expect(try reopened.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
        #expect(try reopened.pendingBookingSyncOperations(for: fixture.binding) == local)

        try reopened.applyReceivedPracticeSyncOperations([], for: fixture.binding)
        for candidate in [Data([2]), nil] {
            #expect(throws: PracticeSyncImportError.unsupportedStream(unsupported.operation.recordType)) {
                try reopened.saveBookingSyncCheckpoint(candidate, for: fixture.binding)
            }
        }
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == Data([1]))
        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: fixture.replacement.generation, prior: fixture.binding.generation)
        let staging = PracticeSyncHead(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
                                       phase: .staging(attempt), highestAllocatedGeneration: attempt.target.number)
        #expect(try reopened.observeBookingSyncHead(.init(head: staging, changeTag: "staging"), for: fixture.binding,
                                                    verifiedAccount: fixture.binding.account) == .restoring)
        let aborted = staging.replacingPhase(.active(fixture.binding.generation), disposition: .aborted(attempt.id))
        #expect(try reopened.observeBookingSyncHead(.init(head: aborted, changeTag: "aborted"), for: fixture.binding,
                                                    verifiedAccount: fixture.binding.account) == .active)
        #expect(try reopened.isPracticeSyncReplayBlocked(for: fixture.binding))
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == Data([1]))
        let foreign = PracticeSyncAccount(containerIdentifier: fixture.binding.account.containerIdentifier,
                                          environment: .development, userRecordName: "DifferentFakeAccount")
        let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: foreign.userRecordName), baseline: fixture.baseline)
        let wrongOwner = PracticeSyncBinding(account: foreign, practiceID: fixture.binding.practiceID, generation: generation)
        #expect(throws: PracticeSyncError.wrongAccount) { try reopened.isPracticeSyncReplayBlocked(for: wrongOwner) }
        #expect(throws: PracticeSyncError.headChanged) { try reopened.isPracticeSyncReplayBlocked(for: fixture.replacement) }
    }

    @Test func compatibleReplayClearsOnlyWitnessesProcessedWithTheSameBytes() throws {
        let fixture = try Fixture()
        let first = try fixture.booking(at: 600)
        let second = try fixture.booking(at: 720)
        let unrelated = try fixture.booking(at: 840)
        try fixture.store.saveBookingSyncCheckpoint(Data([1]), for: fixture.binding)
        // Seed the old build's evidence using a stream supported by this build.
        try fixture.store.db.write { db in
            try PracticeBookingSyncEngineState.recordRejectedReplay([first, second], stream: first.operation.recordType, for: fixture.binding, in: db)
        }
        let reopened = try fixture.reopen()
        let differentBytes = PracticeSyncOperation(id: first.operation.id, recordType: first.operation.recordType,
                                                   payloadJSON: first.operation.payloadJSON + "\n")
        let divergent = PracticeSyncStoredOperation(operation: differentBytes, address: first.address, isBaseline: false)
        try reopened.applyReceivedPracticeSyncOperations([unrelated, divergent, second], for: fixture.binding)
        #expect(try reopened.db.read { try PracticeBookingSyncEngineState.readReplayBlock(for: fixture.binding, in: $0) } == [first])
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == Data([1]))

        try reopened.applyReceivedPracticeSyncOperations([first], for: fixture.binding)
        #expect(try !reopened.isPracticeSyncReplayBlocked(for: fixture.binding))
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == Data([1]))
        let variants = try reopened.db.read { try PracticeBookingSync.variants(for: first.operation.id, in: $0) }
        #expect(variants.contains(first) && variants.contains(divergent))
        try reopened.saveBookingSyncCheckpoint(Data([2]), for: fixture.binding)
        #expect(try fixture.reopen().bookingSyncCheckpoint(for: fixture.binding) == Data([2]))
    }

    @Test func interruptedReplayCompletionKeepsBothTheCheckpointAndTheExactBlock() throws {
        let fixture = try Fixture()
        let exact = try fixture.booking(at: 660)
        try fixture.store.saveBookingSyncCheckpoint(Data([3]), for: fixture.binding)
        try fixture.store.db.write { db in
            try PracticeBookingSyncEngineState.recordRejectedReplay([exact], stream: exact.operation.recordType, for: fixture.binding, in: db)
            try db.execute(sql: """
                CREATE TRIGGER interrupt_compatible_replay BEFORE UPDATE OF replay_block ON practice_sync_engine
                WHEN NEW.replay_block IS NULL
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try fixture.store.applyReceivedPracticeSyncOperations([exact], for: fixture.binding)
        }
        let reopened = try fixture.reopen()
        #expect(try reopened.isPracticeSyncReplayBlocked(for: fixture.binding))
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == Data([3]))
        #expect(try reopened.appointments().isEmpty)
        #expect(try reopened.db.read { try PracticeBookingSync.variants(for: exact.operation.id, in: $0) }.isEmpty)

        try reopened.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_compatible_replay") }
        try reopened.applyReceivedPracticeSyncOperations([exact], for: fixture.binding)
        #expect(try reopened.appointments().count == 1)
        #expect(try !reopened.isPracticeSyncReplayBlocked(for: fixture.binding))
    }

    @Test func verifiedReplacementArchivesEvidenceAndReleasesTheOldGenerationBlock() throws {
        let fixture = try Fixture()
        let unsupported = fixture.future("previous-generation-v1")
        try fixture.store.saveBookingSyncCheckpoint(Data([1]), for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedStream(unsupported.operation.recordType)) {
            try fixture.store.applyReceivedPracticeSyncOperations([unsupported], for: fixture.binding)
        }
        let replacement = fixture.replacement
        let head = PracticeSyncHeadRevision(head: .init(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            phase: .active(replacement.generation), highestAllocatedGeneration: 2, latestDisposition: .published(UUID())), changeTag: "replacement")
        try fixture.store.adoptVerifiedReplacement(.init(binding: replacement, baseline: fixture.baseline, laterOperations: []),
                                                   from: fixture.binding, authenticatedHead: head)
        let reopened = try fixture.reopen()
        #expect(try !reopened.isPracticeSyncReplayBlocked(for: replacement))
        #expect(try reopened.bookingSyncCheckpoint(for: replacement) == nil)
        let archived = try reopened.db.read { db in
            try PracticeObsoletePendingInventory.items(from: fixture.binding, accessedFrom: replacement, in: db)
        }
        let witness = try #require(archived.first { $0.id == unsupported.operation.id })
        guard case .receivedEnvelope(let bytes, quarantined: false) = witness.record else {
            Issue.record("The exact received envelope should be available in the archived practice.")
            return
        }
        #expect(try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes) == unsupported)
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.saveBookingSyncCheckpoint(Data([2]), for: fixture.binding)
        }
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let store: PracticeStore
        let client: Client
        let binding: PracticeSyncBinding
        let replacement: PracticeSyncBinding
        let baseline: PracticeSyncBaseline

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            client = try seed.addClient(name: "Avery Example")
            let capture = try seed.captureInitialSyncSource()
            baseline = capture.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development, userRecordName: "FakeReplayOwner")
            binding = .init(account: account, practiceID: capture.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: capture.baseline))
            replacement = .init(account: account, practiceID: capture.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: capture.baseline))
            store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: Self.now)
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        func reopen() throws -> PracticeStore {
            try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: Self.now)
        }

        func booking(at minute: Int) throws -> PracticeSyncStoredOperation {
            let operation = BookingOperation(id: UUID(), appointmentID: UUID(), clientID: client.id, kind: .create,
                                             time: try Self.time(at: minute), recordedAt: Self.now())
            return try PracticeBookingSyncWire.entry(for: operation, binding: binding)
        }

        func future(_ type: String) -> PracticeSyncStoredOperation {
            let id = UUID()
            let operation = PracticeSyncOperation(id: id, recordType: type, payloadJSON: "{\"opaque\":123456789.123456789}")
            return .init(operation: operation, address: binding.address(for: id), isBaseline: false)
        }

        static func time(at minute: Int) throws -> AppointmentTime {
            try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: minute, zone: .gmt, duration: 60)
        }

        private static func now() -> Date { Date(timeIntervalSince1970: 1_796_300_000) }
    }
}
