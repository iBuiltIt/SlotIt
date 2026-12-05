import Foundation
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

@Suite struct DevelopmentRecurringStopChoiceSyncTests {
    @Test @MainActor func theEndDateOptionDispatchesEligibleStopsAndChoicesAndKeepsMixedAcknowledgmentsAtomic() async throws {
        let fixture = try Fixture()
        let store = fixture.store
        let binding = fixture.binding
        let ready = try fixture.prepareChoice()
        let exact = try #require(store.pendingRecurringStopChoiceSyncOperations(for: binding).first)
        let firstStop = try fixture.prepareFirstStop()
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
        let endDatesOnly = DevelopmentPracticeSyncStore(store: store, binding: binding, includesClientProfiles: false, includesRecurringStopChoices: true,
                                                        observedWriteAccess: { _ in }, hasAccess: { true })
        let ordinary = try await defaults.pendingOperations(for: binding)
        let plan = try #require(ordinary.first(where: { $0.operation.id == localPlan.id }))
        #expect(plan.operation.recordType == PracticeRecurringAttendeeWire.planType)
        #expect(ordinary == [profile, plan])
        #expect(try await endDatesOnly.pendingOperations(for: binding) == [firstStop, exact, plan])
        #expect(try await enabled.pendingOperations(for: binding) == [profile, firstStop, exact, plan])
        #expect(exact.operation.id == ready.id && exact.operation.recordType == PracticeRecurringStopChoices.recordType)
        #expect(firstStop.operation.recordType == PracticeRecurringAttendeeWire.stopType)

        try await defaults.acknowledgeOperations([firstStop, exact], for: binding)
        try store.acknowledgePracticeSyncOperations([firstStop.address, exact.address], for: binding)
        #expect(try await enabled.pendingOperations(for: binding) == [profile, firstStop, exact, plan])

        let unequal = fixture.unequalReceipt(exact)
        await #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try await enabled.acknowledgeOperations([plan, profile, firstStop, unequal], for: binding)
        }
        #expect(try await enabled.pendingOperations(for: binding) == [profile, firstStop, exact, plan])
        #expect(try await store.db.read { try PracticeBookingSync.variants(for: firstStop.operation.id, in: $0).isEmpty })
        try await enabled.acknowledgeOperations([profile, firstStop, exact, plan], for: binding)
        try await enabled.acknowledgeOperations([profile, firstStop, exact, plan], for: binding)
        let stopAfterPlan = try await enabled.pendingOperations(for: binding)
        #expect(stopAfterPlan.map(\.operation.recordType) == [PracticeRecurringAttendeeWire.stopType])
        let stop = try #require(stopAfterPlan.first)
        let effectiveDate = try #require(localStop.schedule.stoppedBefore)
        #expect(try PracticeRecurringAttendeeWire.decode(stop, in: store.timeZone) ==
            .stop(.init(planID: localPlan.id, effectiveDate: effectiveDate)))
        try await enabled.acknowledgeOperations(stopAfterPlan, for: binding)
        #expect(try await enabled.pendingOperations(for: binding).isEmpty)
        #expect(try await store.db.read { try PracticeBookingSync.variants(for: firstStop.operation.id, in: $0) } == [firstStop])
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: binding).isEmpty)
        #expect(try store.scheduledDropInPlans(for: fixture.slot.seriesID).contains { $0.id == localPlan.id })
    }

    @Test @MainActor func theEnabledChoiceRespectsTheRestoreAndIdentityHolds() async throws {
        let fixture = try Fixture()
        let store = fixture.store
        let binding = fixture.binding
        _ = try fixture.prepareChoice()
        let adapter = DevelopmentPracticeSyncStore(store: store, binding: binding, includesClientProfiles: false, includesRecurringStopChoices: true,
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

    @Test(arguments: [false, true])
    @MainActor func aSameIDServerRaceQuarantinesAnEnrolledFirstStopWithoutAReceipt(differentDate: Bool) async throws {
        let fixture = try Fixture()
        let store = fixture.store
        let binding = fixture.binding
        let local = try fixture.prepareFirstStop()
        let adapter = DevelopmentPracticeSyncStore(store: store, binding: binding, includesClientProfiles: false, includesRecurringStopChoices: true,
                                                   observedWriteAccess: { _ in }, hasAccess: { true })
        #expect(try await adapter.pendingOperations(for: binding) == [local])
        #expect(try await store.db.read { try PracticeBookingSync.variants(for: local.operation.id, in: $0).isEmpty })
        let before = try store.reviewRecurringAttendeeStops(for: fixture.activePlan.id, binding: binding)

        let remote: PracticeSyncStoredOperation
        if differentDate {
            let stop = PracticeRecurringAttendeeWire.Stop(planID: fixture.activePlan.id, effectiveDate: "2026-12-10")
            remote = fixture.entry(try PracticeRecurringAttendeeWire.stop(stop).operation(id: local.operation.id))
        } else {
            remote = fixture.unequalReceipt(local)
        }
        #expect(try !PracticeSyncEngineRecords.receiptMatches(local, remote))
        await #expect(throws: PracticeSyncError.headChanged) {
            try await adapter.quarantineCollision(local: remote, remote: local, for: binding)
        }
        #expect(try await adapter.pendingOperations(for: binding) == [local])

        try await adapter.quarantineCollision(local: local, remote: remote, for: binding)
        #expect(try await adapter.pendingOperations(for: binding).isEmpty)
        let variants = try await store.db.read { try PracticeBookingSync.variants(for: local.operation.id, in: $0) }
        #expect(variants.count == 2 && variants.contains(local) && variants.contains(remote))
        let after = try store.reviewRecurringAttendeeStops(for: fixture.activePlan.id, binding: binding)
        #expect(after.status == .identityConflict)
        #expect(after.visibleHeadID == before.visibleHeadID && after.visibleStopDate == before.visibleStopDate)
        #expect(try store.bookingSyncCollisionCount(for: binding) == 1)

        let unrelated = try fixture.planRoot(id: UUID())
        try await adapter.applyReceivedOperations([remote, unrelated], for: binding)
        #expect(try store.scheduledDropInPlans(for: fixture.slot.seriesID).contains { $0.id == unrelated.operation.id })
        #expect(try await adapter.replayBlockReason(for: binding) == nil)
        try await adapter.acknowledgeOperations([local], for: binding)
        #expect(try await store.db.read {
            try PracticeRecurringAttendeeOutbox.enrolled(local.operation.id, for: binding, in: $0)
        } == local)
        #expect(throws: RecurringAttendeeReplayError.portableEvidenceRequired) { try store.captureInitialSyncSource() }
    }

    private struct Fixture {
        let store: PracticeStore
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let slot: StandingSlot
        let host: Client
        let planID: UUID
        let initialStopID: UUID
        let activePlan: ScheduledDropInPlan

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
            activePlan = try seed.previewScheduledDropIn(slotID: slot.id, person: .guest, startDate: start.civilDate,
                                                         ending: .through("2027-01-07"), id: UUID())
            try seed.saveScheduledDropIn(activePlan)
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
            let first = try stop(id, on: "2026-12-01")
            let second = try stop(id, on: "2026-12-12")
            try store.applyReceivedPracticeSyncOperations([first, planRoot(id: id), second], for: binding)
            let choice = try store.resolveRecurringAttendeeStop(for: id, keeping: first.operation.id,
                expectedHeads: [first.operation.id, second.operation.id], binding: binding)
            try store.applyReceivedPracticeSyncOperations([stop(id, on: "2026-12-19")], for: binding)
            return choice
        }

        func prepareFirstStop() throws -> PracticeSyncStoredOperation {
            try store.endScheduledDropIn(activePlan)
            return try #require(store.pendingRecurringFirstStopSyncOperations(for: binding).first)
        }

        func planRoot(id: UUID) throws -> PracticeSyncStoredOperation {
            let plan = PracticeRecurringAttendeeWire.Plan(seriesID: slot.seriesID, groupID: nil, soloHostID: host.id,
                clientID: nil, startDate: "2026-11-26", visitCount: nil, endDate: "2027-01-07", usesOwnSessions: false)
            return try entry(PracticeRecurringAttendeeWire.plan(plan).operation(id: id))
        }

        func unequalReceipt(_ exact: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
            entry(PracticeSyncOperation(id: exact.operation.id, recordType: exact.operation.recordType,
                payloadJSON: String(exact.operation.payloadJSON.dropLast()) + #", "unknown":1.00000000000000000001}"#))
        }

        private func stop(_ planID: UUID, on date: String) throws -> PracticeSyncStoredOperation {
            let stop = PracticeRecurringAttendeeWire.Stop(planID: planID, effectiveDate: date)
            return try entry(PracticeRecurringAttendeeWire.stop(stop).operation(id: stop.id))
        }

        func entry(_ operation: PracticeSyncOperation) -> PracticeSyncStoredOperation {
            PracticeSyncStoredOperation(operation: operation, address: binding.address(for: operation.id), isBaseline: false)
        }
    }
}
