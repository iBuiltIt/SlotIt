import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentStandingCutoffSyncTests {
    @Test(arguments: [false, true])
    func anEarlierClockChangeCombinesWithALaterCompatibleRevision(shorten: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let clock = fixture.first, editor = fixture.second
        let saved = try await series(in: fixture, recurrence: .weekly, bookedOn: "2026-12-17")
        let early = try Self.time("2026-12-10", minute: 780)
        let late = try Self.time("2026-12-24", duration: shorten ? 30 : 60)
        let cadence: StandingRecurrence = shorten ? .weekly : .everyOtherWeek
        let earlyID = UUID(), lateID = UUID()
        let firstOccurrence = try #require(saved.slot.visit(on: early.start))
        let laterOccurrence = try #require(saved.slot.visit(on: late.start))
        let earlyChange = try clock.store.previewStandingRevision(from: firstOccurrence, startingAt: early)
        let lateChange = try editor.store.previewStandingRevision(from: laterOccurrence, startingAt: late, recurrence: cadence,
                                                                  movingBookedVisits: shorten)
        _ = try clock.store.saveStandingRevision(earlyChange, id: earlyID)
        _ = try editor.store.saveStandingRevision(lateChange, id: lateID)

        for peer in [clock, editor] {
            let pending = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 1)
            #expect(try pending.prepareBackupExport().summary.pending == 2)
            try checkHistory(saved, in: pending, fixture: fixture)
        }
        let clockBatch = try await fixture.upload(clock)
        let editorBatch = try await fixture.upload(editor)
        let clockReceipt = try #require(clockBatch.first)
        let editorReceipt = try #require(editorBatch.first)
        #expect(clockBatch.count == 1 && editorBatch.count == 1)
        let clockWire = try command(clockReceipt)
        let editorWire = try command(editorReceipt)
        #expect(clockWire.replacement?.id == earlyID && clockWire.replacement?.sourceID == saved.slot.id)
        #expect(clockWire.replacement?.minute == early.minuteOfDay && clockWire.ends.map(\.effectiveDate) == [early.civilDate])
        #expect(editorWire.replacement?.id == lateID && editorWire.replacement?.sourceID == saved.slot.id)
        #expect(editorWire.replacement?.duration == late.duration && editorWire.replacement?.recurrence == cadence)
        #expect(editorWire.replacement?.minute == late.minuteOfDay && editorWire.ends.map(\.effectiveDate) == [late.civilDate])
        #expect((clockWire.bookings ?? []).isEmpty && (editorWire.bookings ?? []).isEmpty)
        try await fixture.fetch([editorReceipt.operation.id, editorReceipt.operation.id], on: clock)
        try await fixture.fetch([clockReceipt.operation.id], on: editor)

        let combined = try Self.time(late.civilDate, minute: early.minuteOfDay, duration: late.duration)
        func checkMerged(_ store: PracticeStore) throws {
            #expect(try store.standingSeriesSyncConflicts().isEmpty)
            let slots = try store.standingSlots()
            #expect(slots.first { $0.id == saved.slot.id }?.endsBefore == early.civilDate)
            #expect(slots.first { $0.id == earlyID }?.firstTime == early)
            #expect(slots.first { $0.id == earlyID }?.endsBefore == late.civilDate)
            #expect(slots.first { $0.id == lateID }?.firstTime == combined)
            #expect(slots.first { $0.id == lateID }?.recurrence == cadence)
            #expect(try store.projectedStandingVisits(on: early.start).compactMap(\.time) == [early])
            #expect(try store.projectedStandingVisits(on: combined.start).compactMap(\.time) == [combined])
            let after = try Self.time("2026-12-31", minute: early.minuteOfDay, duration: late.duration)
            #expect(try store.projectedStandingVisits(on: after.start).compactMap(\.time) == (shorten ? [after] : []))
            try checkHistory(saved, in: store, fixture: fixture)
        }
        for peer in [clock, editor] {
            try checkMerged(peer.store)
            try fixture.checkRetained([clockReceipt, editorReceipt], on: peer)
        }
        let retried = try editor.store.saveStandingRevision(lateChange, id: lateID)
        #expect(retried.first { $0.id == lateID }?.firstTime == combined)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: (shorten ? clock : editor).store, expectedRemainingSessions: 1)
        try checkMerged(recovered.first.store)
        try checkMerged(recovered.second.store)
        let future = try Self.time("2027-01-07", minute: 900, duration: late.duration)
        let active = try #require(try recovered.second.store.standingSlots().first { $0.id == lateID })
        let selected = try #require(active.visit(on: future.start))
        let laterID = UUID()
        _ = try recovered.second.store.saveStandingRevision(
            recovered.second.store.previewStandingRevision(from: selected, startingAt: future), id: laterID)
        let following = try await recovered.upload(recovered.second)
        let receipt = try #require(following.first)
        let revision = try command(receipt)
        #expect(following.count == 1 && revision.replacement?.sourceID == lateID && revision.replacement?.id == laterID)
        #expect(Set(revision.parents) == [clockReceipt.operation.id, editorReceipt.operation.id])
        try await recovered.fetch([receipt.operation.id], on: recovered.first)
        for peer in [recovered.first, recovered.second] {
            #expect(try peer.store.standingSeriesSyncConflicts().isEmpty)
            #expect(try peer.store.standingSlots().first { $0.id == earlyID }?.endsBefore == late.civilDate)
            #expect(try peer.store.standingSlots().first { $0.id == lateID }?.endsBefore == future.civilDate)
            #expect(try peer.store.projectedStandingVisits(on: future.start).compactMap(\.time) == [future])
            try checkHistory(saved, in: peer.store, fixture: fixture)
        }
        try await recovered.checkCaughtUp()
    }

    @Test func changeFromTheOriginalSlotCanUndoAndRedoAfterTheTwoCutoffsMerge() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first, peer = fixture.second
        let saved = try await series(in: fixture, recurrence: .weekly, bookedOn: "2026-12-24")
        let early = try Self.time("2026-12-17", minute: 780)
        let late = try Self.time("2026-12-31")
        let earlyID = UUID(), lateID = UUID()
        let clock = try #require(saved.slot.visit(on: early.start))
        let cadence = try #require(saved.slot.visit(on: late.start))
        _ = try author.store.saveStandingRevision(author.store.previewStandingRevision(from: clock, startingAt: early), id: earlyID)
        _ = try peer.store.saveStandingRevision(peer.store.previewStandingRevision(from: cadence, startingAt: late,
                                                                                    recurrence: .everyOtherWeek), id: lateID)
        let clockBatch = try await fixture.upload(author), cadenceBatch = try await fixture.upload(peer)
        try await fixture.fetch(cadenceBatch.map(\.operation.id), on: author)
        try await fixture.fetch(clockBatch.map(\.operation.id), on: peer)
        let merged = try author.store.standingSlots()
        let root = try #require(merged.first { $0.id == saved.slot.id })
        let earlier = try Self.time("2026-12-10", minute: 600)
        let selected = try #require(root.visit(on: earlier.start))
        let changedID = UUID()
        var captured: StandingEditReceipt?
        _ = try author.store.saveStandingRevision(author.store.previewStandingRevision(from: selected, startingAt: earlier),
                                                   id: changedID, capture: { captured = $0 })
        let receipt = try #require(captured)
        let changedBatch = try await fixture.upload(author)
        let change = try command(#require(changedBatch.first))
        #expect(changedBatch.count == 1 && change.replacement?.sourceID == saved.slot.id)
        #expect(Set(change.parents) == Set((clockBatch + cadenceBatch).map(\.operation.id)))
        try await fixture.fetch(changedBatch.map(\.operation.id), on: peer)
        let changed = try author.store.standingSlots()
        #expect(try peer.store.standingSlots() == changed)
        #expect(try peer.store.projectedStandingVisits(on: early.start).first?.time?.minuteOfDay == earlier.minuteOfDay)

        let undone = try author.store.restoreStandingEdit(receipt, undo: true)
        let undoBatch = try await fixture.pending(author)
        let undo = try command(#require(undoBatch.first))
        #expect(undoBatch.count == 1 && undo.kind == .toggle)
        #expect(undo.toggles.map(\.effectID) == [changedID] && undo.toggles.map(\.enabled) == [false])
        #expect(undo.parents == changedBatch.map(\.operation.id))
        let pending = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 1)
        #expect(try pending.standingSlots() == merged)
        try checkHistory(saved, in: pending, fixture: fixture)
        #expect(try await fixture.upload(author) == undoBatch)
        try await fixture.fetch(undoBatch.map(\.operation.id), on: peer)
        #expect(try author.store.standingSlots() == merged && peer.store.standingSlots() == merged)

        _ = try author.store.restoreStandingEdit(undone, undo: false)
        let redoBatch = try await fixture.upload(author)
        let redo = try command(#require(redoBatch.first))
        #expect(redoBatch.count == 1 && redo.kind == .toggle)
        #expect(redo.toggles.map(\.effectID) == [changedID] && redo.toggles.map(\.enabled) == [true])
        #expect(redo.parents == undoBatch.map(\.operation.id))
        try await fixture.fetch(redoBatch.map(\.operation.id), on: peer)
        for device in [author, peer] {
            #expect(try device.store.standingSlots() == changed)
            #expect(try device.store.standingSeriesSyncConflicts().isEmpty)
            try checkHistory(saved, in: device.store, fixture: fixture)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pending, expectedRemainingSessions: 1)
        let nextVisit = try recovered.second.store.bookStandingVisit(slotID: lateID, on: late.start)
        let next = try await recovered.upload(recovered.second)
        let booked = try PracticeBookingSyncWire.booking(#require(next.first))
        #expect(next.count == 1 && booked.appointmentID == nextVisit.id && booked.time.minuteOfDay == early.minuteOfDay)
        try await recovered.fetch([booked.id], on: recovered.first)
        #expect(try recovered.first.store.appointments().contains(nextVisit))
        try checkHistory(saved, in: recovered.first.store, fixture: fixture)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func recurrenceExpansionAtAnUnapprovedClockNeedsAnExactChoice(keepExpansion: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let clock = fixture.first, cadence = fixture.second
        let saved = try await series(in: fixture, recurrence: .everyOtherWeek, bookedOn: "2026-12-31")
        let cutoff = try Self.time("2026-12-17")
        let selected = try #require(saved.slot.visit(on: cutoff.start))
        let laterClock = try Self.time(cutoff.civilDate, minute: 780)
        let clockID = UUID(), expansionID = UUID()
        _ = try clock.store.saveStandingRevision(clock.store.previewStandingRevision(from: selected, startingAt: laterClock), id: clockID)
        _ = try cadence.store.saveStandingRevision(cadence.store.previewStandingRevision(from: selected, startingAt: cutoff,
            recurrence: .weekly), id: expansionID)
        let clockBatch = try await fixture.upload(clock)
        let cadenceBatch = try await fixture.upload(cadence)
        let clockChoice = try #require(clockBatch.first).operation.id
        let expandedChoice = try #require(cadenceBatch.first).operation.id
        #expect(clockBatch.count == 1 && cadenceBatch.count == 1)
        try await fixture.fetch([expandedChoice], on: clock)
        try await fixture.fetch([clockChoice], on: cadence)
        let review = try #require(try clock.store.standingSeriesSyncConflicts().first)
        #expect(review.id == saved.slot.id && review.firstHeldDate == cutoff.civilDate)
        #expect(review.candidateRevisionIDs == [clockChoice, expandedChoice])
        #expect(review.options.first { $0.id == clockChoice }?.intent ==
            .revises(firstDate: cutoff.civilDate, startMinute: 780, duration: 60, .everyOtherWeek))
        #expect(review.options.first { $0.id == expandedChoice }?.intent ==
            .revises(firstDate: cutoff.civilDate, startMinute: 540, duration: 60, .weekly))
        let newDay = try Self.time("2027-01-07")
        for peer in [clock, cadence] {
            #expect(try peer.store.standingSeriesSyncConflicts() == [review])
            #expect(try peer.store.projectedStandingVisits(on: newDay.start).isEmpty)
            try checkHistory(saved, in: peer.store, fixture: fixture)
            let open = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 1)
            #expect(try open.standingSeriesSyncConflicts() == [review])
        }

        let chooser = keepExpansion ? clock : cadence
        let receiver = keepExpansion ? cadence : clock
        let selectedCommand = keepExpansion ? expandedChoice : clockChoice
        let selectedSlot = keepExpansion ? expansionID : clockID
        let chosen = try chooser.store.resolveStandingSeriesSyncConflict(review, keeping: selectedCommand)
        let choiceBatch = try await fixture.pending(chooser)
        let resolution = try command(#require(choiceBatch.first))
        #expect(choiceBatch.map(\.operation.id) == [chosen] && resolution.kind == .choose)
        #expect(Set(resolution.parents) == [clockChoice, expandedChoice] && resolution.keeping == selectedCommand)
        let pending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(chooser) == choiceBatch)
        try await fixture.fetch([chosen, chosen], on: receiver)

        func checkSelected(_ store: PracticeStore) throws {
            #expect(try store.standingSeriesSyncConflicts().isEmpty)
            #expect(try store.projectedStandingVisits(on: newDay.start).compactMap(\.time) == (keepExpansion ? [newDay] : []))
            #expect(try store.standingSlots().first { $0.id == selectedSlot }?.firstTime == (keepExpansion ? cutoff : laterClock))
            try checkHistory(saved, in: store, fixture: fixture)
        }
        for store in [chooser.store, receiver.store, pending] { try checkSelected(store) }
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: pending, expectedRemainingSessions: 1)
        let followingTime = try Self.time("2027-01-14", minute: keepExpansion ? 540 : 780)
        let following = try recovered.second.store.bookStandingVisit(slotID: selectedSlot, on: followingTime.start)
        let batch = try await recovered.upload(recovered.second)
        let booked = try PracticeBookingSyncWire.booking(#require(batch.first))
        #expect(batch.count == 1 && booked.appointmentID == following.id && booked.time == followingTime)
        try await recovered.fetch([booked.id], on: recovered.first)
        #expect(try recovered.first.store.appointments().contains(following))
        try checkSelected(recovered.first.store)
        try await recovered.checkCaughtUp()
    }

    private struct SavedSeries {
        let slot: StandingSlot
        let paid: Appointment
        let booking: Appointment
        let debit: LedgerEntry
        let bookingOperations: [BookingOperation]
    }

    private func series(in fixture: DevelopmentProfileCloudFixture, recurrence: StandingRecurrence, bookedOn date: String)
        async throws -> SavedSeries {
        let author = fixture.first
        let start = try Self.time("2026-12-03")
        let slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: start, recurrence: recurrence)
        let root = try await fixture.upload(author)
        try await fixture.fetch(root.map(\.operation.id), on: fixture.second)
        let proposal = try #require(slot.visit(on: start.start))
        let debitID = UUID()
        let paid = try author.store.saveStandingAttendance(AttendanceInput(.attended), for: proposal, id: debitID).appointment
        let booking = try author.store.bookStandingVisit(slotID: slot.id, on: Self.time(date).start)
        try author.store.setBookingConfirmation(true, for: booking)
        let bookings = try await fixture.upload(author)
        try await fixture.fetch(bookings.map(\.operation.id), on: fixture.second)
        let outcomes = try await fixture.upload(author)
        try await fixture.fetch(outcomes.map(\.operation.id), on: fixture.second)
        let debit = try PracticeLedgerSyncWire.decode(#require(outcomes.first { $0.operation.id == debitID })).entry
        let operations = try author.store.bookingHistory(appointmentID: booking.id)
        #expect(operations.contains { $0.kind == .confirm })
        return .init(slot: slot, paid: paid, booking: booking, debit: debit, bookingOperations: operations)
    }

    private func checkHistory(_ saved: SavedSeries, in store: PracticeStore, fixture: DevelopmentProfileCloudFixture) throws {
        let appointments = try store.appointments()
        #expect(appointments.contains(saved.booking) && appointments.contains(saved.paid))
        #expect(try store.bookingHistory(appointmentID: saved.booking.id) == saved.bookingOperations)
        #expect(try store.bookingStates().first { $0.id == saved.booking.id }?.phase == .confirmed)
        #expect(try store.ledgerHistory().filter { $0.id == saved.debit.id } == [saved.debit])
        #expect(try store.soloPackages(clientID: fixture.clientID).balances[DevelopmentProfileCloudFixture.package] == 1)
    }

    private func command(_ receipt: PracticeSyncStoredOperation) throws -> PracticeStandingCommandWire {
        try PracticeStandingCommandWire.decode(receipt.operation.payloadJSON, id: receipt.operation.id, zone: .gmt)
    }

    private static func time(_ date: String, minute: Int = 540, duration: Int = 60) throws -> AppointmentTime {
        try .init(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: duration)
    }
}
