import Foundation
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

@Suite struct DevelopmentRecurringStopChoiceSyncTests {
    @Test @MainActor func theChoiceOptionDispatchesOnlyEligibleChoicesAndKeepsMixedAcknowledgmentsAtomic() async throws {
        let fixture = try Fixture()
        let store = fixture.store
        let binding = fixture.binding
        let ready = try fixture.prepareChoice()
        let exact = try #require(store.pendingRecurringStopChoiceSyncOperations(for: binding).first)
        let stale = try fixture.prepareStaleChoice()
        let localPlan = try store.previewScheduledDropIn(slotID: fixture.slot.id, person: .guest,
            startDate: "2026-11-26", ending: .through("2027-01-07"), id: UUID())
        try store.saveScheduledDropIn(localPlan)
        let localStop = try store.endScheduledDropIn(localPlan)
        #expect(localStop.schedule.stoppedBefore != nil)
        #expect(stale.id != ready.id)

        _ = try store.addClientProfile(name: "Avery Example")
        let profile = try #require(store.pendingProfileSyncOperations(for: binding).first)
        let defaults = DevelopmentPracticeSyncStore(store: store, binding: binding, includesClientProfiles: true,
                                                    observedWriteAccess: { _ in }, hasAccess: { true })
        let enabled = DevelopmentPracticeSyncStore(store: store, binding: binding, includesClientProfiles: true,
                                                   includesRecurringStopChoices: true, observedWriteAccess: { _ in },
                                                   hasAccess: { true })
        let choicesOnly = DevelopmentPracticeSyncStore(store: store, binding: binding, includesRecurringStopChoices: true,
                                                       observedWriteAccess: { _ in }, hasAccess: { true })
        #expect(try await defaults.pendingOperations(for: binding) == [profile])
        #expect(try await choicesOnly.pendingOperations(for: binding) == [exact])
        #expect(try await enabled.pendingOperations(for: binding) == [profile, exact])
        #expect(exact.operation.id == ready.id && exact.operation.recordType == PracticeRecurringStopChoices.recordType)

        try await defaults.acknowledgeOperations([exact], for: binding)
        try store.acknowledgePracticeSyncOperations([exact.address], for: binding)
        #expect(try await enabled.pendingOperations(for: binding) == [profile, exact])

        let unequal = fixture.unequalReceipt(exact)
        await #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try await enabled.acknowledgeOperations([profile, unequal], for: binding)
        }
        #expect(try await enabled.pendingOperations(for: binding) == [profile, exact])
        try await enabled.acknowledgeOperations([profile, exact], for: binding)
        try await enabled.acknowledgeOperations([profile, exact], for: binding)
        #expect(try await enabled.pendingOperations(for: binding).isEmpty)
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: binding).isEmpty)
        #expect(try store.scheduledDropInPlans(for: fixture.slot.seriesID).contains { $0.id == localPlan.id })
    }

    @Test @MainActor func theEnabledChoiceRespectsTheRestoreAndIdentityHolds() async throws {
        let fixture = try Fixture()
        let store = fixture.store
        let binding = fixture.binding
        _ = try fixture.prepareChoice()
        let adapter = DevelopmentPracticeSyncStore(store: store, binding: binding, includesRecurringStopChoices: true,
                                                   observedWriteAccess: { _ in }, hasAccess: { true })
        let exact = try #require(try await adapter.pendingOperations(for: binding).first)
        let target = PracticeSyncGeneration(number: 2, zone: .init(ownerName: binding.account.userRecordName),
                                            baseline: fixture.baseline)
        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: target, prior: binding.generation)
        let staging = PracticeSyncHead(account: binding.account, practiceID: binding.practiceID, phase: .staging(attempt),
                                       highestAllocatedGeneration: target.number)
        #expect(try await adapter.observeHead(.init(head: staging, changeTag: "fake stage"), for: binding,
                                              verifiedAccount: binding.account) == .restoring)
        #expect(try await adapter.pendingOperations(for: binding).isEmpty)
        await #expect(throws: PracticeSyncError.headChanged) {
            try await adapter.acknowledgeOperations([exact], for: binding)
        }
        let aborted = staging.replacingPhase(.active(binding.generation), disposition: .aborted(attempt.id))
        #expect(try await adapter.observeHead(.init(head: aborted, changeTag: "fake abort"), for: binding,
                                              verifiedAccount: binding.account) == .active)
        #expect(try await adapter.pendingOperations(for: binding) == [exact])
        try await adapter.quarantineCollision(local: exact, remote: fixture.unequalReceipt(exact), for: binding)
        #expect(try await adapter.pendingOperations(for: binding).isEmpty)
    }

    private struct Fixture {
        let store: PracticeStore
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let slot: StandingSlot
        let host: Client
        let planID: UUID
        let initialStopID: UUID

        init() throws {
            let start = try AppointmentTime(civilDate: "2026-11-26", minuteOfDay: 540, zone: .gmt, duration: 60)
            let now = try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: 720, zone: .gmt, duration: 60).end
            let seed = try PracticeStore(inMemoryWith: .gmt, now: { now })
            host = try seed.addClient(name: "Taylor Example")
            slot = try seed.addStandingSlot(clientID: host.id, startingAt: start)
            let plan = try seed.previewScheduledDropIn(slotID: slot.id, person: .guest, startDate: start.civilDate,
                                                       ending: .through("2027-01-07"), id: UUID())
            try seed.saveScheduledDropIn(plan)
            let ended = try seed.endScheduledDropIn(plan)
            planID = plan.id
            initialStopID = try ScheduledDropIns.initialStopID(scheduleID: plan.id, date: #require(ended.schedule.stoppedBefore))
            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakeChoiceOwner")
            let accepted = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            binding = accepted
            store = try PracticeStore(inMemoryWith: .gmt, now: { now })
            let contents = PracticeSyncZoneContents(manifest: .init(binding: accepted), operations: baseline.operations.map {
                .init(operation: $0, address: accepted.address(for: $0.id), isBaseline: true)
            })
            try store.importInitialSyncBaseline(contents, for: accepted)
        }

        func prepareChoice() throws -> RecurringAttendeeStopSelection {
            let later = try stop(planID, on: "2026-12-12")
            try store.applyReceivedPracticeSyncOperations([later], for: binding)
            return try store.resolveRecurringAttendeeStop(for: planID, keeping: later.operation.id,
                expectedHeads: [initialStopID, later.operation.id], binding: binding)
        }

        func prepareStaleChoice() throws -> RecurringAttendeeStopSelection {
            let id = UUID()
            let plan = PracticeRecurringAttendeeWire.Plan(seriesID: slot.seriesID, groupID: nil, soloHostID: host.id,
                clientID: nil, startDate: "2026-11-26", visitCount: nil, endDate: "2027-01-07", usesOwnSessions: false)
            let first = try stop(id, on: "2026-12-01")
            let second = try stop(id, on: "2026-12-12")
            try store.applyReceivedPracticeSyncOperations([first, entry(PracticeRecurringAttendeeWire.plan(plan).operation(id: id)),
                                                           second], for: binding)
            let choice = try store.resolveRecurringAttendeeStop(for: id, keeping: first.operation.id,
                expectedHeads: [first.operation.id, second.operation.id], binding: binding)
            try store.applyReceivedPracticeSyncOperations([stop(id, on: "2026-12-19")], for: binding)
            return choice
        }

        func unequalReceipt(_ exact: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
            entry(PracticeSyncOperation(id: exact.operation.id, recordType: exact.operation.recordType,
                payloadJSON: String(exact.operation.payloadJSON.dropLast()) + #", "unknown":1.00000000000000000001}"#))
        }

        private func stop(_ planID: UUID, on date: String) throws -> PracticeSyncStoredOperation {
            let stop = PracticeRecurringAttendeeWire.Stop(planID: planID, effectiveDate: date)
            return try entry(PracticeRecurringAttendeeWire.stop(stop).operation(id: stop.id))
        }

        private func entry(_ operation: PracticeSyncOperation) -> PracticeSyncStoredOperation {
            PracticeSyncStoredOperation(operation: operation, address: binding.address(for: operation.id), isBaseline: false)
        }
    }
}
