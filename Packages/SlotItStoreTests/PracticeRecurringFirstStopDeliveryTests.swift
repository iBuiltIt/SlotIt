import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeRecurringFirstStopDeliveryTests {
    @Test(arguments: [false, true])
    func bothPeersCanDeliverEvenWhenOneLearnsAboutTheRivalBeforeSending(reverse: Bool) throws {
        let fixture = try Fixture()
        let first = try fixture.peer(on: "2026-12-01")
        let second = try fixture.peer(on: "2026-12-12")
        try first.endScheduledDropIn(fixture.plan)
        try second.endScheduledDropIn(fixture.plan)
        let earlier = try #require(first.pendingRecurringFirstStopSyncOperations(for: fixture.binding).first)
        let later = try #require(second.pendingRecurringFirstStopSyncOperations(for: fixture.binding).first)
        #expect(earlier.operation.id != later.operation.id)
        if reverse {
            try second.applyReceivedPracticeSyncOperations([earlier], for: fixture.binding)
            #expect(try second.pendingRecurringFirstStopSyncOperations(for: fixture.binding) == [later])
        } else {
            try first.applyReceivedPracticeSyncOperations([later], for: fixture.binding)
            #expect(try first.pendingRecurringFirstStopSyncOperations(for: fixture.binding) == [earlier])
        }
        try first.applyReceivedPracticeSyncOperations([later], for: fixture.binding)
        try second.applyReceivedPracticeSyncOperations([earlier], for: fixture.binding)
        try first.acknowledgeRecurringFirstStopSyncReceipts([earlier], for: fixture.binding)
        try second.acknowledgeRecurringFirstStopSyncReceipts([later], for: fixture.binding)

        let expectedHeads = Set([earlier.operation.id, later.operation.id])
        for (store, anchor) in [(first, earlier.operation.id), (second, later.operation.id)] {
            let review = try fixture.review(in: store)
            #expect(review.status == .competingDates)
            #expect(review.visibleHeadID == anchor)
            #expect(Set(review.candidates.map(\.id)) == expectedHeads)
            #expect(try store.pendingRecurringFirstStopSyncOperations(for: fixture.binding).isEmpty)
        }
        let selection = try first.resolveRecurringAttendeeStop(for: fixture.plan.id, keeping: later.operation.id,
            expectedHeads: expectedHeads, binding: fixture.binding)
        #expect(try first.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).map(\.operation.id) == [selection.id])
    }

    @Test(arguments: [false, true])
    func aHistoricalRootSendsOnlyWhenTheCurrentLocalChoiceNeedsIt(localChoice: Bool) throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        try store.endScheduledDropIn(fixture.plan)
        let local = try #require(store.pendingRecurringFirstStopSyncOperations(for: fixture.binding).first)
        let later = try fixture.stop(on: "2026-12-12")
        try store.applyReceivedPracticeSyncOperations([later], for: fixture.binding)
        let parents = [local.operation.id, later.operation.id]
        let chosenID: UUID
        if localChoice {
            chosenID = try store.resolveRecurringAttendeeStop(for: fixture.plan.id, keeping: later.operation.id,
                expectedHeads: Set(parents), binding: fixture.binding).id
            #expect(try store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).isEmpty)
            #expect(try store.pendingRecurringFirstStopSyncOperations(for: fixture.binding) == [local])
        } else {
            chosenID = UUID()
            let choice = PracticeRecurringStopChoices.Choice(planID: fixture.plan.id, selectedHeadID: later.operation.id,
                parentIDs: parents, effectiveDate: "2026-12-12")
            let operation = try PracticeRecurringAttendeeWire.choice(choice).operation(id: chosenID)
            try store.applyReceivedPracticeSyncOperations([fixture.entry(operation)], for: fixture.binding)
            #expect(try store.pendingRecurringFirstStopSyncOperations(for: fixture.binding).isEmpty)
        }
        try store.acknowledgeRecurringFirstStopSyncReceipts([local], for: fixture.binding)
        #expect(try fixture.review(in: store).visibleHeadID == chosenID)
        #expect(try store.pendingRecurringFirstStopSyncOperations(for: fixture.binding).isEmpty)
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).map(\.operation.id) ==
            (localChoice ? [chosenID] : []))
    }

    @Test func exactAcknowledgmentRepairsNeitherHistoryNorProjectionAndRollsBackAsAUnit() throws {
        let fixture = try Fixture()
        let file = fixture.directory.appending(path: "FirstStop.sqlite")
        let store = try fixture.peer(at: file)
        let original = try store.endScheduledDropIn(fixture.plan)
        let local = try #require(store.pendingRecurringFirstStopSyncOperations(for: fixture.binding).first)
        let id = local.operation.id
        let wrong = fixture.unequal(local)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try store.acknowledgeRecurringFirstStopSyncReceipts([local, wrong], for: fixture.binding)
        }
        let retired = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: fixture.baseline))
        let foreign = PracticeSyncStoredOperation(operation: local.operation, address: retired.address(for: id), isBaseline: false)
        #expect(throws: PracticeSyncError.headChanged) {
            try store.acknowledgeRecurringFirstStopSyncReceipts([foreign], for: fixture.binding)
        }

        try store.db.write { try $0.execute(sql: """
            CREATE TRIGGER fail_first_stop_ack BEFORE DELETE ON scheduled_drop_in_stop_outbox
            BEGIN SELECT RAISE(ABORT, 'fake receipt interruption'); END
            """) }
        #expect(throws: DatabaseError.self) {
            try store.acknowledgeRecurringFirstStopSyncReceipts([local], for: fixture.binding)
        }
        let reopened = try PracticeStore(url: file, now: { Date(timeIntervalSince1970: 1_797_076_800) })
        #expect(try reopened.pendingRecurringFirstStopSyncOperations(for: fixture.binding) == [local])
        #expect(try reopened.db.read { try PracticeBookingSync.variants(for: id, in: $0).isEmpty })
        #expect(try reopened.db.read { try PracticeRecurringStopChoices.rootEvidence(for: id, in: $0) } == nil)
        try reopened.db.write { try $0.execute(sql: "DROP TRIGGER fail_first_stop_ack") }

        try reopened.acknowledgeRecurringFirstStopSyncReceipts([local, local], for: fixture.binding)
        let afterAck = try PracticeStore(url: file, now: { Date(timeIntervalSince1970: 1_797_076_800) })
        try afterAck.acknowledgeRecurringFirstStopSyncReceipts([local], for: fixture.binding)
        #expect(try afterAck.db.read { try PracticeBookingSync.variants(for: id, in: $0) } == [local])
        #expect(try afterAck.db.read { try PracticeRecurringStopChoices.rootEvidence(for: id, in: $0) } == local.operation.payloadJSON)
        #expect(try afterAck.pendingRecurringFirstStopSyncOperations(for: fixture.binding).isEmpty)
        #expect(try afterAck.endScheduledDropIn(fixture.plan) == original)
        #expect(try fixture.review(in: afterAck).visibleHeadID == id)
    }

    @Test func anExactLocalPlanIntentIsNotPlanProofButAnAcceptedOrdinaryPlanIs() throws {
        let fixture = try Fixture(includePlanInBaseline: false)
        let local = try fixture.peer()
        try local.saveScheduledDropIn(fixture.plan)
        try local.endScheduledDropIn(fixture.plan)
        let planEnvelope = try #require(try local.db.read {
            try PracticeRecurringAttendeeOutbox.enrolled(fixture.plan.id, for: fixture.binding, in: $0)
        })
        let rawStop = try #require(try local.db.read {
            try PracticeRecurringAttendeeOutbox.enrolled(fixture.firstStopID, for: fixture.binding, in: $0)
        })
        #expect(try local.pendingRecurringFirstStopSyncOperations(for: fixture.binding).isEmpty)
        try local.acknowledgeRecurringFirstStopSyncReceipts([rawStop], for: fixture.binding)
        #expect(try local.db.read { try PracticeBookingSync.variants(for: fixture.firstStopID, in: $0).isEmpty })

        let peer = try fixture.peer()
        try peer.applyReceivedPracticeSyncOperations([planEnvelope], for: fixture.binding)
        try peer.endScheduledDropIn(fixture.plan)
        #expect(try peer.pendingRecurringFirstStopSyncOperations(for: fixture.binding) == [rawStop])
        #expect(try peer.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
        #expect(try peer.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
                                                       includesRecurringStopChoices: true) == [rawStop])
    }

    enum Hold: CaseIterable, Sendable { case hidden, legacyOverride, pendingRevision, quarantine, rawOnly, absentPlanProof }

    @Test(arguments: Hold.allCases)
    func unsafeOrRawOnlyStateCannotPublishOrAcknowledgeTheStop(hold: Hold) throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        if hold == .pendingRevision {
            let edit = try store.previewScheduledDropInEdit(fixture.plan, from: "2026-11-26", ending: .visits(2), id: UUID())
            try store.saveScheduledDropIn(edit)
        }
        let before = try #require(store.scheduledDropInPlans(for: fixture.plan.schedule.seriesID).first)
        _ = try store.endScheduledDropIn(before)
        let exact = try #require(try store.db.read {
            try PracticeRecurringAttendeeOutbox.enrolled(fixture.firstStopID, for: fixture.binding, in: $0)
        })
        switch hold {
        case .hidden:
            try store.db.write {
                try ScheduledDropIns.appendHistory(scheduleID: fixture.plan.id, subject: "plan".databaseValue,
                                                   visible: false, zone: .gmt, in: $0)
            }
        case .legacyOverride:
            try store.db.write {
                try ScheduledDropIns.appendHistory(scheduleID: fixture.plan.id, subject: "stop".databaseValue, zone: .gmt, in: $0)
            }
        case .pendingRevision:
            break
        case .quarantine:
            try store.applyReceivedPracticeSyncOperations([fixture.unequal(exact)], for: fixture.binding)
        case .rawOnly:
            try store.db.write { try $0.execute(sql: "DELETE FROM \(PracticeRecurringAttendeeOutbox.stopTable)") }
        case .absentPlanProof:
            try store.db.write { try $0.execute(sql: "UPDATE practice_sync_state SET recurring_baseline_membership = NULL") }
        }
        #expect(try store.pendingRecurringFirstStopSyncOperations(for: fixture.binding).isEmpty)
        try store.acknowledgeRecurringFirstStopSyncReceipts([exact], for: fixture.binding)
        #expect(try store.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM scheduled_drop_in_stop_outbox") } == [fixture.firstStopID])
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let plan: ScheduledDropInPlan
        var firstStopID: UUID { ScheduledDropIns.initialStopID(scheduleID: plan.id, date: "2026-12-01") }

        init(includePlanInBaseline: Bool = true) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let first = try Self.time("2026-11-26")
            let seed = try PracticeStore(inMemoryWith: .gmt, now: { first.end })
            let host = try seed.addClient(name: "Taylor Example")
            let slot = try seed.addStandingSlot(clientID: host.id, startingAt: first)
            plan = try seed.previewScheduledDropIn(slotID: slot.id, person: .guest, startDate: first.civilDate,
                                                   ending: .through("2027-01-07"), id: UUID())
            if includePlanInBaseline { try seed.saveScheduledDropIn(plan) }
            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakeFirstStopOwner")
            binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func time(_ date: String) throws -> AppointmentTime {
            try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        }

        func peer(on date: String = "2026-12-01", at url: URL? = nil) throws -> PracticeStore {
            let now = try Self.time(date).end
            let store: PracticeStore
            if let url { store = try PracticeStore(url: url, initialTimeZone: .gmt, now: { now }) }
            else { store = try PracticeStore(inMemoryWith: .gmt, now: { now }) }
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return store
        }

        func review(in store: PracticeStore) throws -> RecurringAttendeeStopReview {
            try store.reviewRecurringAttendeeStops(for: plan.id, binding: binding)
        }

        func stop(on date: String) throws -> PracticeSyncStoredOperation {
            let stop = PracticeRecurringAttendeeWire.Stop(planID: plan.id, effectiveDate: date)
            return try entry(PracticeRecurringAttendeeWire.stop(stop).operation(id: stop.id))
        }

        func entry(_ operation: PracticeSyncOperation) -> PracticeSyncStoredOperation {
            PracticeSyncStoredOperation(operation: operation, address: binding.address(for: operation.id), isBaseline: false)
        }

        func unequal(_ exact: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
            entry(.init(id: exact.operation.id, recordType: exact.operation.recordType,
                        payloadJSON: String(exact.operation.payloadJSON.dropLast()) + #", "future":1.00000000000001}"#))
        }
    }
}
