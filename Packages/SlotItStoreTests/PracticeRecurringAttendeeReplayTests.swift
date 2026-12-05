import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeRecurringAttendeeReplayTests {
    @Test(arguments: [false, true])
    func aNewStopDisputeFencesAttendanceEvenWithTheSameVisibleRoster(booked: Bool) throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.attendancePeer()
        let date = try RecurringReplayFixture.time("2026-12-03").start
        let visit = try #require(fixture.slot.visit(on: date))
        let before = try fixture.stop("2026-12-01")
        let after = try fixture.stop("2026-12-12")
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root, before], for: fixture.binding)

        let session: GroupAttendanceSession
        if booked {
            let booking = try peer.bookStandingVisit(slotID: fixture.slot.id, on: date)
            session = try peer.groupAttendanceSession(for: booking)
        } else {
            session = try peer.groupAttendanceSession(for: visit)
        }
        let regulars = Set(session.roster.members.map(\.id))
        let preview = try peer.previewGroupAttendance(regulars, in: session)
        let history = try peer.bookingHistory(appointmentID: visit.id)
        let ledger = try peer.ledgerHistory()

        try peer.applyReceivedRecurringAttendeeOperations([after], for: fixture.binding)
        if booked { #expect(try peer.groupAttendanceSession(for: session.appointment) == session) }
        else { #expect(try peer.groupAttendanceSession(for: visit) == session) }
        #expect(throws: AttendanceError.attendeesNeedReview) {
            try peer.previewGroupAttendance(regulars, in: session)
        }
        let requestID = UUID()
        #expect(throws: AttendanceError.attendeesNeedReview) {
            try peer.saveGroupAttendance(preview, in: session, id: requestID)
        }
        #expect(try peer.bookingHistory(appointmentID: visit.id) == history)
        #expect(try peer.ledgerHistory() == ledger)

        try peer.resolveRecurringAttendeeStop(for: fixture.root.operation.id, keeping: before.operation.id,
            expectedHeads: [before.operation.id, after.operation.id], binding: fixture.binding)
        guard case .recorded = try peer.saveGroupAttendance(preview, in: session, id: requestID) else {
            Issue.record("Expected attendance after choosing the displayed cutoff")
            return
        }
        #expect(try peer.ledgerHistory().count == ledger.count + 1)
    }

    @Test func anEarlierMovedVisitCanRecordWhileALaterAttendanceReceiptStillRetriesExactly() throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.attendancePeer()
        let before = try fixture.stop("2026-12-01")
        let after = try fixture.stop("2026-12-12")
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root, before], for: fixture.binding)
        let date = try RecurringReplayFixture.time("2026-12-03").start
        let booking = try peer.bookStandingVisit(slotID: fixture.slot.id, on: date)
        let session = try peer.groupAttendanceSession(for: booking)
        let regulars = Set(session.roster.members.map(\.id))
        let preview = try peer.previewGroupAttendance(regulars, in: session)
        let requestID = UUID()
        let recorded = try peer.saveGroupAttendance(preview, in: session, id: requestID)

        try peer.applyReceivedRecurringAttendeeOperations([after], for: fixture.binding)
        let history = try peer.ledgerHistory()
        #expect(try peer.saveGroupAttendance(preview, in: session, id: requestID) == recorded)
        #expect(try peer.ledgerHistory() == history)
        let historicalSession = try peer.groupAttendanceSession(for: booking)
        #expect(historicalSession.review?.decision?.attendeeIDs == regulars)
        _ = try peer.previewGroupAttendance(regulars, in: historicalSession)

        let moved = try peer.groupAttendanceSession(for: fixture.moved)
        #expect(moved.scheduledDropIns.map(\.id) == [fixture.root.operation.id])
        let movedPreview = try peer.previewGroupAttendance(regulars, guestCount: 1, in: moved)
        guard case .recorded = try peer.saveGroupAttendance(movedPreview, in: moved) else {
            Issue.record("Expected attendance at the earlier actual time of the moved visit")
            return
        }
        #expect(try peer.bookingHistory(appointmentID: fixture.moved.id) == fixture.bookingHistory)
        #expect(try peer.ledgerHistory().count == history.count + 1)
    }

    @Test func aDatedRemovalKeepsAnUncertainGuestOffTheAttendanceRoster() throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.attendancePeer()
        let after = try fixture.stop("2026-12-12")
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root, after], for: fixture.binding)
        let date = try RecurringReplayFixture.time("2026-12-03").start
        let booking = try peer.bookStandingVisit(slotID: fixture.slot.id, on: date)
        let review = try peer.reviewPlannedAttendees(for: .booking(booking))
        try peer.savePlannedAttendees([], removedRecurring: [fixture.root.operation.id], review: review, id: UUID())
        try peer.applyReceivedRecurringAttendeeOperations([fixture.stop("2026-12-01")], for: fixture.binding)

        let session = try peer.groupAttendanceSession(for: booking)
        #expect(session.scheduledDropIns.isEmpty)
        let preview = try peer.previewGroupAttendance(Set(session.roster.members.map(\.id)), in: session)
        guard case .recorded = try peer.saveGroupAttendance(preview, in: session) else {
            Issue.record("Expected attendance with the dated removal settled")
            return
        }
    }

    @Test(arguments: [false, true])
    func duplicateNamedPlansCanChangeTheEffectivePayerWithoutChangingThePerson(samePayer: Bool) throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.attendancePeer()
        let client = try peer.addClient(name: "Alex Example")
        let root = try fixture.namedPlan(for: client.id, start: "2026-11-26", usesOwnSessions: true)
        let fallback = try fixture.namedPlan(for: client.id, start: "2026-12-03", usesOwnSessions: samePayer)
        let before = try fixture.stop("2026-12-01", planID: root.operation.id)
        let after = try fixture.stop("2026-12-12", planID: root.operation.id)
        try peer.applyReceivedRecurringAttendeeOperations([root, fallback, before, after], for: fixture.binding)
        let date = try RecurringReplayFixture.time("2026-12-03").start
        let booking = try peer.bookStandingVisit(slotID: fixture.slot.id, on: date)
        let session = try peer.groupAttendanceSession(for: booking)
        #expect(session.scheduledDropIns.map(\.attendeeID) == [.client(client.id)])
        let attendees = Set(session.roster.members.map(\.id) + [client.id])
        if samePayer {
            let preview = try peer.previewGroupAttendance(attendees, in: session)
            #expect(preview.operation.decision?.attendeePayments[client.id] == .needsPayment)
        } else {
            #expect(throws: AttendanceError.attendeesNeedReview) {
                try peer.previewGroupAttendance(attendees, in: session)
            }
        }
    }

    @Test(arguments: [nil, 2] as [Int?])
    func aChoiceMissingEvidenceOnlyFencesVisitsWithinThePlansScope(visitCount: Int?) throws {
        let fixture = try RecurringReplayFixture(visitCount: visitCount)
        let peer = try fixture.attendancePeer(on: "2027-01-20")
        let before = try fixture.stop("2026-12-01")
        let after = try fixture.stop("2026-12-12")
        let choice = try fixture.choice([before, after], keeping: before)
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root, before], for: fixture.binding)
        try peer.applyReceivedRecurringAttendeeOperations([choice], for: fixture.binding)
        #expect(try fixture.review(in: peer).status == .waitingForDependencies)

        let inside = try peer.bookStandingVisit(slotID: fixture.slot.id, on: RecurringReplayFixture.time("2026-12-03").start)
        let held = try peer.groupAttendanceSession(for: inside)
        let attendees = Set(held.roster.members.map(\.id))
        #expect(throws: AttendanceError.attendeesNeedReview) {
            try peer.previewGroupAttendance(attendees, in: held)
        }
        let outside = try visitCount.map { _ in fixture.moved } ??
            peer.bookStandingVisit(slotID: fixture.slot.id, on: RecurringReplayFixture.time("2027-01-14").start)
        let clear = try peer.groupAttendanceSession(for: outside)
        _ = try peer.previewGroupAttendance(attendees, in: clear)

        try peer.applyReceivedRecurringAttendeeOperations([after], for: fixture.binding)
        _ = try peer.previewGroupAttendance(attendees, in: held)
    }

    @Test(arguments: [false, true])
    func aChoiceWaitsForAllParentsAndPreservesItsExactPayload(choiceFirst: Bool) throws {
        let fixture = try RecurringReplayFixture()
        let first = try fixture.stop("2026-12-01")
        let second = try fixture.stop("2026-12-12")
        let selection = try fixture.choice([first, second], keeping: second)
        let opaque = fixture.replacingPayload(of: selection,
            with: String(selection.operation.payloadJSON.dropLast()) + #", "futureOptional":1.000000000000000000003}"#)
        let url = fixture.directory.appending(path: "Receipts.sqlite")

        do {
            let peer = try fixture.peer(at: url)
            if choiceFirst {
                try peer.applyReceivedRecurringAttendeeOperations([opaque, opaque], for: fixture.binding)
                try peer.applyReceivedRecurringAttendeeOperations([first, fixture.root], for: fixture.binding)
                let review = try fixture.review(in: peer)
                #expect(review.status == .waitingForDependencies)
                #expect(review.visibleStopDate == nil)
                #expect(review.candidates.contains { $0.receipts == [opaque] })
                #expect(throws: RecurringAttendeeReplayError.portableEvidenceRequired) { try peer.prepareBackupExport() }
            } else {
                try peer.applyReceivedRecurringAttendeeOperations([fixture.root, first, second], for: fixture.binding)
                #expect(try fixture.review(in: peer).status == .competingDates)
            }
        }
        let reopened = try PracticeStore(url: url, now: RecurringReplayFixture.clock)
        try reopened.applyReceivedRecurringAttendeeOperations(choiceFirst ? [second, opaque] : [opaque, opaque], for: fixture.binding)
        let result = try fixture.review(in: reopened)
        #expect(result.status == .installed && result.visibleStopDate == "2026-12-12")
        #expect(result.visibleHeadID == selection.operation.id)
        #expect(try reopened.db.read { try PracticeRecurringStopChoices.choiceEvidence(for: selection.operation.id, in: $0) }?
            .utf8.elementsEqual(opaque.operation.payloadJSON.utf8) == true)
        #expect(try reopened.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM scheduled_drop_in_stop_choice_outbox") } == 0)
        #expect(try reopened.ledgerHistory() == fixture.ledger)
        #expect(try reopened.bookingHistory(appointmentID: fixture.moved.id) == fixture.bookingHistory)
        _ = try reopened.prepareBackupExport()
        let baseline = try reopened.captureInitialSyncSource().baseline
        let restored = try fixture.peer(baseline: baseline)
        #expect(try restored.captureInitialSyncSource().baseline == baseline)
    }

    @Test(arguments: [false, true])
    func competingReceivedChoicesPreserveThePreviousCutoff(reverse: Bool) throws {
        let fixture = try RecurringReplayFixture()
        let first = try fixture.stop("2026-12-01")
        let second = try fixture.stop("2026-12-12")
        let left = try fixture.choice([first, second], keeping: first)
        let right = try fixture.choice([first, second], keeping: second)
        let pair = reverse ? [right, left] : [left, right]

        let peer = try fixture.peer()
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root, first], for: fixture.binding)
        try peer.applyReceivedRecurringAttendeeOperations(pair + [second], for: fixture.binding)
        let simultaneous = try fixture.review(in: peer)
        let heads = Set(pair.map(\.operation.id))
        #expect(simultaneous.status == .competingDates)
        #expect(simultaneous.visibleHeadID == first.operation.id)
        #expect(Set(simultaneous.candidates.map(\.id)) == heads)
        #expect(simultaneous.candidates.flatMap(\.receipts).count == 2)

        let sequential = try fixture.peer()
        try sequential.applyReceivedRecurringAttendeeOperations([fixture.root, first, second, pair[0]], for: fixture.binding)
        try sequential.applyReceivedRecurringAttendeeOperations([pair[1]], for: fixture.binding)
        let visible = try fixture.review(in: sequential)
        #expect(visible.status == .competingDates && visible.visibleHeadID == pair[0].operation.id)
        let final = try sequential.resolveRecurringAttendeeStop(for: fixture.root.operation.id, keeping: right.operation.id,
                                                               expectedHeads: heads, binding: fixture.binding)
        #expect(final.date == "2026-12-12")
        #expect(try fixture.review(in: sequential).visibleHeadID == final.id)

        let last = try #require(try sequential.db.read { try PracticeBookingSync.variants(for: final.id, in: $0).first })
        let delayed = try fixture.peer()
        try delayed.applyReceivedRecurringAttendeeOperations([last, pair[1], first], for: fixture.binding)
        #expect(try fixture.review(in: delayed).status == .waitingForDependencies)
        try delayed.applyReceivedRecurringAttendeeOperations([second, pair[0], fixture.root], for: fixture.binding)
        #expect(try fixture.review(in: delayed).visibleHeadID == final.id)
        #expect(try fixture.review(in: delayed).visibleStopDate == final.date)
    }

    @Test func anIndependentLaterDateDoesNotGetConsumedByAnOlderChoice() throws {
        let fixture = try RecurringReplayFixture()
        let first = try fixture.stop("2026-12-01")
        let second = try fixture.stop("2026-12-12")
        let later = try fixture.stop("2027-01-02")
        let choice = try fixture.choice([first, second], keeping: second)
        let peer = try fixture.peer()
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root, first], for: fixture.binding)
        try peer.applyReceivedRecurringAttendeeOperations([choice, later, second], for: fixture.binding)
        let review = try fixture.review(in: peer)
        #expect(review.status == .competingDates)
        #expect(review.visibleHeadID == first.operation.id)
        #expect(Set(review.candidates.map(\.id)) == [choice.operation.id, later.operation.id])
    }

    @Test func aMalformedChoiceRollsBackNewParentsAndKeepsPreviouslyStagedEvidence() throws {
        let fixture = try RecurringReplayFixture()
        let first = try fixture.stop("2026-12-01")
        let second = try fixture.stop("2026-12-12")
        let good = try fixture.choice([first, second], keeping: second)
        let malformed = fixture.replacingPayload(of: good, with: good.operation.payloadJSON.replacingOccurrences(
            of: "2026-12-12", with: "2026-12-10"))
        let receiver = try fixture.peer()
        try receiver.applyReceivedRecurringAttendeeOperations([malformed], for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try receiver.applyReceivedRecurringAttendeeOperations([first, fixture.root, second], for: fixture.binding)
        }
        #expect(try receiver.scheduledDropInPlans(for: fixture.slot.seriesID).isEmpty)
        #expect(try receiver.db.read { try PracticeBookingSync.variants(for: first.operation.id, in: $0) }.isEmpty)
        #expect(try fixture.review(in: receiver).candidates.first?.receipts == [malformed])

        let clean = try fixture.peer()
        let parent = try #require(fixture.bookingHistory.first).id
        let badOwner = try fixture.rawChoice(parents: [first.operation.id, parent], keeping: first.operation.id, date: "2026-12-01")
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try clean.applyReceivedRecurringAttendeeOperations([fixture.root, first, badOwner], for: fixture.binding)
        }
        let left = UUID(), right = UUID()
        let one = try fixture.rawChoice(parents: [first.operation.id, right], keeping: first.operation.id, date: "2026-12-01", id: left)
        let two = try fixture.rawChoice(parents: [first.operation.id, left], keeping: first.operation.id, date: "2026-12-01", id: right)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try clean.applyReceivedRecurringAttendeeOperations([two, fixture.root, first, one], for: fixture.binding)
        }
        try clean.applyReceivedRecurringAttendeeOperations([fixture.root, first, second, good], for: fixture.binding)
        let redundant = try fixture.rawChoice(parents: [first.operation.id, good.operation.id], keeping: first.operation.id, date: "2026-12-01")
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try clean.applyReceivedRecurringAttendeeOperations([redundant], for: fixture.binding)
        }
        #expect(try fixture.review(in: clean).visibleHeadID == good.operation.id)
    }

    @Test func competingBytesQuarantineAChoiceInstalledFromTheVerifiedBaseline() throws {
        let fixture = try RecurringReplayFixture()
        let first = try fixture.stop("2026-12-01")
        let second = try fixture.stop("2026-12-12")
        let vote = try fixture.choice([first, second], keeping: second)
        let peer = try fixture.peer()
        try peer.applyReceivedRecurringAttendeeOperations([vote, fixture.root, first, second], for: fixture.binding)
        let accepted = try fixture.peer(baseline: peer.captureInitialSyncSource().baseline)
        let binding = try #require(try accepted.syncInitializationStore.initializationState(for: fixture.binding.account).acceptedBinding)
        let variant = fixture.replacingPayload(of: vote, with: vote.operation.payloadJSON + "\n", binding: binding)
        try accepted.applyReceivedRecurringAttendeeOperations([variant], for: binding)
        let review = try accepted.reviewRecurringAttendeeStops(for: fixture.root.operation.id, binding: binding)
        #expect(review.status == .identityConflict && review.visibleHeadID == vote.operation.id)
        let variants = try accepted.db.read { try PracticeBookingSync.variants(for: vote.operation.id, in: $0) }
        #expect(variants.count == 2 && variants.contains(variant))
        #expect(variants.contains { $0.operation == vote.operation && $0.address == variant.address })
    }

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
        let choice = try fixture.choice([initial, competing], keeping: competing)
        try peer.applyReceivedRecurringAttendeeOperations([choice], for: fixture.binding)
        let blocked = try fixture.review(in: peer)
        #expect(blocked.status == .stopHistoryNeedsReview)
        #expect(blocked.visibleStopDate == nil)
        #expect(blocked.candidates.contains { $0.receipts == [choice] })
        #expect(try peer.db.read { try PracticeRecurringStopChoices.choice(choice.operation.id, in: $0) } == nil)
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
                                                visible: false, zone: .gmt, in: db)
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
                                                visible: false, zone: .gmt, in: db)
        }
        #expect(try fixture.review(in: imported).status == .stopHistoryNeedsReview)
        #expect(throws: ScheduledDropInError.scheduleChanged) {
            try imported.resolveRecurringAttendeeStop(for: fixture.root.operation.id, keeping: incoming.operation.id,
                expectedHeads: [incoming.operation.id, later.operation.id], binding: fixture.binding)
        }
    }
}

