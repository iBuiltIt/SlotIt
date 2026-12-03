import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeInitiatingReplacementHoldTests {
    @Test func aLocalHoldSurvivesOfflineReopenAndProtectsExistingPendingWork() throws {
        let fixture = try Fixture()
        let pending = try fixture.pendingMove()
        try fixture.store.beginInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim)
        let reopened = try fixture.reopen()
        let hold = try #require(try reopened.initiatingReplacementHold(for: fixture.binding))
        #expect(hold.claim == fixture.claim && !hold.claimMayHaveBeenSubmitted)
        #expect(try reopened.bookingSyncWriteFence(for: fixture.binding)?.isRestorePending == false)
        #expect(try reopened.pendingBookingSyncOperations(for: fixture.binding).isEmpty)
        #expect(try reopened.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)

        #expect(throws: DatabaseError.self) {
            try reopened.move(appointmentID: fixture.visit.id, to: Fixture.time(at: 840))
        }
        #expect(throws: DatabaseError.self) { try reopened.addClientProfile(name: "Paused Example") }
        #expect(throws: DatabaseError.self) {
            try reopened.recordPurchase(.init(date: "2026-12-03", sessions: 1, amount: 10_000), clientID: fixture.visit.client.id)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.acknowledgePracticeSyncOperations([pending.address], for: fixture.binding)
        }
        #expect(try reopened.appointments().first?.time == Fixture.time(at: 720))
        #expect(try reopened.clients().count == 1)
        #expect(try reopened.ledgerHistory().isEmpty)

        try reopened.releaseInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim,
                                                      authenticatedHead: fixture.claim.expected)
        #expect(try reopened.initiatingReplacementHold(for: fixture.binding) == nil)
        #expect(try reopened.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true) == [pending])
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.authorizeInitiatingReplacementClaim(for: fixture.binding, claim: fixture.claim)
        }
        try reopened.acknowledgePracticeSyncOperations([pending.address], for: fixture.binding)
        #expect(try reopened.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
    }

    @Test func authorizationRejectsPreClaimReleaseAndOnlyTheExactAbortResumesEdits() throws {
        let fixture = try Fixture()
        let pending = try fixture.pendingMove()
        try fixture.store.beginInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim)
        try fixture.store.authorizeInitiatingReplacementClaim(for: fixture.binding, claim: fixture.claim)
        let reopened = try fixture.reopen()
        try reopened.beginInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim)
        #expect(try reopened.initiatingReplacementHold(for: fixture.binding)?.claimMayHaveBeenSubmitted == true)
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.releaseInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim,
                                                          authenticatedHead: fixture.claim.expected)
        }
        _ = try reopened.observeBookingSyncHead(fixture.staged, for: fixture.binding, verifiedAccount: fixture.binding.account)
        let unrelatedAbort = fixture.claim.replacement.replacingPhase(.active(fixture.binding.generation), disposition: .aborted(UUID()))
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.releaseInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim,
                                                          authenticatedHead: .init(head: unrelatedAbort, changeTag: "unrelated"))
        }
        _ = try reopened.observeBookingSyncHead(fixture.aborted, for: fixture.binding, verifiedAccount: fixture.binding.account)
        #expect(try reopened.bookingSyncWriteFence(for: fixture.binding)?.isRestorePending == false)
        #expect(try reopened.initiatingReplacementHold(for: fixture.binding) != nil)
        try reopened.releaseInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim, authenticatedHead: fixture.aborted)
        #expect(try reopened.initiatingReplacementHold(for: fixture.binding) == nil)
        #expect(try reopened.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true) == [pending])
        _ = try reopened.move(appointmentID: fixture.visit.id, to: Fixture.time(at: 840))
    }

    @Test func anUnassignedPricePlanDoesNotPreventOpeningAHeldStore() throws {
        let fixture = try Fixture(pricingBeforeAssignment: true)
        try fixture.store.beginInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim)
        let reopened = try fixture.reopen()
        #expect(try reopened.clientProfile(id: fixture.visit.client.id).details.soloPricingPlanID == nil)
        try reopened.releaseInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim,
                                                      authenticatedHead: fixture.claim.expected)
        let active = try fixture.reopen()
        #expect(try active.clientProfile(id: fixture.visit.client.id).details.soloPricingPlanID != nil)
    }

    @Test func failedHoldWriteAndForeignClaimsDoNotCommitLocalApproval() throws {
        let fixture = try Fixture()
        let original = try fixture.store.bookingSyncWriteFence(for: fixture.binding)
        try fixture.store.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER interrupt_replacement_hold BEFORE INSERT ON practice_initiating_replacement_hold
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try fixture.store.beginInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim)
        }
        #expect(try fixture.store.initiatingReplacementHold(for: fixture.binding) == nil)
        #expect(try fixture.store.bookingSyncWriteFence(for: fixture.binding) == original)
        try fixture.store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_replacement_hold") }

        let unrelated = PracticeSyncHead(account: fixture.binding.account, practiceID: UUID(),
            phase: fixture.claim.replacement.phase, highestAllocatedGeneration: fixture.attempt.target.number)
        let claim = PracticeSyncRestoreChange(expected: fixture.claim.expected, replacement: unrelated)
        #expect(throws: PracticeSyncError.wrongPractice) {
            try fixture.store.beginInitiatingReplacementHold(for: fixture.binding, claim: claim)
        }
        #expect(try fixture.store.initiatingReplacementHold(for: fixture.binding) == nil)
        _ = try fixture.pendingMove()

        try fixture.store.beginInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim)
        try fixture.store.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER interrupt_replacement_authorization BEFORE UPDATE ON practice_initiating_replacement_hold
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try fixture.store.authorizeInitiatingReplacementClaim(for: fixture.binding, claim: fixture.claim)
        }
        let reopened = try fixture.reopen()
        #expect(try reopened.initiatingReplacementHold(for: fixture.binding)?.claimMayHaveBeenSubmitted == false)
        try reopened.releaseInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim, authenticatedHead: fixture.claim.expected)
        #expect(try reopened.initiatingReplacementHold(for: fixture.binding) == nil)
    }

    @Test func anAbortCannotReleaseAnIrreversibleCloudCutover() throws {
        let fixture = try Fixture()
        try fixture.store.beginInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim)
        try fixture.store.authorizeInitiatingReplacementClaim(for: fixture.binding, claim: fixture.claim)
        let cutover = fixture.claim.replacement.replacingPhase(.cutover(fixture.attempt))
        _ = try fixture.store.observeBookingSyncHead(.init(head: cutover, changeTag: "cutover"), for: fixture.binding,
                                                     verifiedAccount: fixture.binding.account)
        #expect(throws: PracticeSyncError.invalidHead) {
            try fixture.store.releaseInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim, authenticatedHead: fixture.aborted)
        }
        #expect(try fixture.store.initiatingReplacementHold(for: fixture.binding)?.claimMayHaveBeenSubmitted == true)
        #expect(try fixture.store.bookingSyncWriteFence(for: fixture.binding)?.isRestorePending == true)
    }

    @Test func failedAdoptionLeavesTheHoldAndVerifiedAdoptionClearsItAtomically() throws {
        let fixture = try Fixture()
        let pending = try fixture.pendingMove()
        try fixture.store.beginInitiatingReplacementHold(for: fixture.binding, claim: fixture.claim)
        try fixture.store.authorizeInitiatingReplacementClaim(for: fixture.binding, claim: fixture.claim)
        let unsupported = PracticeSyncOperation(id: UUID(), recordType: "unknown-example", payloadJSON: "{}")
        let badTail = PracticeSyncStoredOperation(operation: unsupported, address: fixture.target.address(for: unsupported.id), isBaseline: false)
        let invalid = PracticeSyncDownload(binding: fixture.target, baseline: fixture.baseline, laterOperations: [badTail])
        #expect(throws: PracticeSyncImportError.unsupportedStream(unsupported.recordType)) {
            try fixture.store.adoptVerifiedReplacement(invalid, from: fixture.binding, authenticatedHead: fixture.published)
        }
        let reopened = try fixture.reopen()
        #expect(try reopened.initiatingReplacementHold(for: fixture.binding)?.claimMayHaveBeenSubmitted == true)
        #expect(try reopened.bookingSyncWriteFence(for: fixture.binding)?.isRestorePending == true)
        #expect(try reopened.appointments().first?.time == Fixture.time(at: 720))

        let verified = PracticeSyncDownload(binding: fixture.target, baseline: fixture.baseline, laterOperations: [])
        try reopened.adoptVerifiedReplacement(verified, from: fixture.binding, authenticatedHead: fixture.published)
        let replacement = try fixture.reopen()
        #expect(try replacement.initiatingReplacementHold(for: fixture.target) == nil)
        #expect(try replacement.appointments() == [fixture.visit])
        let recovery = try replacement.db.read { try PracticeObsoletePendingInventory.items(from: fixture.binding, accessedFrom: fixture.target, in: $0) }
        #expect(recovery.contains { $0.id == pending.operation.id })
        _ = try replacement.move(appointmentID: fixture.visit.id, to: Fixture.time(at: 840))
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let store: PracticeStore
        let binding: PracticeSyncBinding
        let claim: PracticeSyncRestoreChange
        let baseline: PracticeSyncBaseline
        let visit: Appointment

        init(pricingBeforeAssignment: Bool = false) throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            let client = try seed.addClient(name: "Avery Example")
            visit = try seed.book(clientID: client.id, at: Self.time(at: 540))
            if pricingBeforeAssignment {
                let pricing = SessionPricing(durations: [60], maximumPeople: 1, plans: [.init(name: "Example")])
                let fact = LedgerEntry.Fact.billing(.init(change: .sessionPricing(pricing)))
                try seed.db.write {
                    try LedgerRecords.append(.init(id: UUID(), clientID: nil, recordedAt: Self.now(), fact: fact), in: $0)
                }
            }
            let capture = try seed.captureInitialSyncSource()
            baseline = capture.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development, userRecordName: "FakeRestoreOwner")
            let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline)
            let binding = PracticeSyncBinding(account: account, practiceID: capture.practiceID, generation: generation)
            self.binding = binding
            store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: Self.now)
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            let current = PracticeSyncHeadRevision(head: .init(account: account, practiceID: capture.practiceID,
                phase: .active(generation), highestAllocatedGeneration: generation.number,
                latestDisposition: .published(UUID())), changeTag: "original")
            var evidence = PracticeSyncRestoreEvidence(accepted: binding)
            try evidence.observe(current, verifiedAccount: account)
            claim = try PracticeSyncRestore.claim(baseline, replacing: binding, using: evidence)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        var attempt: PracticeSyncHead.Attempt {
            guard case .staging(let attempt) = claim.replacement.phase else { preconditionFailure("Expected a restore claim") }
            return attempt
        }

        var target: PracticeSyncBinding { .init(account: binding.account, practiceID: binding.practiceID, generation: attempt.target) }
        var staged: PracticeSyncHeadRevision { .init(head: claim.replacement, changeTag: "staged") }
        var aborted: PracticeSyncHeadRevision {
            .init(head: claim.replacement.replacingPhase(.active(binding.generation), disposition: .aborted(attempt.id)), changeTag: "aborted")
        }
        var published: PracticeSyncHeadRevision {
            .init(head: claim.replacement.replacingPhase(.active(target.generation), disposition: .published(attempt.id)), changeTag: "published")
        }

        func reopen() throws -> PracticeStore {
            try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: Self.now)
        }

        func pendingMove() throws -> PracticeSyncStoredOperation {
            _ = try store.move(appointmentID: visit.id, to: Self.time(at: 720))
            return try #require(try store.pendingBookingSyncOperations(for: binding).first)
        }

        static func time(at minute: Int) throws -> AppointmentTime {
            try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: minute, zone: .gmt, duration: 60)
        }

        private static func now() -> Date { Date(timeIntervalSince1970: 1_796_300_000) }
    }
}
