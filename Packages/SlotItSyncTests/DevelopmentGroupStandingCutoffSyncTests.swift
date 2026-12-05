import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupStandingCutoffSyncTests {
    @Test(arguments: [false, true])
    func anEarlierGroupClockChangeCombinesWithALaterShorteningOrCadence(shorten: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let saved = try await groupSeries(in: fixture)
        let changes = try editCutoffs(of: saved.slot, in: fixture, shorten: shorten)
        for peer in [fixture.first, fixture.second] {
            let pending = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 1)
            #expect(try pending.prepareBackupExport().summary.pending == 2)
            try checkHistory(saved, in: pending, fixture: fixture, cancelled: false)
        }
        let clock = try #require(try await fixture.upload(fixture.first).first)
        let later = try #require(try await fixture.upload(fixture.second).first)
        try checkRevisions(clock, later, changes: changes, saved: saved)
        try await fixture.fetch([later.operation.id], on: fixture.first)
        try await fixture.fetch([clock.operation.id], on: fixture.second)
        let combined = try time(changes.lateTime.civilDate, minute: changes.earlyTime.minuteOfDay, duration: changes.lateTime.duration)
        func checkMerged(_ store: PracticeStore) throws {
            #expect(try store.standingSeriesSyncConflicts().isEmpty)
            let segments = try store.standingSlots()
            #expect(segments.first { $0.id == saved.slot.id }?.endsBefore == changes.earlyTime.civilDate)
            #expect(segments.first { $0.id == changes.earlyID }?.endsBefore == changes.lateTime.civilDate)
            let final = try #require(segments.first { $0.id == changes.lateID })
            #expect(final.firstTime == combined && final.recurrence == changes.cadence)
            #expect(final.group?.roster == saved.group.roster)
            #expect(try store.projectedStandingVisits(on: changes.earlyTime.start).compactMap(\.time) == [changes.earlyTime])
            #expect(try store.projectedStandingVisits(on: combined.start).compactMap(\.time) == [combined])
            #expect(try store.clientGroups().map(\.id) == [saved.group.id])
            try checkHistory(saved, in: store, fixture: fixture, cancelled: false)
        }
        for peer in [fixture.first, fixture.second] {
            try checkMerged(peer.store)
            try fixture.checkRetained([clock, later], on: peer)
        }
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: 1)
        try checkMerged(recovered.first.store)
        try checkMerged(recovered.second.store)
        let next = try recovered.second.store.bookStandingVisit(slotID: changes.lateID, on: time("2027-01-07").start)
        let after = try #require(try await recovered.upload(recovered.second).first)
        let booking = try PracticeBookingSyncWire.booking(after)
        #expect(booking.standingSlotID == changes.lateID && next.group == saved.group.roster)
        #expect(next.time.minuteOfDay == combined.minuteOfDay && next.time.duration == combined.duration)
        try await recovered.fetch([booking.id], on: recovered.first)
        #expect(try recovered.first.store.appointments().contains(next))
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func aDisbandBeforeTheSplitKeepsItsExactCutoffWithoutLeavingAnUnseenProposal(closeArrivesFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let saved = try await groupSeries(in: fixture)
        let clock = fixture.first, editor = fixture.second
        let changes = try editCutoffs(of: saved.slot, in: fixture, shorten: false)
        let preview = try clock.store.previewGroupDisband(groupID: saved.group.id)
        #expect(preview.canDisband && preview.repeats.map(\.id) == [changes.earlyID])
        #expect(preview.repeats.map(\.firstRemovedDate) == [changes.earlyTime.civilDate])
        #expect(preview.visits.map(\.id) == [saved.committed.id])
        let closeID = UUID()
        try clock.store.disbandGroup(preview, id: closeID)
        let clockRevision = try #require(try await fixture.upload(clock).first)
        let lateRevision = try #require(try await fixture.upload(editor).first)
        try checkRevisions(clockRevision, lateRevision, changes: changes, saved: saved)
        let unseenBooking = try editor.store.bookStandingVisit(slotID: changes.lateID, on: time("2027-01-07").start)
        try editor.store.setBookingConfirmation(true, for: unseenBooking)
        let unseenReceipts = try await fixture.upload(editor)
        let unseenOperations = try unseenReceipts.map(PracticeBookingSyncWire.booking)
        #expect(Set(unseenOperations.map(\.kind)) == [.create, .confirm])
        #expect(unseenOperations.allSatisfy { $0.standingSlotID == changes.lateID && $0.appointmentID == unseenBooking.id })
        let pending = try fixture.restoreLocal(from: clock.store, expectedRemainingSessions: 1)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        try checkHistory(saved, in: pending, fixture: fixture, cancelled: true)
        let close = try #require(try await fixture.upload(clock).first)
        #expect(close.operation.id == closeID)
        let disband = try #require(try PracticeGroupSync.Revision.decode(close, zone: .gmt).disband)
        #expect(disband.ends.map(\.standingID) == [changes.earlyID])
        #expect(disband.ends.map(\.effectiveDate) == [changes.earlyTime.civilDate])
        let cancellation = try PracticeBookingSyncWire.booking(#require(disband.bookingReceipts.first))
        #expect(cancellation.appointmentID == saved.committed.id && cancellation.kind == .cancel)

        if closeArrivesFirst {
            try await fixture.fetch([closeID], on: editor)
            #expect(try editor.store.clientGroups().map(\.id) == [saved.group.id])
            try await fixture.fetch([clockRevision.operation.id], on: editor)
        } else {
            try await fixture.fetch([clockRevision.operation.id], on: editor)
            #expect(try editor.store.standingSeriesSyncConflicts().isEmpty)
            #expect(try editor.store.projectedStandingVisits(on: changes.lateTime.start).map(\.slot.id) == [changes.lateID])
            try await fixture.fetch([closeID], on: editor)
        }
        try await fixture.fetch(unseenReceipts.map(\.operation.id) + [lateRevision.operation.id], on: clock)
        func checkClosed(_ store: PracticeStore) throws {
            #expect(try store.standingSeriesSyncConflicts().isEmpty)
            #expect(try store.disbandedClientGroups().map(\.id) == [saved.group.id])
            #expect(try store.reviewGroupMetadata(for: saved.group.id) == nil)
            #expect(try store.projectedStandingVisits(on: changes.lateTime.start).isEmpty)
            #expect(try store.projectedStandingVisits(on: changes.earlyTime.start).isEmpty)
            #expect(try store.standingSlots().first { $0.id == changes.lateID }?.endsBefore == changes.earlyTime.civilDate)
            #expect(throws: ScheduleError.standingVisitUnavailable) {
                _ = try store.bookStandingVisit(slotID: changes.lateID, on: changes.lateTime.start)
            }
            #expect(try store.appointments().contains(unseenBooking))
            #expect(try store.bookingStates().first { $0.id == unseenBooking.id }?.phase == .confirmed)
            #expect(Set(try store.bookingHistory(appointmentID: unseenBooking.id).map(\.id)) == Set(unseenOperations.map(\.id)))
            try checkHistory(saved, in: store, fixture: fixture, cancelled: true)
        }
        for peer in [clock, editor] {
            try checkClosed(peer.store)
            try fixture.checkRetained([clockRevision, lateRevision, close] + unseenReceipts, on: peer)
        }
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: editor.store, expectedRemainingSessions: 1)
        try checkClosed(restored.second.store)
        let next = try restored.edit(restored.second) { $0.notes = "Fake follow-up after the group closed" }
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [next])
        try await restored.fetch([next], on: restored.first)
        try checkClosed(restored.first.store)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func aStandingChoiceAfterMiddayDisbandDoesNotReviveAnUpcomingProposal(keepClock: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let saved = try await groupSeries(in: fixture)
        let disbanding = try time("2026-12-10", minute: 720)
        let closer = try await fixture.anotherPeer(now: disbanding.start)
        let lateClosure = try await fixture.anotherPeer(now: disbanding.start)
        let started = try closer.store.book(groupID: saved.group.id, expectedRevisionID: saved.group.revisionID,
                                            at: time(disbanding.civilDate, minute: 630))
        try closer.store.setBookingConfirmation(true, for: started)
        let startedCalendar = try await fixture.upload(closer)
        let attendance = try closer.store.groupAttendanceSession(for: started)
        let payment = try closer.store.previewGroupAttendance([fixture.clientID], in: attendance)
        #expect(payment.operation.decision?.purchaseID == fixture.purchaseID)
        let startedDebit = UUID()
        _ = try closer.store.saveGroupAttendance(payment, in: attendance, id: startedDebit)
        let startedLedger = try await fixture.upload(closer)
        #expect(startedLedger.map(\.operation.id) == [startedDebit])
        let exactPayment = try PracticeLedgerSyncWire.decode(#require(startedLedger.first)).entry
        let exactBooking = try closer.store.bookingHistory(appointmentID: started.id)
        for peer in [fixture.first, fixture.second] {
            try await fixture.fetch((startedCalendar + startedLedger).map(\.operation.id), on: peer)
        }

        let changes = try editCutoffs(of: saved.slot, in: fixture, shorten: false)
        #expect(disbanding.start < changes.earlyTime.start)
        let early = try #require(try await fixture.upload(fixture.first).first)
        let late = try #require(try await fixture.upload(fixture.second).first)
        try await fixture.fetch([late.operation.id], on: closer)
        let review = try closer.store.previewGroupDisband(groupID: saved.group.id)
        #expect(Set(review.repeats.map(\.firstRemovedDate)) == ["2026-12-17", "2026-12-24"])
        #expect(review.visits.map(\.id) == [saved.committed.id])
        try closer.store.disbandGroup(review)
        let disband = try #require(try await fixture.upload(closer).first)
        let originalClosure = try #require(try PracticeGroupSync.Revision.decode(disband, zone: .gmt).disband)
        #expect(originalClosure.recordedAt == disbanding.start)
        #expect(Set(originalClosure.ends.map(\.effectiveDate)) == ["2026-12-17", "2026-12-24"])
        let cancelled = try PracticeBookingSyncWire.booking(#require(originalClosure.bookingReceipts.first))
        #expect(originalClosure.bookingReceipts.count == 1 && cancelled.appointmentID == saved.committed.id)
        try await fixture.fetch([disband.operation.id, late.operation.id], on: fixture.first)
        try await fixture.fetch([early.operation.id, disband.operation.id], on: fixture.second)
        let held = try #require(try fixture.first.store.standingSeriesSyncConflicts().first)
        #expect(held.firstHeldDate == changes.earlyTime.civilDate)
        #expect(held.candidateRevisionIDs == [early.operation.id, late.operation.id])
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.standingSeriesSyncConflicts() == [held])
            #expect(try peer.store.projectedStandingVisits(on: changes.earlyTime.start).isEmpty)
            #expect(try peer.store.disbandedClientGroups().map(\.id) == [saved.group.id])
            try checkHistory(saved, in: peer.store, fixture: fixture, cancelled: true, remaining: 0)
        }

        let chooser = keepClock ? fixture.second : fixture.first
        let receiver = keepClock ? fixture.first : fixture.second
        let open = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 0)
        #expect(try open.standingSeriesSyncConflicts() == [held])
        let selected = keepClock ? early.operation.id : late.operation.id
        let choiceID = try chooser.store.resolveStandingSeriesSyncConflict(held, keeping: selected)
        let queued = try await fixture.pending(chooser)
        #expect(queued.map(\.operation.id) == [choiceID])
        let choice = try PracticeStandingCommandWire.decode(#require(queued.first).operation.payloadJSON, id: choiceID, zone: .gmt)
        #expect(choice.kind == .choose && Set(choice.parents) == [early.operation.id, late.operation.id] && choice.keeping == selected)
        #expect(choice.ends.isEmpty && (choice.bookings ?? []).isEmpty)
        let pending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 0)
        func checkClosed(_ store: PracticeStore) throws {
            #expect(try store.standingSeriesSyncConflicts().isEmpty)
            #expect(try store.disbandedClientGroups().map(\.id) == [saved.group.id])
            let proposals = try store.projectedStandingVisits(on: disbanding.start)
            #expect(!proposals.compactMap(\.time).contains { $0.start >= disbanding.start })
            #expect(try store.projectedStandingVisits(on: changes.lateTime.start).isEmpty)
            #expect(throws: ScheduleError.standingVisitUnavailable) {
                _ = try store.bookStandingVisit(slotID: changes.earlyID, on: changes.earlyTime.start)
            }
            #expect(try store.appointments().contains(started))
            #expect(try store.bookingStates().first { $0.id == started.id }?.phase == .confirmed)
            #expect(try store.bookingHistory(appointmentID: started.id) == exactBooking)
            #expect(try store.bookingHistory(appointmentID: saved.committed.id).filter { $0.kind == .cancel } == [cancelled])
            let ledger = try store.ledgerHistory()
            #expect(ledger.filter { $0.id == startedDebit } == [exactPayment])
            let debitIDs = Set(ledger.compactMap { entry -> UUID? in
                guard case .groupAttendance(let outcome) = entry.fact, outcome.decision?.purchaseID == fixture.purchaseID
                else { return nil }
                return entry.id
            })
            #expect(debitIDs == [saved.debit.id, startedDebit])
            try checkHistory(saved, in: store, fixture: fixture, cancelled: true, remaining: 0)
        }
        try checkClosed(pending)
        #expect(try await fixture.upload(chooser) == queued)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        try await fixture.fetch([choiceID], on: closer)
        try await fixture.fetch([early.operation.id], on: closer)
        try await fixture.fetch([choiceID, late.operation.id, early.operation.id], on: lateClosure)
        #expect(try lateClosure.store.clientGroups().map(\.id) == [saved.group.id])
        if keepClock {
            #expect(try lateClosure.store.projectedStandingVisits(on: disbanding.start).compactMap(\.time) == [changes.earlyTime])
        }
        try await fixture.fetch([disband.operation.id] + (startedCalendar + startedLedger).map(\.operation.id), on: lateClosure)
        for peer in [chooser, receiver, closer, lateClosure] {
            try checkClosed(peer.store)
            try fixture.checkRetained([early, late, disband] + queued + startedCalendar + startedLedger, on: peer)
        }
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: pending, expectedRemainingSessions: 0)
        try checkClosed(restored.first.store)
        try checkClosed(restored.second.store)
        let replacement = try restored.second.store.book(clientID: fixture.recipientID, at: changes.earlyTime)
        let queuedBooking = try await restored.upload(restored.second)
        let booked = try PracticeBookingSyncWire.booking(#require(queuedBooking.first))
        #expect(queuedBooking.count == 1 && booked.appointmentID == replacement.id && booked.time == changes.earlyTime)
        try await restored.fetch([booked.id], on: restored.first)
        #expect(try restored.first.store.appointments().contains(replacement))
        try checkClosed(restored.first.store)
        try await restored.checkCaughtUp()
    }

    private struct GroupSeries {
        let group: ClientGroup
        let slot: StandingSlot
        let paid: Appointment
        let committed: Appointment
        let debit: LedgerEntry
        let commitment: [BookingOperation]
    }

    private struct Changes {
        let earlyID: UUID
        let lateID: UUID
        let earlyTime: AppointmentTime
        let lateTime: AppointmentTime
        let cadence: StandingRecurrence
    }

    private func groupSeries(in fixture: DevelopmentProfileCloudFixture) async throws -> GroupSeries {
        let store = fixture.first.store
        let group = try store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID], defaults: .init(duration: 60))
        let series = try store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
                                                       startingAt: time("2026-12-03"))
        let session = try store.groupAttendanceSession(for: series.firstVisit)
        let attendance = try store.previewGroupAttendance([fixture.clientID], in: session)
        #expect(attendance.operation.decision?.purchaseID == fixture.purchaseID)
        let debitID = UUID()
        _ = try store.saveGroupAttendance(attendance, in: session, id: debitID)
        let committed = try store.bookStandingVisit(slotID: series.slot.id, on: time("2026-12-17").start)
        try store.setBookingConfirmation(true, for: committed)
        let calendar = try await fixture.upload(fixture.first)
        try await fixture.fetch(calendar.map(\.operation.id), on: fixture.second)
        let outcomes = try await fixture.upload(fixture.first)
        try await fixture.fetch(outcomes.map(\.operation.id), on: fixture.second)
        let written = try #require((calendar + outcomes).first { $0.operation.id == debitID })
        let debit = try PracticeLedgerSyncWire.decode(written).entry
        return try .init(group: group, slot: series.slot, paid: series.firstVisit, committed: committed, debit: debit,
                         commitment: store.bookingHistory(appointmentID: committed.id))
    }

    private func editCutoffs(of slot: StandingSlot, in fixture: DevelopmentProfileCloudFixture, shorten: Bool) throws -> Changes {
        let clock = fixture.first.store, editor = fixture.second.store
        let early = try time("2026-12-10", minute: 780)
        let late = try time("2026-12-24", duration: shorten ? 30 : 60)
        let first = try #require(slot.visit(on: early.start))
        let later = try #require(slot.visit(on: late.start))
        let earlyID = UUID(), lateID = UUID()
        let cadence: StandingRecurrence = shorten ? .weekly : .everyOtherWeek
        _ = try clock.saveStandingRevision(clock.previewStandingRevision(from: first, startingAt: early), id: earlyID)
        _ = try editor.saveStandingRevision(editor.previewStandingRevision(from: later, startingAt: late, recurrence: cadence,
                                                                           movingBookedVisits: shorten), id: lateID)
        return .init(earlyID: earlyID, lateID: lateID, earlyTime: early, lateTime: late, cadence: cadence)
    }

    private func checkRevisions(_ clock: PracticeSyncStoredOperation, _ later: PracticeSyncStoredOperation,
                                changes: Changes, saved: GroupSeries) throws {
        let left = try PracticeStandingCommandWire.decode(clock.operation.payloadJSON, id: clock.operation.id, zone: .gmt)
        let right = try PracticeStandingCommandWire.decode(later.operation.payloadJSON, id: later.operation.id, zone: .gmt)
        #expect(left.replacement?.id == changes.earlyID && left.replacement?.groupID == saved.group.id)
        #expect(left.replacement?.minute == changes.earlyTime.minuteOfDay)
        #expect(right.replacement?.id == changes.lateID && right.replacement?.groupID == saved.group.id)
        #expect(right.replacement?.duration == changes.lateTime.duration && right.replacement?.recurrence == changes.cadence)
        #expect(left.ends.map(\.standingID) == [saved.slot.id] && right.ends.map(\.standingID) == [saved.slot.id])
        #expect((left.bookings ?? []).isEmpty && (right.bookings ?? []).isEmpty)
    }

    private func checkHistory(_ saved: GroupSeries, in store: PracticeStore, fixture: DevelopmentProfileCloudFixture,
                              cancelled: Bool, remaining: Int = 1) throws {
        #expect(try store.appointments().contains(saved.paid))
        let bookings = try store.bookingHistory(appointmentID: saved.committed.id)
        #expect(bookings.filter { $0.kind != .cancel } == saved.commitment)
        #expect(bookings.filter { $0.kind == .cancel }.count == (cancelled ? 1 : 0))
        let state = try #require(try store.bookingStates().first { $0.id == saved.committed.id })
        #expect(state.phase == (cancelled ? .cancelled : .confirmed))
        #expect(try store.ledgerHistory().filter { $0.id == saved.debit.id } == [saved.debit])
        #expect(try store.soloPackages(clientID: fixture.clientID).balances[DevelopmentProfileCloudFixture.package] == remaining)
    }

    private func time(_ civilDate: String, minute: Int = 540, duration: Int = 60) throws -> AppointmentTime {
        try AppointmentTime(civilDate: civilDate, minuteOfDay: minute, zone: .gmt, duration: duration)
    }
}
