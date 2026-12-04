import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSyncLocalStoreTests {
    private let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test",
                                              environment: .development, userRecordName: "FakeOwner")
    private let otherAccount = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test",
                                                   environment: .development, userRecordName: "SecondFakeOwner")

    @Test func stageSurvivesReopenAndAnInterruptedFinalizationKeepsEveryIntent() async throws {
        let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let url = temporary.appending(path: "practice.sqlite")
        let start = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 600, zone: .gmt, duration: 60)
        let later = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 720, zone: .gmt, duration: 60)
        let mac = try PracticeStore(url: url, initialTimeZone: .gmt, now: { later.start })
        let fake = try mac.addClient(name: "Avery Example")
        let visit = try mac.book(clientID: fake.id, at: start)
        try mac.saveSessionNote("Fake saved note", for: visit.id, expectedRevisionID: nil)
        let row = try #require(mac.sessionVisits(for: fake.id, projecting: []).first)
        let attention = try #require(row.attentionIssues(at: later.start).first)
        let nextDay = try AppointmentTime(civilDate: "2026-12-04", minuteOfDay: 600, zone: .gmt, duration: 60)
        try mac.setSessionAttention(attention, for: fake.id, on: row, sleepUntil: nextDay.start)
        let firstRecurring = try AppointmentTime(civilDate: "2026-11-26", minuteOfDay: 900, zone: .gmt, duration: 60)
        let slot = try mac.addStandingSlot(clientID: fake.id, startingAt: firstRecurring)
        let recurring = try mac.previewScheduledDropIn(slotID: slot.id, person: .guest, startDate: firstRecurring.civilDate,
                                                       ending: .through("2027-01-07"), id: UUID())
        try mac.saveScheduledDropIn(recurring)
        let ended = try mac.endScheduledDropIn(recurring)
        let endDate = try #require(ended.schedule.stoppedBefore)
        let initialStopID = ScheduledDropIns.initialStopID(scheduleID: recurring.id, date: endDate)
        let source = try mac.captureInitialSyncSource()
        let initializer = makeInitializer(for: mac)
        await #expect(throws: StopAfterJournal.interrupted) {
            try await initializer.publish(account: account, practiceID: source.practiceID, zoneOwnerName: account.userRecordName,
                                          source: source.baseline)
        }

        let reopened = try PracticeStore(url: url, initialTimeZone: .gmt, now: { start.start })
        let local = reopened.syncInitializationStore
        #expect(try local.areEditsPaused())
        #expect(throws: PracticeSyncError.wrongAccount) { try local.initializationState(for: otherAccount) }
        #expect(throws: DatabaseError.self) { try reopened.book(clientID: fake.id, at: later) }
        #expect(throws: DatabaseError.self) { try reopened.addClient(name: "Robin Example") }
        #expect(try reopened.appointments() == [visit])
        #expect(try reopened.clients() == [fake])
        #expect(try pendingCounts(reopened) == [1, 1, 1, 1])

        let journal = try #require(local.initializationState(for: account).journal)
        let head = journal.stagingHead
        guard case .staging(let attempt) = head.phase else { Issue.record("Expected a staging journal"); return }
        let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID, generation: attempt.target)
        let unrelatedAttempt = head.replacingPhase(.active(attempt.target), disposition: .published(UUID()))
        #expect(throws: PracticeSyncError.headChanged) {
            try local.finalizeInitialization(binding, activeHead: PracticeSyncHeadRevision(head: unrelatedAttempt, changeTag: "2"))
        }
        let active = head.replacingPhase(.active(attempt.target), disposition: .published(attempt.id))
        let activeRevision = PracticeSyncHeadRevision(head: active, changeTag: "3")

        try await reopened.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_local_acceptance BEFORE UPDATE OF recurring_baseline_membership ON practice_sync_state
                BEGIN SELECT RAISE(ABORT, 'test interrupted acceptance'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try local.finalizeInitialization(binding, activeHead: activeRevision) }
        #expect(try pendingCounts(reopened) == [1, 1, 1, 1])
        #expect(try local.areEditsPaused())
        #expect(try local.initializationState(for: account).acceptedBinding == nil)
        #expect(try await reopened.db.read { try PracticeRecurringBaselineMembership.read(for: binding, in: $0) } == nil)
        #expect(try await reopened.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM scheduled_drop_in_stop_outbox") } == [initialStopID])
        try await reopened.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_local_acceptance") }

        try local.finalizeInitialization(binding, activeHead: activeRevision)
        #expect(try local.initializationState(for: account).journal == nil)
        #expect(try local.initializationState(for: account).acceptedBinding == binding)
        #expect(try !local.areEditsPaused())
        #expect(try pendingCounts(reopened) == [0, 0, 0, 0])
        #expect(try reopened.appointments() == [visit])
        let membership = try #require(try await reopened.db.read { try PracticeRecurringBaselineMembership.read(for: binding, in: $0) })
        #expect(membership.contains(recurring.id, as: .plan))
        #expect(membership.contains(initialStopID, as: .stop))
        #expect(try await reopened.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM scheduled_drop_in_stop_outbox") }.isEmpty)

        let second = PracticeRecurringAttendeeWire.Stop(planID: recurring.id, effectiveDate: "2026-12-12")
        let operation = try PracticeRecurringAttendeeWire.stop(second).operation(id: second.id)
        try reopened.applyReceivedPracticeSyncOperations([.init(operation: operation, address: binding.address(for: second.id),
                                                                isBaseline: false)], for: binding)
        let choice = try reopened.resolveRecurringAttendeeStop(for: recurring.id, keeping: second.id,
            expectedHeads: [initialStopID, second.id], binding: binding)
        #expect(try reopened.pendingRecurringStopChoiceSyncOperations(for: binding).map(\.operation.id) == [choice.id])
        _ = try reopened.book(clientID: fake.id, at: later)
        try local.finalizeInitialization(binding, activeHead: activeRevision)
        #expect(try pendingCounts(reopened) == [1, 0, 0, 0])
    }

    @Test func initializationIndexesStandingProofEvenWhenNoPlansExist() async throws {
        let store = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        let owner = try store.addClientProfile(name: "Taylor Example")
        let first = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot = try store.addStandingSlot(clientID: owner.client.id, startingAt: first)
        let source = try store.captureInitialSyncSource()
        await #expect(throws: StopAfterJournal.interrupted) {
            try await makeInitializer(for: store).publish(account: account, practiceID: source.practiceID,
                                                          zoneOwnerName: account.userRecordName, source: source.baseline)
        }
        let local = store.syncInitializationStore
        let journal = try #require(local.initializationState(for: account).journal)
        guard case .staging(let attempt) = journal.stagingHead.phase else { Issue.record("Expected a staging journal"); return }
        let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID, generation: attempt.target)
        let head = journal.stagingHead.replacingPhase(.active(attempt.target), disposition: .published(attempt.id))
        let active = PracticeSyncHeadRevision(head: head, changeTag: "verified initialization")
        let operations = source.baseline.operations.filter { $0.id == slot.id || $0.id == owner.revisionID }

        try await store.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER interrupt_standing_proof BEFORE UPDATE OF recurring_baseline_membership ON practice_sync_state
                BEGIN SELECT RAISE(ABORT, 'test interrupted proof'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try local.finalizeInitialization(binding, activeHead: active) }
        #expect(try local.initializationState(for: account).acceptedBinding == nil)
        #expect(try await store.db.read { try UUID.fetchAll($0, sql: "SELECT standing_id FROM personal_standing_slot_outbox") } == [slot.id])
        #expect(try await store.db.read { try PracticeRecurringBaselineMembership.read(for: binding, in: $0) } == nil)

        try await store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_standing_proof") }
        try local.finalizeInitialization(binding, activeHead: active)
        let membership = try #require(try await store.db.read { try PracticeRecurringBaselineMembership.read(for: binding, in: $0) })
        #expect(membership.soloStandingProof(for: slot.id) == .init(ownerClientID: owner.client.id, ownerRootID: owner.revisionID,
                                                                    digest: try PracticeSyncBaseline(operations: operations).digest))
        #expect(try await store.db.read { try UUID.fetchAll($0, sql: "SELECT standing_id FROM personal_standing_slot_outbox") }.isEmpty)
    }

    @Test func staleSourceRefusesTheJournalAndLeavesLocalEditingAvailable() async throws {
        let practice = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        let source = try practice.captureInitialSyncSource()
        _ = try practice.addClient(name: "Avery Example")
        let initializer = makeInitializer(for: practice)
        await #expect(throws: PracticeSyncError.sourceChanged) {
            try await initializer.publish(account: account, practiceID: source.practiceID, zoneOwnerName: account.userRecordName,
                                          source: source.baseline)
        }
        #expect(try practice.syncInitializationStore.initializationState(for: account).journal == nil)
        #expect(try !practice.syncInitializationStore.areEditsPaused())
        _ = try practice.addClient(name: "Robin Example")
        #expect(try practice.clients().count == 2)
    }

    @Test func stateWritesUseTheSameOwnerAndPreviouslyReadState() throws {
        let practice = try PracticeStore(inMemoryWith: .gmt, now: Date.init)
        let local = practice.syncInitializationStore
        let unbound = try local.initializationState(for: account)
        let observed = PracticeSyncInitializationState(hasObservedHead: true)
        try local.saveInitializationState(observed, for: account, replacing: unbound)
        #expect(try local.initializationState(for: account) == observed)
        #expect(throws: PracticeSyncError.headChanged) {
            try local.saveInitializationState(observed, for: account, replacing: unbound)
        }
        #expect(throws: PracticeSyncError.invalidHead) {
            try local.saveInitializationState(unbound, for: account, replacing: observed)
        }
        #expect(throws: PracticeSyncError.wrongAccount) {
            try local.saveInitializationState(observed, for: otherAccount, replacing: unbound)
        }
    }

    @Test func publicationIndexesOnlyUnusedSingleSessionPersonalPurchases() async throws {
        let store = try PracticeStore(inMemoryWith: .gmt, now: { Date(timeIntervalSince1970: 1_798_560_000) })
        let client = try store.addClient(name: "Taylor Example")
        let plan = SessionPricing.Plan(name: "Example Rates", prices: [.init(duration: 60, people: 1, cents: 8_800)])
        try store.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
        let package = GroupPackage(duration: 60, people: 1)
        let used = UUID(), unused = UUID(), multiple = UUID()
        for (id, date, quantity) in [(used, "2026-11-25", 1), (unused, "2026-11-26", 1), (multiple, "2026-11-27", 2)] {
            let offer = try store.packagePurchaseOffer(for: .personal(client.id))
            let quote = try #require(offer.quote(package, sessions: quantity, date: date, planID: plan.id))
            try store.recordPackagePurchase(quote, for: .personal(client.id), id: id)
        }
        let booked = try store.book(clientID: client.id, at: AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 540, zone: .gmt, duration: 60))
        let decision = try store.recordAttendance(.init(.attended), for: booked)
        #expect(decision.packagePayment == .prepaid(used))
        let source = try store.captureInitialSyncSource()
        await #expect(throws: StopAfterJournal.interrupted) {
            try await makeInitializer(for: store).publish(account: account, practiceID: source.practiceID,
                zoneOwnerName: account.userRecordName, source: source.baseline)
        }
        let local = store.syncInitializationStore
        let journal = try #require(try local.initializationState(for: account).journal)
        let staging = journal.stagingHead
        guard case .staging(let attempt) = staging.phase else { Issue.record("Expected a staging journal"); return }
        let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID, generation: attempt.target)
        let active = PracticeSyncHeadRevision(head: staging.replacingPhase(.active(attempt.target), disposition: .published(attempt.id)),
                                              changeTag: "Fake published baseline")

        try await store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_package_membership BEFORE UPDATE OF direct_prepaid_baseline_membership ON practice_sync_state
                BEGIN SELECT RAISE(ABORT, 'Fake interrupted membership'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try local.finalizeInitialization(binding, activeHead: active) }
        #expect(try local.initializationState(for: account).journal != nil)
        #expect(try local.initializationState(for: account).acceptedBinding == nil)
        #expect(try local.areEditsPaused())
        try await store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_package_membership") }
        try local.finalizeInitialization(binding, activeHead: active)
        #expect(try local.initializationState(for: account).acceptedBinding == binding)
        #expect(try !local.areEditsPaused())
        try await store.db.read { db in
            for (id, expected) in [(unused, true), (used, false), (multiple, false)] {
                let row = try #require(try PracticeLedgerSyncWire.stored(id, in: db))
                #expect(try PracticeDirectPrepaidBaselineMembership.confirms(row, for: binding, in: db) == expected)
            }
        }

        let changed = try PracticeSyncBaseline(operations: source.baseline.operations.map {
            $0.id == unused ? .init(id: $0.id, recordType: $0.recordType, payloadJSON: $0.payloadJSON + "\n") : $0
        })
        #expect(changed.operations.count == source.baseline.operations.count && changed.digest != source.baseline.digest)
        await #expect(throws: PracticeSyncError.invalidBaseline) {
            try await store.db.write { try PracticeDirectPrepaidBaselineMembership.record(changed, for: binding, in: $0) }
        }
    }

    private func makeInitializer(for store: PracticeStore) -> PracticeSyncInitializer {
        PracticeSyncInitializer(transport: JournalOnlyTransport(account: account), store: store.syncInitializationStore)
    }

    private func pendingCounts(_ practice: PracticeStore) throws -> [Int] {
        try practice.db.read { db in
            try ["appointment_outbox", "practice_data_outbox", "session_note_outbox", "session_attention_outbox"].map {
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \($0)") ?? 0
            }
        }
    }
}

private enum StopAfterJournal: Error {
    case interrupted
}

private struct JournalOnlyTransport: PracticeSyncInitializationTransport {
    let account: PracticeSyncAccount

    func verifiedAccount() async throws -> PracticeSyncAccount { account }
    func head(for account: PracticeSyncAccount) async throws -> PracticeSyncHeadRevision? { nil }

    func saveHead(_ head: PracticeSyncHead, replacing revision: PracticeSyncHeadRevision?) async throws {
        throw StopAfterJournal.interrupted
    }

    func createStagingZone(_ binding: PracticeSyncBinding, under staging: PracticeSyncHeadRevision) async throws {
        throw StopAfterJournal.interrupted
    }

    func saveBaseline(_ baseline: PracticeSyncBaseline, in binding: PracticeSyncBinding,
                      under staging: PracticeSyncHeadRevision) async throws {
        throw StopAfterJournal.interrupted
    }

    func saveManifest(_ manifest: PracticeSyncManifest, under staging: PracticeSyncHeadRevision) async throws {
        throw StopAfterJournal.interrupted
    }

    func contents(of binding: PracticeSyncBinding) async throws -> PracticeSyncZoneContents? {
        throw StopAfterJournal.interrupted
    }
}
