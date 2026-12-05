import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupWeekdayClosureSyncTests {
    enum Closure: CaseIterable, Sendable {
        case beforeBoth, keepStartedWeekday, keepUpcomingWeekday
    }

    @Test(arguments: Closure.allCases)
    func groupWeekdayAndDurationMergeUntilDisbandMakesTheirEffectsDifferent(closure: Closure) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let weekdayPeer = fixture.first, durationPeer = fixture.second
        let initialTime = try time("2026-12-03")
        let original = try time("2026-12-10")
        let moved = try time("2026-12-11")
        let shortened = try time(original.civilDate, duration: 30)
        let combined = try time(moved.civilDate, duration: 30)
        let group = try weekdayPeer.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
            defaults: .init(duration: 60, name: "Example weekday group"))
        let groupReceipts = try await fixture.upload(weekdayPeer)
        try await fixture.fetch(groupReceipts.map(\.operation.id), on: durationPeer)
        let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: fixture.clientID)
        let offer = try weekdayPeer.store.packagePurchaseOffer(for: account)
        let quote = try #require(offer.quote(.init(duration: 60, people: 2), sessions: 1, date: "2026-12-01"))
        let funding = UUID()
        try weekdayPeer.store.recordPackagePurchase(quote, for: account, id: funding)

        let saved = try weekdayPeer.store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
                                                                    startingAt: initialTime)
        let initial = try await fixture.upload(weekdayPeer)
        try await fixture.fetch(initial.map(\.operation.id), on: durationPeer)
        try weekdayPeer.store.setBookingConfirmation(true, for: saved.firstVisit)
        let paidSession = try weekdayPeer.store.groupAttendanceSession(for: saved.firstVisit)
        let paidPreview = try weekdayPeer.store.previewGroupAttendance(Set(group.members.map(\.id)), in: paidSession)
        #expect(paidPreview.operation.decision?.purchaseID == funding)
        let debitID = UUID()
        _ = try weekdayPeer.store.saveGroupAttendance(paidPreview, in: paidSession, id: debitID)
        let paidReceipts = try await fixture.upload(weekdayPeer)
        try await fixture.fetch(paidReceipts.map(\.operation.id), on: durationPeer)
        let exactPaidBooking = try weekdayPeer.store.bookingHistory(appointmentID: saved.firstVisit.id)
        let debitEnvelope = try #require(paidReceipts.first { $0.operation.id == debitID })
        let exactDebit = try PracticeLedgerSyncWire.decode(debitEnvelope).entry
        let settled = try #require(weekdayPeer.store.groupAttendanceReviews()[saved.firstVisit.id]?.settled)

        let closureTime = try time(closure == .beforeBoth ? "2026-12-08" : "2026-12-10", minute: 720)
        let closer = try await fixture.anotherPeer(now: closureTime.start)
        let selected = try #require(saved.slot.visit(on: original.start))
        let weekdayID = UUID(), durationID = UUID()
        _ = try weekdayPeer.store.saveStandingRevision(
            weekdayPeer.store.previewStandingRevision(from: selected, startingAt: moved), id: weekdayID)
        _ = try durationPeer.store.saveStandingRevision(
            durationPeer.store.previewStandingRevision(from: selected, startingAt: shortened, movingBookedVisits: true), id: durationID)
        let weekdayReceipts = try await fixture.upload(weekdayPeer)
        let durationReceipts = try await fixture.upload(durationPeer)
        let weekdayReceipt = try #require(weekdayReceipts.first)
        let durationReceipt = try #require(durationReceipts.first)
        #expect(weekdayReceipts.count == 1 && durationReceipts.count == 1)
        try await fixture.fetch([durationReceipt.operation.id], on: closer)
        try await fixture.fetch([weekdayReceipt.operation.id], on: durationPeer)
        #expect(try durationPeer.store.standingSeriesSyncConflicts().isEmpty)
        #expect(try durationPeer.store.projectedStandingVisits(on: moved.start).compactMap(\.time) == [combined])

        let bookedTime = try time("2026-12-17", duration: 30)
        let future = try closer.store.bookStandingVisit(slotID: durationID, on: bookedTime.start)
        try closer.store.setBookingConfirmation(true, for: future)
        let futureHistory = try closer.store.bookingHistory(appointmentID: future.id)
        let futureReceipts = try await fixture.upload(closer)
        let preview = try closer.store.previewGroupDisband(groupID: group.id)
        #expect(preview.canDisband && preview.visits.map(\.id) == [future.id])
        #expect(preview.repeats.map(\.id) == [durationID])
        let exactEndDate = closure == .beforeBoth ? original.civilDate : bookedTime.civilDate
        #expect(preview.repeats.map(\.firstRemovedDate) == [exactEndDate])
        let disbandID = UUID()
        try closer.store.disbandGroup(preview, id: disbandID)
        let disbandReceipts = try await fixture.upload(closer)
        let disbandReceipt = try #require(disbandReceipts.first)
        let disband = try #require(try PracticeGroupSync.Revision.decode(disbandReceipt, zone: .gmt).disband)
        #expect(disbandReceipts.map(\.operation.id) == [disbandID])
        #expect(disband.recordedAt == closureTime.start && disband.ends.map(\.effectiveDate) == [exactEndDate])
        let cancellation = try PracticeBookingSyncWire.booking(#require(disband.bookingReceipts.first))
        #expect(disband.bookingReceipts.count == 1 && cancellation.kind == .cancel && cancellation.appointmentID == future.id)

        // One receiver gets the closure while both forms are known; the other
        // stages it while the exact shortening and original cancellation are late.
        try await fixture.fetch([disbandID], on: weekdayPeer)
        try await fixture.fetch(futureReceipts.map(\.operation.id) + [durationReceipt.operation.id], on: weekdayPeer)
        try await fixture.fetch(futureReceipts.map(\.operation.id) + [disbandID], on: durationPeer)
        let known = [weekdayReceipt, durationReceipt, disbandReceipt] + futureReceipts

        let chosenID: UUID?
        if closure == .beforeBoth {
            chosenID = nil
            #expect(try weekdayPeer.store.standingSeriesSyncConflicts().isEmpty)
            #expect(try durationPeer.store.standingSeriesSyncConflicts().isEmpty)
        } else {
            let review = try #require(try weekdayPeer.store.standingSeriesSyncConflicts().first)
            #expect(review.candidateRevisionIDs == [weekdayReceipt.operation.id, durationReceipt.operation.id])
            #expect(try durationPeer.store.standingSeriesSyncConflicts() == [review])
            for device in [weekdayPeer, durationPeer] {
                #expect(try device.store.projectedStandingVisits(on: moved.start).isEmpty)
            }
            let open = try fixture.restoreLocal(from: weekdayPeer.store)
            #expect(try open.standingSeriesSyncConflicts() == [review])
            let chooser = closure == .keepStartedWeekday ? weekdayPeer : durationPeer
            let receiver = closure == .keepStartedWeekday ? durationPeer : weekdayPeer
            let keeping = closure == .keepStartedWeekday ? durationReceipt.operation.id : weekdayReceipt.operation.id
            let id = try chooser.store.resolveStandingSeriesSyncConflict(review, keeping: keeping)
            let queued = try await fixture.pending(chooser)
            let choice = try #require(queued.first)
            let wire = try PracticeStandingCommandWire.decode(choice.operation.payloadJSON, id: id, zone: .gmt)
            #expect(queued.map(\.operation.id) == [id] && wire.keeping == keeping && wire.ends.isEmpty)
            #expect(Set(wire.parents) == review.candidateRevisionIDs && (wire.bookings ?? []).isEmpty)
            let pending = try fixture.restoreLocal(from: chooser.store)
            #expect(try pending.projectedStandingVisits(on: moved.start).isEmpty)
            #expect(try await fixture.upload(chooser) == queued)
            try await fixture.fetch([id], on: receiver)
            try await fixture.fetch([id], on: closer)
            chosenID = id
        }
        try await fixture.fetch([weekdayReceipt.operation.id], on: closer)

        func checkClosed(_ store: PracticeStore) throws {
            #expect(try store.standingSeriesSyncConflicts().isEmpty)
            #expect(try store.disbandedClientGroups().map(\.id) == [group.id])
            #expect(try store.projectedStandingVisits(on: moved.start).isEmpty)
            let later = try time("2026-12-18")
            #expect(try store.projectedStandingVisits(on: later.start).isEmpty)
            #expect(try store.bookingStates().first { $0.id == future.id }?.phase == .cancelled)
            let history = try store.bookingHistory(appointmentID: future.id)
            #expect(Set(history.map(\.id)) == Set(futureHistory.map(\.id)).union([cancellation.id]))
            #expect(history.filter { $0.kind == .cancel } == [cancellation])
            #expect(try store.bookingHistory(appointmentID: saved.firstVisit.id) == exactPaidBooking)
            #expect(try store.groupAttendanceReviews()[saved.firstVisit.id]?.settled == settled)
            #expect(try store.ledgerHistory().filter { $0.id == debitID } == [exactDebit])
            #expect(try store.prepareBackupExport().summary.remainingSessions == 2)
        }
        for device in [weekdayPeer, durationPeer, closer] {
            try checkClosed(device.store)
            try fixture.checkRetained(known, on: device)
        }
        #expect(chosenID != nil || closure == .beforeBoth)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: durationPeer.store)
        try checkClosed(restored.first.store)
        try checkClosed(restored.second.store)
        let further = try restored.second.store.book(clientID: fixture.recipientID, at: moved)
        let booking = try await restored.upload(restored.second)
        #expect(booking.count == 1)
        try await restored.fetch(booking.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.appointments().contains(further))
        try checkClosed(restored.first.store)
        try await restored.checkCaughtUp()
    }

    private func time(_ day: String, minute: Int = 540, duration: Int = 60) throws -> AppointmentTime {
        try AppointmentTime(civilDate: day, minuteOfDay: minute, zone: .gmt, duration: duration)
    }
}
