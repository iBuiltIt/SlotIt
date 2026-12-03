import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeRecurringAttendeeReplayTests {
    @Test func migratingTheLegacyStopPreservesItsPendingIDAndPauseTrigger() throws {
        let queue = try DatabaseQueue()
        let plan = UUID()
        let stop = ScheduledDropIns.initialStopID(scheduleID: plan, date: "2026-12-01")
        try queue.write { db in
            try db.execute(sql: """
                CREATE TABLE scheduled_drop_in(id TEXT PRIMARY KEY);
                CREATE TABLE scheduled_drop_in_stop(
                    id TEXT PRIMARY KEY, schedule_id TEXT NOT NULL UNIQUE REFERENCES scheduled_drop_in(id), effective_date TEXT NOT NULL
                );
                CREATE TABLE scheduled_drop_in_stop_outbox(
                    op_id TEXT PRIMARY KEY REFERENCES scheduled_drop_in_stop(id)
                );
                INSERT INTO scheduled_drop_in VALUES (?);
                INSERT INTO scheduled_drop_in_stop VALUES (?, ?, '2026-12-01');
                INSERT INTO scheduled_drop_in_stop_outbox VALUES (?);
                CREATE TRIGGER fake_pause BEFORE INSERT ON scheduled_drop_in_stop_outbox
                BEGIN SELECT RAISE(ABORT, 'fake pause'); END;
                """, arguments: [plan, stop, plan, stop])
            try PracticeRecurringStopChoices.migrate(db)
            #expect(try UUID.fetchAll(db, sql: "SELECT op_id FROM scheduled_drop_in_stop_outbox") == [stop])
            #expect(try PracticeRecurringStopChoices.graph(for: plan, in: db).visibleID == stop)
            let later = ScheduledDropIns.initialStopID(scheduleID: plan, date: "2026-12-12")
            try db.execute(sql: "INSERT INTO scheduled_drop_in_stop VALUES (?, ?, '2026-12-12')", arguments: [later, plan])
            #expect(throws: DatabaseError.self) {
                try db.execute(sql: "INSERT INTO scheduled_drop_in_stop_outbox VALUES (?)", arguments: [later])
            }
        }
    }

    @Test func anEarlyStopWaitsForItsPlanAndKeepsBookedHistoryAcrossReopen() throws {
        let fixture = try RecurringReplayFixture()
        let file = fixture.directory.appending(path: "Peer.sqlite")
        let stop = try fixture.stop("2026-12-01")
        do {
            let peer = try fixture.peer(at: file)
            _ = try peer.prepareBackupExport()
            #expect(try peer.captureInitialSyncSource().baseline == fixture.baseline)
            try peer.applyReceivedRecurringAttendeeOperations([stop, stop], for: fixture.binding)
            let waiting = try fixture.review(in: peer)
            #expect(waiting.status == .waitingForDependencies)
            #expect(waiting.candidates.first?.receipts == [stop])
            #expect(throws: RecurringAttendeeReplayError.portableEvidenceRequired) { try peer.prepareBackupExport() }
            #expect(throws: RecurringAttendeeReplayError.portableEvidenceRequired) { try peer.captureInitialSyncSource() }
        }
        let reopened = try PracticeStore(url: file, now: RecurringReplayFixture.clock)
        #expect(try fixture.review(in: reopened).candidates.first?.receipts == [stop])
        try reopened.applyReceivedRecurringAttendeeOperations([fixture.root, stop, fixture.root], for: fixture.binding)
        let review = try fixture.review(in: reopened)
        #expect(review.status == .installed)
        #expect(review.installedInitialStopID == stop.operation.id)
        #expect(review.visibleStopDate == "2026-12-01")
        #expect(try reopened.scheduledDropInPlans(for: fixture.slot.seriesID).first?.visits.map(\.id) == [fixture.early.id, fixture.moved.id])
        #expect(try reopened.bookingHistory(appointmentID: fixture.moved.id) == fixture.bookingHistory)
        #expect(try reopened.ledgerHistory() == fixture.ledger)
        #expect(try reopened.appointments().first { $0.id == fixture.moved.id }?.group == fixture.moved.group)
        #expect(try reopened.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM scheduled_drop_in_stop_outbox") } == 0)

        let portable = fixture.directory.appending(path: "Practice.json")
        _ = try reopened.exportBackup(to: portable)
        let restored = try PracticeStore(inMemoryWith: .gmt, now: RecurringReplayFixture.clock)
        try restored.restoreBackup(restored.previewRestore(from: portable))
        #expect(try restored.scheduledDropInPlans(for: fixture.slot.seriesID) == reopened.scheduledDropInPlans(for: fixture.slot.seriesID))
        let verified = try reopened.captureInitialSyncSource()
        let installed = try fixture.peer(baseline: verified.baseline)
        #expect(try installed.scheduledDropInPlans(for: fixture.slot.seriesID) == reopened.scheduledDropInPlans(for: fixture.slot.seriesID))
        #expect(try installed.ledgerHistory() == fixture.ledger)
    }

    @Test(arguments: [false, true])
    func bothReceiptOrdersKeepCompetingDatesReviewable(reverse: Bool) throws {
        let fixture = try RecurringReplayFixture()
        let early = try fixture.stop("2026-12-01")
        let late = try fixture.stop("2026-12-12")
        let stops = reverse ? [late, early] : [early, late]
        let together = try fixture.peer()
        try together.applyReceivedRecurringAttendeeOperations(stops + [fixture.root], for: fixture.binding)
        let simultaneous = try fixture.review(in: together)
        #expect(simultaneous.status == .competingDates)
        #expect(simultaneous.visibleStopDate == nil)
        #expect(simultaneous.candidates.map(\.date) == ["2026-12-01", "2026-12-12"])
        #expect(simultaneous.candidates.map(\.receipts) == [[early], [late]])
        #expect(try together.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM scheduled_drop_in_stop") } == 2)

        let separately = try fixture.peer()
        try separately.applyReceivedRecurringAttendeeOperations([fixture.root, stops[0]], for: fixture.binding)
        try separately.applyReceivedRecurringAttendeeOperations([stops[1], stops[1]], for: fixture.binding)
        let review = try fixture.review(in: separately)
        #expect(review.status == .competingDates)
        #expect(review.installedInitialStopID == stops[0].operation.id)
        #expect(review.candidates == simultaneous.candidates)
        #expect(try separately.ledgerHistory() == fixture.ledger)
        #expect(try separately.bookingHistory(appointmentID: fixture.moved.id) == fixture.bookingHistory)
        let baseline = try separately.captureInitialSyncSource().baseline
        let restored = try fixture.peer(baseline: baseline)
        #expect(try restored.scheduledDropInPlans(for: fixture.slot.seriesID).first?.schedule.stoppedBefore ==
            review.visibleStopDate)
        _ = try separately.prepareBackupExport()
    }

    @Test func aNamedPlanWaitsForItsProfileAndAStopKeepsTheMovedVisit() throws {
        let fixture = try RecurringReplayFixture()
        let author = try fixture.peer()
        let attendee = try author.addClient(name: "Casey Example")
        let profile = try #require(try author.pendingProfileSyncOperations(for: fixture.binding).first)
        let receiver = try fixture.peer()
        let id = fixture.root.operation.id
        let original = try PracticeRecurringAttendeeWire.Plan(seriesID: fixture.slot.seriesID,
            groupID: #require(fixture.slot.group?.id), soloHostID: nil, clientID: attendee.id,
            startDate: "2026-12-10", visitCount: 2, endDate: nil, usesOwnSessions: true)
        let fact = try PracticeRecurringAttendeeWire.plan(original).operation(id: id)
        let root = PracticeSyncStoredOperation(operation: fact, address: fixture.binding.address(for: id), isBaseline: false)
        let stop = try fixture.stop("2026-12-01")
        try receiver.applyReceivedRecurringAttendeeOperations([stop, root], for: fixture.binding)
        #expect(try fixture.review(in: receiver).status == .waitingForDependencies)
        #expect(try receiver.scheduledDropInPlans(for: fixture.slot.seriesID).isEmpty)
        try receiver.applyReceivedProfileSyncOperations([profile], for: fixture.binding)
        try receiver.applyReceivedRecurringAttendeeOperations([], for: fixture.binding)
        let plan = try #require(try receiver.scheduledDropInPlans(for: fixture.slot.seriesID).first)
        #expect(plan.schedule.person == .client(attendee.id))
        #expect(plan.schedule.usesOwnSessions)
        #expect(plan.schedule.stoppedBefore == "2026-12-01")
        #expect(plan.visits.map(\.id) == [fixture.moved.id])
        #expect(try fixture.review(in: receiver).status == .installed)
        #expect(try receiver.ledgerHistory() == fixture.ledger)
    }

    @Test func anExistingStopOverrideKeepsItsOriginalOrderAndHoldsACompetingDate() throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.peer()
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root], for: fixture.binding)
        let open = try #require(try peer.scheduledDropInPlans(for: fixture.slot.seriesID).first)
        let initial = try fixture.stop("2026-12-01")
        try peer.applyReceivedRecurringAttendeeOperations([initial], for: fixture.binding)
        let stopped = try #require(try peer.scheduledDropInPlans(for: fixture.slot.seriesID).first)
        _ = try peer.restoreScheduledDropIn(open, ifCurrent: stopped)
        let history = try peer.db.read { try UUID.fetchAll($0, sql: "SELECT id FROM scheduled_drop_in_history ORDER BY rowid") }
        #expect(history.count == 1)
        let competing = try fixture.stop("2026-12-12")
        try peer.applyReceivedRecurringAttendeeOperations([competing], for: fixture.binding)
        let review = try fixture.review(in: peer)
        #expect(review.status == .stopHistoryNeedsReview)
        #expect(review.installedInitialStopID == initial.operation.id)
        #expect(review.visibleStopDate == nil)
        #expect(review.candidates.map(\.receipts) == [[initial], [competing]])
        #expect(try peer.db.read { try UUID.fetchAll($0, sql: "SELECT id FROM scheduled_drop_in_history ORDER BY rowid") } == history)
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.seriesID) == [open])
        #expect(try peer.ledgerHistory() == fixture.ledger)
    }

    @Test func aMalformedStopRollsBackTheBatchAndASameIDVariantIsRetained() throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.peer()
        let stop = try fixture.stop("2026-12-01")
        let wrongID = UUID()
        let mismatched = PracticeSyncOperation(id: wrongID, recordType: stop.operation.recordType, payloadJSON: stop.operation.payloadJSON)
        let invalid = PracticeSyncStoredOperation(operation: mismatched, address: fixture.binding.address(for: wrongID), isBaseline: false)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try peer.applyReceivedRecurringAttendeeOperations([fixture.root, invalid], for: fixture.binding)
        }
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.seriesID).isEmpty)
        #expect(try peer.db.read { try PracticeBookingSync.variants(for: fixture.root.operation.id, in: $0) }.isEmpty)

        let optionalField = String(stop.operation.payloadJSON.dropLast()) + #", "futureOptional":1.000000000000000001}"#
        let operation = PracticeSyncOperation(id: stop.operation.id, recordType: stop.operation.recordType, payloadJSON: optionalField)
        let variant = PracticeSyncStoredOperation(operation: operation, address: stop.address, isBaseline: false)
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root, variant, stop, variant], for: fixture.binding)
        let review = try fixture.review(in: peer)
        let variants = try #require(review.candidates.first?.receipts)
        #expect(review.status == .identityConflict)
        #expect(variants.count == 2 && variants.contains(stop) && variants.contains(variant))
        #expect(review.visibleStopDate == nil)
        #expect(throws: RecurringAttendeeReplayError.portableEvidenceRequired) { try peer.prepareBackupExport() }
    }

    @Test func anAllHeadChoiceRejectsAStaleReviewAndKeepsASecondDisputeVisible() throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.peer()
        let first = try fixture.stop("2026-12-01")
        let second = try fixture.stop("2026-12-12")
        let third = try fixture.stop("2026-12-20")
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root, first], for: fixture.binding)
        try peer.applyReceivedRecurringAttendeeOperations([second], for: fixture.binding)
        let reviewed = try fixture.review(in: peer)
        let oldHeads = Set(reviewed.candidates.map(\.id))
        try peer.applyReceivedRecurringAttendeeOperations([third], for: fixture.binding)

        let planID = fixture.root.operation.id
        #expect(throws: ScheduledDropInError.scheduleChanged) {
            try peer.resolveRecurringAttendeeStop(for: planID, keeping: second.operation.id, expectedHeads: oldHeads, binding: fixture.binding)
        }
        #expect(try fixture.review(in: peer).visibleStopDate == "2026-12-01")
        let exact = oldHeads.union([third.operation.id])
        let id = UUID()
        func settle() throws -> RecurringAttendeeStopSelection {
            try peer.resolveRecurringAttendeeStop(for: planID, keeping: second.operation.id, expectedHeads: exact,
                                                   binding: fixture.binding, id: id)
        }
        try peer.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_stop_choice_intent BEFORE INSERT ON practice_sync_recurring_stop_choice_outbox
                BEGIN SELECT RAISE(ABORT, 'fake interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try settle() }
        #expect(try fixture.review(in: peer).visibleStopDate == "2026-12-01")
        #expect(try peer.db.read { try PracticeRecurringStopChoices.choice(id, in: $0) } == nil)
        try peer.db.write { try $0.execute(sql: "DROP TRIGGER fail_stop_choice_intent") }

        let selected = try settle()
        #expect(selected.date == "2026-12-12")
        #expect(try fixture.review(in: peer).visibleHeadID == id)
        #expect(try fixture.review(in: peer).status == .installed)
        let graph = try peer.db.read { try PracticeRecurringStopChoices.graph(for: planID, in: $0) }
        #expect(graph.parents[id] == exact)
        #expect(graph.dates.count == 4)
        #expect(try peer.db.read { try PracticeRecurringStopChoices.hasPendingIntent(id, binding: fixture.binding, in: $0) })
        let later = try fixture.stop("2027-01-02")
        try peer.applyReceivedRecurringAttendeeOperations([later], for: fixture.binding)
        let reopened = try fixture.review(in: peer)
        #expect(reopened.status == .competingDates)
        #expect(reopened.visibleStopDate == selected.date)
        #expect(Set(reopened.candidates.map(\.id)) == [id, later.operation.id])
        #expect(try settle() == selected)
        #expect(try fixture.review(in: peer) == reopened)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try peer.resolveRecurringAttendeeStop(for: planID, keeping: first.operation.id, expectedHeads: exact,
                                                   binding: fixture.binding, id: id)
        }
        let currentPlan = try #require(try peer.scheduledDropInPlans(for: fixture.slot.seriesID).first)
        #expect(throws: ScheduledDropInError.scheduleChanged) { try peer.endScheduledDropIn(currentPlan) }
        let captured = try peer.captureInitialSyncSource().baseline
        let restored = try fixture.peer(baseline: captured)
        let portableGraph = try restored.db.read { try PracticeRecurringStopChoices.graph(for: planID, in: $0) }
        #expect(portableGraph.visibleID == id)
        #expect(portableGraph.heads == [id, later.operation.id])
        #expect(portableGraph.parents[id] == exact)
        #expect(try peer.ledgerHistory() == fixture.ledger)
        #expect(try peer.bookingHistory(appointmentID: fixture.moved.id) == fixture.bookingHistory)
    }

    @Test func portableAndVerifiedHistoryKeepExactAlternativesAndAnExplicitlyEmptyAnchor() throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.peer()
        let first = try fixture.stop("2026-12-01")
        let late = try fixture.stop("2026-12-12")
        let payload = String(late.operation.payloadJSON.dropLast()) + #", "futureOptional":1.0000000000000000001}"#
        let operation = PracticeSyncOperation(id: late.operation.id, recordType: late.operation.recordType, payloadJSON: payload)
        let opaque = PracticeSyncStoredOperation(operation: operation, address: late.address, isBaseline: false)
        try peer.applyReceivedRecurringAttendeeOperations([opaque, fixture.root, first], for: fixture.binding)
        let planID = fixture.root.operation.id
        let url = fixture.directory.appending(path: "Competing.json")
        _ = try peer.exportBackup(to: url)
        let portable = try PracticeStore(inMemoryWith: .gmt, now: RecurringReplayFixture.clock)
        try portable.restoreBackup(portable.previewRestore(from: url))
        #expect(try portable.scheduledDropInPlans(for: fixture.slot.seriesID).first?.schedule.stoppedBefore == nil)
        #expect(try portable.db.read { try PracticeRecurringStopChoices.rootEvidence(for: late.operation.id, in: $0) }?
            .utf8.elementsEqual(payload.utf8) == true)
        let baseline = try peer.captureInitialSyncSource().baseline
        let installed = try fixture.peer(baseline: baseline)
        #expect(try installed.captureInitialSyncSource().baseline == baseline)
        #expect(try installed.db.read { try PracticeRecurringStopChoices.graph(for: planID, in: $0) }.heads == [first.operation.id, late.operation.id])
        #expect(try installed.db.read { try PracticeRecurringStopChoices.graph(for: planID, in: $0) }.visibleID == nil)
    }

    @Test func aStopDoesNotBecomeEffectiveWhileThePlanIsHiddenByUndo() throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.peer()
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root], for: fixture.binding)
        try peer.db.write { db in
            try ScheduledDropIns.appendHistory(scheduleID: fixture.root.operation.id, subject: "plan".databaseValue,
                                                visible: false, in: db)
        }
        let incoming = try fixture.stop("2026-12-01")
        try peer.applyReceivedRecurringAttendeeOperations([incoming], for: fixture.binding)
        let review = try fixture.review(in: peer)
        #expect(review.status == .stopHistoryNeedsReview)
        #expect(review.installedInitialStopID == nil)
        #expect(review.candidates.first?.receipts == [incoming])
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.seriesID).isEmpty)

        let imported = try fixture.peer()
        let later = try fixture.stop("2026-12-12")
        try imported.applyReceivedRecurringAttendeeOperations([fixture.root, incoming, later], for: fixture.binding)
        try imported.db.write { db in
            try ScheduledDropIns.appendHistory(scheduleID: fixture.root.operation.id, subject: "plan".databaseValue,
                                                visible: false, in: db)
        }
        #expect(try fixture.review(in: imported).status == .stopHistoryNeedsReview)
        #expect(throws: ScheduledDropInError.scheduleChanged) {
            try imported.resolveRecurringAttendeeStop(for: fixture.root.operation.id, keeping: incoming.operation.id,
                expectedHeads: [incoming.operation.id, later.operation.id], binding: fixture.binding)
        }
    }
}

