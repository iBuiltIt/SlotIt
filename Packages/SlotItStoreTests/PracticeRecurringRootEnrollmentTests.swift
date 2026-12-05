import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeRecurringRootEnrollmentTests {
    @Test(arguments: [false, true])
    func combinedAttendeeSaveEnrollsOnlyTheExactImmutablePlanAndFirstStop(group: Bool) throws {
        let fixture = try Fixture(group: group)
        let store = fixture.store
        let time = try Fixture.time("2026-12-03")
        let visit = try #require(fixture.slot.visit(on: time.start))
        let target = PlannedAttendeesTarget.proposal(visit)
        let review = try store.reviewPlannedAttendees(for: target)
        let draft = try store.previewScheduledDropIn(slotID: fixture.slot.id, person: .client(fixture.guest.id),
            startDate: time.civilDate, ending: .visits(3), id: UUID(), usesOwnSessions: true)
        let creation = UUID()
        try store.savePlannedAttendees([], recurringChanges: [draft], review: review, id: creation)
        try store.savePlannedAttendees([], recurringChanges: [draft], review: review, id: creation)

        let endingReview = try store.reviewPlannedAttendees(for: target)
        let end = UUID()
        try store.savePlannedAttendees([], endingRecurring: [draft.id], review: endingReview, id: end)
        try store.savePlannedAttendees([], endingRecurring: [draft.id], review: endingReview, id: end)

        let plan = PracticeRecurringAttendeeWire.Plan(seriesID: fixture.slot.seriesID, groupID: fixture.slot.group?.id,
            soloHostID: group ? nil : fixture.host.id, clientID: fixture.guest.id, startDate: time.civilDate, visitCount: 3,
            endDate: nil, usesOwnSessions: true)
        let stop = PracticeRecurringAttendeeWire.Stop(planID: draft.id, effectiveDate: "2026-12-01")
        let planEnvelope = try fixture.entry(.plan(plan), id: draft.id)
        let stopEnvelope = try fixture.entry(.stop(stop), id: stop.id)
        #expect(try fixture.enrolled(draft.id) == planEnvelope)
        #expect(try fixture.enrolled(stop.id) == stopEnvelope)
        #expect(try fixture.received(draft.id).isEmpty && fixture.received(stop.id).isEmpty)
        let pending = try store.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
                                                             includesRecurringStopChoices: true)
        let planned = pending.filter { $0.operation.recordType == PracticePlannedAttendeeSync.recordType }
        #expect(pending.count == 3)
        #expect(Set(planned.map(\.operation.id)) == [creation, end])
        #expect(pending.contains(planEnvelope))
        #expect(!pending.contains(stopEnvelope))
        #expect(try store.bookingHistory(appointmentID: visit.id).isEmpty)

        try store.applyReceivedPracticeSyncOperations([stopEnvelope, planEnvelope], for: fixture.binding)
        #expect(try fixture.received(draft.id) == [planEnvelope])
        #expect(try fixture.received(stop.id) == [stopEnvelope])
        #expect(try fixture.enrolled(draft.id) == planEnvelope && fixture.enrolled(stop.id) == stopEnvelope)
    }

    @Test func bothEnvelopeInsertFailuresRollBackAndTheCommittedBytesSurviveReopen() throws {
        let fixture = try Fixture()
        let store = fixture.store
        let plan = try fixture.previewGuest()
        let stop = PracticeRecurringAttendeeWire.Stop(planID: plan.id, effectiveDate: "2026-12-01")
        try interruptEnrollment(PracticeRecurringAttendeeOutbox.planTable, in: store)
        #expect(throws: DatabaseError.self) { try store.saveScheduledDropIn(plan) }
        #expect(try store.scheduledDropInPlans(for: fixture.slot.seriesID).isEmpty)
        #expect(try store.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM scheduled_drop_in_outbox") }.isEmpty)
        try allowEnrollment(in: store)
        try store.saveScheduledDropIn(plan)
        let originalPlan = try #require(try fixture.enrolled(plan.id))

        try interruptEnrollment(PracticeRecurringAttendeeOutbox.stopTable, in: store)
        #expect(throws: DatabaseError.self) { try store.endScheduledDropIn(plan) }
        #expect(try store.scheduledDropInPlans(for: fixture.slot.seriesID) == [plan])
        #expect(try store.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM scheduled_drop_in_stop_outbox") }.isEmpty)
        try allowEnrollment(in: store)
        let ended = try store.endScheduledDropIn(plan)
        let originalStop = try #require(try fixture.enrolled(stop.id))

        let reopenTime = try Fixture.time("2026-12-04").start
        let reopened = try PracticeStore(url: fixture.url, now: { reopenTime })
        try reopened.saveScheduledDropIn(plan)
        #expect(try reopened.endScheduledDropIn(plan) == ended)
        #expect(try reopened.db.read { try PracticeRecurringAttendeeOutbox.enrolled(plan.id, for: fixture.binding, in: $0) } == originalPlan)
        #expect(try reopened.db.read { try PracticeRecurringAttendeeOutbox.enrolled(stop.id, for: fixture.binding, in: $0) } == originalStop)
        #expect(try fixture.received(plan.id).isEmpty && fixture.received(stop.id).isEmpty)

        let portable = fixture.directory.appending(path: "PortableRecurring.json")
        _ = try reopened.exportBackup(to: portable)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try restored.restoreBackup(restored.previewRestore(from: portable))
        #expect(try restored.scheduledDropInPlans(for: fixture.slot.seriesID) == [ended])
        #expect(try restored.db.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(PracticeRecurringAttendeeOutbox.planTable)") == 0 &&
                Int.fetchOne($0, sql: "SELECT COUNT(*) FROM \(PracticeRecurringAttendeeOutbox.stopTable)") == 0
        })
    }

    @Test func oldRawIntentsAndNewUndoHistoryNeverBecomeOrdinaryEnvelopes() throws {
        let fixture = try Fixture(bound: false)
        let store = fixture.store
        let oldPlan = try fixture.previewGuest()
        try store.saveScheduledDropIn(oldPlan)
        let oldStop = try store.endScheduledDropIn(oldPlan)
        // Model a practice that was bound by an earlier build without enrollment.
        try store.db.write { try PracticeSyncLocalStore.acceptDownloadedBinding(fixture.binding, in: $0) }
        try store.saveScheduledDropIn(oldPlan)
        #expect(try store.endScheduledDropIn(oldPlan) == oldStop)
        let oldStopID = ScheduledDropIns.initialStopID(scheduleID: oldPlan.id, date: "2026-12-01")
        #expect(try fixture.enrolled(oldPlan.id) == nil && fixture.enrolled(oldStopID) == nil)

        let newPlan = try fixture.previewGuest()
        try store.saveScheduledDropIn(newPlan)
        let revision = try store.previewScheduledDropInEdit(newPlan, from: "2026-12-03", ending: .visits(3), id: UUID())
        try store.saveScheduledDropIn(revision)
        let edited = try #require(store.scheduledDropInPlans(for: fixture.slot.seriesID).first { $0.id == newPlan.id })
        let ended = try store.endScheduledDropIn(edited)
        let firstStopID = ScheduledDropIns.initialStopID(scheduleID: newPlan.id, date: "2026-12-01")
        let originalPlan = try #require(try fixture.enrolled(newPlan.id))
        let originalStop = try #require(try fixture.enrolled(firstStopID))

        #expect(try store.restoreScheduledDropIn(edited, ifCurrent: ended) == edited)
        #expect(try store.endScheduledDropIn(edited) == ended)
        #expect(try fixture.enrolled(newPlan.id) == originalPlan && fixture.enrolled(firstStopID) == originalStop)
        #expect(try store.db.read { db in
            try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM scheduled_drop_in_stop WHERE schedule_id = ?", arguments: [newPlan.id]) == 1 &&
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM scheduled_drop_in_history WHERE schedule_id = ? AND subject = 'stop'",
                             arguments: [newPlan.id]) == 2
        })
    }

    @Test(arguments: [false, true])
    func receivedAliasesPreserveTheOriginalEnrolledBytes(crossStream: Bool) throws {
        let fixture = try Fixture()
        let store = fixture.store
        let plan = try fixture.previewGuest()
        try store.saveScheduledDropIn(plan)
        let ended = try store.endScheduledDropIn(plan)
        let stopID = ScheduledDropIns.initialStopID(scheduleID: plan.id, date: "2026-12-01")
        let id = crossStream ? plan.id : stopID
        let local = try #require(try fixture.enrolled(id))
        let alias: PracticeSyncStoredOperation
        if crossStream {
            let peer = try fixture.peer()
            let client = try peer.addClientProfile(name: "Avery Example")
            let profile = try #require(peer.pendingProfileSyncOperations(for: fixture.binding).first)
            alias = try PracticeProfileSyncWire.projectedRevision(profile, zone: .gmt).wire.entry(id: id, binding: fixture.binding)
            try store.applyReceivedPracticeSyncOperations([alias], for: fixture.binding)
            #expect(try !store.clients().contains(where: { $0.id == client.client.id }))
        } else {
            let changed = PracticeSyncOperation(id: id, recordType: local.operation.recordType,
                payloadJSON: String(local.operation.payloadJSON.dropLast()) + #", "futureOptional":1.000000000000001}"#)
            alias = .init(operation: changed, address: local.address, isBaseline: false)
            try store.applyReceivedRecurringAttendeeOperations([alias], for: fixture.binding)
        }
        let variants = try fixture.received(id)
        #expect(variants.count == 2 && variants.contains(local) && variants.contains(alias))
        #expect(try fixture.enrolled(id) == local)
        #expect(try store.reviewRecurringAttendeeStops(for: plan.id, binding: fixture.binding).status == .identityConflict)
        #expect(try store.scheduledDropInPlans(for: fixture.slot.seriesID) == [ended])
    }

    @Test func replacementInventoryPreservesBothEnvelopesAndTheirRawIntents() throws {
        let fixture = try Fixture()
        let plan = try fixture.previewGuest()
        try fixture.store.saveScheduledDropIn(plan)
        try fixture.store.endScheduledDropIn(plan)
        let stopID = ScheduledDropIns.initialStopID(scheduleID: plan.id, date: "2026-12-01")
        let source = fixture.binding
        let target = PracticeSyncBinding(account: source.account, practiceID: source.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: source.account.userRecordName), baseline: fixture.baseline))
        let archived = try fixture.store.db.write { db in
            try PracticeObsoletePendingInventory.capture(from: source, replacingWith: target, in: db)
            return try PracticeObsoletePendingInventory.items(from: source, accessedFrom: source, in: db)
        }
        for (id, table) in [(plan.id, PracticeRecurringAttendeeOutbox.planTable), (stopID, PracticeRecurringAttendeeOutbox.stopTable)] {
            let expected = try #require(try fixture.enrolled(id))
            let envelopes = try archived.filter { $0.id == id }.compactMap { item -> PracticeSyncStoredOperation? in
                guard case .enrolledEnvelope(let name, let bytes) = item.record, name == table else { return nil }
                return try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            }
            #expect(envelopes == [expected])
            #expect(archived.contains { item in
                guard case .localPending = item.record else { return false }
                return item.id == id
            })
        }
    }

    private func interruptEnrollment(_ table: String, in store: PracticeStore) throws {
        try store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_recurring_envelope BEFORE INSERT ON \(table)
                BEGIN SELECT RAISE(ABORT, 'fake outbox interruption'); END
                """)
        }
    }

    private func allowEnrollment(in store: PracticeStore) throws {
        try store.db.write { try $0.execute(sql: "DROP TRIGGER fail_recurring_envelope") }
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let url: URL
        let store: PracticeStore
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let host: Client
        let guest: Client
        let slot: StandingSlot

        init(group: Bool = false, bound: Bool = true) throws {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            url = directory.appending(path: "practice.sqlite")
            let seed = try bound ? PracticeStore(inMemoryWith: .gmt, now: Self.clock) :
                PracticeStore(url: url, initialTimeZone: .gmt, now: Self.clock)
            host = try seed.addClient(name: "Taylor Example")
            guest = try seed.addClient(name: "Avery Example")
            let start = try Self.time("2026-11-26")
            if group {
                let member = try seed.addClient(name: "Rowan Example")
                let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 3, cents: 9000)])
                try seed.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 3, plans: [plan]), expectedRevisionID: nil)
                let pair = try seed.createClientGroup(memberIDs: [host.id, member.id], defaults: .init(planID: plan.id, duration: 60))
                slot = try seed.addGroupStandingSlot(groupID: pair.id, expectedRevisionID: pair.revisionID, startingAt: start)
            } else {
                slot = try seed.addStandingSlot(clientID: host.id, startingAt: start)
            }
            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakeEnrollmentOwner")
            binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            if bound {
                store = try PracticeStore(url: url, initialTimeZone: .gmt, now: Self.clock)
                try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            } else {
                store = seed
            }
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_796_126_400) }

        static func time(_ date: String) throws -> AppointmentTime {
            try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        }

        func previewGuest() throws -> ScheduledDropInPlan {
            try store.previewScheduledDropIn(slotID: slot.id, person: .guest, startDate: "2026-11-26",
                                              ending: .through("2027-01-07"), id: UUID())
        }

        func peer() throws -> PracticeStore {
            let peer = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            try peer.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return peer
        }

        func enrolled(_ id: UUID) throws -> PracticeSyncStoredOperation? {
            try store.db.read { try PracticeRecurringAttendeeOutbox.enrolled(id, for: binding, in: $0) }
        }

        func received(_ id: UUID) throws -> [PracticeSyncStoredOperation] {
            try store.db.read { try PracticeBookingSync.variants(for: id, in: $0) }
        }

        func entry(_ wire: PracticeRecurringAttendeeWire, id: UUID) throws -> PracticeSyncStoredOperation {
            PracticeSyncStoredOperation(operation: try wire.operation(id: id), address: binding.address(for: id), isBaseline: false)
        }
    }
}