@Suite struct PracticeRecurringAttendeeStopInventoryTests {
    @Test func anEndedPlanRemainsReviewableUntilTheExactHeadsAreResolved() throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.attendancePeer()
        let first = try fixture.stop("2026-12-01")
        let second = try fixture.stop("2026-12-12")
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root, first], for: fixture.binding)
        #expect(try peer.unresolvedRecurringAttendeeStops(binding: fixture.binding).isEmpty)

        try peer.applyReceivedRecurringAttendeeOperations([second], for: fixture.binding)
        let entries = try peer.unresolvedRecurringAttendeeStops(binding: fixture.binding)
        let entry = try #require(entries.first)
        #expect(entries.count == 1)
        #expect(entry.id == fixture.root.operation.id)
        #expect(entry.plan?.seriesID == fixture.slot.seriesID)
        #expect(entry.plan?.stoppedBefore == "2026-12-01")
        #expect(entry.review == (try fixture.review(in: peer)))
        #expect(entry.review.status == .competingDates)
        let heads = Set(entry.review.candidates.map(\.id))
        #expect(heads == [first.operation.id, second.operation.id])
        _ = try peer.resolveRecurringAttendeeStop(for: entry.id, keeping: second.operation.id,
                                                 expectedHeads: heads, binding: fixture.binding)
        #expect(try peer.unresolvedRecurringAttendeeStops(binding: fixture.binding).isEmpty)
    }

    @Test func aHiddenPlanRetainsContextAndAnUninstalledPlanHasNone() throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.peer()
        let stop = try fixture.stop("2026-12-01")
        try peer.applyReceivedRecurringAttendeeOperations([stop], for: fixture.binding)
        let waiting = try #require(try peer.unresolvedRecurringAttendeeStops(binding: fixture.binding).first)
        #expect(waiting.review.status == .waitingForDependencies)
        #expect(waiting.id == fixture.root.operation.id)
        #expect(waiting.plan == nil)
        #expect(waiting.review.candidates.first?.receipts == [stop])

        let hiddenPeer = try fixture.peer()
        try hiddenPeer.applyReceivedRecurringAttendeeOperations([fixture.root], for: fixture.binding)
        try hiddenPeer.db.write { db in
            try ScheduledDropIns.appendHistory(scheduleID: fixture.root.operation.id, subject: "plan".databaseValue,
                                                visible: false, zone: .gmt, in: db)
        }
        try hiddenPeer.applyReceivedRecurringAttendeeOperations([stop], for: fixture.binding)
        #expect(try hiddenPeer.scheduledDropInPlans(for: fixture.slot.seriesID).isEmpty)
        let hidden = try #require(try hiddenPeer.unresolvedRecurringAttendeeStops(binding: fixture.binding).first)
        #expect(hidden.review.status == .stopHistoryNeedsReview)
        #expect(hidden.plan?.seriesID == fixture.slot.seriesID)
        #expect(hidden.review.candidates.first?.receipts == [stop])
    }

    @Test func quarantinedVariantsAreHeldWithoutPresentingAnAttendeeIdentity() throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.peer()
        let stop = try fixture.stop("2026-12-01")
        let payload = String(stop.operation.payloadJSON.dropLast()) + #", "futureOptional":"rival"}"#
        let rival = fixture.replacingPayload(of: stop, with: payload)
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root, stop, rival], for: fixture.binding)

        let entries = try peer.unresolvedRecurringAttendeeStops(binding: fixture.binding)
        let entry = try #require(entries.first)
        #expect(entries.count == 1)
        #expect(entry.id == fixture.root.operation.id)
        #expect(entry.review.status == .identityConflict)
        #expect(entry.plan == nil)
        let receipts = try #require(entry.review.candidates.first?.receipts)
        #expect(receipts.count == 2 && receipts.contains(stop) && receipts.contains(rival))
    }

    @Test func restoredHeadEvidenceDoesNotRequireOrdinaryReceipts() throws {
        let fixture = try RecurringReplayFixture()
        let peer = try fixture.peer()
        let first = try fixture.stop("2026-12-01")
        let second = try fixture.stop("2026-12-12")
        try peer.applyReceivedRecurringAttendeeOperations([fixture.root, first, second], for: fixture.binding)
        let baseline = try peer.captureInitialSyncSource().baseline
        let reopened = try fixture.peer(baseline: baseline)
        let state = try reopened.syncInitializationStore.initializationState(for: fixture.binding.account)
        let binding = try #require(state.acceptedBinding)
        let entry = try #require(try reopened.unresolvedRecurringAttendeeStops(binding: binding).first)
        #expect(entry.review.status == .competingDates)
        #expect(Set(entry.review.candidates.map(\.id)) == [first.operation.id, second.operation.id])
        #expect(entry.review.candidates.allSatisfy { $0.receipts.isEmpty })
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.unresolvedRecurringAttendeeStops(binding: fixture.binding)
        }
        let anotherPractice = PracticeSyncBinding(account: binding.account, practiceID: UUID(), generation: binding.generation)
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.unresolvedRecurringAttendeeStops(binding: anotherPractice)
        }
        let account = PracticeSyncAccount(containerIdentifier: binding.account.containerIdentifier,
                                          environment: binding.account.environment, userRecordName: "another-fake-account")
        let anotherAccount = PracticeSyncBinding(account: account, practiceID: binding.practiceID, generation: binding.generation)
        #expect(throws: PracticeSyncError.wrongAccount) {
            try reopened.unresolvedRecurringAttendeeStops(binding: anotherAccount)
        }
    }
}

