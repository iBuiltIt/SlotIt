import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSessionAttentionSyncTests {
    @Test func anInterruptedEnrollmentRollsBackTheSnoozeAndItsPendingIntent() throws {
        let fixture = try Fixture(booked: true)
        let store = try fixture.peer()
        let visit = try #require(fixture.booking)
        let (row, marker) = try fixture.attention(for: visit.id, in: store)
        let date = try Fixture.time("2026-12-17")
        #expect(throws: SessionAttentionError.chooseFutureDate) {
            try store.setSessionAttention(marker, for: fixture.client.id, on: row, sleepUntil: Fixture.clock())
        }
        try store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_attention_enrollment BEFORE INSERT ON practice_sync_attention_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try store.setSessionAttention(marker, for: fixture.client.id, on: row, sleepUntil: date.start)
        }
        #expect(try fixture.attention(for: visit.id, in: store).1 == marker)
        #expect(try Fixture.intents(in: store).isEmpty)
        try store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_attention_enrollment") }
        try store.setSessionAttention(marker, for: fixture.client.id, on: row, sleepUntil: date.start)
        let (sleepingRow, sleeping) = try fixture.attention(for: visit.id, in: store)
        #expect(sleeping.isSleeping(at: Fixture.clock()))
        try store.setSessionAttention(sleeping, for: fixture.client.id, on: sleepingRow, sleepUntil: nil)
        let pending = try store.pendingSessionAttentionSyncOperations(for: fixture.binding)
        let snooze = try #require(pending.first)
        let wake = try #require(pending.last)
        #expect(pending.count == 2)
        #expect(try store.pendingOrdinarySessionAttentionSyncOperations(for: fixture.binding) == pending)
        #expect(try Fixture.intents(in: store) == [snooze.operation.id, wake.operation.id])
        let encoded = try PracticeSessionAttentionSyncWire.decode(snooze, zone: .gmt)
        #expect(encoded.wakeDate == date.civilDate)
        #expect(try encoded.key == marker.key)
        #expect(wake.operation.payloadJSON.contains(#""wakeDate":null"#))
        #expect(try PracticeSessionAttentionSyncWire.decode(wake, zone: .gmt).predecessorID == snooze.operation.id)

        let stale = fixture.anotherBinding()
        #expect(throws: PracticeSyncError.headChanged) {
            try store.acknowledgeSessionAttentionSyncOperations([snooze.address, stale.address(for: wake.operation.id)], for: fixture.binding)
        }
        #expect(try store.pendingSessionAttentionSyncOperations(for: fixture.binding) == pending)
        try store.acknowledgeSessionAttentionSyncOperations([snooze.address, snooze.address], for: fixture.binding)
        #expect(try store.pendingSessionAttentionSyncOperations(for: fixture.binding) == [wake])
        #expect(try Fixture.variants(snooze, in: store) == [snooze])
        try store.acknowledgeExactOrdinarySessionAttentionSyncOperations([wake], for: fixture.binding)
        #expect(try Fixture.intents(in: store).isEmpty)
    }

    @Test func ordinarySnoozeAndWakeWaitForTheBookingAndOnlyClearOnExactReceipts() throws {
        let fixture = try Fixture(booked: false)
        let source = try fixture.peer()
        let receiver = try fixture.peer()
        let visit = try source.book(clientID: fixture.client.id, at: Fixture.time("2026-12-14"))
        let booking = try #require(try source.pendingBookingSyncOperations(for: fixture.binding).first)
        let (row, marker) = try fixture.attention(for: visit.id, in: source)
        try source.setSessionAttention(marker, for: fixture.client.id, on: row, sleepUntil: Fixture.time("2026-12-17").start)
        let (sleepingRow, sleeping) = try fixture.attention(for: visit.id, in: source)
        try source.setSessionAttention(sleeping, for: fixture.client.id, on: sleepingRow, sleepUntil: nil)
        #expect(try source.pendingOrdinarySessionAttentionSyncOperations(for: fixture.binding).isEmpty)
        try receiver.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
        try source.acknowledgeVerifiedPracticeSyncOperations([booking], for: fixture.binding, includesSessionNotes: false)

        let pending = try source.pendingOrdinarySessionAttentionSyncOperations(for: fixture.binding)
        let snooze = try #require(pending.first)
        let wake = try #require(pending.last)
        #expect(pending.count == 2)
        #expect(try PracticeSessionAttentionSyncWire.decode(wake, zone: .gmt).predecessorID == snooze.operation.id)
        #expect(try source.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
        #expect(try source.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
                                                         includesSessionAttention: true) == pending)
        try source.acknowledgeVerifiedPracticeSyncOperations(pending, for: fixture.binding, includesSessionNotes: true)
        #expect(try source.pendingOrdinarySessionAttentionSyncOperations(for: fixture.binding) == pending)

        let variant = Fixture.replacingPayload(in: wake, with: wake.operation.payloadJSON + "\n")
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try source.acknowledgeExactOrdinarySessionAttentionSyncOperations([snooze, variant], for: fixture.binding)
        }
        let stale = PracticeSyncStoredOperation(operation: wake.operation,
            address: fixture.anotherBinding().address(for: wake.operation.id), isBaseline: false)
        #expect(throws: PracticeSyncError.headChanged) {
            try source.acknowledgeExactOrdinarySessionAttentionSyncOperations([snooze, stale], for: fixture.binding)
        }
        #expect(try source.pendingOrdinarySessionAttentionSyncOperations(for: fixture.binding) == pending)

        try receiver.applyReceivedPracticeSyncOperations([wake, snooze, wake], for: fixture.binding)
        #expect(try fixture.attention(for: visit.id, in: receiver).1.revisionID == wake.operation.id)
        #expect(try fixture.attention(for: visit.id, in: receiver).1.sleepUntil == nil)
        #expect(try Fixture.intents(in: receiver).isEmpty)
        try source.acknowledgeVerifiedPracticeSyncOperations([snooze, wake, snooze], for: fixture.binding,
                                                           includesSessionNotes: false, includesSessionAttention: true)
        try source.acknowledgeExactOrdinarySessionAttentionSyncOperations(pending, for: fixture.binding)
        #expect(try Fixture.intents(in: source).isEmpty)
        for peer in [source, receiver] {
            #expect(try Fixture.variants(snooze, in: peer) == [snooze])
            #expect(try Fixture.variants(wake, in: peer) == [wake])
        }
    }

    @Test func aLocallyReplayedLedgerHeadDoesNotMakeAnAttentionMarkerEligibleForOrdinaryDelivery() throws {
        let fixture = try Fixture(booked: false)
        let source = try fixture.peer()
        let receiver = try fixture.peer()
        let visit = try source.book(clientID: fixture.client.id, at: Fixture.time("2026-12-14"))
        let acceptedBooking = try #require(try source.pendingBookingSyncOperations(for: fixture.binding).first)
        try source.acknowledgeVerifiedPracticeSyncOperations([acceptedBooking], for: fixture.binding, includesSessionNotes: false)
        try receiver.applyReceivedPracticeSyncOperations([acceptedBooking], for: fixture.binding)
        let ledgerFixture = try fixture.peer()
        try ledgerFixture.applyReceivedPracticeSyncOperations([acceptedBooking], for: fixture.binding)
        // Reconciliation creates a legacy outcome that can be corrected locally.
        try ledgerFixture.reconcileAttendance([visit.id: .init(.noShow)])
        let review = try ledgerFixture.attendanceReview(appointmentID: visit.id)
        let original = try #require(review.headIDs.first)
        let records = try ledgerFixture.db.read { try PracticeBookingSync.variants(for: original, in: $0) }
        #expect(records.map(\.operation.recordType) == [PracticeLedgerSyncWire.recordType])
        let cleared = UUID()
        try ledgerFixture.correctAttendance(appointmentID: visit.id, expectedHeads: review.headIDs,
            replacement: nil, note: "Fake correction", id: cleared)
        try source.replayLedgerEntries(ledgerFixture.ledgerHistory())
        #expect(try source.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox") }.isEmpty)

        let (row, _) = try fixture.attention(for: visit.id, in: source)
        let marker = try #require(row.attentionIssues(at: Fixture.clock()).first { $0.kind == .needsAttendance })
        #expect(marker.key.context.hasSuffix(cleared.uuidString))
        try source.setSessionAttention(marker, for: fixture.client.id, on: row, sleepUntil: Fixture.time("2026-12-17").start)
        let exact = try #require(try source.pendingSessionAttentionSyncOperations(for: fixture.binding).first)
        #expect(try source.pendingOrdinarySessionAttentionSyncOperations(for: fixture.binding).isEmpty)
        try source.acknowledgeExactOrdinarySessionAttentionSyncOperations([exact], for: fixture.binding)
        #expect(try Fixture.intents(in: source) == [exact.operation.id])

        try receiver.applyReceivedPracticeSyncOperations([exact], for: fixture.binding)
        #expect(try Fixture.materializedIDs(in: receiver).isEmpty)
        #expect(try Fixture.variants(exact, in: receiver) == [exact])
    }

    @Test func anOrdinaryAttentionCollisionHoldsItsExactReceiptAndItsDependentWake() throws {
        let fixture = try Fixture(booked: false)
        let source = try fixture.peer()
        let visit = try source.book(clientID: fixture.client.id, at: Fixture.time("2026-12-14"))
        let booking = try #require(try source.pendingBookingSyncOperations(for: fixture.binding).first)
        try source.acknowledgeVerifiedPracticeSyncOperations([booking], for: fixture.binding, includesSessionNotes: false)
        let (row, marker) = try fixture.attention(for: visit.id, in: source)
        try source.setSessionAttention(marker, for: fixture.client.id, on: row, sleepUntil: Fixture.time("2026-12-17").start)
        let (sleepingRow, sleeping) = try fixture.attention(for: visit.id, in: source)
        try source.setSessionAttention(sleeping, for: fixture.client.id, on: sleepingRow, sleepUntil: nil)
        let pending = try source.pendingOrdinarySessionAttentionSyncOperations(for: fixture.binding)
        #expect(pending.count == 2)
        let snooze = try #require(pending.first)
        let variant = Fixture.replacingPayload(in: snooze, with: snooze.operation.payloadJSON + "\n")
        try source.applyReceivedPracticeSyncOperations([variant], for: fixture.binding)
        #expect(try source.pendingOrdinarySessionAttentionSyncOperations(for: fixture.binding).isEmpty)
        try source.acknowledgeExactOrdinarySessionAttentionSyncOperations(pending, for: fixture.binding)
        #expect(try Fixture.intents(in: source) == Set(pending.map(\.operation.id)))
        let receipts = try Fixture.variants(snooze, in: source)
        #expect(receipts.count == 2 && receipts.contains(snooze) && receipts.contains(variant))
    }

    @Test func anEarlyWakeWaitsForTheBookingHeadAndItsSnoozeAcrossReopen() throws {
        let fixture = try Fixture(booked: false)
        let source = try fixture.peer()
        let booked = try source.book(clientID: fixture.client.id, at: Fixture.time("2026-12-14"))
        let booking = try #require(try source.pendingBookingSyncOperations(for: fixture.binding).first)
        let (row, marker) = try fixture.attention(for: booked.id, in: source)
        let end = try Fixture.time("2026-12-17")
        try source.setSessionAttention(marker, for: fixture.client.id, on: row, sleepUntil: end.start)
        let (sleepingRow, asleep) = try fixture.attention(for: booked.id, in: source)
        try source.setSessionAttention(asleep, for: fixture.client.id, on: sleepingRow, sleepUntil: nil)
        #expect(try source.pendingSessionAttentionSyncOperations(for: fixture.binding).isEmpty)
        try source.acknowledgeBookingSyncOperations([booking.address], for: fixture.binding)
        let pending = try source.pendingSessionAttentionSyncOperations(for: fixture.binding)
        let snooze = try #require(pending.first)
        let wake = try #require(pending.last)
        let exactWake = Fixture.replacingPayload(in: wake, with:
            String(wake.operation.payloadJSON.dropLast()) + #", "futureOptional":1.0000000000000000007}"#)
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appending(path: "attention.sqlite")
        do {
            let receiver = try fixture.peer(at: url)
            try receiver.applyReceivedPracticeSyncOperations([exactWake, exactWake], for: fixture.binding)
            #expect(try Fixture.variants(exactWake, in: receiver) == [exactWake])
        }
        let reopened = try PracticeStore(url: url, now: Fixture.clock)
        try reopened.applyReceivedPracticeSyncOperations([snooze], for: fixture.binding)
        #expect(try Fixture.materializedIDs(in: reopened).isEmpty)
        try reopened.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
        let (_, settled) = try fixture.attention(for: booked.id, in: reopened)
        #expect(settled.revisionID == wake.operation.id && settled.sleepUntil == nil)
        #expect(try Fixture.materializedIDs(in: reopened) == [snooze.operation.id, wake.operation.id])
        #expect(try Fixture.variants(exactWake, in: reopened) == [exactWake])
        #expect(try Fixture.intents(in: reopened).isEmpty)

        let firstDownload = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try firstDownload.importInitialSyncDownload(.init(binding: fixture.binding, baseline: fixture.baseline,
            laterOperations: [exactWake, snooze, booking]))
        #expect(try fixture.attention(for: booked.id, in: firstDownload).1 == settled)
        #expect(try Fixture.variants(exactWake, in: firstDownload) == [exactWake])
        #expect(try source.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
    }

    @Test(arguments: [false, true])
    func aMixedFetchHoldsBothVariantsOfAReusedBookingIdentity(reverse: Bool) throws {
        let fixture = try Fixture(booked: false)
        let source = try fixture.peer()
        let visit = try source.book(clientID: fixture.client.id, at: Fixture.time("2026-12-14"))
        let booking = try #require(try source.pendingBookingSyncOperations(for: fixture.binding).first)
        let (_, marker) = try fixture.attention(for: visit.id, in: source)
        let wire = PracticeSessionAttentionSyncWire(marker.key, predecessorID: nil, wakeDate: "2026-12-17")
        let snooze = try wire.entry(id: booking.operation.id, binding: fixture.binding)
        let receiver = try fixture.peer()
        try receiver.applyReceivedPracticeSyncOperations(reverse ? [snooze, booking] : [booking, snooze], for: fixture.binding)
        let variants = try Fixture.variants(booking, in: receiver)
        #expect(variants.count == 2 && variants.contains(booking) && variants.contains(snooze))
        #expect(try receiver.appointments().isEmpty)
        #expect(try Fixture.materializedIDs(in: receiver).isEmpty)
        #expect(try receiver.sessionAttentionSyncConflictVisitIDs(for: fixture.binding) == [visit.id])
    }

    @Test func anImpossibleStagedPredecessorHoldsTheMixedFetchAndItsExactEvidence() throws {
        let fixture = try Fixture(booked: false)
        let source = try fixture.peer()
        let visit = try source.book(clientID: fixture.client.id, at: Fixture.time("2026-12-14"))
        let booking = try #require(try source.pendingBookingSyncOperations(for: fixture.binding).first)
        let (_, marker) = try fixture.attention(for: visit.id, in: source)
        let wire = PracticeSessionAttentionSyncWire(marker.key, predecessorID: booking.operation.id, wakeDate: nil)
        let wake = try wire.entry(id: UUID(), binding: fixture.binding)
        let receiver = try fixture.peer()
        try receiver.applyReceivedPracticeSyncOperations([wake], for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try receiver.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
        }
        #expect(try receiver.appointments().isEmpty)
        #expect(try Fixture.variants(booking, in: receiver).isEmpty)
        #expect(try Fixture.variants(wake, in: receiver) == [wake])
        #expect(try receiver.practiceSyncReplayBlockReason(for: fixture.binding) == .malformedPayload)
        let evidence = try receiver.db.read { try PracticeBookingSyncEngineState.readReplayBlock(for: fixture.binding, in: $0) }
        #expect(evidence.count == 2 && evidence.contains(booking) && evidence.contains(wake))
    }

    @Test func aLateSnoozeKeepsItsOriginalDayAndDoesNotHideAnExpiredIssue() throws {
        let fixture = try Fixture(booked: true)
        let source = try fixture.peer()
        let visit = try #require(fixture.booking)
        let (row, marker) = try fixture.attention(for: visit.id, in: source)
        let date = try Fixture.time("2026-12-17")
        try source.setSessionAttention(marker, for: fixture.client.id, on: row, sleepUntil: date.start)
        let entry = try #require(try source.pendingSessionAttentionSyncOperations(for: fixture.binding).first)
        let later = try Fixture.time("2026-12-18").start
        let receiver = try fixture.peer(now: { later })
        try receiver.applyReceivedSessionAttentionSyncOperations([entry], for: fixture.binding)
        let (_, received) = try fixture.attention(for: visit.id, in: receiver, at: later)
        #expect(received.sleepUntil == receiver.sessionCalendar.startOfDay(for: date.start))
        #expect(!received.isSleeping(at: later))
        #expect(try receiver.sessionAttentionSummary().clientIDs == [fixture.client.id])
    }

    @Test func aMarkerForClearedAttendanceWaitsForTheExactLedgerHead() throws {
        let fixture = try Fixture(booked: true)
        let source = try fixture.peer()
        let receiver = try fixture.peer()
        let visit = try #require(fixture.booking)
        try source.recordAttendance(.init(.noShow), appointmentID: visit.id)
        let reviewed = try source.attendanceReview(appointmentID: visit.id)
        let cleared = UUID()
        try source.correctAttendance(appointmentID: visit.id, expectedHeads: reviewed.headIDs,
                                     replacement: nil, note: "Fake correction", id: cleared)
        let (row, marker) = try fixture.attention(for: visit.id, in: source)
        #expect(marker.key.context.hasSuffix(cleared.uuidString))
        try source.setSessionAttention(marker, for: fixture.client.id, on: row, sleepUntil: Fixture.time("2026-12-17").start)
        #expect(try source.pendingSessionAttentionSyncOperations(for: fixture.binding).isEmpty)
        let exact = try Fixture.enrolled(in: source)
        try receiver.applyReceivedSessionAttentionSyncOperations([exact], for: fixture.binding)
        #expect(try Fixture.materializedIDs(in: receiver).isEmpty)
        try receiver.replayLedgerEntries(source.ledgerHistory())
        try receiver.applyReceivedSessionAttentionSyncOperations([], for: fixture.binding)
        #expect(try fixture.attention(for: visit.id, in: receiver).1.revisionID == exact.operation.id)
        #expect(try Fixture.variants(exact, in: receiver) == [exact])
    }

    @Test func competingWakeAndNewSnoozeAreHeldWithoutInterruptingAttentionProjection() throws {
        let fixture = try Fixture(booked: true, initiallySleeping: true)
        let left = try fixture.peer()
        let date = try Fixture.time("2026-12-18").start
        let right = try fixture.peer(now: { date })
        let receiver = try fixture.peer()
        let visit = try #require(fixture.booking)
        let (row, common) = try fixture.attention(for: visit.id, in: left)
        try left.setSessionAttention(common, for: fixture.client.id, on: row, sleepUntil: nil)
        let (laterRow, old) = try fixture.attention(for: visit.id, in: right, at: date)
        let future = try Fixture.time("2026-12-21")
        try right.setSessionAttention(old, for: fixture.client.id, on: laterRow, sleepUntil: future.start)
        let wake = try #require(try left.pendingSessionAttentionSyncOperations(for: fixture.binding).first)
        let snooze = try #require(try right.pendingSessionAttentionSyncOperations(for: fixture.binding).first)

        try receiver.applyReceivedSessionAttentionSyncOperations([snooze, wake], for: fixture.binding)
        #expect(try fixture.attention(for: visit.id, in: receiver).1 == common)
        #expect(try receiver.sessionAttentionSyncConflictVisitIDs(for: fixture.binding) == [visit.id])
        #expect(try Fixture.variants(wake, in: receiver) == [wake])
        #expect(try Fixture.variants(snooze, in: receiver) == [snooze])
        try left.applyReceivedSessionAttentionSyncOperations([snooze], for: fixture.binding)
        try left.acknowledgeSessionAttentionSyncOperations([wake.address], for: fixture.binding)
        #expect(try left.pendingSessionAttentionSyncOperations(for: fixture.binding).isEmpty)
        #expect(try Fixture.intents(in: left) == [wake.operation.id])
        let (visible, awake) = try fixture.attention(for: visit.id, in: left)
        #expect(awake.revisionID == wake.operation.id && awake.sleepUntil == nil)
        #expect(throws: SessionAttentionError.issueChanged) {
            try left.setSessionAttention(awake, for: fixture.client.id, on: visible, sleepUntil: future.start)
        }
    }

    @Test func anUnbookedAttentionMarkerWaitsForItsExactStandingOccurrence() throws {
        let fixture = try Fixture(booked: false)
        let source = try fixture.peer()
        let receiver = try fixture.peer()
        let time = try Fixture.time("2026-12-17")
        let slot = try source.addStandingSlot(clientID: fixture.client.id, startingAt: time)
        let proposal = try #require(slot.visit(on: time.start))
        let weekday = source.sessionCalendar.component(.weekday, from: time.start)
        let availability = try WeeklyAvailability(weekday: weekday, window: 1200..<1320)
        try source.setWeeklyAvailability(availability, for: fixture.client.id)
        let (row, marker) = try fixture.attention(for: proposal.id, in: source, projecting: [time.start])
        #expect(marker.kind == .needsNewTime)
        try source.setSessionAttention(marker, for: fixture.client.id, on: row, sleepUntil: Fixture.time("2026-12-18").start)
        #expect(try source.pendingSessionAttentionSyncOperations(for: fixture.binding).isEmpty)
        let exact = try Fixture.enrolled(in: source)
        #expect(try source.pendingOrdinarySessionAttentionSyncOperations(for: fixture.binding).isEmpty)
        try source.acknowledgeExactOrdinarySessionAttentionSyncOperations([exact], for: fixture.binding)
        #expect(try Fixture.intents(in: source) == [exact.operation.id])
        try receiver.applyReceivedSessionAttentionSyncOperations([exact], for: fixture.binding)
        #expect(try Fixture.materializedIDs(in: receiver).isEmpty)
        // Simulate receipt of the existing standing slot independently.
        try receiver.db.write { try receiver.insertStandingSlot(slot, in: $0) }
        try receiver.setWeeklyAvailability(availability, for: fixture.client.id)
        try receiver.applyReceivedSessionAttentionSyncOperations([], for: fixture.binding)
        #expect(try fixture.attention(for: proposal.id, in: receiver, projecting: [time.start]).1.revisionID == exact.operation.id)
        #expect(try receiver.appointments().isEmpty)
    }

    @Test func unrelatedBookingEvidenceAndBlackoutsCannotCreateAnAttentionMarker() throws {
        let fixture = try Fixture(booked: true)
        let peer = try fixture.peer()
        let visit = try #require(fixture.booking)
        let (_, known) = try fixture.attention(for: visit.id, in: peer)
        let scheduledDay = try Fixture.time("2026-12-17").civilDate
        let forged = PracticeSessionAttentionSyncWire(visitID: UUID(), issue: known.kind.rawValue, subject: "",
            context: known.key.context, predecessorID: nil, wakeDate: scheduledDay)
        let blackout = PracticeSessionAttentionSyncWire(visitID: visit.id, issue: SessionAttention.Kind.blackout.rawValue,
            subject: "", context: known.key.context, predecessorID: nil, wakeDate: scheduledDay)
        for wire in [forged, blackout] {
            let entry = try wire.entry(id: UUID(), binding: fixture.binding)
            #expect(throws: PracticeSyncImportError.unsupportedPayload) {
                try peer.applyReceivedSessionAttentionSyncOperations([entry], for: fixture.binding)
            }
            #expect(try Fixture.variants(entry, in: peer).isEmpty)
        }
        #expect(try Fixture.materializedIDs(in: peer).isEmpty)
        #expect(try fixture.attention(for: visit.id, in: peer).1 == known)
    }
}

