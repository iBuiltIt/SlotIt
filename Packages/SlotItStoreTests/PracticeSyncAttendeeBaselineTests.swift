import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSyncAttendeeBaselineTests {
    @Test func proposedAttendeePlansKeepTheirOrderAndUndoHistoryAcrossBaselineImport() throws {
        let fixture = try Fixture()
        let initial = try fixture.seed()
        let source = fixture.store
        let review = try source.reviewPlannedAttendees(for: fixture.target)
        let ended = try #require(try source.savePlannedAttendees([], endingRecurring: [initial.schedule.id],
            review: review, id: UUID()))
        #expect(try source.reviewPlannedAttendees(for: fixture.target).recurringDropIns.isEmpty)
        _ = try source.restorePlannedAttendees(ended.before, ifCurrent: ended.after)
        _ = try source.restorePlannedAttendees(initial.secondEdit.before, ifCurrent: initial.secondEdit.after)
        _ = try source.restorePlannedAttendees(initial.secondEdit.after, ifCurrent: initial.secondEdit.before)

        let nextDay = try Fixture.time("2027-01-18")
        let skipped = try #require(fixture.slot.visit(on: nextDay.start))
        let skipID = UUID()
        try source.db.write { db in
            try db.execute(sql: "INSERT INTO scheduled_drop_in_skip VALUES (?, ?, ?)",
                           arguments: [skipID, initial.schedule.id, skipped.id])
            try db.execute(sql: "INSERT INTO scheduled_drop_in_skip_outbox VALUES (?)", arguments: [skipID])
            try db.execute(sql: "UPDATE scheduled_drop_in_revision SET own_sessions = NULL WHERE id = ?",
                           arguments: [initial.firstEditID])
        }

        let snapshot = try source.captureInitialSyncSource()
        let (binding, contents) = fixture.download(snapshot)
        let received = try fixture.peer()
        try received.importInitialSyncBaseline(contents, for: binding)
        #expect(try received.captureInitialSyncSource().baseline == snapshot.baseline)
        #expect(try received.appointments().isEmpty)
        let oldReview = try source.reviewPlannedAttendees(for: fixture.target)
        let newReview = try received.reviewPlannedAttendees(for: fixture.target)
        #expect(newReview == oldReview)
        #expect(newReview.recurringPlans.first?.visits.count == 3)
        #expect(newReview.recurringPlans.first?.visits.contains { $0.id == skipped.id } == false)
        #expect(try received.db.read {
            try UUID.fetchAll($0, sql: "SELECT id FROM scheduled_drop_in_revision ORDER BY rowid")
        } == [initial.firstEditID, initial.secondEditID])
        #expect(try received.db.read { db in
            let stop = try UUID.fetchOne(db, sql: "SELECT id FROM scheduled_drop_in_stop")
            return stop == ScheduledDropIns.initialStopID(scheduleID: initial.schedule.id, date: "2027-01-04")
        })
        #expect(try received.db.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM planned_attendees_restoration")
        } == 3)
        #expect(try received.db.read { db in
            try Int.fetchOne(db, sql: """
                SELECT (SELECT COUNT(*) FROM scheduled_drop_in_outbox)
                    + (SELECT COUNT(*) FROM scheduled_drop_in_stop_outbox)
                    + (SELECT COUNT(*) FROM scheduled_drop_in_skip_outbox)
                    + (SELECT COUNT(*) FROM scheduled_drop_in_revision_outbox)
                    + (SELECT COUNT(*) FROM scheduled_drop_in_history_outbox)
                    + (SELECT COUNT(*) FROM planned_attendees_outbox)
                """)
        } == 0)
    }

    @Test func verifiedManifestsCannotDuplicateArrivalOrderOrPlaceARevisionBeforeItsParent() throws {
        let fixture = try Fixture()
        let edits = try fixture.seed()
        let source = try fixture.store.captureInitialSyncSource()
        for changedFirst in [0, 1] {
            // 0 repeats the first ordinal. 1 swaps the two records while
            // keeping a dense order, putting the child before its parent.
            let operations = source.baseline.operations.map { operation in
                let updated: String
                switch operation.id {
                case edits.firstEditID:
                    updated = operation.payloadJSON.replacingOccurrences(of: #""arrivalOrder":0"#,
                                                                        with: "\"arrivalOrder\":\(changedFirst)")
                case edits.secondEditID:
                    updated = operation.payloadJSON.replacingOccurrences(of: #""arrivalOrder":1"#, with: #""arrivalOrder":0"#)
                default: return operation
                }
                return PracticeSyncOperation(id: operation.id, recordType: operation.recordType, payloadJSON: updated)
            }
            let altered = try PracticeSyncBaseline(operations: operations)
            #expect(altered.digest != source.baseline.digest)
            let (binding, contents) = fixture.download(PracticeSyncSource(practiceID: source.practiceID, baseline: altered))
            let destination = try fixture.peer()
            #expect(throws: PracticeSyncImportError.unsupportedPayload) {
                try destination.importInitialSyncBaseline(contents, for: binding)
            }
            #expect(try destination.clients().isEmpty)
            #expect(try destination.syncInitializationStore.initializationState(for: binding.account).acceptedBinding == nil)
        }
    }

    @Test func theBaselineKeepsBothParentsOfAResolvedAttendeePlan() throws {
        let fixture = try Fixture()
        let store = fixture.store
        let review = try store.reviewPlannedAttendees(for: fixture.target)
        let root = UUID()
        _ = try store.savePlannedAttendees([], oneTimeDropIns: [fixture.named], review: review, id: root)
        let left = UUID(), right = UUID(), resolution = UUID()
        try store.db.write { db in
            try db.execute(sql: """
                INSERT INTO planned_attendees_revision (id, visit_id, predecessor_id, away, drop_ins, removed_recurring)
                SELECT ?, visit_id, id, away, NULL, NULL FROM planned_attendees_revision WHERE id = ?
                """, arguments: [left, root])
            try db.execute(sql: """
                INSERT INTO planned_attendees_revision (id, visit_id, predecessor_id, away, drop_ins, removed_recurring)
                SELECT ?, visit_id, id, ?, drop_ins, NULL FROM planned_attendees_revision WHERE id = ?
                """, arguments: [right, try JSONEncoder().encode([fixture.named.attendeeID]), root])
        }
        let targetID = fixture.target.id
        try store.resolvePlannedAttendees(targetID, choosing: right, observedHeads: [left, right], id: resolution)
        let snapshot = try store.captureInitialSyncSource()
        let (binding, contents) = fixture.download(snapshot)
        let peer = try fixture.peer()
        try peer.importInitialSyncBaseline(contents, for: binding)
        #expect(try peer.captureInitialSyncSource().baseline == snapshot.baseline)
        #expect(try peer.reviewPlannedAttendees(for: fixture.target).away == [fixture.named.attendeeID])
        #expect(try peer.plannedAttendeeHeads(for: targetID).map(\.id) == [resolution])
        #expect(try peer.db.read { db in
            try UUID.fetchAll(db, sql: "SELECT parent_id FROM planned_attendees_parent WHERE revision_id = ?",
                              arguments: [resolution])
        } == [left])
    }
}

