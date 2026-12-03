import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSyncWriteFenceTests {
    @Test func stagePersistsAcrossReopenAndOnlyItsVerifiedAbortResumesPendingWork() throws {
        let fixture = try Fixture()
        _ = try fixture.store.move(appointmentID: fixture.visit.id, to: Fixture.time(720))
        _ = try fixture.store.addClient(name: "Robin Example")
        let pending = try fixture.store.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true)
        try #require(pending.count == 2)
        let checkpoint = Data([1, 2, 3])
        try fixture.store.saveBookingSyncCheckpoint(checkpoint, for: fixture.binding)
        #expect(try fixture.observe(fixture.stage) == .restoring)

        let reopened = try PracticeStore(url: fixture.url, initialTimeZone: .gmt)
        let saved = try #require(try reopened.bookingSyncWriteFence(for: fixture.binding))
        #expect(saved.isRestorePending)
        #expect(try reopened.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
        #expect(throws: DatabaseError.self) { _ = try reopened.addClient(name: "Paused Example") }
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.acknowledgePracticeSyncOperations(pending.map(\.address), for: fixture.binding)
        }
        #expect(throws: PracticeSyncError.missingHead) { try fixture.observe(nil, in: reopened) }
        let wrongAbort = fixture.revision(.active(fixture.binding.generation), disposition: .aborted(UUID()))
        #expect(throws: PracticeSyncError.invalidHead) { try fixture.observe(wrongAbort, in: reopened) }
        #expect(try reopened.bookingSyncWriteFence(for: fixture.binding) == saved)

        #expect(try fixture.observe(fixture.abort, in: reopened) == .active)
        #expect(try reopened.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true) == pending)
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == checkpoint)
        #expect(throws: PracticeSyncError.invalidHead) { try fixture.observe(fixture.stage, in: reopened) }
        #expect(try reopened.bookingSyncWriteFence(for: fixture.binding)?.isRestorePending == false)
    }

    @Test func sameAllocationCannotChangeAttemptOrUndoCutover() throws {
        let fixture = try Fixture()
        #expect(try fixture.observe(fixture.stage) == .restoring)
        let stale = try #require(try fixture.store.bookingSyncWriteFence(for: fixture.binding))
        let competing = try PracticeSyncHead.Attempt(id: UUID(), target: fixture.generation(2), prior: fixture.binding.generation)
        #expect(throws: PracticeSyncError.invalidHead) { try fixture.observe(fixture.revision(.staging(competing))) }
        #expect(try fixture.observe(fixture.cutover) == .restoring)
        let cutover = try #require(try fixture.store.bookingSyncWriteFence(for: fixture.binding))
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.store.saveBookingSyncWriteFence(stale, for: fixture.binding)
        }
        #expect(throws: PracticeSyncError.invalidHead) { try fixture.observe(fixture.stage) }
        #expect(throws: PracticeSyncError.invalidHead) { try fixture.observe(fixture.abort) }
        #expect(try fixture.store.bookingSyncWriteFence(for: fixture.binding) == cutover)

        let replacement = PracticeSyncBinding(account: fixture.binding.account,
            practiceID: fixture.binding.practiceID, generation: fixture.attempt.target)
        #expect(try fixture.observe(fixture.published) == .adoptionRequired(replacement))
        #expect(try fixture.store.bookingSyncWriteFence(for: fixture.binding)?.isRestorePending == true)
        #expect(throws: DatabaseError.self) {
            _ = try fixture.store.move(appointmentID: fixture.visit.id, to: Fixture.time(720))
        }
        #expect(try fixture.store.appointments() == [fixture.visit])
    }

    @Test func aMalformedOrForeignControlRecordCannotSetTheFlag() throws {
        let fixture = try Fixture()
        let wrongOwner = try fixture.generation(2, owner: "Unrelated Example")
        let unowned = PracticeSyncHead.Attempt(id: UUID(), target: wrongOwner, prior: fixture.binding.generation)
        let withoutPrior = PracticeSyncHead.Attempt(id: UUID(), target: fixture.attempt.target, prior: nil)
        let wrongPrior = try PracticeSyncHead.Attempt(id: UUID(), target: fixture.attempt.target, prior: fixture.generation(1))
        #expect(throws: PracticeSyncError.wrongAccount) { try fixture.observe(fixture.revision(.cutover(unowned))) }
        #expect(throws: PracticeSyncError.invalidHead) { try fixture.observe(fixture.revision(.staging(withoutPrior))) }
        #expect(throws: PracticeSyncError.invalidHead) { try fixture.observe(fixture.revision(.cutover(wrongPrior))) }
        #expect(throws: PracticeSyncError.invalidHead) {
            try fixture.observe(.init(head: fixture.stage.head, changeTag: ""))
        }
        #expect(throws: PracticeSyncError.wrongPractice) {
            try fixture.observe(fixture.revision(.staging(fixture.attempt), practiceID: UUID()))
        }
        let account = PracticeSyncAccount(containerIdentifier: fixture.binding.account.containerIdentifier,
                                          environment: .development, userRecordName: "Another Example")
        #expect(throws: PracticeSyncError.wrongAccount) {
            try fixture.store.observeBookingSyncHead(fixture.stage, for: fixture.binding, verifiedAccount: account)
        }
        #expect(try fixture.store.bookingSyncWriteFence(for: fixture.binding) == nil)
    }

    @Test func failedPersistenceRetainsThePreviousFenceAndCheckpoint() throws {
        let fixture = try Fixture()
        let bytes = Data([42])
        try fixture.store.saveBookingSyncCheckpoint(bytes, for: fixture.binding)
        try fixture.store.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER interrupt_fence BEFORE UPDATE ON practice_sync_engine
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try fixture.observe(fixture.stage) }
        #expect(try fixture.store.bookingSyncWriteFence(for: fixture.binding) == nil)
        #expect(try fixture.store.bookingSyncCheckpoint(for: fixture.binding) == bytes)
        try fixture.store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_fence") }
        #expect(try fixture.observe(fixture.stage) == .restoring)
        #expect(try fixture.store.bookingSyncCheckpoint(for: fixture.binding) == bytes)
    }

    @Test func legacyPauseKeepsItsWatermarkAndIrreversibleBoundary() throws {
        let fixture = try Fixture()
        var legacy = PracticeSyncWriteFence(binding: fixture.binding)
        _ = try legacy.observe(fixture.stage, verifiedAccount: fixture.binding.account)
        let staged = try withoutExactEvidence(legacy)
        let other = PracticeSyncHead.Attempt(id: UUID(), target: fixture.attempt.target, prior: fixture.binding.generation)
        var restored = staged
        #expect(throws: PracticeSyncError.invalidHead) { try restored.observe(fixture.revision(.cutover(other)), verifiedAccount: fixture.binding.account) }
        #expect(restored == staged)
        #expect(try restored.observe(fixture.abort, verifiedAccount: fixture.binding.account) == .active)

        _ = try legacy.observe(fixture.cutover, verifiedAccount: fixture.binding.account)
        var irreversible = try withoutExactEvidence(legacy)
        #expect(throws: PracticeSyncError.invalidHead) { try irreversible.observe(fixture.stage, verifiedAccount: fixture.binding.account) }
        #expect(throws: PracticeSyncError.invalidHead) { try irreversible.observe(fixture.abort, verifiedAccount: fixture.binding.account) }
        let observation = try irreversible.observe(fixture.published, verifiedAccount: fixture.binding.account)
        guard case .adoptionRequired = observation else { Issue.record("Expected adoption before ordinary writes"); return }
        #expect(irreversible.isRestorePending)
    }

    private func withoutExactEvidence(_ fence: PracticeSyncWriteFence) throws -> PracticeSyncWriteFence {
        var old = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(fence)) as? [String: Any])
        let exactEvidence = old.removeValue(forKey: "evidence")
        try #require(exactEvidence != nil)
        return try JSONDecoder().decode(PracticeSyncWriteFence.self, from: JSONSerialization.data(withJSONObject: old))
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        var url: URL { directory.appending(path: "Practice.sqlite") }
        let store: PracticeStore
        let binding: PracticeSyncBinding
        let visit: Appointment
        let attempt: PracticeSyncHead.Attempt

        init() throws {
            let first = try Self.time(600)
            let original = try PracticeStore(inMemoryWith: .gmt, now: { first.start })
            let client = try original.addClient(name: "Avery Example")
            self.visit = try original.book(clientID: client.id, at: first)
            let source = try original.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.FenceTest",
                                              environment: .development, userRecordName: "Fake Owner")
            let prior = PracticeSyncGeneration(number: 1, zone: PracticeSyncZoneID(ownerName: account.userRecordName),
                                               baseline: source.baseline)
            self.binding = PracticeSyncBinding(account: account, practiceID: source.practiceID, generation: prior)
            let target = PracticeSyncGeneration(number: 2, zone: PracticeSyncZoneID(ownerName: account.userRecordName),
                                                baseline: source.baseline)
            self.attempt = PracticeSyncHead.Attempt(id: UUID(), target: target, prior: prior)
            self.store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt,
                                           now: { first.start })
            try store.importInitialSyncDownload(.init(binding: binding, baseline: source.baseline, laterOperations: []))
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func time(_ minute: Int) throws -> AppointmentTime {
            try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: minute, zone: .gmt, duration: 60)
        }

        var stage: PracticeSyncHeadRevision { revision(.staging(attempt)) }
        var cutover: PracticeSyncHeadRevision { revision(.cutover(attempt)) }
        var abort: PracticeSyncHeadRevision { revision(.active(binding.generation), disposition: .aborted(attempt.id)) }
        var published: PracticeSyncHeadRevision { revision(.active(attempt.target), disposition: .published(attempt.id)) }

        func revision(_ phase: PracticeSyncHead.Phase, disposition: PracticeSyncHead.Disposition? = nil,
                      practiceID: UUID? = nil) -> PracticeSyncHeadRevision {
            let head = PracticeSyncHead(account: binding.account, practiceID: practiceID ?? binding.practiceID,
                                       phase: phase, highestAllocatedGeneration: 2, latestDisposition: disposition)
            return PracticeSyncHeadRevision(head: head, changeTag: UUID().uuidString)
        }

        func generation(_ number: Int, owner: String? = nil) throws -> PracticeSyncGeneration {
            let zone = PracticeSyncZoneID(ownerName: owner ?? binding.account.userRecordName)
            return PracticeSyncGeneration(number: number, zone: zone, baseline: try PracticeSyncBaseline(operations: []))
        }

        func observe(_ head: PracticeSyncHeadRevision?, in store: PracticeStore? = nil) throws -> PracticeSyncWriteFence.Observation {
            try (store ?? self.store).observeBookingSyncHead(head, for: binding, verifiedAccount: binding.account)
        }
    }
}