@Suite struct PracticeRecurringAttendeeMixedReceiveTests {
    @Test(arguments: [false, true])
    func aMixedChoiceWaitsForTheProfileAndBothStopParents(reverse: Bool) throws {
        let fixture = try RecurringReplayFixture()
        let tail = try Tail(fixture: fixture)
        let peer = try fixture.peer()
        let staged = [tail.plan, tail.before, tail.choice]
        try peer.applyReceivedPracticeSyncOperations(reverse ? Array(staged.reversed()) : staged, for: fixture.binding)
        let pending = try peer.reviewRecurringAttendeeStops(for: tail.plan.operation.id, binding: fixture.binding)
        #expect(pending.status == .waitingForDependencies)
        #expect(try peer.scheduledDropInPlans(for: fixture.slot.seriesID).isEmpty)

        let rest = [tail.profile, tail.after]
        try peer.applyReceivedPracticeSyncOperations(reverse ? Array(rest.reversed()) : rest, for: fixture.binding)
        let installed = try peer.reviewRecurringAttendeeStops(for: tail.plan.operation.id, binding: fixture.binding)
        #expect(installed.status == .installed)
        #expect(installed.visibleHeadID == tail.choice.operation.id)
        #expect(installed.visibleStopDate == "2026-12-12")
        #expect(installed.candidates.first?.receipts == [tail.choice])
        #expect(try peer.ledgerHistory() == fixture.ledger)
        #expect(try peer.bookingHistory(appointmentID: fixture.moved.id) == fixture.bookingHistory)
        try peer.applyReceivedPracticeSyncOperations(tail.operations, for: fixture.binding)
        #expect(try peer.reviewRecurringAttendeeStops(for: tail.plan.operation.id, binding: fixture.binding) == installed)
        #expect(try peer.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
    }