private final class RecurringReplayFixture {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
    let binding: PracticeSyncBinding
    let baseline: PracticeSyncBaseline
    let slot: StandingSlot
    let early: Appointment
    let moved: Appointment
    let ledger: [LedgerEntry]
    let bookingHistory: [BookingOperation]
    let root: PracticeSyncStoredOperation

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        let host = try seed.addClient(name: "Taylor Example")
        let member = try seed.addClient(name: "Rowan Example")
        let pricing = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 3, cents: 9000)])
        try seed.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 3, plans: [pricing]), expectedRevisionID: nil)
        let group = try seed.createClientGroup(memberIDs: [host.id, member.id], defaults: GroupDefaults(planID: pricing.id, duration: 60))
        let first = try Self.time("2026-11-26")
        slot = try seed.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
        early = try seed.bookStandingVisit(slotID: slot.id, on: first.start)
        let future = try seed.bookStandingVisit(slotID: slot.id, on: Self.time("2026-12-10").start)
        moved = try seed.move(appointmentID: future.id, to: Self.time("2026-11-27"))
        try seed.cancelStandingVisit(slotID: slot.id, on: Self.time("2026-12-17").start, reason: "Fake skip")
        let package = GroupPackage(duration: 60, people: 3)
        let buyer = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: host.id)
        let offer = try seed.packagePurchaseOffer(for: buyer)
        try seed.recordPackagePurchase(#require(offer.quote(package, sessions: 1, date: "2026-11-26")), for: buyer)
        let attendance = try seed.groupAttendanceSession(for: early)
        let preview = try seed.previewGroupAttendance([host.id, member.id], guestCount: 1, in: attendance)
        _ = try seed.saveGroupAttendance(preview, in: attendance)
        ledger = try seed.ledgerHistory()
        bookingHistory = try seed.bookingHistory(appointmentID: moved.id)
        let captured = try seed.captureInitialSyncSource()
        baseline = captured.baseline
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development, userRecordName: "FakeOwner")
        binding = PracticeSyncBinding(account: account, practiceID: captured.practiceID,
            generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
        let operation = try PracticeRecurringAttendeeWire.plan(.init(seriesID: slot.seriesID, groupID: group.id, soloHostID: nil,
            clientID: nil, startDate: first.civilDate, visitCount: nil, endDate: "2027-01-07", usesOwnSessions: false)).operation(id: UUID())
        root = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: operation.id), isBaseline: false)
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    static func clock() -> Date { Date(timeIntervalSince1970: 1_796_160_000) }

    static func time(_ date: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
    }

    func peer(at url: URL? = nil, baseline imported: PracticeSyncBaseline? = nil) throws -> PracticeStore {
        let store: PracticeStore
        if let url { store = try PracticeStore(url: url, initialTimeZone: .gmt, now: Self.clock) }
        else { store = try PracticeStore(inMemoryWith: .gmt, now: Self.clock) }
        let accepted = imported.map {
            PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: binding.account.userRecordName), baseline: $0))
        } ?? binding
        try store.importInitialSyncDownload(.init(binding: accepted, baseline: imported ?? baseline, laterOperations: []))
        return store
    }

    func stop(_ date: String) throws -> PracticeSyncStoredOperation {
        let stop = PracticeRecurringAttendeeWire.Stop(planID: root.operation.id, effectiveDate: date)
        let operation = try PracticeRecurringAttendeeWire.stop(stop).operation(id: stop.id)
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: stop.id), isBaseline: false)
    }

    func review(in store: PracticeStore) throws -> RecurringAttendeeStopReview {
        try store.reviewRecurringAttendeeStops(for: root.operation.id, binding: binding)
    }
}