private struct Fixture {
    let store: PracticeStore
    let slot: StandingSlot
    let target: PlannedAttendeesTarget
    let named: PlannedDropIn
    let clock: Date

    init() throws {
        let clock = try Self.time("2027-01-04").start
        self.clock = clock
        store = try PracticeStore(inMemoryWith: .gmt, now: { clock })
        let host = try store.addClient(name: "Taylor Example")
        let client = try store.addClient(name: "Rowan Example")
        named = PlannedDropIn(person: .client(client.id))
        let first = try Self.time("2027-01-11")
        slot = try store.addStandingSlot(clientID: host.id, startingAt: first)
        target = .proposal(try #require(slot.visit(on: first.start)))
    }

    static func time(_ date: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
    }

    struct Seed {
        let schedule: ScheduledDropInPlan
        let firstEditID: UUID
        let secondEditID: UUID
        let secondEdit: (before: PlannedAttendeesHistoryState, after: PlannedAttendeesHistoryState)
    }

    func seed() throws -> Seed {
        let review = try store.reviewPlannedAttendees(for: target)
        let schedule = try store.previewScheduledDropIn(slotID: slot.id, person: .guest,
            startDate: review.time.civilDate, ending: .visits(2), id: UUID())
        _ = try store.savePlannedAttendees([], oneTimeDropIns: [named], recurringChanges: [schedule],
                                            review: review, id: UUID())
        let first = try #require(UUID(uuidString: "f0000000-0000-4000-8000-000000000001"))
        let second = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        _ = try edit(count: 5, id: first)
        let outcome = try edit(count: 3, id: second)
        return Seed(schedule: schedule, firstEditID: first, secondEditID: second, secondEdit: outcome)
    }

    private func edit(count: Int, id: UUID) throws -> (before: PlannedAttendeesHistoryState, after: PlannedAttendeesHistoryState) {
        let review = try store.reviewPlannedAttendees(for: target)
        let current = try #require(review.recurringPlans.first)
        let request = try store.previewScheduledDropInEdit(current, from: review.time.civilDate, ending: .visits(count), id: id)
        return try #require(try store.savePlannedAttendees([], recurringChanges: [request], review: review, id: UUID()))
    }

    func peer() throws -> PracticeStore {
        try PracticeStore(inMemoryWith: .gmt, now: { [clock] in clock })
    }

    func download(_ source: PracticeSyncSource) -> (PracticeSyncBinding, PracticeSyncZoneContents) {
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                          userRecordName: "FakeOwner")
        let generation = PracticeSyncGeneration(number: 1, zone: .init(ownerName: account.userRecordName), baseline: source.baseline)
        let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID, generation: generation)
        let contents = PracticeSyncZoneContents(manifest: .init(binding: binding), operations: source.baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        })
        return (binding, contents)
    }
}