private struct Fixture {
    let client: Client
    let booking: Appointment?
    let binding: PracticeSyncBinding
    let contents: PracticeSyncZoneContents
    let baseline: PracticeSyncBaseline

    init(booked: Bool, initiallySleeping: Bool = false) throws {
        let source = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
        let client = try source.addClient(name: "Taylor Example")
        self.client = client
        booking = try booked ? source.book(clientID: client.id, at: Self.time("2026-12-14")) : nil
        if initiallySleeping, let booking {
            let row = try #require(try source.sessionVisits(for: client.id, projecting: []).first { $0.id == booking.id })
            let marker = try #require(row.attentionIssues(at: Self.clock()).first)
            try source.setSessionAttention(marker, for: client.id, on: row, sleepUntil: Self.time("2026-12-17").start)
        }
        let snapshot = try source.captureInitialSyncSource()
        baseline = snapshot.baseline
        let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                          userRecordName: "FakeOwner")
        let binding = PracticeSyncBinding(account: account, practiceID: snapshot.practiceID, generation:
            .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: snapshot.baseline))
        self.binding = binding
        contents = PracticeSyncZoneContents(manifest: .init(binding: binding), operations: snapshot.baseline.operations.map {
            PracticeSyncStoredOperation(operation: $0, address: binding.address(for: $0.id), isBaseline: true)
        })
    }

    static func time(_ date: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: 600, zone: .gmt, duration: 60)
    }

    static func clock() -> Date { Date(timeIntervalSince1970: 1_797_324_000) }

    func peer(at url: URL? = nil, now: @escaping @Sendable () -> Date = { Self.clock() }) throws -> PracticeStore {
        let store: PracticeStore
        if let url { store = try PracticeStore(url: url, initialTimeZone: .gmt, now: now) }
        else { store = try PracticeStore(inMemoryWith: .gmt, now: now) }
        try store.importInitialSyncBaseline(contents, for: binding)
        return store
    }

    func attention(for visit: UUID, in store: PracticeStore, projecting: [Date] = [], at date: Date = Self.clock())
        throws -> (SessionVisit, SessionAttention) {
        let row = try #require(try store.sessionVisits(for: client.id, projecting: projecting).first { $0.id == visit })
        return (row, try #require(row.attentionIssues(at: date).first))
    }

    func anotherBinding() -> PracticeSyncBinding {
        PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID,
                            generation: .init(number: 2, zone: .init(ownerName: binding.account.userRecordName), baseline: baseline))
    }

    static func intents(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { try Set(UUID.fetchAll($0, sql: "SELECT op_id FROM session_attention_outbox")) }
    }

    static func materializedIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { try Set(UUID.fetchAll($0, sql: "SELECT id FROM session_attention_op")) }
    }

    static func variants(_ entry: PracticeSyncStoredOperation, in store: PracticeStore) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0) }
    }

    static func enrolled(in store: PracticeStore) throws -> PracticeSyncStoredOperation {
        try store.db.read { db in
            let bytes = try #require(try Data.fetchOne(db, sql: "SELECT envelope FROM practice_sync_attention_outbox"))
            return try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
        }
    }

    static func replacingPayload(in entry: PracticeSyncStoredOperation, with payload: String) -> PracticeSyncStoredOperation {
        let operation = PracticeSyncOperation(id: entry.operation.id, recordType: entry.operation.recordType, payloadJSON: payload)
        return PracticeSyncStoredOperation(operation: operation, address: entry.address, isBaseline: false)
    }
}
