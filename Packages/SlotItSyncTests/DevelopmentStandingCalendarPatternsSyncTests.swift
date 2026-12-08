import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentStandingCalendarPatternsSyncTests {
    struct Cadence: Sendable {
        let recurrence: StandingRecurrence
        let groupBooking: Bool
        let first: String
        let changed: String
        let ended: String

        static let cases: [Self] = [
            .init(recurrence: .daily, groupBooking: false, first: "2026-12-04", changed: "2026-12-05", ended: "2026-12-06"),
            .init(recurrence: .weekdays, groupBooking: true, first: "2026-12-04", changed: "2026-12-07", ended: "2026-12-08"),
            .init(recurrence: .monthlyDate, groupBooking: false, first: "2026-12-07", changed: "2027-01-07", ended: "2027-02-07"),
            .init(recurrence: .monthlyWeekday, groupBooking: true, first: "2026-12-07", changed: "2027-01-04", ended: "2027-02-01"),
            .init(recurrence: .everyThreeMonths, groupBooking: false, first: "2026-12-07", changed: "2027-03-07", ended: "2027-06-07"),
            .init(recurrence: .everySixMonths, groupBooking: true, first: "2026-12-07", changed: "2027-06-07", ended: "2027-12-07"),
            .init(recurrence: .yearly, groupBooking: false, first: "2026-12-07", changed: "2027-12-07", ended: "2028-12-07"),
            .init(recurrence: .customWeekly(CustomWeeklyRepeat(weeks: 2, weekdays: [2, 4])!), groupBooking: true,
                  first: "2026-12-07", changed: "2026-12-09", ended: "2026-12-21"),
        ]
    }

    @Test
    func repeatConversionAndReviewedCancellationReplayAcrossPeers() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let start = try time("2026-12-08")
        let booking = try author.store.book(clientID: fixture.clientID, at: start)
        try author.store.startRepeating(booking, recurrence: .weekly)
        let bookingEntries = try await fixture.upload(author)
        let rootEntries = try await fixture.upload(author)
        let root = try #require((bookingEntries + rootEntries).first {
            $0.operation.recordType == PracticeStandingRootSync.recordType
        })
        try await fixture.fetch([root.operation.id], on: peer)
        #expect(try peer.store.standingSlots().isEmpty)
        let initial = (bookingEntries + rootEntries).filter { $0.operation.id != root.operation.id }
        try await fixture.fetch(initial.map(\.operation.id), on: peer)
        let future = try #require(try peer.store.firstContinuation(for: booking))
        #expect(future.civilDate == "2026-12-15")
        #expect(try peer.store.appointments() == [booking])

        let booked = try peer.store.bookStandingVisit(slotID: future.slot.id, on: try time(future.civilDate).start)
        let commitments = try await fixture.upload(peer)
        try await fixture.fetch(commitments.map(\.operation.id), on: author)
        let review = try author.store.previewKeepingOnly(.booking(booking), from: future)
        #expect(review.cancelledIDs == [booked.id])
        _ = try author.store.saveStandingDeletion(review, id: UUID())
        let ending = try await fixture.upload(author)
        try await fixture.fetch(ending.map(\.operation.id), on: peer)
        #expect(try peer.store.firstContinuation(for: booking) == nil)
        #expect(try peer.store.standingSlots().first?.keptAppointmentID == booking.id)
        #expect(try peer.store.bookingStates().first { $0.id == booked.id }?.phase == .cancelled)
        #expect(try peer.store.appointments() == [booking])
    }

    @Test func repeatConversionWaitsForTheKeptProjectedVisitToBecomeABooking() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first, peer = fixture.second
        let first = try time("2026-12-08")
        let root = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: first)
        let initial = try await fixture.upload(author)
        try await fixture.fetch(initial.map(\.operation.id), on: peer)
        let visit = try #require(root.visit(on: first.start))
        let review = try author.store.previewKeepingOnly(.proposal(visit), from: visit)
        _ = try author.store.saveStandingDeletion(review, id: UUID())
        let booking = try await fixture.upload(author)
        let ending = try await fixture.upload(author)
        #expect(booking.count == 1 && ending.count == 1)
        try await fixture.fetch(ending.map(\.operation.id), on: peer)
        #expect(try peer.store.standingSlots().first?.endsBefore == nil)
        try await fixture.fetch(booking.map(\.operation.id), on: peer)
        #expect(try peer.store.standingSlots().first?.keptAppointmentID == visit.id)
        #expect(try peer.store.appointments().map(\.id) == [visit.id])
        #expect(try peer.store.projectedStandingVisits(on: time("2026-12-15").start).isEmpty)
    }

    @Test(arguments: Cadence.cases)
    func normalStandingSaveChangeEndUndoAndRedoKeepTheAuthoredCadence(pattern: Cadence) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: pattern.groupBooking ? 2 : 1)
        let author = pattern.groupBooking ? fixture.second : fixture.first
        let peer = pattern.groupBooking ? fixture.first : fixture.second
        let firstTime = try time(pattern.first)
        let saved: (slot: StandingSlot, firstVisit: Appointment)
        if pattern.groupBooking {
            let group = try author.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                defaults: .init(duration: 60, name: "Example calendar pattern"))
            let roster = try await fixture.upload(author)
            try await fixture.fetch(roster.map(\.operation.id), on: peer)
            saved = try author.store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
                                                               startingAt: firstTime, recurrence: pattern.recurrence)
        } else {
            saved = try author.store.bookRepeatingAppointment(clientID: fixture.clientID, startingAt: firstTime,
                                                               recurrence: pattern.recurrence)
        }
        let initial = try await fixture.pending(author)
        let root = try #require(initial.first { $0.operation.recordType == PracticeStandingRootSync.recordType })
        let bookingEnvelope = try #require(initial.first { $0.operation.id != root.operation.id })
        let booking = try PracticeBookingSyncWire.booking(bookingEnvelope)
        let payload = try #require(try JSONSerialization.jsonObject(with: Data(root.operation.payloadJSON.utf8)) as? [String: Any])
        #expect(payload["firstDate"] as? String == pattern.first)
        #expect(payload["recurrence"] as? String == pattern.recurrence.rawValue)
        #expect(initial.count == 2 && root.operation.id == saved.slot.id)
        #expect(booking.standingSlotID == saved.slot.id && booking.time == firstTime && booking.group == saved.slot.group?.roster)
        let rootCopy = try fixture.restoreLocal(from: author.store)
        #expect(try rootCopy.standingSlots().first?.recurrence == pattern.recurrence)
        #expect(try rootCopy.bookingHistory(appointmentID: saved.firstVisit.id) == [booking])
        #expect(try await fixture.upload(author) == initial)
        try await fixture.fetch([booking.id, root.operation.id], on: peer)

        let original = try time(pattern.changed)
        let selected = try #require(try peer.store.projectedStandingVisits(on: original.start).first)
        #expect(selected.time == original && selected.slot.id == saved.slot.id)
        let changed = try time(pattern.changed, minute: 660)
        let edit = try peer.store.previewStandingRevision(from: selected, startingAt: changed)
        let changedID = UUID()
        _ = try peer.store.saveStandingRevision(edit, id: changedID)
        let changes = try await fixture.pending(peer)
        let change = try decode(changes)
        #expect(change.kind == .revise && change.replacement?.id == changedID && change.replacement?.sourceID == saved.slot.id)
        #expect(change.replacement?.recurrence == pattern.recurrence && change.replacement?.firstDate == pattern.changed)
        #expect(try fixture.restoreLocal(from: peer.store).projectedStandingVisits(on: changed.start).first?.time == changed)
        #expect(try await fixture.upload(peer) == changes)
        try await fixture.fetch(changes.map(\.operation.id), on: author)

        let endedTime = try time(pattern.ended, minute: 660)
        #expect(try author.store.projectedStandingVisits(on: endedTime.start).first?.time == endedTime)
        let end = try author.store.previewStandingSeriesEnd(slotID: changedID, from: endedTime.start)
        #expect(end.cancelledIDs.isEmpty && end.effectiveDate == pattern.ended)
        var captured: StandingEditReceipt?
        let endID = UUID()
        _ = try author.store.saveStandingDeletion(end, id: endID, capture: { captured = $0 })
        let ended = try #require(captured)
        let endings = try await fixture.pending(author)
        let cutoff = try decode(endings)
        #expect(cutoff.kind == .end && cutoff.effectiveDate == pattern.ended && cutoff.ends.map(\.standingID) == [changedID])
        #expect(cutoff.parents == changes.map(\.operation.id))
        #expect(try fixture.restoreLocal(from: author.store).projectedStandingVisits(on: endedTime.start).isEmpty)
        #expect(try await fixture.upload(author) == endings)
        try await fixture.fetch(endings.map(\.operation.id), on: peer)

        let undone = try author.store.restoreStandingEdit(ended, undo: true)
        let undo = try await fixture.pending(author)
        let opened = try decode(undo)
        #expect(opened.kind == .toggle && opened.toggles.map(\.effectID) == [endID])
        #expect(opened.toggles.map(\.enabled) == [false] && opened.parents == endings.map(\.operation.id))
        #expect(try fixture.restoreLocal(from: author.store).projectedStandingVisits(on: endedTime.start).first?.time == endedTime)
        #expect(try await fixture.upload(author) == undo)
        try await fixture.fetch(undo.map(\.operation.id), on: peer)
        #expect(try peer.store.projectedStandingVisits(on: endedTime.start).first?.time == endedTime)

        _ = try author.store.restoreStandingEdit(undone, undo: false)
        let redo = try await fixture.pending(author)
        let closed = try decode(redo)
        #expect(closed.kind == .toggle && closed.toggles.map(\.effectID) == [endID])
        #expect(closed.toggles.map(\.enabled) == [true] && closed.parents == undo.map(\.operation.id))
        let copy = try fixture.restoreLocal(from: author.store)
        #expect(try copy.projectedStandingVisits(on: endedTime.start).isEmpty)
        #expect(try copy.prepareBackupExport().summary.pending > 0)
        #expect(try await fixture.upload(author) == redo)
        try await fixture.fetch(redo.map(\.operation.id), on: peer)
        for device in [author, peer] {
            #expect(try device.store.standingSeriesSyncConflicts().isEmpty)
            #expect(try device.store.projectedStandingVisits(on: endedTime.start).isEmpty)
            #expect(try device.store.projectedStandingVisits(on: changed.start).first?.time == changed)
            #expect(try device.store.bookingHistory(appointmentID: saved.firstVisit.id) == [booking])
            try fixture.checkRetained(initial + changes + endings + undo + redo, on: device)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: copy)
        let booked = try restored.second.store.book(clientID: #require(fixture.thirdClientID), at: endedTime)
        let further = try await restored.upload(restored.second)
        #expect(further.count == 1)
        try await restored.fetch(further.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.appointments().contains(booked))
        #expect(try restored.first.store.bookingHistory(appointmentID: saved.firstVisit.id) == [booking])
        try await restored.checkCaughtUp()
    }

    private func time(_ date: String, minute: Int = 540) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60)
    }

    private func decode(_ batch: [PracticeSyncStoredOperation]) throws -> PracticeStandingCommandWire {
        #expect(batch.count == 1)
        let entry = try #require(batch.first)
        return try PracticeStandingCommandWire.decode(entry.operation.payloadJSON, id: entry.operation.id, zone: .gmt)
    }
}