    @Test(arguments: [false, true])
    func verifiedFirstDownloadReplaysTheOrdinaryRecurringTail(reverse: Bool) throws {
        let fixture = try RecurringReplayFixture()
        let tail = try Tail(fixture: fixture)
        let baseline = fixture.baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: fixture.binding.address(for: $0.id), isBaseline: true)
        }
        let operations = baseline + (reverse ? Array(tail.operations.reversed()) : tail.operations)
        let store = try PracticeStore(inMemoryWith: .gmt, now: RecurringReplayFixture.clock)
        try store.importInitialSyncBaseline(.init(manifest: .init(binding: fixture.binding), operations: operations),
                                            for: fixture.binding)

        let plan = try #require(store.scheduledDropInPlans(for: fixture.slot.seriesID).first)
        #expect(plan.id == tail.plan.operation.id)
        #expect(plan.schedule.stoppedBefore == "2026-12-12")
        #expect(plan.visits.contains(where: { $0.id == fixture.moved.id }))
        let graph = try store.db.read { try PracticeRecurringStopChoices.graph(for: plan.id, in: $0) }
        #expect(graph.parents[tail.choice.operation.id] == [tail.before.operation.id, tail.after.operation.id])
        #expect(try store.ledgerHistory() == fixture.ledger)
        #expect(try store.bookingHistory(appointmentID: fixture.moved.id) == fixture.bookingHistory)
    }

    @Test func aRejectedFirstDownloadLeavesTheEmptyDestinationReadyForTheVerifiedTail() throws {
        let fixture = try RecurringReplayFixture()
        let tail = try Tail(fixture: fixture)
        let wrongChoice = try fixture.rawChoice(planID: tail.plan.operation.id,
            parents: [tail.before.operation.id, tail.after.operation.id], keeping: tail.after.operation.id, date: "2026-12-08")
        let store = try PracticeStore(inMemoryWith: .gmt, now: RecurringReplayFixture.clock)
        let invalid = [wrongChoice, tail.after, tail.profile, tail.plan, tail.before]
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try store.importInitialSyncDownload(.init(binding: fixture.binding, baseline: fixture.baseline, laterOperations: invalid))
        }
        #expect(try store.clients().isEmpty)
        #expect(try store.db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM practice_sync_received") } == 0)

        try store.importInitialSyncDownload(.init(binding: fixture.binding, baseline: fixture.baseline,
                                                  laterOperations: tail.operations))
        let review = try store.reviewRecurringAttendeeStops(for: tail.plan.operation.id, binding: fixture.binding)
        #expect(review.visibleHeadID == tail.choice.operation.id)
    }

    @Test(arguments: [false, true])
    func aSameIDRecurringAndProfilePairProjectsNeither(reverse: Bool) throws {
        let fixture = try RecurringReplayFixture()
        let store = try fixture.peer()
        let (profile, clientID) = try fixture.ordinaryNamedProfile()
        let wire = try PracticeProfileSyncWire.projectedRevision(profile, zone: .gmt).wire
        let alias = try wire.entry(id: fixture.root.operation.id, binding: fixture.binding)
        let mixed = [fixture.root, alias]
        try store.applyReceivedPracticeSyncOperations(reverse ? Array(mixed.reversed()) : mixed, for: fixture.binding)

        let variants = try store.db.read { try PracticeBookingSync.variants(for: alias.operation.id, in: $0) }
        #expect(variants.count == 2 && variants.contains(alias) && variants.contains(fixture.root))
        #expect(try fixture.review(in: store).status == .identityConflict)
        #expect(try store.profileSyncCollisionClientIDs(for: fixture.binding) == [clientID])
        #expect(try !store.clients().contains(where: { $0.id == clientID }))
        #expect(try store.scheduledDropInPlans(for: fixture.slot.seriesID).isEmpty)
    }

    enum AliasedFact: CaseIterable, Sendable { case plan, stop, choice }

    @Test(arguments: AliasedFact.allCases)
    func aVerifiedBaselinePinsAnAliasOnlyWithRetainedExactBytes(fact: AliasedFact) throws {
        let fixture = try RecurringReplayFixture()
        let sender = try fixture.peer()
        let earlier = try fixture.stop("2026-12-01")
        let later = try fixture.stop("2026-12-12")
        let opaqueStop = fixture.replacingPayload(of: later,
            with: String(later.operation.payloadJSON.dropLast()) + #", "futureStop":1.000000000000000003}"#)
        let choice = try fixture.rawChoice(parents: [earlier.operation.id, later.operation.id],
            keeping: later.operation.id, date: "2026-12-12")
        let opaqueChoice = fixture.replacingPayload(of: choice,
            with: String(choice.operation.payloadJSON.dropLast()) + #", "futureChoice":"keep me"}"#)
        try sender.applyReceivedPracticeSyncOperations([opaqueChoice, opaqueStop, earlier, fixture.root], for: fixture.binding)

        let baseline = try sender.captureInitialSyncSource().baseline
        let binding = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: baseline))
        let store = try PracticeStore(inMemoryWith: .gmt, now: RecurringReplayFixture.clock)
        try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
        let (profile, clientID) = try fixture.ordinaryNamedProfile()
        let wire = try PracticeProfileSyncWire.projectedRevision(profile, zone: .gmt).wire
        let original: PracticeSyncStoredOperation = switch fact {
        case .plan: fixture.root
        case .stop: opaqueStop
        case .choice: opaqueChoice
        }
        let id = original.operation.id
        let alias = try wire.entry(id: id, binding: binding)
        if fact == .plan {
            #expect(throws: PracticeSyncError.operationIdentityCollision) {
                try store.applyReceivedPracticeSyncOperations([alias], for: binding)
            }
            #expect(try store.db.read { try PracticeBookingSync.variants(for: id, in: $0) }.isEmpty)
        } else {
            try store.applyReceivedPracticeSyncOperations([alias], for: binding)
            let retained = PracticeSyncStoredOperation(operation: original.operation, address: alias.address, isBaseline: false)
            let variants = try store.db.read { try PracticeBookingSync.variants(for: id, in: $0) }
            #expect(variants.count == 2 && variants.contains(alias) && variants.contains(retained))
            let review = try store.reviewRecurringAttendeeStops(for: fixture.root.operation.id, binding: binding)
            #expect(review.status == .identityConflict)
            #expect(review.visibleHeadID == choice.operation.id)
        }
        #expect(try !store.clients().contains(where: { $0.id == clientID }))
        #expect(try store.scheduledDropInPlans(for: fixture.slot.seriesID).first?.schedule.stoppedBefore == "2026-12-12")
    }

    @Test func aMalformedMixedReplayPreservesTheStagedRecurringWitnessesAcrossReopen() throws {
        let fixture = try RecurringReplayFixture()
        let tail = try Tail(fixture: fixture)
        let file = fixture.directory.appending(path: "MalformedRecurring.sqlite")
        let checkpoint = Data("Last accepted cursor".utf8)
        let wrongChoice = try fixture.rawChoice(planID: tail.plan.operation.id,
            parents: [tail.before.operation.id, tail.after.operation.id], keeping: tail.after.operation.id, date: "2026-12-08")
        let staged = [wrongChoice, tail.before, tail.plan]
        let triggering = [tail.after, tail.profile]
        do {
            let store = try fixture.peer(at: file)
            try store.saveBookingSyncCheckpoint(checkpoint, for: fixture.binding)
            try store.applyReceivedPracticeSyncOperations(staged, for: fixture.binding)
            #expect(throws: PracticeSyncImportError.unsupportedPayload) {
                try store.applyReceivedPracticeSyncOperations(triggering, for: fixture.binding)
            }
        }
        let reopened = try PracticeStore(url: file, now: RecurringReplayFixture.clock)
        #expect(try reopened.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)
        #expect(try reopened.bookingSyncCheckpoint(for: fixture.binding) == checkpoint)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try reopened.saveBookingSyncCheckpoint(Data("Skipped evidence".utf8), for: fixture.binding)
        }
        let evidence = try reopened.db.read { db in
            try PracticeBookingSyncEngineState.readReplayBlock(for: fixture.binding, in: db)
        }
        #expect(evidence.count == 5 && (staged + triggering).allSatisfy(evidence.contains))
        #expect(try reopened.scheduledDropInPlans(for: fixture.slot.seriesID).isEmpty)
        #expect(try !reopened.clients().contains(where: { $0.id == tail.clientID }))
        #expect(try reopened.db.read { db in
            for entry in staged where try PracticeBookingSync.variants(for: entry.operation.id, in: db) != [entry] {
                return false
            }
            for entry in triggering where try !PracticeBookingSync.variants(for: entry.operation.id, in: db).isEmpty {
                return false
            }
            return true
        })
    }

    private struct Tail {
        let clientID: UUID
        let profile: PracticeSyncStoredOperation
        let plan: PracticeSyncStoredOperation
        let before: PracticeSyncStoredOperation
        let after: PracticeSyncStoredOperation
        let choice: PracticeSyncStoredOperation

        var operations: [PracticeSyncStoredOperation] { [choice, before, plan, after, profile] }

        init(fixture: RecurringReplayFixture) throws {
            (profile, clientID) = try fixture.ordinaryNamedProfile()
            plan = try fixture.namedPlan(for: clientID, start: "2026-11-26", usesOwnSessions: true)
            before = try fixture.stop("2026-12-01", planID: plan.operation.id)
            after = try fixture.stop("2026-12-12", planID: plan.operation.id)
            choice = try fixture.rawChoice(planID: plan.operation.id, parents: [before.operation.id, after.operation.id],
                                            keeping: after.operation.id, date: "2026-12-12")
        }
    }
}

