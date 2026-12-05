import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentStandingRecombinationSyncTests {
    @Test(arguments: [false, true])
    func independentClockAndCadenceChangesSurviveABookingAndAnEndFromEitherPhysicalSlot(lateOnClock: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let clockPeer = fixture.first
        let cadencePeer = fixture.second
        let root = try clockPeer.store.addStandingSlot(clientID: fixture.clientID, startingAt: Self.time("2026-12-10", 540))
        let publishedRoot = try await fixture.upload(clockPeer)
        try await fixture.fetch(publishedRoot.map(\.operation.id), on: cadencePeer)

        let cutoff = try Self.time("2026-12-17", 540)
        let selected = try #require(root.visit(on: cutoff.start))
        let newStart = try Self.time("2026-12-17", 840)
        let clockEdit = try clockPeer.store.previewStandingRevision(from: selected, startingAt: newStart)
        let cadenceEdit = try cadencePeer.store.previewStandingRevision(from: selected, startingAt: cutoff, recurrence: .everyOtherWeek)
        let firstID = try #require(UUID(uuidString: "00000000-0000-4000-8000-000000000001"))
        let secondID = try #require(UUID(uuidString: "FFFFFFFF-FFFF-4FFF-BFFF-FFFFFFFFFFFF"))
        let clockID = lateOnClock ? firstID : secondID
        let cadenceID = lateOnClock ? secondID : firstID
        let canonical = cadenceID
        _ = try clockPeer.store.saveStandingRevision(clockEdit, id: clockID)
        _ = try cadencePeer.store.saveStandingRevision(cadenceEdit, id: cadenceID)
        let clockBatch = try await fixture.upload(clockPeer)
        let cadenceBatch = try await fixture.upload(cadencePeer)
        let clockReceipt = try #require(clockBatch.first)
        let cadenceReceipt = try #require(cadenceBatch.first)
        #expect(clockBatch.count == 1 && cadenceBatch.count == 1)
        let clockCommand = try PracticeStandingCommandWire.decode(clockReceipt.operation.payloadJSON, id: clockReceipt.operation.id, zone: .gmt)
        let cadenceCommand = try PracticeStandingCommandWire.decode(cadenceReceipt.operation.payloadJSON, id: cadenceReceipt.operation.id, zone: .gmt)
        #expect(clockCommand.replacement?.id == clockID && clockCommand.replacement?.minute == 840)
        #expect(cadenceCommand.replacement?.id == cadenceID && cadenceCommand.replacement?.recurrence == .everyOtherWeek)

        let author = lateOnClock ? clockPeer : cadencePeer
        let receiver = lateOnClock ? cadencePeer : clockPeer
        let parent = lateOnClock ? clockReceipt : cadenceReceipt
        let independent = lateOnClock ? cadenceReceipt : clockReceipt
        let lateID = lateOnClock ? clockID : cadenceID
        let physical = try #require(try author.store.standingSlots().first { $0.id == lateID })
        let bookedDay = try Self.time("2026-12-31", 540).start
        let booking = try author.store.bookStandingVisit(slotID: lateID, on: bookedDay)
        let endingDay = try Self.time("2027-02-11", 540)
        let finalOccurrence = try #require(physical.visit(on: endingDay.start))
        _ = try author.store.endStandingSchedule(from: finalOccurrence)
        let pending = try await fixture.pending(author)
        #expect(pending.count == 2)
        let bookingEnvelope = try #require(pending.first { PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType) })
        let endingEnvelope = try #require(pending.first { $0.operation.recordType == PracticeStandingCommandSync.recordType })
        let booked = try PracticeBookingSyncWire.booking(bookingEnvelope)
        let end = try PracticeStandingCommandWire.decode(endingEnvelope.operation.payloadJSON, id: endingEnvelope.operation.id, zone: .gmt)
        #expect(booked.standingSlotID == lateID && booked.appointmentID == booking.id)
        #expect(booked.time == booking.time)
        #expect(end.kind == .end && end.parents == [parent.operation.id])
        #expect(end.ends.map(\.standingID) == [lateID] && end.ends.map(\.effectiveDate) == [endingDay.civilDate])
        let awaiting = try fixture.restoreLocal(from: author.store)
        #expect(try awaiting.bookingHistory(appointmentID: booking.id) == [booked])
        #expect(try awaiting.standingSlots().first { $0.id == lateID }?.endsBefore == endingDay.civilDate)

        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([endingEnvelope.operation.id, booked.id], on: receiver)
        #expect(try receiver.store.bookingStates().isEmpty)
        #expect(try receiver.store.standingSlots().first { $0.id == canonical }?.endsBefore == nil)
        try await fixture.fetch([parent.operation.id], on: receiver)
        try await fixture.fetch([independent.operation.id], on: author)
        for peer in [author, receiver] {
            #expect(try peer.store.standingSeriesSyncConflicts().isEmpty)
            let projected = try #require(try peer.store.standingSlots().first { $0.id == canonical })
            #expect(projected.firstTime == newStart && projected.recurrence == .everyOtherWeek)
            #expect(projected.endsBefore == endingDay.civilDate)
            #expect(try peer.store.appointments() == [booking])
            #expect(try peer.store.bookingHistory(appointmentID: booking.id) == [booked])
            #expect(try peer.store.projectedStandingVisits(on: Self.time("2026-12-24", 540).start).isEmpty)
            #expect(try peer.store.projectedStandingVisits(on: endingDay.start).isEmpty)
            let raw = try await peer.store.db.read { db in
                let minute = try Int.fetchOne(db, sql: "SELECT minute_of_day FROM standing_slot WHERE id = ?", arguments: [clockID])
                let recurrence = try String.fetchOne(db, sql: "SELECT recurrence FROM standing_slot WHERE id = ?", arguments: [cadenceID])
                let end = try String.fetchOne(db, sql: "SELECT effective_date FROM standing_slot_end WHERE standing_id = ?", arguments: [lateID])
                return (minute, recurrence, end)
            }
            #expect(raw.0 == newStart.minuteOfDay)
            #expect(raw.1 == StandingRecurrence.everyOtherWeek.rawValue)
            #expect(raw.2 == endingDay.civilDate)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: receiver.store)
        #expect(try recovered.second.store.standingSlots().first { $0.id == canonical }?.firstTime == newStart)
        let nextTime = try Self.time("2027-01-28", 840)
        let next = try recovered.second.store.bookStandingVisit(slotID: canonical, on: nextTime.start)
        let afterRecovery = try await recovered.upload(recovered.second)
        let established = try PracticeBookingSyncWire.booking(#require(afterRecovery.first))
        #expect(afterRecovery.count == 1 && established.standingSlotID == canonical && established.time == nextTime)
        try await recovered.fetch([established.id], on: recovered.first)
        #expect(try recovered.first.store.appointments() == [booking, next])
        #expect(try recovered.first.store.standingSeriesSyncConflicts().isEmpty)
        try await recovered.checkCaughtUp()

        let merged = try #require(try recovered.second.store.standingSlots().first { $0.id == canonical })
        let followUp = try #require(merged.visit(on: bookedDay))
        let laterStart = try Self.time("2026-12-31", 900)
        let postMerge = try recovered.second.store.previewStandingRevision(from: followUp, startingAt: laterStart)
        let laterID = UUID()
        _ = try recovered.second.store.saveStandingRevision(postMerge, id: laterID)
        let laterBatch = try await recovered.upload(recovered.second)
        let laterReceipt = try #require(laterBatch.first)
        let later = try PracticeStandingCommandWire.decode(laterReceipt.operation.payloadJSON, id: laterReceipt.operation.id, zone: .gmt)
        #expect(laterBatch.count == 1 && later.replacement?.sourceID == canonical)
        #expect(later.replacement?.recurrence == .everyOtherWeek)
        try await recovered.fetch([laterReceipt.operation.id], on: recovered.first)
        #expect(try recovered.first.store.standingSeriesSyncConflicts().isEmpty)
        #expect(try recovered.first.store.standingSlots().first { $0.id == laterID }?.firstTime == laterStart)
        #expect(try recovered.first.store.standingSlots().first { $0.id == laterID }?.endsBefore == endingDay.civilDate)
        #expect(try recovered.first.store.appointments() == [booking, next])
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [30, 90])
    func sameCutoffStartAndCompatibleDurationMergeAndAFurtherBookingUsesTheExactDuration(duration: Int) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let clockPeer = fixture.first
        let durationPeer = fixture.second
        let root = try clockPeer.store.addStandingSlot(clientID: fixture.clientID, startingAt: Self.time("2026-12-10", 540))
        let setup = try await fixture.upload(clockPeer)
        try await fixture.fetch(setup.map(\.operation.id), on: durationPeer)
        let cutoff = try Self.time("2026-12-17", 540)
        let selected = try #require(root.visit(on: cutoff.start))
        let newMinute = duration > cutoff.duration ? 525 : 840
        let newStart = try Self.time("2026-12-17", newMinute)
        let resized = try AppointmentTime(civilDate: cutoff.civilDate, minuteOfDay: cutoff.minuteOfDay, zone: .gmt, duration: duration)
        let left = try clockPeer.store.previewStandingRevision(from: selected, startingAt: newStart)
        let right = try durationPeer.store.previewStandingRevision(from: selected, startingAt: resized, movingBookedVisits: true)
        #expect(right.bookedChanges.isEmpty)
        let clockID = UUID()
        let durationID = UUID()
        _ = try clockPeer.store.saveStandingRevision(left, id: clockID)
        _ = try durationPeer.store.saveStandingRevision(right, id: durationID)
        let clockBatch = try await fixture.upload(clockPeer)
        let durationBatch = try await fixture.upload(durationPeer)
        #expect(clockBatch.count == 1 && durationBatch.count == 1)
        try await fixture.fetch(clockBatch.map(\.operation.id), on: durationPeer)
        try await fixture.fetch(durationBatch.map(\.operation.id), on: clockPeer)
        for peer in [clockPeer, durationPeer] {
            #expect(try peer.store.standingSeriesSyncConflicts().isEmpty)
            let effective = try #require(try peer.store.standingSlots().first { $0.id == durationID })
            #expect(effective.firstTime.minuteOfDay == newMinute && effective.firstTime.duration == duration)
            #expect(try peer.store.projectedStandingVisits(on: cutoff.start).map(\.slot.id) == [durationID])
        }
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: durationPeer.store)
        let later = try Self.time("2026-12-31", newMinute)
        let booked = try recovered.second.store.bookStandingVisit(slotID: durationID, on: later.start)
        let updates = try await recovered.upload(recovered.second)
        let operation = try PracticeBookingSyncWire.booking(#require(updates.first))
        #expect(updates.count == 1 && operation.standingSlotID == durationID && operation.time.duration == duration)
        try await recovered.fetch([operation.id], on: recovered.first)
        #expect(try recovered.first.store.appointments() == [booked])
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherStandingEditWhenTheCombinedIntervalWouldExpand(chooseOnClock: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let clock = fixture.first
        let duration = fixture.second
        let root = try clock.store.addStandingSlot(clientID: fixture.clientID, startingAt: Self.time("2026-12-10", 540))
        let setup = try await fixture.upload(clock)
        try await fixture.fetch(setup.map(\.operation.id), on: duration)
        let cutoff = try Self.time("2026-12-17", 540)
        let newClock = try Self.time(cutoff.civilDate, 570)
        let longer = try AppointmentTime(civilDate: cutoff.civilDate, minuteOfDay: 540, zone: .gmt, duration: 90)
        let selected = try #require(root.visit(on: cutoff.start))
        let clockID = UUID()
        let durationID = UUID()
        _ = try clock.store.saveStandingRevision(clock.store.previewStandingRevision(from: selected, startingAt: newClock), id: clockID)
        _ = try duration.store.saveStandingRevision(duration.store.previewStandingRevision(from: selected, startingAt: longer,
            movingBookedVisits: true), id: durationID)
        let extra = try fixture.edit(duration) { $0.notes = "Independent fake profile change" }
        let clockChanges = try await fixture.upload(clock)
        let durationChanges = try await fixture.upload(duration)
        let clockEntry = try #require(clockChanges.first)
        let durationEntry = try #require(durationChanges.first { $0.operation.recordType == PracticeStandingCommandSync.recordType })
        let clockCommandID = clockEntry.operation.id
        let durationCommandID = durationEntry.operation.id
        #expect(clockChanges.map(\.operation.id) == [clockCommandID])
        #expect(Set(durationChanges.map(\.operation.id)) == [durationCommandID, extra])
        #expect(try PracticeStandingCommandWire.decode(clockEntry.operation.payloadJSON, id: clockCommandID, zone: .gmt).replacement?.id == clockID)
        #expect(try PracticeStandingCommandWire.decode(durationEntry.operation.payloadJSON, id: durationCommandID, zone: .gmt).replacement?.id == durationID)
        try await fixture.fetch([durationCommandID, extra], on: clock)
        try await fixture.fetch([clockCommandID], on: duration)
        let review = try #require(try clock.store.standingSeriesSyncConflicts().first)
        #expect(review.candidateRevisionIDs == [clockCommandID, durationCommandID] && review.firstHeldDate == cutoff.civilDate)
        #expect(review.options.first { $0.id == clockCommandID }?.intent == .revises(firstDate: cutoff.civilDate, startMinute: 570, duration: 60, .weekly))
        #expect(review.options.first { $0.id == durationCommandID }?.intent == .revises(firstDate: cutoff.civilDate, startMinute: 540, duration: 90, .weekly))
        for peer in [clock, duration] {
            #expect(try peer.store.standingSeriesSyncConflicts() == [review])
            #expect(try peer.store.projectedStandingVisits(on: cutoff.start).isEmpty)
            #expect(try fixture.restoreLocal(from: peer.store).standingSeriesSyncConflicts() == [review])
        }

        let author = chooseOnClock ? clock : duration
        let receiver = chooseOnClock ? duration : clock
        let pickedID = chooseOnClock ? durationID : clockID
        let pickedCommandID = chooseOnClock ? durationCommandID : clockCommandID
        let pickedTime = chooseOnClock ? longer : newClock
        let decisionID = try author.store.resolveStandingSeriesSyncConflict(review, keeping: pickedCommandID)
        let pending = try await fixture.pending(author)
        let entry = try #require(pending.first)
        let decision = try PracticeStandingCommandWire.decode(entry.operation.payloadJSON, id: decisionID, zone: .gmt)
        #expect(pending.map(\.operation.id) == [decisionID])
        #expect(decision.kind == .choose && Set(decision.parents) == [clockCommandID, durationCommandID] && decision.keeping == pickedCommandID)
        let backup = try fixture.restoreLocal(from: author.store)
        #expect(try backup.standingSlots().first { $0.id == pickedID }?.firstTime == pickedTime)
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([decisionID], on: receiver)
        for peer in [author, receiver] {
            #expect(try peer.store.standingSlots().first { $0.id == pickedID }?.firstTime == pickedTime)
            #expect(try peer.store.standingSeriesSyncConflicts().isEmpty)
            #expect(try peer.store.clientProfile(id: fixture.clientID).details.notes == "Independent fake profile change")
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: backup)
        let visit = try recovered.second.store.bookStandingVisit(slotID: pickedID, on: cutoff.start)
        let next = try await recovered.upload(recovered.second)
        let booked = try PracticeBookingSyncWire.booking(#require(next.first))
        #expect(next.count == 1 && booked.standingSlotID == pickedID && booked.time == pickedTime)
        try await recovered.fetch([booked.id], on: recovered.first)
        #expect(try recovered.first.store.appointments() == [visit])
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanSettleALateEndWithoutDiscardingTheMergedStartOrCadence(chooseOnClock: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let clockPeer = fixture.first
        let cadencePeer = fixture.second
        let root = try clockPeer.store.addStandingSlot(clientID: fixture.clientID, startingAt: Self.time("2026-12-10", 540))
        let setup = try await fixture.upload(clockPeer)
        try await fixture.fetch(setup.map(\.operation.id), on: cadencePeer)
        let initial = try Self.time("2026-12-17", 540)
        let selected = try #require(root.visit(on: initial.start))
        let start = try Self.time("2026-12-17", 840)
        let clockEdit = try clockPeer.store.previewStandingRevision(from: selected, startingAt: start)
        let cadenceEdit = try cadencePeer.store.previewStandingRevision(from: selected, startingAt: initial, recurrence: .everyOtherWeek)
        let clockID = UUID()
        let cadenceID = UUID()
        _ = try clockPeer.store.saveStandingRevision(clockEdit, id: clockID)
        _ = try cadencePeer.store.saveStandingRevision(cadenceEdit, id: cadenceID)
        let clockSlot = try #require(try clockPeer.store.standingSlots().first { $0.id == clockID })
        let cadenceSlot = try #require(try cadencePeer.store.standingSlots().first { $0.id == cadenceID })
        let clockDate = try Self.time("2027-01-14", 840)
        let cadenceDate = try Self.time("2027-01-28", 540)
        _ = try clockPeer.store.endStandingSchedule(from: #require(clockSlot.visit(on: clockDate.start)))
        _ = try cadencePeer.store.endStandingSchedule(from: #require(cadenceSlot.visit(on: cadenceDate.start)))
        let first = try await fixture.upload(clockPeer)
        let second = try await fixture.upload(cadencePeer)
        #expect(first.count == 2 && second.count == 2)
        try await fixture.fetch(first.map(\.operation.id).reversed(), on: cadencePeer)
        try await fixture.fetch(second.map(\.operation.id).reversed(), on: clockPeer)
        let review = try #require(try clockPeer.store.standingSeriesSyncConflicts().first)
        #expect(review.options.count == 2 && review.firstHeldDate == clockDate.civilDate)
        #expect(try cadencePeer.store.standingSeriesSyncConflicts() == [review])
        let chooser = chooseOnClock ? clockPeer : cadencePeer
        let receiver = chooseOnClock ? cadencePeer : clockPeer
        let expectedDate = chooseOnClock ? cadenceDate : clockDate
        let selectedEnd = try #require(review.options.first { $0.intent == .ends([expectedDate.civilDate]) })
        let choice = try chooser.store.resolveStandingSeriesSyncConflict(review, keeping: selectedEnd.id)
        let backup = try fixture.restoreLocal(from: chooser.store)
        #expect(try backup.standingSlots().first { $0.id == cadenceID }?.firstTime == start)
        let decision = try await fixture.upload(chooser)
        #expect(decision.map(\.operation.id) == [choice])
        try await fixture.fetch([choice], on: receiver)
        for peer in [chooser, receiver] {
            #expect(try peer.store.standingSeriesSyncConflicts().isEmpty)
            let merged = try #require(try peer.store.standingSlots().first { $0.id == cadenceID })
            #expect(merged.firstTime == start && merged.recurrence == .everyOtherWeek)
            #expect(merged.endsBefore == expectedDate.civilDate)
        }
        try await fixture.checkCaughtUp()
    }

    private static func time(_ date: String, _ minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60)
    }
}
