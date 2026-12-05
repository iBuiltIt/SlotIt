import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentStandingWeekdayMergeSyncTests {
    @Test(arguments: [false, true], [false, true])
    func aWeekdayChangeMergesWithShorteningAndKeepsAnEndFromEitherOriginalSlot(endOnWeekdayPeer: Bool,
                                                                              moveEarlier: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let weekdayPeer = fixture.first, durationPeer = fixture.second
        let start = try time("2026-12-03")
        let selectedTime = try time("2026-12-10")
        let movedWeekday = try time(moveEarlier ? "2026-12-09" : "2026-12-11")
        let shortened = try time("2026-12-10", duration: 30)
        let root = try weekdayPeer.store.addStandingSlot(clientID: fixture.clientID, startingAt: start)
        let roots = try await fixture.upload(weekdayPeer)
        try await fixture.fetch(roots.map(\.operation.id), on: durationPeer)

        let selected = try #require(root.visit(on: selectedTime.start))
        let weekdayID = UUID(), durationID = UUID()
        _ = try weekdayPeer.store.saveStandingRevision(
            weekdayPeer.store.previewStandingRevision(from: selected, startingAt: movedWeekday), id: weekdayID)
        _ = try durationPeer.store.saveStandingRevision(
            durationPeer.store.previewStandingRevision(from: selected, startingAt: shortened, movingBookedVisits: true), id: durationID)
        let weekdayCommands = try await fixture.upload(weekdayPeer)
        let durationCommands = try await fixture.upload(durationPeer)
        let weekdayReceipt = try #require(weekdayCommands.first)
        let durationReceipt = try #require(durationCommands.first)
        let weekdayEdit = try decode(weekdayReceipt)
        let durationEdit = try decode(durationReceipt)
        #expect(weekdayCommands.count == 1 && durationCommands.count == 1)
        #expect(weekdayEdit.replacement?.firstDate == movedWeekday.civilDate && weekdayEdit.replacement?.id == weekdayID)
        #expect(durationEdit.replacement?.firstDate == shortened.civilDate && durationEdit.replacement?.id == durationID)
        #expect(weekdayEdit.replacement?.effectiveDate == selectedTime.civilDate)
        #expect(durationEdit.replacement?.effectiveDate == selectedTime.civilDate)
        #expect(weekdayEdit.replacement?.duration == 60 && durationEdit.replacement?.duration == 30)

        let bookingTime = try time("2026-12-17", duration: 30)
        let booked = try durationPeer.store.bookStandingVisit(slotID: durationID, on: bookingTime.start)
        let bookings = try await fixture.upload(durationPeer)
        let bookingReceipt = try #require(bookings.first)
        let booking = try PracticeBookingSyncWire.booking(bookingReceipt)
        #expect(bookings.count == 1 && booking.standingSlotID == durationID && booking.time == bookingTime)

        let ender = endOnWeekdayPeer ? weekdayPeer : durationPeer
        let other = endOnWeekdayPeer ? durationPeer : weekdayPeer
        let movedEndDate = moveEarlier ? "2026-12-23" : "2026-12-25"
        let authoredEndTime = try endOnWeekdayPeer ? time(movedEndDate) : time("2026-12-24", duration: 30)
        let endTarget = endOnWeekdayPeer ? weekdayID : durationID
        let endingSlot = try #require(ender.store.standingSlots().first { $0.id == endTarget })
        let last = try #require(endingSlot.visit(on: authoredEndTime.start))
        _ = try ender.store.endStandingSchedule(from: last)
        let endCommands = try await fixture.pending(ender)
        let endReceipt = try #require(endCommands.first)
        let end = try decode(endReceipt)
        #expect(endCommands.count == 1 && end.ends.map(\.standingID) == [endTarget])
        #expect(end.ends.map(\.effectiveDate) == [authoredEndTime.civilDate])
        let pending = try fixture.restoreLocal(from: ender.store)
        #expect(try pending.standingSlots().first { $0.id == endTarget }?.endsBefore == authoredEndTime.civilDate)
        #expect(try await fixture.upload(ender) == endCommands)
        try await fixture.fetch([endReceipt.operation.id], on: other)
        try await fixture.fetch([booking.id, durationReceipt.operation.id], on: weekdayPeer)
        try await fixture.fetch([weekdayReceipt.operation.id], on: durationPeer)

        let combined = try time(movedWeekday.civilDate, duration: 30)
        let correspondingBookedDate = try time(moveEarlier ? "2026-12-16" : "2026-12-18", duration: 30)
        let firstRemoved = try time(movedEndDate, duration: 30)
        func check(_ store: PracticeStore) throws {
            #expect(try store.standingSeriesSyncConflicts().isEmpty)
            let actual = try #require(store.standingSlots().first { $0.id == weekdayID })
            #expect(actual.firstTime == combined && actual.endsBefore == firstRemoved.civilDate)
            let projected = try store.projectedStandingVisits(on: combined.start).compactMap(\.time)
            #expect(projected == [combined])
            #expect(try store.projectedStandingVisits(on: correspondingBookedDate.start).isEmpty)
            #expect(try store.projectedStandingVisits(on: firstRemoved.start).isEmpty)
            #expect(try store.appointments() == [booked])
            #expect(try store.bookingHistory(appointmentID: booked.id) == [booking])
        }
        for device in [weekdayPeer, durationPeer] {
            try check(device.store)
            try fixture.checkRetained(weekdayCommands + durationCommands + bookings + endCommands, on: device)
        }
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: other.store)
        for device in [restored.first, restored.second] { try check(device.store) }
        let next = try restored.second.store.book(clientID: fixture.recipientID, at: firstRemoved)
        let update = try await restored.upload(restored.second)
        #expect(update.count == 1)
        try await restored.fetch(update.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.appointments().contains(next))
        try await restored.checkCaughtUp()
    }

    private func time(_ date: String, duration: Int = 60) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: duration)
    }

    private func decode(_ receipt: PracticeSyncStoredOperation) throws -> PracticeStandingCommandWire {
        try PracticeStandingCommandWire.decode(receipt.operation.payloadJSON, id: receipt.operation.id, zone: .gmt)
    }
}