@Suite struct PracticeRecurringStopChoiceDeliveryTests {
    @Test func exactAcknowledgmentRollsBackAndKeepsTheChoiceRetryableAcrossReopen() throws {
        let fixture = try RecurringReplayFixture()
        let file = fixture.directory.appending(path: "RecurringDelivery.sqlite")
        let choice: RecurringAttendeeStopSelection
        let receipt: PracticeSyncStoredOperation
        let parents: Set<UUID>
        do {
            let store = try fixture.peer(at: file)
            let reviewed = try prepareChoice(fixture, in: store)
            (choice, parents) = reviewed
            receipt = try #require(store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).first)
            #expect(receipt.operation.id == choice.id)
            #expect(try store.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)

            let unequal = fixture.replacingPayload(of: receipt,
                with: String(receipt.operation.payloadJSON.dropLast()) + #", "futureOptional":1.50000000000000001}"#)
            #expect(throws: PracticeSyncError.operationIdentityCollision) {
                try store.acknowledgeRecurringStopChoiceSyncReceipts([receipt, unequal], for: fixture.binding)
            }
            try store.db.write { try $0.execute(sql: """
                CREATE TRIGGER fail_choice_ack BEFORE DELETE ON scheduled_drop_in_stop_choice_outbox
                BEGIN SELECT RAISE(ABORT, 'fake acknowledgment interruption'); END
                """) }
            #expect(throws: DatabaseError.self) {
                try store.acknowledgeRecurringStopChoiceSyncReceipts([receipt], for: fixture.binding)
            }
        }
        let reopened = try PracticeStore(url: file, now: RecurringReplayFixture.clock)
        #expect(try reopened.pendingRecurringStopChoiceSyncOperations(for: fixture.binding) == [receipt])
        try reopened.db.write { try $0.execute(sql: "DROP TRIGGER fail_choice_ack") }
        try reopened.acknowledgeRecurringStopChoiceSyncReceipts([receipt, receipt], for: fixture.binding)
        let afterAcknowledgment = try PracticeStore(url: file, now: RecurringReplayFixture.clock)
        try afterAcknowledgment.acknowledgeRecurringStopChoiceSyncReceipts([receipt], for: fixture.binding)
        #expect(try afterAcknowledgment.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).isEmpty)
        #expect(try afterAcknowledgment.db.read { try PracticeBookingSync.variants(for: choice.id, in: $0) } == [receipt])
        #expect(try afterAcknowledgment.resolveRecurringAttendeeStop(for: choice.planID, keeping: choice.selectedHeadID,
            expectedHeads: parents, binding: fixture.binding, id: choice.id) == choice)
        #expect(try fixture.review(in: afterAcknowledgment).visibleHeadID == choice.id)
    }

    @Test func aStaleUnsentChoiceAndItsDescendantWaitForExactConfirmationOfTheEarlierChoice() throws {
        let fixture = try RecurringReplayFixture()
        let store = try fixture.peer()
        let (first, firstParents) = try prepareChoice(fixture, in: store)
        let inFlight = try #require(store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).first)
        let late = try fixture.stop("2026-12-19")
        try store.applyReceivedPracticeSyncOperations([late], for: fixture.binding)
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).isEmpty)
        let second = try store.resolveRecurringAttendeeStop(for: first.planID, keeping: late.operation.id,
            expectedHeads: [first.id, late.operation.id], binding: fixture.binding)
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).isEmpty)

        try store.acknowledgeRecurringStopChoiceSyncReceipts([inFlight], for: fixture.binding)
        #expect(try fixture.review(in: store).visibleHeadID == second.id)
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).map(\.operation.id) == [second.id])
        #expect(try store.resolveRecurringAttendeeStop(for: first.planID, keeping: first.selectedHeadID,
            expectedHeads: firstParents, binding: fixture.binding, id: first.id) == first)

        // A proof of the direct choice parent is insufficient without its own exact ancestry.
        try store.db.write { try $0.execute(sql: "DELETE FROM practice_sync_received WHERE op_id = ?",
                                           arguments: [first.selectedHeadID]) }
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).isEmpty)
    }

    @Test func baselineOnlyDependenciesWaitForExactReceiptsInTheAcceptedGeneration() throws {
        let fixture = try RecurringReplayFixture()
        let sender = try fixture.peer()
        let before = try fixture.stop("2026-12-01")
        let after = try fixture.stop("2026-12-12")
        try sender.applyReceivedPracticeSyncOperations([fixture.root, before, after], for: fixture.binding)
        let baseline = try sender.captureInitialSyncSource().baseline
        let accepted = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: baseline))
        let store = try PracticeStore(inMemoryWith: .gmt, now: RecurringReplayFixture.clock)
        try store.importInitialSyncDownload(.init(binding: accepted, baseline: baseline, laterOperations: []))
        try store.db.write { try $0.execute(sql: "UPDATE practice_sync_state SET recurring_baseline_membership = NULL") }
        let choice = try store.resolveRecurringAttendeeStop(for: fixture.root.operation.id, keeping: before.operation.id,
            expectedHeads: [before.operation.id, after.operation.id], binding: accepted)
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: accepted).isEmpty)
        #expect(throws: PracticeSyncError.headChanged) {
            try store.applyReceivedPracticeSyncOperations([fixture.root, before, after], for: accepted)
        }
        func exactReceipt(_ original: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
            fixture.replacingPayload(of: original, with: original.operation.payloadJSON, binding: accepted)
        }
        try store.applyReceivedPracticeSyncOperations([exactReceipt(fixture.root), exactReceipt(before)], for: accepted)
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: accepted).isEmpty)
        try store.applyReceivedPracticeSyncOperations([exactReceipt(after)], for: accepted)
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: accepted).map(\.operation.id) == [choice.id])
    }

    @Test func quarantinedParentAndTheReplayHoldKeepChoicesPending() throws {
        let fixture = try RecurringReplayFixture()
        let store = try fixture.peer()
        let (choice, _) = try prepareChoice(fixture, in: store)
        let receipt = try #require(store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).first)
        let original = try fixture.stop("2026-12-01")
        let alias = fixture.replacingPayload(of: original,
            with: String(original.operation.payloadJSON.dropLast()) + #", "opaque":1.00000000000000000001}"#)
        try store.applyReceivedPracticeSyncOperations([alias], for: fixture.binding)
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).isEmpty)
        try store.acknowledgeRecurringStopChoiceSyncReceipts([receipt], for: fixture.binding)
        #expect(try store.db.read { try PracticeRecurringStopChoices.hasPendingIntent(choice.id, binding: fixture.binding, in: $0) })

        let peer = try fixture.peer()
        let (unblocked, _) = try prepareChoice(fixture, in: peer)
        let unknown = PracticeSyncOperation(id: UUID(), recordType: "future-attendee-v100", payloadJSON: "{}")
        let entry = PracticeSyncStoredOperation(operation: unknown, address: fixture.binding.address(for: unknown.id), isBaseline: false)
        #expect(throws: PracticeSyncImportError.unsupportedStream(unknown.recordType)) {
            try peer.applyReceivedPracticeSyncOperations([entry], for: fixture.binding)
        }
        #expect(try peer.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).isEmpty)
        #expect(try peer.db.read { try PracticeRecurringStopChoices.hasPendingIntent(unblocked.id, binding: fixture.binding, in: $0) })
    }

    @Test func rawOnlyAndWrongGenerationEnrollmentsCannotDeleteTheIntent() throws {
        let fixture = try RecurringReplayFixture()
        let store = try fixture.peer()
        let (choice, _) = try prepareChoice(fixture, in: store)
        let receipt = try #require(store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).first)
        let other = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: fixture.baseline))
        let wrong = fixture.replacingPayload(of: receipt, with: receipt.operation.payloadJSON, binding: other)
        try store.db.write { try $0.execute(sql: "UPDATE practice_sync_recurring_stop_choice_outbox SET envelope = ? WHERE op_id = ?",
                                           arguments: [try JSONEncoder().encode(wrong), choice.id]) }
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).isEmpty)
        #expect(throws: PracticeSyncError.headChanged) {
            try store.acknowledgeRecurringStopChoiceSyncReceipts([wrong], for: fixture.binding)
        }
        try store.acknowledgeRecurringStopChoiceSyncReceipts([receipt], for: fixture.binding)
        #expect(try store.db.read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM practice_sync_recurring_stop_choice_outbox") == 1
        })

        try store.db.write { try $0.execute(sql: "DELETE FROM practice_sync_recurring_stop_choice_outbox WHERE op_id = ?",
                                           arguments: [choice.id]) }
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).isEmpty)
        try store.acknowledgeRecurringStopChoiceSyncReceipts([receipt], for: fixture.binding)
        #expect(try store.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM scheduled_drop_in_stop_choice_outbox") } == [choice.id])
    }

    @Test func aLegacyStopOverrideKeepsEvenAnExactChoiceOutOfDelivery() throws {
        let fixture = try RecurringReplayFixture()
        let store = try fixture.peer()
        let (choice, _) = try prepareChoice(fixture, in: store)
        let receipt = try #require(store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).first)
        try store.db.write { db in
            try ScheduledDropIns.appendHistory(scheduleID: choice.planID, subject: "stop".databaseValue,
                                                effectiveDate: choice.date, zone: .gmt, in: db)
        }
        #expect(try store.pendingRecurringStopChoiceSyncOperations(for: fixture.binding).isEmpty)
        try store.acknowledgeRecurringStopChoiceSyncReceipts([receipt], for: fixture.binding)
        #expect(try store.db.read { try PracticeRecurringStopChoices.hasPendingIntent(choice.id, binding: fixture.binding, in: $0) })
    }

    private func prepareChoice(_ fixture: RecurringReplayFixture, in store: PracticeStore)
        throws -> (RecurringAttendeeStopSelection, Set<UUID>) {
        let before = try fixture.stop("2026-12-01")
        let after = try fixture.stop("2026-12-12")
        try store.applyReceivedPracticeSyncOperations([after, fixture.root, before], for: fixture.binding)
        let parents = Set([before.operation.id, after.operation.id])
        let choice = try store.resolveRecurringAttendeeStop(for: fixture.root.operation.id, keeping: before.operation.id,
                                                             expectedHeads: parents, binding: fixture.binding)
        return (choice, parents)
    }
}

