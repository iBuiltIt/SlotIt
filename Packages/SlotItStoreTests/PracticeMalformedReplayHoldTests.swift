import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeMalformedReplayHoldTests {
    @Test func anExactFailedBatchAndItsEarlierEvidenceAreHeldAcrossReopen() throws {
        let fixture = try MalformedReplayFixture()
        let store = fixture.store
        _ = try store.book(clientID: fixture.booking.client.id, at: MalformedReplayFixture.time(780))
        let pending = try store.pendingBookingSyncOperations(for: fixture.binding)
        #expect(pending.count == 1)
        try store.saveBookingSyncCheckpoint(Data([0x43]), for: fixture.binding)
        try fixture.reject()

        let reopened = try fixture.reopen()
        #expect(try reopened.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)
        #expect(try reopened.isPracticeSyncReplayBlocked(for: fixture.binding))
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == Data([0x43]))
        #expect(try reopened.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
        #expect(try reopened.pendingBookingSyncOperations(for: fixture.binding) == pending)
        #expect(try fixture.blocked(in: reopened) == [fixture.edit, fixture.clear, fixture.malformed])
        #expect(try fixture.variants(of: fixture.edit, in: reopened).isEmpty)
        #expect(try fixture.variants(of: fixture.clear, in: reopened).isEmpty)
        #expect(try fixture.variants(of: fixture.malformed, in: reopened) == [fixture.malformed])
        #expect(try reopened.calendarSessionNotes(for: [fixture.booking], proposals: []).current[fixture.booking.id]?.revisionID == fixture.rootID)

        for attemptedCursor in [nil, Data([0x44])] {
            #expect(throws: PracticeSyncImportError.unsupportedPayload) {
                try reopened.saveBookingSyncCheckpoint(attemptedCursor, for: fixture.binding)
            }
        }
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == Data([0x43]))
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.practiceSyncReplayBlockReason(for: fixture.replacement)
        }
    }

    @Test func onlyAnAcceptedExactBatchCanReleaseTheHold() throws {
        let fixture = try MalformedReplayFixture()
        try fixture.store.saveBookingSyncCheckpoint(Data([0x50]), for: fixture.binding)
        try fixture.reject()
        let reopened = try fixture.reopen()

        // Quarantine the staged malformed settlement by receiving a second
        // exact identity variant from the active binding.
        try reopened.applyReceivedPracticeSyncOperations([fixture.rival], for: fixture.binding)
        #expect(try fixture.variants(of: fixture.malformed, in: reopened).contains(fixture.malformed))
        let whitespace = PracticeSyncOperation(id: fixture.edit.operation.id, recordType: fixture.edit.operation.recordType,
            payloadJSON: fixture.edit.operation.payloadJSON + "\n")
        let changedBytes = PracticeSyncStoredOperation(operation: whitespace, address: fixture.edit.address, isBaseline: false)
        try reopened.applyReceivedPracticeSyncOperations([fixture.clear, changedBytes], for: fixture.binding)
        try reopened.applyReceivedPracticeSyncOperations([fixture.edit], for: fixture.binding)
        try reopened.applyReceivedPracticeSyncOperations([], for: fixture.binding)
        #expect(try reopened.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == Data([0x50]))

        try reopened.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER fail_to_release_malformed BEFORE UPDATE OF replay_block ON practice_sync_engine
                WHEN NEW.replay_block IS NULL
                BEGIN SELECT RAISE(ABORT, 'fake interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try reopened.applyReceivedPracticeSyncOperations([fixture.clear, fixture.edit], for: fixture.binding)
        }
        #expect(try reopened.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)
        try reopened.db.write { try $0.execute(sql: "DROP TRIGGER fail_to_release_malformed") }
        try reopened.applyReceivedPracticeSyncOperations([fixture.clear, fixture.edit], for: fixture.binding)
        #expect(try reopened.practiceSyncReplayBlockReason(for: fixture.binding) == nil)
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == Data([0x50]))
        try reopened.saveBookingSyncCheckpoint(Data([0x51]), for: fixture.binding)
        #expect(try fixture.reopen().bookingSyncCheckpoint(for: fixture.binding) == Data([0x51]))
    }

    @Test func malformedAndUnsupportedReasonsRemainIndependent() throws {
        let fixture = try MalformedReplayFixture()
        let incoming = fixture.edit
        // Represents previous software that did not implement this stream.
        try fixture.store.db.write {
            try PracticeBookingSyncEngineState.recordRejectedReplay([incoming], stream: incoming.operation.recordType,
                                                                    for: fixture.binding, in: $0)
        }
        #expect(try fixture.store.practiceSyncReplayBlockReason(for: fixture.binding) == .unsupportedStream(incoming.operation.recordType))
        try fixture.reject()
        #expect(try fixture.store.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)

        try fixture.store.applyReceivedPracticeSyncOperations([fixture.rival, incoming], for: fixture.binding)
        #expect(try fixture.store.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)
        #expect(try fixture.blocked(in: fixture.store) == [fixture.edit, fixture.clear, fixture.malformed])
        try fixture.store.applyReceivedPracticeSyncOperations([fixture.edit, fixture.clear], for: fixture.binding)
        #expect(try fixture.store.practiceSyncReplayBlockReason(for: fixture.binding) == nil)
    }

    @Test func missingStagedEvidenceCannotReleaseAnOtherwiseExactBatch() throws {
        let fixture = try MalformedReplayFixture()
        try fixture.reject()
        try fixture.store.db.write {
            try $0.execute(sql: "DELETE FROM practice_sync_received WHERE op_id = ?", arguments: [fixture.malformed.operation.id])
        }
        try fixture.store.applyReceivedPracticeSyncOperations([fixture.edit, fixture.clear], for: fixture.binding)
        #expect(try fixture.store.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)
        #expect(try fixture.blocked(in: fixture.store) == [fixture.edit, fixture.clear, fixture.malformed])
    }

    @Test func aVerifiedReplacementClearsTheHoldAndArchivesTheOldEvidence() throws {
        let fixture = try MalformedReplayFixture()
        try fixture.store.saveBookingSyncCheckpoint(Data([0x60]), for: fixture.binding)
        try fixture.reject()
        let next = PracticeSyncHead.Attempt(id: UUID(), target: fixture.replacement.generation, prior: fixture.binding.generation)
        let preparing = PracticeSyncHead(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            phase: .staging(next), highestAllocatedGeneration: fixture.replacement.generation.number)
        #expect(try fixture.store.observeBookingSyncHead(.init(head: preparing, changeTag: "prepare"),
            for: fixture.binding, verifiedAccount: fixture.binding.account) == .restoring)
        #expect(try fixture.store.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)

        let active = preparing.replacingPhase(.active(fixture.replacement.generation), disposition: .published(next.id))
        let revision = PracticeSyncHeadRevision(head: active, changeTag: "replacement")
        let badOperation = PracticeSyncOperation(id: UUID(), recordType: PracticeSessionNoteSyncWire.recordType, payloadJSON: "{}")
        let bad = PracticeSyncStoredOperation(operation: badOperation, address: fixture.replacement.address(for: badOperation.id), isBaseline: false)
        let badDownload = PracticeSyncDownload(binding: fixture.replacement, baseline: fixture.baseline, laterOperations: [bad])
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try fixture.store.adoptVerifiedReplacement(badDownload, from: fixture.binding, authenticatedHead: revision)
        }
        #expect(try fixture.store.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)
        #expect(try fixture.store.bookingSyncCheckpoint(for: fixture.binding) == Data([0x60]))
        #expect(try fixture.store.bookingSyncWriteFence(for: fixture.binding)?.replacementBinding == fixture.replacement)

        let download = PracticeSyncDownload(binding: fixture.replacement, baseline: fixture.baseline, laterOperations: [])
        try fixture.store.adoptVerifiedReplacement(download, from: fixture.binding, authenticatedHead: revision)
        let reopened = try fixture.reopen()
        #expect(try reopened.practiceSyncReplayBlockReason(for: fixture.replacement) == nil)
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.replacement) == nil)
        let preserved = try reopened.db.read {
            try PracticeObsoletePendingInventory.items(from: fixture.binding, accessedFrom: fixture.replacement, in: $0)
        }
        let envelopes = try preserved.compactMap { item -> PracticeSyncStoredOperation? in
            guard case .receivedEnvelope(let bytes, _) = item.record else { return nil }
            return try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
        }
        #expect([fixture.edit, fixture.clear, fixture.malformed].allSatisfy { envelopes.contains($0) })
    }
}

