import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeReplacementAdoptionTests {
    @Test func replacesTheProjectionAndKeepsObsoleteWorkAcrossReopen() throws {
        let fixture = try Fixture()
        let secondOldWriter = try PracticeStore(url: fixture.database, now: Fixture.now)
        try fixture.store.adoptVerifiedReplacement(fixture.download, from: fixture.source, authenticatedHead: fixture.head)

        let reopened = try PracticeStore(url: fixture.database, now: Fixture.now)
        #expect(try reopened.appointments() == [fixture.original])
        #expect(try reopened.attendanceReview(appointmentID: fixture.original.id).decision == nil)
        #expect(try reopened.pendingPracticeSyncOperations(for: fixture.target, includesClientProfiles: true).isEmpty)
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.target) == nil)
        #expect(try reopened.localDraft() == nil)
        #expect(try reopened.bookingSyncWriteFence(for: fixture.target)?.isRestorePending == false)
        let recycledZone = PracticeSyncGeneration(number: 3, zone: fixture.source.generation.zone, baseline: fixture.download.baseline)
        let unexpectedHead = PracticeSyncHead(account: fixture.target.account, practiceID: fixture.target.practiceID,
            phase: .active(recycledZone), highestAllocatedGeneration: 3, latestDisposition: .published(UUID()))
        #expect(throws: PracticeSyncError.invalidHead) {
            try reopened.observeBookingSyncHead(.init(head: unexpectedHead, changeTag: "reused"), for: fixture.target,
                                                verifiedAccount: fixture.target.account)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.acknowledgePracticeSyncOperations([fixture.oldMove.address], for: fixture.source)
        }

        let recovered = try reopened.db.read {
            try PracticeObsoletePendingInventory.items(from: fixture.source, accessedFrom: fixture.target, in: $0)
        }
        #expect(try recovered.contains { item in
            guard case .bookingEnvelope(let bytes) = item.record else { return false }
            return try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes) == fixture.oldMove
        })
        #expect(recovered.contains { if case .ledgerRow = $0.record { return true }; return false })
        #expect(recovered.contains(.init(id: fixture.draft.id,
            record: .localDraft(kind: fixture.draft.kind.rawValue, payload: fixture.draft.payload))))
        #expect(recovered.contains { item in
            guard case .priorHistory(let bytes) = item.record else { return false }
            return String(decoding: bytes, as: UTF8.self).contains(fixture.receiptID.uuidString.lowercased())
        })
        let savedLinks = try reopened.db.read { try UUID.fetchAll($0, sql: "SELECT reference_id FROM client_file_location") }
        #expect(savedLinks == [fixture.originalReference.id])
        #expect(try reopened.clientProfile(id: fixture.original.client.id).details.references == [fixture.originalReference])
        for oldWriter in [fixture.store, secondOldWriter] {
            #expect(throws: DatabaseError.self) {
                try oldWriter.move(appointmentID: fixture.original.id, to: Fixture.time(at: 900))
            }
        }
        _ = try reopened.move(appointmentID: fixture.original.id, to: Fixture.time(at: 900))
        let newPending = try reopened.pendingPracticeSyncOperations(for: fixture.target, includesClientProfiles: true)
        #expect(newPending.count == 1)
        #expect(newPending.allSatisfy { $0.address == fixture.target.address(for: $0.operation.id) })
    }

    @Test func badReplacementTailRollsBackAdoptionAndKeepsTheDurablePause() throws {
        let fixture = try Fixture()
        let unexpected = PracticeSyncOperation(id: UUID(), recordType: "future-example-stream", payloadJSON: "{}")
        let invalid = PracticeSyncDownload(binding: fixture.target, baseline: fixture.download.baseline,
            laterOperations: [.init(operation: unexpected, address: fixture.target.address(for: unexpected.id), isBaseline: false)])
        #expect(throws: PracticeSyncImportError.unsupportedStream(unexpected.recordType)) {
            try fixture.store.adoptVerifiedReplacement(invalid, from: fixture.source, authenticatedHead: fixture.head)
        }

        let reopened = try PracticeStore(url: fixture.database, now: Fixture.now)
        #expect(try reopened.appointments() == [fixture.moved])
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.source) == Data([1, 2, 3]))
        #expect(try reopened.bookingSyncWriteFence(for: fixture.source)?.isRestorePending == true)
        #expect(try reopened.pendingPracticeSyncOperations(for: fixture.source, includesClientProfiles: true).isEmpty)
        #expect(try reopened.pendingBookingSyncOperations(for: fixture.source) == [fixture.oldMove])
        #expect(try reopened.localDraft() == fixture.draft)
        #expect(try reopened.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM practice_obsolete_pending") } == 0)
        #expect(throws: DatabaseError.self) { try reopened.addClientProfile(name: "New Example") }
    }

    @Test func anUnrelatedHeadCannotRetireTheOldProjection() throws {
        let fixture = try Fixture()
        let account = fixture.source.account
        let wrongHead = PracticeSyncHead(account: account, practiceID: UUID(), phase: .active(fixture.target.generation),
            highestAllocatedGeneration: fixture.target.generation.number, latestDisposition: .published(UUID()))
        #expect(throws: PracticeSyncError.wrongPractice) {
            try fixture.store.adoptVerifiedReplacement(fixture.download, from: fixture.source,
                authenticatedHead: .init(head: wrongHead, changeTag: "other"))
        }
        #expect(try fixture.store.appointments() == [fixture.moved])
        #expect(try fixture.store.bookingSyncWriteFence(for: fixture.source) == nil)
    }

    @Test func aNewerHeadPausesTheOldCopyEvenWhenItInvalidatesTheDownload() throws {
        let fixture = try Fixture()
        let account = fixture.source.account
        let zone = PracticeSyncZoneID(ownerName: account.userRecordName)
        let newer = PracticeSyncGeneration(number: 3, zone: zone, baseline: fixture.download.baseline)
        let newHead = PracticeSyncHead(account: account, practiceID: fixture.source.practiceID, phase: .active(newer),
                                       highestAllocatedGeneration: 3, latestDisposition: .published(UUID()))
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.store.adoptVerifiedReplacement(fixture.download, from: fixture.source,
                authenticatedHead: .init(head: newHead, changeTag: "newer"))
        }
        #expect(try fixture.store.appointments() == [fixture.moved])
        #expect(try fixture.store.bookingSyncWriteFence(for: fixture.source)?.isRestorePending == true)
    }

    private struct Fixture {
        let database: URL
        let store: PracticeStore
        let source: PracticeSyncBinding
        let target: PracticeSyncBinding
        let download: PracticeSyncDownload
        let head: PracticeSyncHeadRevision
        let original: Appointment
        let moved: Appointment
        let oldMove: PracticeSyncStoredOperation
        let originalReference: ClientReference
        let draft: LocalPracticeDraft
        let receiptID: UUID
        private let cleanup: Cleanup

        init() throws {
            let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            cleanup = Cleanup(directory)
            database = directory.appending(path: "practice.sqlite")
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            let reference = ClientReference(label: "Shared example", target: .desktopFile)
            originalReference = reference
            var details = ClientDetails()
            details.references = [reference]
            let client = try seed.addClientProfile(name: "Avery Example", details: details).client
            original = try seed.book(clientID: client.id, at: Self.time(at: 540))
            let baseline = try seed.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeRestoreOwner")
            let old = PracticeSyncGeneration(number: 1, zone: PracticeSyncZoneID(ownerName: account.userRecordName), baseline: baseline.baseline)
            let new = PracticeSyncGeneration(number: 2, zone: PracticeSyncZoneID(ownerName: account.userRecordName), baseline: baseline.baseline)
            source = PracticeSyncBinding(account: account, practiceID: baseline.practiceID, generation: old)
            target = PracticeSyncBinding(account: account, practiceID: baseline.practiceID, generation: new)
            download = .init(binding: target, baseline: baseline.baseline, laterOperations: [])
            head = .init(head: PracticeSyncHead(account: account, practiceID: baseline.practiceID, phase: .active(new),
                highestAllocatedGeneration: new.number, latestDisposition: .published(UUID())), changeTag: "replaced")

            store = try PracticeStore(url: database, initialTimeZone: .gmt, now: Self.now)
            try store.importInitialSyncDownload(.init(binding: source, baseline: baseline.baseline, laterOperations: []))
            let extra = ClientReference(label: "Unsent example", target: .desktopFile)
            let current = try store.clientProfile(id: client.id)
            details.references.append(extra)
            _ = try store.editClientProfile(clientID: client.id, expectedRevisionID: current.revisionID, name: client.name, details: details,
                fileLocations: [reference.id: .init(url: directory.appending(path: "retained.txt"), bookmark: Data([1])),
                                extra.id: .init(url: directory.appending(path: "retired.txt"), bookmark: Data([2]))])
            moved = try store.move(appointmentID: original.id, to: Self.time(at: 720))
            oldMove = try #require(try store.pendingBookingSyncOperations(for: source).first)
            let receipt = try store.recordPurchase(.init(date: "2026-12-03", sessions: 2, amount: 10_000), clientID: client.id)
            receiptID = receipt
            try store.db.write { try $0.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [receipt]) }
            try store.recordAttendance(.init(.attended), appointmentID: original.id)
            draft = .init(id: UUID(), kind: .sessionNote, payload: Data("Unfinished note".utf8))
            try store.saveLocalDraft(draft)
            try store.saveBookingSyncCheckpoint(Data([1, 2, 3]), for: source)
        }

        static func now() -> Date { Date(timeIntervalSince1970: 1_796_320_000) }

        static func time(at minute: Int) throws -> AppointmentTime {
            try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: minute, zone: .gmt, duration: 60)
        }
    }

    private final class Cleanup {
        let directory: URL
        init(_ directory: URL) { self.directory = directory }
        deinit { try? FileManager.default.removeItem(at: directory) }
    }
}