@Suite struct PracticeRecurringBaselineMembershipTests {
    @Test func aVerifiedDownloadProvesTypedPlanAndAncestorIDsAcrossReopen() throws {
        let fixture = try RecurringReplayFixture()
        let sender = try fixture.peer()
        let first = try fixture.stop("2026-12-01")
        let second = try fixture.stop("2026-12-12")
        let late = try fixture.stop("2026-12-19")
        let planID = fixture.root.operation.id
        try sender.applyReceivedPracticeSyncOperations([fixture.root, first, second], for: fixture.binding)
        let earlierChoice = try sender.resolveRecurringAttendeeStop(for: planID, keeping: first.operation.id,
            expectedHeads: [first.operation.id, second.operation.id], binding: fixture.binding)
        try sender.applyReceivedPracticeSyncOperations([late], for: fixture.binding)
        let baseline = try sender.captureInitialSyncSource().baseline
        let accepted = nextBinding(for: fixture, baseline: baseline)
        let file = fixture.directory.appending(path: "AcceptedRecurringMembership.sqlite")

        let mismatched = nextBinding(for: fixture, baseline: fixture.baseline)
        let unused = try PracticeStore(inMemoryWith: .gmt, now: RecurringReplayFixture.clock)
        #expect(throws: PracticeSyncError.invalidBaseline) {
            try unused.importInitialSyncDownload(.init(binding: mismatched, baseline: baseline, laterOperations: []))
        }
        #expect(try unused.clients().isEmpty)
        #expect(try unused.syncInitializationStore.initializationState(for: accepted.account).acceptedBinding == nil)