private final class MalformedReplayFixture {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let store: PracticeStore
    let binding: PracticeSyncBinding
    let replacement: PracticeSyncBinding
    let baseline: PracticeSyncBaseline
    let booking: Appointment
    let rootID: UUID
    let edit: PracticeSyncStoredOperation
    let clear: PracticeSyncStoredOperation
    let malformed: PracticeSyncStoredOperation
    let rival: PracticeSyncStoredOperation

    init() throws {
        let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
        let client = try seed.addClient(name: "Taylor Example")
        booking = try seed.book(clientID: client.id, at: Self.time(600))
        try seed.saveSessionNote("Original fake note", for: booking.id, expectedRevisionID: nil)
        rootID = try #require(seed.calendarSessionNotes(for: [booking], proposals: []).current[booking.id]).revisionID
        let snapshot = try seed.captureInitialSyncSource()
        baseline = snapshot.baseline
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development, userRecordName: "FakeOwner")
        binding = PracticeSyncBinding(account: account, practiceID: snapshot.practiceID,
            generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
        replacement = PracticeSyncBinding(account: account, practiceID: snapshot.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: baseline))
        store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: Self.now)
        try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
        edit = try PracticeSessionNoteSyncWire(visitID: booking.id, predecessorID: rootID, body: "Reviewed fake note")
            .entry(id: UUID(), binding: binding)
        clear = try PracticeSessionNoteSyncWire(visitID: booking.id, predecessorID: rootID, body: nil)
            .entry(id: UUID(), binding: binding)
        let resolutionID = UUID()
        malformed = try Self.settlement(id: resolutionID, visit: booking.id, parents: [edit.operation.id, clear.operation.id],
                                         keeping: clear.operation.id, body: "Different fake note", binding: binding)
        rival = try Self.settlement(id: resolutionID, visit: booking.id, parents: [edit.operation.id, clear.operation.id],
                                     keeping: clear.operation.id, body: nil, binding: binding)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static func now() -> Date { Date(timeIntervalSince1970: 1_796_202_000) }

    static func time(_ minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: "2026-12-05", minuteOfDay: minute, zone: .gmt, duration: 60)
    }

    func reopen() throws -> PracticeStore {
        try PracticeStore(url: directory.appending(path: "Practice.sqlite"), now: Self.now)
    }

    func reject() throws {
        try store.applyReceivedPracticeSyncOperations([malformed], for: binding)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try store.applyReceivedPracticeSyncOperations([edit, clear, edit], for: binding)
        }
    }

    func blocked(in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: $0) }
    }

    func variants(of entry: PracticeSyncStoredOperation, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0) }
    }

    private static func settlement(id: UUID, visit: UUID, parents: [UUID], keeping: UUID, body: String?,
                                   binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        let payload = PracticeSessionNoteResolutionRecords.Payload(visitID: visit, parentIDs: parents, selectedHeadID: keeping, body: body)
        let encoded = String(decoding: try JSONEncoder().encode(payload), as: UTF8.self)
        let exact = String(encoded.dropLast()) + #", "optional":0.00000000000000000012345}"#
        let operation = PracticeSyncOperation(id: id, recordType: PracticeSessionNoteResolutionRecords.recordType, payloadJSON: exact)
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
    }
}
