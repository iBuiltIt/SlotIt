import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentStandingEndCommitmentSyncTests {
    @Test(arguments: [false, true], [false, true])
    func differentCutoffsKeepTheirExactCancelledCommitments(groupBooking: Bool, chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: groupBooking ? 2 : 1)
        let first = fixture.first, second = fixture.second
        let preservedTime = try time("2026-12-08")
        let early = try time("2026-12-15")
        let late = try time("2026-12-22")
        let root: StandingSlot
        if groupBooking {
            let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                defaults: .init(duration: 60, name: "Example repeating partners"))
            root = try first.store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: preservedTime)
        } else {
            root = try first.store.addStandingSlot(clientID: fixture.clientID, startingAt: preservedTime)
        }
        let roots = try await fixture.upload(first)
        try await fixture.fetch(roots.map(\.operation.id), on: second)
        let preserved = try first.store.bookStandingVisit(slotID: root.id, on: preservedTime.start)
        let earlyBooked = try first.store.bookStandingVisit(slotID: root.id, on: early.start)
        let lateBooked = try first.store.bookStandingVisit(slotID: root.id, on: late.start)
        try first.store.confirm(appointmentID: preserved.id)
        let initial = try await fixture.upload(first)
        try await fixture.fetch(initial.map(\.operation.id), on: second)
        let commitment = try first.store.bookingHistory(appointmentID: preserved.id)
        let earlyRoot = try #require(first.store.bookingHistory(appointmentID: earlyBooked.id).first)
        let lateRoot = try #require(first.store.bookingHistory(appointmentID: lateBooked.id).first)

        let earlyChoiceID = UUID(), lateChoiceID = UUID()
        let earlyPreview = try first.store.previewStandingSeriesEnd(slotID: root.id, from: early.start)
        let latePreview = try second.store.previewStandingSeriesEnd(slotID: root.id, from: late.start)
        #expect(earlyPreview.cancelledIDs == [earlyBooked.id, lateBooked.id])
        #expect(latePreview.cancelledIDs == [lateBooked.id])
        _ = try first.store.saveStandingDeletion(earlyPreview, id: earlyChoiceID)
        _ = try second.store.saveStandingDeletion(latePreview, id: lateChoiceID)
        let firstBatch = try await fixture.pending(first)
        let secondBatch = try await fixture.pending(second)
        let left = try command(in: firstBatch, effectiveDate: early.civilDate, effect: earlyChoiceID, root: root)
        let right = try command(in: secondBatch, effectiveDate: late.civilDate, effect: lateChoiceID, root: root)
        let leftCancels = try (left.bookings ?? []).map(PracticeBookingSyncWire.booking)
        let rightCancels = try (right.bookings ?? []).map(PracticeBookingSyncWire.booking)
        #expect(Set(leftCancels.map(\.appointmentID)) == [earlyBooked.id, lateBooked.id])
        #expect(rightCancels.map(\.appointmentID) == [lateBooked.id])
        for edit in leftCancels + rightCancels {
            let booking = edit.appointmentID == earlyBooked.id ? earlyRoot : lateRoot
            #expect(edit.kind == .cancel && edit.predecessors == [booking.id])
            #expect(edit.time == booking.time && edit.occurrenceDate == booking.occurrenceDate && edit.group == booking.group)
        }
        for (device, bookings) in [(first, [preserved]), (second, [preserved, earlyBooked])] {
            let copy = try fixture.restoreLocal(from: device.store)
            #expect(try copy.appointments() == bookings)
            #expect(try copy.prepareBackupExport().summary.pending > 0)
        }
        #expect(try await fixture.upload(first) == firstBatch)
        #expect(try await fixture.upload(second) == secondBatch)
        let leftID = try #require(firstBatch.first?.operation.id)
        let rightID = try #require(secondBatch.first?.operation.id)
        try await fixture.fetch([rightID], on: first)
        try await fixture.fetch([leftID], on: second)
        let conflict = try #require(first.store.standingSeriesSyncConflicts().first)
        #expect(conflict.id == root.id && conflict.firstHeldDate == early.civilDate)
        #expect(conflict.candidateRevisionIDs == [leftID, rightID])
        let earlyOption = try #require(conflict.options.first { $0.id == leftID })
        let lateOption = try #require(conflict.options.first { $0.id == rightID })
        #expect(earlyOption.intent == .ends([early.civilDate]) && lateOption.intent == .ends([late.civilDate]))
        #expect(Set(earlyOption.datedChanges.map(\.appointmentID)) == [earlyBooked.id, lateBooked.id])
        #expect(lateOption.datedChanges.map(\.appointmentID) == [lateBooked.id])
        #expect(try fixture.restoreLocal(from: first.store).standingSeriesSyncConflicts() == [conflict])
        for device in [first, second] {
            #expect(try device.store.standingSeriesSyncConflicts() == [conflict])
            #expect(try device.store.appointments() == [preserved, earlyBooked, lateBooked])
            #expect(try device.store.bookingHistory(appointmentID: preserved.id) == commitment)
            #expect(throws: BookingError.unresolvedConflict) { try device.store.confirm(appointmentID: earlyBooked.id) }
        }

        let chooser = chooseOnFirst ? first : second
        let receiver = chooseOnFirst ? second : first
        let chosen = chooseOnFirst ? rightID : leftID
        let expectedDate = chooseOnFirst ? late.civilDate : early.civilDate
        let expectedAppointments = chooseOnFirst ? [preserved, earlyBooked] : [preserved]
        let choiceID = try chooser.store.resolveStandingSeriesSyncConflict(conflict, keeping: chosen)
        let pending = try await fixture.pending(chooser)
        let envelope = try #require(pending.first)
        let choice = try PracticeStandingCommandWire.decode(envelope.operation.payloadJSON, id: choiceID, zone: .gmt)
        #expect(pending.map(\.operation.id) == [choiceID] && choice.keeping == chosen && Set(choice.parents) == [leftID, rightID])
        let copy = try fixture.restoreLocal(from: chooser.store)
        #expect(try copy.appointments() == expectedAppointments)
        #expect(try copy.standingSlots().first { $0.id == root.id }?.endsBefore == expectedDate)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choiceID], on: receiver)
        for device in [chooser, receiver] {
            #expect(try device.store.standingSeriesSyncConflicts().isEmpty)
            #expect(try device.store.appointments() == expectedAppointments)
            #expect(try device.store.bookingHistory(appointmentID: preserved.id) == commitment)
            #expect(Set(try device.store.bookingHistory(appointmentID: lateBooked.id).map(\.id)) ==
                    Set([lateRoot.id] + (leftCancels + rightCancels).filter { $0.appointmentID == lateBooked.id }.map(\.id)))
            try fixture.checkRetained(firstBatch + secondBatch + pending, on: device)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: copy)
        let free = chooseOnFirst ? late : early
        let replacement = try restored.second.store.book(clientID: #require(fixture.thirdClientID), at: free)
        let further = try await restored.upload(restored.second)
        let booking = try PracticeBookingSyncWire.booking(#require(further.first))
        #expect(further.count == 1 && booking.appointmentID == replacement.id && booking.time == free)
        try await restored.fetch([booking.id], on: restored.first)
        #expect(try restored.first.store.appointments().contains(replacement))
        #expect(try restored.first.store.bookingHistory(appointmentID: preserved.id) == commitment)
        try await restored.checkCaughtUp()
    }

    private func time(_ day: String) throws -> AppointmentTime {
        try AppointmentTime(civilDate: day, minuteOfDay: 540, zone: .gmt, duration: 60)
    }

    private func command(in batch: [PracticeSyncStoredOperation], effectiveDate: String, effect: UUID,
                         root: StandingSlot) throws -> PracticeStandingCommandWire {
        let entry = try #require(batch.first)
        #expect(batch.count == 1)
        let value = try PracticeStandingCommandWire.decode(entry.operation.payloadJSON, id: entry.operation.id, zone: .gmt)
        #expect(value.kind == .end && value.seriesID == root.id && value.effectiveDate == effectiveDate)
        #expect(value.ends.count == 1 && value.ends.first?.standingID == root.id && value.ends.first?.id == effect)
        return value
    }
}