        do {
            let receiver = try PracticeStore(url: file, initialTimeZone: .gmt, now: RecurringReplayFixture.clock)
            let entries = baseline.operations.map {
                PracticeSyncStoredOperation(operation: $0, address: accepted.address(for: $0.id), isBaseline: true)
            }
            try receiver.importInitialSyncBaseline(.init(manifest: .init(binding: accepted), operations: entries), for: accepted)
        }
        let reopened = try PracticeStore(url: file, now: RecurringReplayFixture.clock)
        let proof = try #require(try reopened.db.read { try PracticeRecurringBaselineMembership.read(for: accepted, in: $0) })
        #expect(proof.contains(planID, as: .plan))
        #expect(proof.contains(first.operation.id, as: .stop))
        #expect(proof.contains(second.operation.id, as: .stop))
        #expect(proof.contains(earlierChoice.id, as: .choice))
        #expect(!proof.contains(earlierChoice.id, as: .plan))
        #expect(try reopened.db.read { try PracticeBookingSync.variants(for: earlierChoice.id, in: $0).isEmpty })

        let newerChoice = try reopened.resolveRecurringAttendeeStop(for: planID, keeping: late.operation.id,
            expectedHeads: [earlierChoice.id, late.operation.id], binding: accepted)
        let queued = try reopened.pendingRecurringStopChoiceSyncOperations(for: accepted)
        #expect(queued.map(\.operation.id) == [newerChoice.id])
        try reopened.acknowledgeRecurringStopChoiceSyncReceipts(queued, for: accepted)
        #expect(try reopened.pendingRecurringStopChoiceSyncOperations(for: accepted).isEmpty)

        let portable = fixture.directory.appending(path: "Portable.json")
        _ = try reopened.exportBackup(to: portable)
        let localRestore = try PracticeStore(inMemoryWith: .gmt, now: RecurringReplayFixture.clock)
        try localRestore.restoreBackup(localRestore.previewRestore(from: portable))
        #expect(try localRestore.scheduledDropInPlans(for: fixture.slot.seriesID).first?.id == planID)
        #expect(try localRestore.db.read { try PracticeRecurringBaselineMembership.read(for: accepted, in: $0) } == nil)
        #expect(try localRestore.syncInitializationStore.initializationState(for: accepted.account).acceptedBinding == nil)
    }

    @Test func replacementSwitchesProofWithTheProjectionAndRollsBackWithAFailedTail() throws {
        let fixture = try RecurringReplayFixture()
        let sender = try fixture.peer()
        let oldPlan = fixture.root
        try sender.applyReceivedPracticeSyncOperations([oldPlan], for: fixture.binding)
        let oldBaseline = try sender.captureInitialSyncSource().baseline
        let source = PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 1, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: oldBaseline))
        let file = fixture.directory.appending(path: "RecurringReplacement.sqlite")
        let store = try PracticeStore(url: file, initialTimeZone: .gmt, now: RecurringReplayFixture.clock)
        try store.importInitialSyncDownload(.init(binding: source, baseline: oldBaseline, laterOperations: []))

        let newSource = try fixture.peer()
        let newPlan = planLike(oldPlan, for: fixture.binding)
        try newSource.applyReceivedPracticeSyncOperations([newPlan], for: fixture.binding)
        let replacementBaseline = try newSource.captureInitialSyncSource().baseline
        let replacement = nextBinding(for: fixture, baseline: replacementBaseline)
        let active = PracticeSyncHead(account: source.account, practiceID: source.practiceID, phase: .active(replacement.generation),
            highestAllocatedGeneration: replacement.generation.number, latestDisposition: .published(UUID()))
        let head = PracticeSyncHeadRevision(head: active, changeTag: "fake replacement")
        let tail = planLike(oldPlan, for: replacement)
        let invalid = PracticeSyncOperation(id: UUID(), recordType: "future-recurring-v100", payloadJSON: "{}")
        let badTail = PracticeSyncStoredOperation(operation: invalid, address: replacement.address(for: invalid.id), isBaseline: false)
        #expect(throws: PracticeSyncImportError.unsupportedStream(invalid.recordType)) {
            try store.adoptVerifiedReplacement(.init(binding: replacement, baseline: replacementBaseline,
                                                     laterOperations: [tail, badTail]), from: source, authenticatedHead: head)
        }
        #expect(try store.db.read {
            try PracticeRecurringBaselineMembership.read(for: source, in: $0)?.contains(oldPlan.operation.id, as: .plan) == true
        })
        #expect(try store.db.read { try PracticeRecurringBaselineMembership.read(for: replacement, in: $0) } == nil)
        #expect(try store.bookingSyncWriteFence(for: source)?.isRestorePending == true)

        try store.adoptVerifiedReplacement(.init(binding: replacement, baseline: replacementBaseline, laterOperations: [tail]),
                                           from: source, authenticatedHead: head)
        let reopened = try PracticeStore(url: file, now: RecurringReplayFixture.clock)
        let proof = try #require(try reopened.db.read { try PracticeRecurringBaselineMembership.read(for: replacement, in: $0) })
        #expect(proof.contains(newPlan.operation.id, as: .plan))
        #expect(!proof.contains(oldPlan.operation.id, as: .plan))
        #expect(!proof.contains(tail.operation.id, as: .plan))
        #expect(try reopened.db.read { try PracticeRecurringBaselineMembership.read(for: source, in: $0) } == nil)
        #expect(try reopened.db.read { try PracticeBookingSync.variants(for: tail.operation.id, in: $0) } == [tail])
    }

    private func nextBinding(for fixture: RecurringReplayFixture, baseline: PracticeSyncBaseline) -> PracticeSyncBinding {
        PracticeSyncBinding(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            generation: .init(number: 2, zone: .init(ownerName: fixture.binding.account.userRecordName), baseline: baseline))
    }

    private func planLike(_ original: PracticeSyncStoredOperation, for binding: PracticeSyncBinding) -> PracticeSyncStoredOperation {
        let operation = PracticeSyncOperation(id: UUID(), recordType: original.operation.recordType,
                                              payloadJSON: original.operation.payloadJSON)
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: operation.id), isBaseline: false)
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

    init(visitCount: Int? = nil) throws {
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
            clientID: nil, startDate: first.civilDate, visitCount: visitCount, endDate: visitCount == nil ? "2027-01-07" : nil,
            usesOwnSessions: false)).operation(id: UUID())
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

    func attendancePeer(on today: String = "2026-12-15") throws -> PracticeStore {
        let now = try Self.time(today).start
        let store = try PracticeStore(inMemoryWith: .gmt, now: { now })
        try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
        return store
    }

    func namedPlan(for clientID: UUID, start: String, usesOwnSessions: Bool) throws -> PracticeSyncStoredOperation {
        let group = try #require(slot.group)
        let operation = try PracticeRecurringAttendeeWire.plan(.init(seriesID: slot.seriesID, groupID: group.id, soloHostID: nil,
            clientID: clientID, startDate: start, visitCount: nil, endDate: "2027-01-07",
            usesOwnSessions: usesOwnSessions)).operation(id: UUID())
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: operation.id), isBaseline: false)
    }

    func stop(_ date: String, planID: UUID? = nil) throws -> PracticeSyncStoredOperation {
        let stop = PracticeRecurringAttendeeWire.Stop(planID: planID ?? root.operation.id, effectiveDate: date)
        let operation = try PracticeRecurringAttendeeWire.stop(stop).operation(id: stop.id)
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: stop.id), isBaseline: false)
    }

    func choice(_ stops: [PracticeSyncStoredOperation], keeping selected: PracticeSyncStoredOperation) throws
        -> PracticeSyncStoredOperation {
        let sender = try peer()
        try sender.applyReceivedRecurringAttendeeOperations([root] + stops, for: binding)
        let receipt = try sender.resolveRecurringAttendeeStop(for: root.operation.id, keeping: selected.operation.id,
                                                             expectedHeads: Set(stops.map(\.operation.id)), binding: binding)
        let variants = try sender.db.read { try PracticeBookingSync.variants(for: receipt.id, in: $0) }
        return try #require(variants.first)
    }

    func ordinaryNamedProfile() throws -> (PracticeSyncStoredOperation, UUID) {
        let store = try peer()
        let profile = try store.addClientProfile(name: "Avery Example")
        let envelope = try #require(store.pendingProfileSyncOperations(for: binding).first)
        return (envelope, profile.client.id)
    }

    func rawChoice(planID: UUID? = nil, parents: [UUID], keeping selected: UUID, date: String, id: UUID = UUID()) throws
        -> PracticeSyncStoredOperation {
        let choice = PracticeRecurringStopChoices.Choice(planID: planID ?? root.operation.id, selectedHeadID: selected,
                                                        parentIDs: parents, effectiveDate: date)
        let operation = try PracticeRecurringAttendeeWire.choice(choice).operation(id: id)
        return PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
    }

    func replacingPayload(of entry: PracticeSyncStoredOperation, with payload: String, binding: PracticeSyncBinding? = nil)
        -> PracticeSyncStoredOperation {
        let operation = PracticeSyncOperation(id: entry.operation.id, recordType: entry.operation.recordType, payloadJSON: payload)
        return PracticeSyncStoredOperation(operation: operation, address: binding?.address(for: operation.id) ?? entry.address,
                                           isBaseline: false)
    }

    func review(in store: PracticeStore) throws -> RecurringAttendeeStopReview {
        try store.reviewRecurringAttendeeStops(for: root.operation.id, binding: binding)
    }
}
