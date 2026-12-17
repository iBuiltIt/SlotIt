import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test(arguments: [false, true])
func confirmingFromAClientCardKeepsTheMovedBookingAndOtherWeeks(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try practice.time("2026-12-03")
    let selectedWeek = try practice.time("2026-12-08").start
    let original = try practice.time("2026-12-10")
    let movedTime = try practice.time("2026-12-14", minute: 600)
    let confirmedWeek = try practice.time("2026-12-17")
    let later = try practice.time("2026-12-24")
    let slot: StandingSlot
    if isGroup {
        try practice.setPricing(in: store)
        let partner = try store.addClient(name: "Robin Example")
        let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: practice.defaults)
        slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    } else {
        slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    }
    let selected = try store.bookStandingVisit(slotID: slot.id, on: original.start)
    let moved = try store.move(appointmentID: selected.id, to: movedTime)
    let existing = try store.bookStandingVisit(slotID: slot.id, on: confirmedWeek.start)
    try store.confirm(appointmentID: existing.id)
    let week = try store.reviewStandingWeek(slotID: slot.id, inWeekOf: selectedWeek)
    guard case .booked(let reviewedVisit) = week.visit else {
        Issue.record("Expected the moved visit in its original week")
        return
    }
    #expect(week.standingVisit?.time == original)
    #expect(reviewedVisit.appointment == moved)
    #expect(reviewedVisit.move != nil)
    #expect(reviewedVisit.canCancel)
    let review = try store.reviewStandingBookedVisit(slotID: slot.id, inWeekOf: selectedWeek)
    guard case .booked(let booking, false, let revisions) = review else {
        Issue.record("Expected the moved booking in its original week")
        return
    }
    #expect(booking == moved)
    try store.setBookingConfirmation(true, for: booking, expectedRevisionIDs: revisions)
    let confirmed = try peer.reviewStandingBookedVisit(slotID: slot.id, inWeekOf: selectedWeek)
    guard case .booked(_, true, let confirmedRevisions) = confirmed else {
        Issue.record("Expected the selected booking to be confirmed")
        return
    }
    #expect(throws: BookingError.appointmentChanged) {
        try peer.setBookingConfirmation(false, for: booking, expectedRevisionIDs: revisions)
    }
    try peer.setBookingConfirmation(false, for: booking, expectedRevisionIDs: confirmedRevisions)

    let reopened = try practice.open()
    #expect(try reopened.appointments() == [moved, existing])
    #expect(try reopened.bookingStates().first { $0.id == moved.id }?.phase == .scheduled)
    #expect(try reopened.bookingStates().first { $0.id == existing.id }?.phase == .confirmed)
    #expect(try reopened.projectedStandingVisits(on: original.start).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: later.start).first?.time == later)
}

@Test(arguments: [false, true])
func movingFromAClientCardMovesOnlyTheReviewedBookedVisit(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open(asOf: "2027-01-05")
    let client = try store.addClient(name: "Jamie Example")
    let other = try store.addClient(name: "Avery Example")
    let first = try practice.time("2026-12-03")
    let original = try practice.time("2026-12-10")
    let selectedWeek = try practice.time("2026-12-08").start
    let currentTime = try practice.time("2026-12-14", minute: 600)
    let occupiedTime = try practice.time("2026-12-14", minute: 660)
    let newTime = try practice.time("2026-12-15", minute: 690)
    let confirmedDay = try practice.time("2026-12-17")
    let later = try practice.time("2026-12-24")
    let extraTime = try practice.time("2026-12-24", minute: 600)
    let slot: StandingSlot
    if isGroup {
        try practice.setPricing(in: store)
        let partner = try store.addClient(name: "Robin Example")
        let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: practice.defaults)
        slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    } else {
        slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    }

    let selected = try store.bookStandingVisit(slotID: slot.id, on: original.start)
    let moved = try store.move(appointmentID: selected.id, to: currentTime)
    let existing = try store.bookStandingVisit(slotID: slot.id, on: confirmedDay.start)
    try store.confirm(appointmentID: existing.id)
    let confirmed = try store.reviewStandingMove(slotID: slot.id, inWeekOf: confirmedDay.start)
    if case .blocked(let booking, .confirmedVisitLocked) = confirmed {
        #expect(booking == existing)
    } else {
        Issue.record("Expected a confirmed visit to block movement")
    }

    let protected = try store.bookStandingVisit(slotID: slot.id, on: first.start)
    let beforeAttendance = try store.reviewStandingMove(slotID: slot.id, inWeekOf: first.start)
    guard case .ready(let protectedSelection) = beforeAttendance else {
        Issue.record("Expected the visit to be movable before attendance")
        return
    }
    if isGroup {
        let session = try peer.groupAttendanceSession(for: protected)
        let review = try peer.previewGroupAttendance([], in: session)
        _ = try peer.saveGroupAttendance(review, in: session)
    } else {
        try peer.recordAttendance(AttendanceInput(.attended), appointmentID: protected.id)
    }
    #expect(throws: BookingError.visitHasRecordedOutcome) {
        try store.moveBookedStandingVisit(protectedSelection, to: newTime)
    }

    let review = try store.reviewStandingMove(slotID: slot.id, inWeekOf: selectedWeek)
    guard case .ready(let selection) = review else {
        Issue.record("Expected the original week to find the moved booking")
        return
    }
    #expect(selection.appointment == moved)
    let blocker = try peer.book(clientID: other.id, at: occupiedTime)
    #expect(throws: ScheduleError.overlap(client: other.name)) {
        try store.moveBookedStandingVisit(selection, to: occupiedTime)
    }
    #expect(throws: BookingError.sameDayVisitNeedsReview) {
        try store.moveBookedStandingVisit(selection, to: extraTime)
    }
    try peer.confirm(appointmentID: moved.id)
    #expect(throws: BookingError.confirmedVisitLocked) {
        try store.moveBookedStandingVisit(selection, to: newTime)
    }
    try peer.setBookingConfirmation(false, for: moved)
    let ledger = try store.ledgerHistory()
    let saved = try store.moveBookedStandingVisit(selection, to: newTime)
    #expect(saved.id == moved.id && saved.time == newTime && saved.group == moved.group)
    #expect(try peer.moveBookedStandingVisit(selection, to: newTime) == saved)

    let reopened = try practice.open()
    #expect(try reopened.appointments() == [protected, blocker, saved, existing])
    #expect(try reopened.bookingStates().first { $0.id == existing.id }?.phase == .confirmed)
    #expect(try reopened.projectedStandingVisits(on: original.start).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: later.start).first?.time == later)
    #expect(try reopened.bookingHistory(appointmentID: saved.id).filter { $0.kind == .move }.count == 2)
    #expect(try reopened.ledgerHistory() == ledger)
}

@Test(arguments: [false, true])
func restoringACancelledBookingUsesItsLastBookedTimeAndRechecksConflicts(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let other = try store.addClient(name: "Avery Example")
    let first = try practice.time("2026-12-03")
    let original = try practice.time("2026-12-10")
    let originalWeek = try practice.time("2026-12-08").start
    let movedTime = try practice.time("2026-12-14", minute: 600)
    let otherWeek = try practice.time("2026-12-17")
    let later = try practice.time("2026-12-24")
    let slot: StandingSlot
    if isGroup {
        try practice.setPricing(in: store)
        let partner = try store.addClient(name: "Robin Example")
        let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: practice.defaults)
        slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    } else {
        slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    }

    try store.cancelStandingVisit(slotID: slot.id, on: first.start, reason: "Skipped for testing")
    let skippedWeek = try store.reviewStandingWeek(slotID: slot.id, inWeekOf: first.start)
    guard case .skipped(let skippedTime, let skippedHeads) = skippedWeek.visit else {
        Issue.record("Expected the selected date to be skipped")
        return
    }
    #expect(skippedTime == first && !skippedHeads.isEmpty)
    let skipped = try store.previewStandingReinstatement(slotID: slot.id, inWeekOf: first.start)
    if case .skipped = skipped {} else { Issue.record("A skipped proposal cannot be restored as booked") }
    let existing = try store.bookStandingVisit(slotID: slot.id, on: otherWeek.start)
    try store.confirm(appointmentID: existing.id)
    let initial = try store.bookStandingVisit(slotID: slot.id, on: original.start)
    let moved = try store.move(appointmentID: initial.id, to: movedTime)
    try store.confirm(appointmentID: moved.id)
    try store.cancel(appointmentID: moved.id, reason: "Removed from calendar")
    let ledger = try store.ledgerHistory()
    let cancelledWeek = try store.reviewStandingWeek(slotID: slot.id, inWeekOf: originalWeek)
    guard case .cancelled(.ready(let cancelledVisit, _)) = cancelledWeek.visit else {
        Issue.record("Expected the moved cancellation in its original week")
        return
    }
    #expect(cancelledVisit == moved)

    let review = try store.previewStandingReinstatement(slotID: slot.id, inWeekOf: originalWeek)
    guard case .ready(let reviewed, let heads) = review else {
        Issue.record("Expected the cancelled booking in the original week")
        return
    }
    #expect(reviewed == moved)
    #expect(try store.appointments() == [existing])
    let otherDate = try store.previewStandingReinstatement(slotID: slot.id, inWeekOf: movedTime.start)
    if case .noCancellation = otherDate {} else { Issue.record("The moved visit belongs to its original week") }

    let occupying = try peer.book(clientID: other.id, at: movedTime)
    let blocked = try store.previewStandingReinstatement(slotID: slot.id, inWeekOf: originalWeek)
    guard case .blocked(let stillCancelled, let issue) = blocked else {
        Issue.record("Expected the booking that now occupies the time to block restoration")
        return
    }
    #expect(stillCancelled == moved)
    #expect(issue == .overlap(client: other.name))
    #expect(throws: ScheduleError.overlap(client: other.name)) {
        try store.restoreCancelledStandingBooking(reviewed, expectedHeads: heads)
    }
    #expect(try store.appointments() == [occupying, existing])
    try peer.cancel(appointmentID: occupying.id, reason: "Freed the time")

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_reinstate_week_outbox BEFORE INSERT ON appointment_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.restoreCancelledStandingBooking(reviewed, expectedHeads: heads) }
    #expect(try store.appointments() == [existing])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_reinstate_week_outbox") }
    #expect(try store.restoreCancelledStandingBooking(reviewed, expectedHeads: heads) == moved)
    #expect(try peer.restoreCancelledStandingBooking(reviewed, expectedHeads: heads) == moved)

    let reopened = try practice.open()
    #expect(try reopened.appointments() == [moved, existing])
    #expect(try reopened.bookingHistory(appointmentID: moved.id).filter { $0.kind == .reinstate }.count == 1)
    #expect(try reopened.bookingStates().first { $0.id == moved.id }?.phase == .scheduled)
    #expect(try reopened.bookingStates().first { $0.id == existing.id }?.phase == .confirmed)
    #expect(try reopened.projectedStandingVisits(on: original.start).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: first.start).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: later.start).first?.time == later)
    #expect(try reopened.ledgerHistory() == ledger)
}

@Test(arguments: [false, true])
func cancellingOneBookedWeekUsesTheMovedBookingAndProtectsAttendance(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open(asOf: "2027-01-05")
    let client = try store.addClient(name: "Jamie Example")
    let first = try practice.time("2026-12-03")
    let original = try practice.time("2026-12-10")
    let originalWeek = try practice.time("2026-12-08").start
    let destination = try practice.time("2026-12-14", minute: 600)
    let changedTime = try practice.time("2026-12-15", minute: 690)
    let next = try practice.time("2026-12-17")
    let futureBooking = try practice.time("2026-12-24")
    let slot: StandingSlot
    if isGroup {
        try practice.setPricing(in: store)
        let partner = try store.addClient(name: "Robin Example")
        let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: practice.defaults)
        slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    } else {
        slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    }

    let protected = try store.bookStandingVisit(slotID: slot.id, on: first.start)
    let beforeAttendance = try store.previewStandingCancellation(slotID: slot.id, inWeekOf: first.start)
    guard case .ready(_, let protectedRevisions) = beforeAttendance else {
        Issue.record("Expected a booking without attendance")
        return
    }
    if isGroup {
        let session = try peer.groupAttendanceSession(for: protected)
        let review = try peer.previewGroupAttendance([], in: session)
        _ = try peer.saveGroupAttendance(review, in: session)
    } else {
        try peer.recordAttendance(AttendanceInput(.attended), appointmentID: protected.id)
    }
    let locked = try store.previewStandingCancellation(slotID: slot.id, inWeekOf: first.start)
    guard case .hasAttendance(let lockedVisit) = locked else {
        Issue.record("Expected recorded attendance to protect the booking")
        return
    }
    #expect(lockedVisit == protected)
    #expect(throws: BookingError.visitHasRecordedOutcome) {
        try store.cancelUnrecordedBooking(protected, expectedRevisionIDs: protectedRevisions, reason: "Removed from calendar")
    }

    let selected = try store.bookStandingVisit(slotID: slot.id, on: original.start)
    let moved = try store.move(appointmentID: selected.id, to: destination)
    let preview = try store.previewStandingCancellation(slotID: slot.id, inWeekOf: originalWeek)
    guard case .ready(let reviewed, let revisions) = preview else {
        Issue.record("Expected to find the moved visit in its original week")
        return
    }
    #expect(reviewed == moved)
    let empty = try store.previewStandingCancellation(slotID: slot.id, inWeekOf: destination.start)
    if case .noBooking = empty {} else { Issue.record("A moved booking still belongs to its original week") }
    let changed = try peer.move(appointmentID: selected.id, to: changedTime)
    try peer.confirm(appointmentID: selected.id)
    #expect(throws: BookingError.appointmentChanged) {
        try store.cancelUnrecordedBooking(reviewed, expectedRevisionIDs: revisions, reason: "Removed from calendar")
    }
    let refreshed = try store.previewStandingCancellation(slotID: slot.id, inWeekOf: originalWeek)
    guard case .ready(let actual, let freshRevisions) = refreshed else {
        Issue.record("Expected a refreshed cancellation review")
        return
    }
    #expect(actual == changed)
    let ledger = try store.ledgerHistory()
    try store.cancelUnrecordedBooking(actual, expectedRevisionIDs: freshRevisions, reason: "Removed from calendar")

    let reopened = try practice.open()
    #expect(try reopened.appointments() == [protected])
    #expect(try reopened.projectedStandingVisits(on: original.start).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: next.start).first?.time == next)
    #expect(try reopened.ledgerHistory() == ledger)
    let cancelled = try reopened.previewStandingCancellation(slotID: slot.id, inWeekOf: originalWeek)
    if case .cancelled = cancelled {} else { Issue.record("Expected the cancellation to survive relaunch") }

    let retained = try reopened.bookStandingVisit(slotID: slot.id, on: futureBooking.start)
    let cutoff = try #require(slot.visit(on: next.start))
    _ = try reopened.endStandingSchedule(from: cutoff)
    let afterCutoff = try reopened.previewStandingCancellation(slotID: slot.id, inWeekOf: futureBooking.start)
    #expect(afterCutoff.appointment == retained)
}

@Test(arguments: [false, true])
func reviewingOneCardWeekBooksOnlyTheSelectedOccurrence(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try practice.time("2026-12-03")
    let weekSelection = try practice.time("2026-12-08")
    let bookedTime = try practice.time("2026-12-17")
    let skippedTime = try practice.time("2026-12-24")
    let later = try practice.time("2026-12-31")
    let slot: StandingSlot
    if isGroup {
        try practice.setPricing(in: store)
        let partner = try store.addClient(name: "Robin Example")
        let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: practice.defaults)
        slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    } else {
        slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    }
    let existing = try store.bookStandingVisit(slotID: slot.id, on: bookedTime.start)
    try store.confirm(appointmentID: existing.id)
    let alreadyBooked = try #require(slot.visit(on: bookedTime.start))
    #expect(try store.previewStandingBooking(alreadyBooked).booking?.phase == .confirmed)
    let skipped = try #require(slot.visit(on: skippedTime.start))
    try store.cancelStandingVisit(slotID: slot.id, on: skippedTime.start, reason: "Removed from calendar",
                                  expectedProposal: skipped)
    #expect(try store.previewStandingBooking(skipped).booking?.canRestoreStandingProposal == true)

    let selected = try #require(slot.visit(on: slot.occurrenceDay(inWeekOf: weekSelection.start)))
    let time = try practice.time("2026-12-10")
    let preview = try store.previewStandingBooking(selected)
    #expect(preview.visit.time == time)
    #expect(preview.visit.slot.group?.roster == slot.group?.roster)
    #expect(preview.issue == nil && preview.booking == nil)
    #expect(try store.bookingHistory(appointmentID: selected.id).isEmpty)

    let peer = try practice.open()
    let block = try peer.saveTrainerBlock(civilDate: time.civilDate, localMinutes: 900..<960)
    #expect(try store.previewStandingBooking(selected).issue == .trainerBlocked)
    #expect(throws: ScheduleError.trainerBlocked) { try store.bookStandingVisits([preview.visit]) }
    #expect(throws: ScheduleError.trainerBlocked) { try store.lockStandingVisit(preview.visit) }
    #expect(try store.bookingHistory(appointmentID: selected.id).isEmpty)
    try peer.withdrawTrainerBlock(id: block.id)
    let refreshed = try store.previewStandingBooking(selected)
    let saved = try store.bookStandingVisits([refreshed.visit])
    #expect(saved.map(\.id) == [selected.id])

    let reopened = try practice.open()
    #expect(try reopened.bookingHistory(appointmentID: selected.id).map(\.kind) == [.create])
    #expect(try reopened.appointments() == saved + [existing])
    #expect(try reopened.bookingStates().first { $0.id == existing.id }?.phase == .confirmed)
    #expect(try reopened.projectedStandingVisits(on: first.start).first?.time == first)
    #expect(try reopened.projectedStandingVisits(on: skippedTime.start).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: later.start).first?.time == later)

    let revisedTime = try practice.time(time.civilDate, minute: 600)
    let revisedLater = try practice.time(later.civilDate, minute: 600)
    let revision = try reopened.previewStandingRevision(from: selected, startingAt: revisedTime)
    _ = try reopened.saveStandingRevision(revision, id: UUID())
    #expect(try reopened.appointments() == saved + [existing])
    #expect(try reopened.bookingStates().first { $0.id == selected.id }?.phase == .scheduled)
    #expect(try reopened.projectedStandingVisits(on: time.start).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: later.start).first?.time == revisedLater)
}

@Test(arguments: [false, true])
func restoringASkippedWeekReturnsAProposalWithoutMakingABooking(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let partner = try store.addClient(name: "Robin Example")
    let other = try store.addClient(name: "Avery Example")
    let first = try practice.time("2026-12-03")
    let bookedDay = try practice.time("2026-12-10").start
    let cancelledDay = try practice.time("2026-12-17").start
    let skippedDay = try practice.time("2026-12-24").start
    let later = try practice.time("2026-12-31")
    let slot: StandingSlot
    if isGroup {
        try practice.setPricing(in: store)
        let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: practice.defaults)
        slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    } else {
        slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    }

    let confirmed = try store.bookStandingVisit(slotID: slot.id, on: bookedDay)
    try store.confirm(appointmentID: confirmed.id)
    let cancelled = try store.bookStandingVisit(slotID: slot.id, on: cancelledDay)
    try store.cancel(appointmentID: cancelled.id, reason: "Client cancelled their booking")
    let cancelledVisit = try #require(slot.visit(on: cancelledDay))
    let cancellation = try #require(try store.bookingStates().first { $0.id == cancelled.id })
    #expect(!cancellation.canRestoreStandingProposal)
    #expect(throws: BookingError.appointmentChanged) {
        try store.restoreSkippedStandingVisit(cancelledVisit, expectedHeads: cancellation.headIDs)
    }

    let skip = try #require(slot.visit(on: skippedDay))
    let time = try #require(skip.time)
    try store.cancelStandingVisit(slotID: slot.id, on: skippedDay, reason: "Removed from calendar", expectedProposal: skip)
    let skipped = try #require(try store.bookingStates().first { $0.id == skip.id })
    #expect(skipped.canRestoreStandingProposal)
    let overlapping = try store.book(clientID: other.id, at: time)

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_restore_week_outbox BEFORE INSERT ON appointment_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.restoreSkippedStandingVisit(skip, expectedHeads: skipped.headIDs) }
    #expect(try store.projectedStandingVisits(on: skippedDay).isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_restore_week_outbox") }
    try store.restoreSkippedStandingVisit(skip, expectedHeads: skipped.headIDs)
    try store.restoreSkippedStandingVisit(skip, expectedHeads: skipped.headIDs)

    let reopened = try practice.open()
    #expect(try reopened.projectedStandingVisits(on: skippedDay) == [skip])
    #expect(try reopened.projectedStandingVisits(on: cancelledDay).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: later.start).first?.time == later)
    let history = try reopened.bookingHistory(appointmentID: skip.id)
    #expect(history.count == 2)
    #expect(Set(history.map(\.kind)) == [.cancel, .restoreProposal])
    #expect(try reopened.appointments() == [confirmed, overlapping])
    #expect(try reopened.bookingStates().first { $0.id == confirmed.id }?.phase == .confirmed)
    #expect(throws: ScheduleError.overlap(client: other.name)) { try reopened.bookStandingVisits([skip]) }

    try reopened.cancelStandingVisit(slotID: slot.id, on: skippedDay, reason: "Removed from calendar", expectedProposal: skip)
    let skippedAgain = try #require(try reopened.bookingStates().first { $0.id == skip.id })
    #expect(throws: BookingError.appointmentChanged) {
        try reopened.restoreSkippedStandingVisit(skip, expectedHeads: skipped.headIDs)
    }
    try reopened.restoreSkippedStandingVisit(skip, expectedHeads: skippedAgain.headIDs)
    try reopened.cancel(appointmentID: overlapping.id, reason: "Freed the time")
    #expect(try reopened.bookStandingVisits([skip]).map(\.id) == [skip.id])

    let future = try #require(slot.visit(on: later.start))
    let offlineSkip = BookingOperation(appointmentID: future.id, clientID: client.id, kind: .cancel, time: later,
                                       standingSlotID: slot.id, occurrenceDate: later.civilDate,
                                       reason: "Removed from calendar", recordedAt: later.start, group: slot.group?.roster)
    let offlineRestore = BookingOperation(appointmentID: future.id, clientID: client.id, kind: .restoreProposal,
                                          time: later, predecessors: [offlineSkip.id], standingSlotID: slot.id,
                                          occurrenceDate: later.civilDate, recordedAt: later.start, group: slot.group?.roster)
    try reopened.replayBookingOperations([offlineRestore])
    try reopened.replayBookingOperations([offlineSkip])
    #expect(try reopened.projectedStandingVisits(on: later.start) == [future])
}

@Test(arguments: [false, true])
func skippingCardWeekKeepsBookingsAndLaterProposals(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try practice.time("2026-12-03")
    let bookedWeek = try practice.time("2026-12-08")
    let skippedWeek = try practice.time("2026-12-19")
    let later = try practice.time("2026-12-24")
    let slot: StandingSlot
    if isGroup {
        try practice.setPricing(in: store)
        let partner = try store.addClient(name: "Robin Example")
        let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: practice.defaults)
        slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    } else {
        slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    }

    let bookedDay = slot.occurrenceDay(inWeekOf: bookedWeek.start)
    let bookedSelection = try #require(slot.visit(on: bookedDay))
    let peer = try practice.open()
    let booked = try peer.bookStandingVisit(slotID: slot.id, on: bookedDay)
    try peer.confirm(appointmentID: booked.id)
    #expect(throws: BookingError.appointmentChanged) {
        try store.cancelStandingVisit(slotID: slot.id, on: bookedDay, reason: "Removed from calendar",
                                      expectedProposal: bookedSelection)
    }

    let skipDay = slot.occurrenceDay(inWeekOf: skippedWeek.start)
    let skip = try #require(slot.visit(on: skipDay))
    try store.cancelStandingVisit(slotID: slot.id, on: skipDay, reason: "Removed from calendar",
                                  expectedProposal: skip)
    let reopened = try practice.open()
    #expect(try reopened.projectedStandingVisits(on: skipDay).isEmpty)
    #expect(try reopened.bookingHistory(appointmentID: skip.id).map(\.kind) == [.cancel])
    #expect(try reopened.projectedStandingVisits(on: first.start).first?.time == first)
    #expect(try reopened.previewStandingBookings(firstDate: later.start, lastDate: later.start).first?.visit.time == later)
    #expect(try reopened.appointments() == [booked])
    #expect(try reopened.bookingStates().first { $0.id == booked.id }?.phase == .confirmed)
}

@Test(arguments: [false, true])
func weeklyScheduleCanStartAnEditAndEndOnBookedWeeks(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let partner = try store.addClient(name: "Robin Example")
    let first = try practice.time("2026-12-03")
    let editWeek = try practice.time("2026-12-07")
    let endWeek = try practice.time("2026-12-20")
    let bookedDays = try ["2026-12-10", "2026-12-17"].map { try practice.time($0).start }
    let newFirst = try practice.time("2026-12-11", minute: 600)
    let nextWeek = try practice.time("2026-12-25", minute: 600)
    let slot: StandingSlot
    if isGroup {
        try practice.setPricing(in: store)
        let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: practice.defaults)
        slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
        #expect(try store.standingSlots(for: partner.id) == [slot])
    } else {
        slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    }
    let bookings = try bookedDays.map { day in
        let booking = try store.bookStandingVisit(slotID: slot.id, on: day)
        try store.confirm(appointmentID: booking.id)
        return booking
    }

    let fromCard = try #require(try store.standingSlots(for: client.id).first)
    let editDay = fromCard.occurrenceDay(inWeekOf: editWeek.start)
    #expect(try store.projectedStandingVisits(on: editDay).isEmpty)
    let edit = try #require(fromCard.visit(on: editDay))
    #expect(edit.id == bookings[0].id)
    let review = try store.previewStandingRevision(from: edit, startingAt: newFirst)
    #expect(review.firstWeekAlreadyHandled)
    #expect(review.savedVisits.map(\.id) == [bookings[0].id])
    let revisionID = UUID()
    _ = try store.saveStandingRevision(review, id: revisionID)

    let reopened = try practice.open()
    let cardID = isGroup ? partner.id : client.id
    let revised = try #require(try reopened.standingSlots(for: cardID).first { $0.id == revisionID })
    let endDay = revised.occurrenceDay(inWeekOf: endWeek.start)
    #expect(try reopened.projectedStandingVisits(on: endDay).isEmpty)
    let end = try #require(revised.visit(on: endDay))
    #expect(end.id == bookings[1].id)
    #expect(try reopened.projectedStandingVisits(on: nextWeek.start).first?.time == nextWeek)
    _ = try reopened.endStandingSchedule(from: end)

    let final = try practice.open()
    #expect(try final.projectedStandingVisits(on: first.start).first?.time == first)
    #expect(try final.projectedStandingVisits(on: nextWeek.start).isEmpty)
    #expect(try final.appointments() == bookings)
    #expect(try final.bookingStates().allSatisfy { $0.phase == .confirmed })
    let retainedWeek = try final.reviewStandingWeek(slotID: revised.id, inWeekOf: endWeek.start)
    guard case .booked(let retainedVisit) = retainedWeek.visit else {
        Issue.record("Expected to find the retained booking from the revised schedule")
        return
    }
    #expect(retainedWeek.standingVisit == nil)
    #expect(retainedVisit.appointment == bookings[1])
    #expect(retainedVisit.confirmed)
}

@Test(arguments: [false, true])
func editingWeeklyVisitsKeepsSavedVisitsAndOccurrenceHistory(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let partner = try store.addClient(name: "Robin Example")
    let original = try practice.time("2026-12-03")
    let cutoff = try practice.time("2026-12-10")
    let bookedTime = try practice.time("2026-12-17")
    let skippedTime = try practice.time("2026-12-24")
    let first = try practice.time("2026-12-09", minute: 1020)
    let replacementBookedDay = try practice.time("2026-12-16", minute: 1020)
    let replacementSkippedDay = try practice.time("2026-12-23", minute: 1020)
    let last = try practice.time("2026-12-30", minute: 1020)
    let slot: StandingSlot
    if isGroup {
        try practice.setPricing(in: store)
        let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: practice.defaults)
        slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: original)
    } else {
        slot = try store.addStandingSlot(clientID: client.id, startingAt: original)
    }

    let selected = try #require(slot.visit(on: cutoff.start))
    let booked = try store.bookStandingVisit(slotID: slot.id, on: bookedTime.start)
    try store.confirm(appointmentID: booked.id)
    try store.cancelStandingVisit(slotID: slot.id, on: skippedTime.start, reason: "Skipped for testing")
    let preview = try store.previewStandingRevision(from: selected, startingAt: first)
    #expect(preview.previousTime == original)
    #expect(preview.savedVisits.isEmpty)

    let sameWeekBooking = try peer.book(clientID: client.id, at: practice.time("2026-12-08", minute: 660))
    #expect(throws: BookingError.appointmentChanged) { try store.saveStandingRevision(preview, id: UUID()) }
    let reviewed = try store.previewStandingRevision(from: selected, startingAt: first)
    #expect(reviewed.savedVisits.map(\.id) == [sameWeekBooking.id])

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_standing_revision_outbox BEFORE INSERT ON standing_slot_revision_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    let request = UUID()
    #expect(throws: DatabaseError.self) { try store.saveStandingRevision(reviewed, id: request) }
    #expect(try peer.standingSlots() == [slot])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_standing_revision_outbox") }

    let saved = try store.saveStandingRevision(reviewed, id: request)
    #expect(try peer.saveStandingRevision(reviewed, id: request) == saved)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM standing_slot_revision_outbox") } == 1)
    #expect(throws: BookingError.appointmentChanged) { try peer.endStandingSlot(from: selected) }
    #expect(throws: ScheduleError.standingVisitUnavailable) { try peer.bookStandingVisits([selected]) }
    #expect(throws: BookingError.appointmentChanged) { try peer.lockStandingVisit(selected) }

    let reopened = try practice.open()
    #expect(try reopened.projectedStandingVisits(on: original.start).first?.time == original)
    #expect(try reopened.projectedStandingVisits(on: cutoff.start).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: replacementBookedDay.start).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: replacementSkippedDay.start).isEmpty)
    #expect(try reopened.previewStandingBookings(firstDate: first.start, lastDate: cutoff.start).map(\.visit.time) == [first])
    let changed = try #require(try reopened.projectedStandingVisits(on: first.start).first)
    #expect(changed.id == selected.id)
    #expect(changed.time == first)
    #expect(changed.slot.group?.roster == slot.group?.roster)
    #expect(try reopened.appointments() == [sameWeekBooking, booked])
    #expect(try reopened.bookingStates().first { $0.id == booked.id }?.phase == .confirmed)

    let later = try #require(try reopened.projectedStandingVisits(on: last.start).first)
    let timeOnly = try practice.time(last.civilDate, minute: 1080)
    let secondEdit = try reopened.previewStandingRevision(from: later, startingAt: timeOnly)
    _ = try reopened.saveStandingRevision(secondEdit, id: UUID())
    let updated = try #require(try reopened.projectedStandingVisits(on: last.start).first)
    #expect(updated.id == later.id)
    #expect(updated.time == timeOnly)

    // A peer may have booked the original occurrence before learning about the edit.
    let onOldWeekday = try practice.time("2026-12-31")
    let incoming = BookingOperation(appointmentID: updated.id, clientID: client.id, kind: .create, time: onOldWeekday,
                                    standingSlotID: slot.id, occurrenceDate: onOldWeekday.civilDate,
                                    recordedAt: original.start, group: slot.group?.roster)
    try reopened.replayBookingOperations([incoming])
    #expect(try reopened.projectedStandingVisits(on: last.start).isEmpty)
    #expect(try reopened.appointments().last?.time == onOldWeekday)

    let next = try practice.time("2027-01-06", minute: 1080)
    let originalNext = try practice.time("2027-01-07")
    let nextVisit = try #require(try reopened.projectedStandingVisits(on: next.start).first)
    _ = try reopened.bookStandingVisits([nextVisit])
    let concurrentOriginal = BookingOperation(appointmentID: nextVisit.id, clientID: client.id, kind: .create,
                                               time: originalNext, standingSlotID: slot.id,
                                               occurrenceDate: originalNext.civilDate, recordedAt: original.start,
                                               group: slot.group?.roster)
    try reopened.replayBookingOperations([concurrentOriginal])
    let conflict = try #require(try reopened.bookingStates().first { $0.id == nextVisit.id })
    #expect(conflict.phase == .conflict)
    #expect(conflict.heldTimes.contains(next) && conflict.heldTimes.contains(originalNext))

    _ = try reopened.endStandingSlot(from: changed)
    let laterWeek = try practice.time("2027-01-13", minute: 1080)
    #expect(try reopened.projectedStandingVisits(on: laterWeek.start).isEmpty)
    #expect(try reopened.appointments().last?.time == onOldWeekday)
}

@Test(arguments: [false, true])
func endingWeeklyAppointmentsPreservesDatedBookings(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let other = try store.addClient(name: "Robin Example")
    let before = try practice.time("2026-11-30")
    let skipped = try practice.time("2026-12-07")
    let cutoff = try practice.time("2026-12-14")
    let later = try practice.time("2026-12-21")
    let last = try practice.time("2026-12-28")
    let slot: StandingSlot
    if isGroup {
        try practice.setPricing(in: store)
        let group = try store.createClientGroup(memberIDs: [client.id, other.id], defaults: practice.defaults)
        slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: before)
    } else {
        slot = try store.addStandingSlot(clientID: client.id, startingAt: before)
    }

    let skip = try #require(slot.visit(on: skipped.start))
    try store.cancelStandingVisit(slotID: slot.id, on: skipped.start, reason: "Skipped for testing", expectedProposal: skip)
    #expect(try store.projectedStandingVisits(on: skipped.start).isEmpty)
    let selected = try #require(try store.projectedStandingVisits(on: cutoff.start).first)
    let stale = try #require(slot.visit(on: last.start))
    let booked = try store.bookStandingVisit(slotID: slot.id, on: later.start)
    try store.confirm(appointmentID: booked.id)
    let bookedHistory = try store.bookingHistory(appointmentID: booked.id)

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_standing_end_outbox BEFORE INSERT ON standing_slot_end_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.endStandingSlot(from: selected) }
    #expect(try peer.projectedStandingVisits(on: cutoff.start) == [selected])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_standing_end_outbox") }

    let concurrentBooking = try peer.bookStandingVisit(slotID: slot.id, on: cutoff.start)
    let ended = try store.endStandingSlot(from: selected)
    #expect(ended.endsBefore == cutoff.civilDate)
    #expect(try peer.endStandingSlot(from: selected) == ended)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM standing_slot_end_outbox") } == 1)
    #expect(try peer.bookStandingVisits([selected]) == [concurrentBooking])
    #expect(try peer.bookStandingVisit(slotID: slot.id, on: later.start) == booked)
    #expect(throws: ScheduleError.standingVisitUnavailable) { try peer.bookStandingVisits([stale]) }
    #expect(throws: BookingError.appointmentChanged) { try peer.endStandingSlot(from: stale) }

    let reopened = try practice.open()
    #expect(try reopened.projectedStandingVisits(on: before.start).map(\.slot.id) == [slot.id])
    #expect(try reopened.projectedStandingVisits(on: skipped.start).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: last.start).isEmpty)
    #expect(try reopened.previewStandingBookings(firstDate: last.start, lastDate: last.start).isEmpty)
    #expect(try reopened.appointments() == [concurrentBooking, booked])
    #expect(try reopened.bookingHistory(appointmentID: booked.id) == bookedHistory)
    #expect(try reopened.bookingStates().first { $0.id == booked.id }?.phase == .confirmed)

    // A booking committed offline before the end can still arrive afterward.
    let incoming = BookingOperation(appointmentID: stale.id, clientID: client.id, kind: .create, time: last,
                                    standingSlotID: slot.id, occurrenceDate: last.civilDate,
                                    recordedAt: before.start, group: slot.group?.roster)
    try reopened.replayBookingOperations([incoming])
    #expect(try reopened.appointments().map(\.id) == [concurrentBooking.id, booked.id, stale.id])
}

@Test(arguments: [false, true]) func groupDefaultsFollowTheFoundingClientAndSoloDefaultsReturn(karenHasDefaults: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let day = "2026-11-26"
    let originals = SessionPricing.Plan(name: "Originals", prices: [.init(duration: 90, people: 1, cents: 9_000)])
    let grandfathered = SessionPricing.Plan(name: "Grandfathered")
    try practice.setPricing(in: store, plans: [grandfathered, originals])
    let jack = try store.addClient(name: "Jack Example")
    let jackProfile = try store.clientProfile(id: jack.id)
    #expect(jackProfile.details.soloPricingPlanID == grandfathered.id)
    #expect(jackProfile.details.soloSessionLength == nil)
    let jackDetails = ClientDetails(soloPricingPlanID: originals.id, soloSessionLength: 90)
    let savedJack = try store.updateClientProfile(clientID: jack.id, expectedRevisionID: jackProfile.revisionID,
                                                  name: jack.name, details: jackDetails)
    let karenDetails = ClientDetails(soloPricingPlanID: grandfathered.id, soloSessionLength: karenHasDefaults ? 60 : nil)
    let karen = try store.addClientProfile(name: "Karen Example", details: karenHasDefaults ? karenDetails : ClientDetails()).client

    let soloOffer = try store.groupPurchaseOffer(for: jack.id)
    #expect(soloOffer.plan == originals)
    #expect(soloOffer.defaultDuration == 90)
    let package = GroupPackage(duration: 90, people: 1)
    let purchase = try #require(soloOffer.quote(package, sessions: 2, date: day))
    try store.recordGroupPurchase(purchase, for: jack.id)
    let booking = try store.book(clientID: jack.id, at: practice.time(day, duration: 90))

    let founder = karenHasDefaults ? karen : jack
    let joiner = karenHasDefaults ? jack : karen
    let founderOffer = try store.groupPurchaseOffer(for: founder.id)
    let defaults = try GroupDefaults(planID: #require(founderOffer.plan?.id), duration: #require(founderOffer.defaultDuration))
    #expect(defaults == (karenHasDefaults ? GroupDefaults(planID: grandfathered.id, duration: 60)
        : GroupDefaults(planID: originals.id, duration: 90)))
    let group = try store.createClientGroup(memberIDs: [founder.id, joiner.id], defaults: defaults)

    let reopened = try practice.open()
    for member in [founder, joiner] {
        let offer = try reopened.groupPurchaseOffer(for: member.id)
        #expect(offer.group == group)
        #expect(offer.plan?.id == defaults.planID)
        #expect(offer.defaultDuration == defaults.duration)
    }
    let revisedDefaults = GroupDefaults(planID: originals.id, duration: 60)
    let revisedGroup = try reopened.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                                        defaults: revisedDefaults)
    let current = try reopened.updateGroupDefaults(groupID: group.id, expectedRevisionID: revisedGroup.revisionID,
                                                    defaults: revisedDefaults, removing: joiner.id)

    let final = try practice.open()
    let restored = try final.groupPurchaseOffer(for: joiner.id)
    #expect(restored.group == nil)
    #expect(restored.plan == (karenHasDefaults ? originals : grandfathered))
    #expect(restored.defaultDuration == (karenHasDefaults ? 90 : 60))
    #expect(try final.groupPurchaseOffer(for: founder.id).group == current)
    #expect(try final.clientProfile(id: jack.id) == savedJack)
    #expect(try final.clientProfile(id: karen.id).details == karenDetails)
    #expect(try final.appointments() == [booking])
    #expect(try final.soloPackages(clientID: jack.id).history.map(\.purchase) == [purchase])
}

@Test func groupQuotesFollowTheOwnersPlanAndKeepTheRecordedPayer() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let standard = SessionPricing.Plan(name: "Standard", prices: [.init(duration: 60, people: 3, cents: 12_000)])
    let alternate = SessionPricing.Plan(name: "Alternate", prices: [.init(duration: 60, people: 3, cents: 9_000)])
    try practice.setPricing(in: store, capacity: 3, plans: [alternate, standard])
    let first = try store.addClientProfile(name: "Jamie Example", details: ClientDetails(soloPricingPlanID: standard.id))
    let second = try store.addClientProfile(name: "Robin Example", details: ClientDetails(soloPricingPlanID: alternate.id))
    let group = try store.createClientGroup(memberIDs: [first.client.id, second.client.id],
                                            defaults: GroupDefaults(planID: alternate.id, duration: 60))
    let time = try practice.time("2026-11-25", duration: 60)
    let appointment = try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
    let session = try store.groupAttendanceSession(for: appointment)
    let preview = try store.previewGroupAttendance([first.client.id, second.client.id], guestCount: 1, in: session)
    _ = try store.saveGroupAttendance(preview, in: session)

    func payment() throws -> VisitPaymentLine {
        try #require(try store.reviewVisitPayment(for: appointment).first)
    }
    let initial = try payment()
    #expect(initial.account == .personal(first.client.id))
    #expect(initial.pricingPlanID == standard.id)
    let initialDropIn = try #require(initial.dropInPayment)
    let quote = try #require(initialDropIn.offer.quote(initialDropIn.required, sessions: 1, date: time.civilDate))
    #expect(quote.charge == 12_000)

    var details = first.details
    details.soloPricingPlanID = alternate.id
    let revised = try store.updateClientProfile(clientID: first.client.id, expectedRevisionID: first.revisionID,
                                                name: first.client.name, details: details)
    #expect(try payment().pricingPlanID == alternate.id)
    #expect(throws: VisitDropInPaymentError.reviewChanged) {
        try store.saveDropInPayment(.purchase(quote), from: initialDropIn, id: UUID())
    }
    _ = try store.updateClientProfile(clientID: first.client.id, expectedRevisionID: revised.revisionID,
                                       name: first.client.name, details: first.details)
    let transferred = try store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID, to: second.client.id)
    #expect(transferred.ownerID == second.client.id)
    let current = try payment()
    #expect(current.account == .personal(first.client.id))
    #expect(current.pricingPlanID == alternate.id)
    let currentDropIn = try #require(current.dropInPayment)
    #expect(currentDropIn.offer.quote(currentDropIn.required, sessions: 1, date: time.civilDate)?.charge == 9_000)
    #expect(try store.soloPackages(clientID: first.client.id).history.isEmpty)
}

@Test func groupSharesDefaultsAndBooksOnlyTheSelectedStandingVisit() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let alternatePlan = SessionPricing.Plan(name: "Old Example")
    try practice.setPricing(in: store, plans: [practice.plan, alternatePlan])
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let existing = try store.book(clientID: karen.id, at: practice.time("2026-11-30", minute: 600))
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let first = try practice.time("2026-11-30", duration: 90)
    let next = try practice.time("2026-12-07", duration: 90)

    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    #expect(try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first) == slot)
    #expect(try store.standingSlots(for: jack.id) == [slot])
    #expect(try store.standingSlots(for: karen.id) == [slot])
    let proposals = try store.projectedStandingVisits(on: [first.start, next.start])
    let visit = try #require(proposals.first?.first)
    let nextVisit = try #require(proposals.last?.first)
    #expect(visit.slot.group?.id == group.id)
    #expect(try store.appointments() == [existing])

    let booked = try #require(try store.bookStandingVisits([visit]).first)
    #expect(booked.id == visit.id)
    #expect(booked.group == group.roster)
    #expect(booked.displayName == "Jack Example & Karen Example")
    #expect(try store.bookStandingVisits([visit]) == [booked])
    try store.setBookingConfirmation(true, for: booked)
    #expect(try store.bookingHistory(appointmentID: booked.id).map(\.group) == [group.roster, group.roster])
    let defaults = GroupDefaults(planID: alternatePlan.id, duration: 60)
    let saved = try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID, defaults: defaults)

    let reopened = try practice.open(asOf: "2026-12-01")
    #expect(try reopened.clientGroups() == [saved])
    #expect(try reopened.standingSlots(for: jack.id).first?.group?.defaults == defaults)
    #expect(try reopened.standingSlots(for: karen.id).first?.group?.defaults == defaults)
    #expect(try reopened.appointments(for: karen.id) == [existing, booked])
    #expect(try reopened.appointments(for: jack.id) == [booked])
    #expect(try reopened.bookingStates().first { $0.id == booked.id }?.phase == .confirmed)
    #expect(try reopened.projectedStandingVisits(on: first.start).isEmpty)
    let followingVisit = try #require(try reopened.projectedStandingVisits(on: next.start).first)
    #expect(followingVisit.id == nextVisit.id)
    #expect(followingVisit.time == next)
    #expect(try reopened.eligibleForReconciliation(on: first.civilDate) == [existing.id])
    #expect(throws: AttendanceError.appointmentNotEligible) {
        try reopened.recordAttendance(AttendanceInput(.attended), appointmentID: booked.id)
    }
    #expect(try reopened.sessionBalance(for: jack.id).usedQuarterUnits == 0)
    #expect(try reopened.sessionBalance(for: karen.id).usedQuarterUnits == 0)
    #expect(try practice.groupOutboxCount() == 3)
}

@Test func groupCreationRechecksMembershipCapacityAndTheOutboxOnSave() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    try practice.setPricing(in: store, capacity: 2)
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let third = try store.addClient(name: "Sam Example")
    let other = try store.addClient(name: "Pat Example")
    let time = try practice.time("2026-11-30")
    #expect(throws: ClientGroupError.capacityExceeded) {
        try store.createClientGroup(memberIDs: [first.id, second.id, third.id], defaults: practice.defaults)
    }
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_outbox BEFORE INSERT ON client_group_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    }
    #expect(try peer.clientGroups().isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_outbox") }

    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let overlapping = try peer.createClientGroup(memberIDs: [other.id, second.id], defaults: practice.defaults)
    #expect(overlapping.ownerID == other.id)
    #expect(try peer.clientGroups().filter { $0.members.contains(second) }.count == 2)
    let revised = GroupDefaults(planID: practice.plan.id, duration: 60)
    let newer = try peer.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID, defaults: revised)
    #expect(throws: ClientGroupError.groupChanged) {
        try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID, defaults: practice.defaults)
    }
    #expect(throws: ClientGroupError.groupChanged) {
        try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    }
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_slot_outbox BEFORE INSERT ON client_group_outbox WHEN NEW.standing_id IS NOT NULL
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: newer.revisionID, startingAt: time)
    }
    #expect(try peer.standingSlots(for: second.id).isEmpty)
    #expect(try practice.groupOutboxCount() == 3)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_slot_outbox") }
    let saved = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: newer.revisionID, startingAt: time)
    #expect(try peer.standingSlots(for: second.id) == [saved])
}

@Test func groupMembersCanKeepAndAddPersonalRepeats() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    try practice.setPricing(in: store)
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let personalTime = try practice.time("2026-11-30", minute: 600)
    let groupTime = try practice.time("2026-11-30", minute: 720)
    let personal = try store.addStandingSlot(clientID: jack.id, startingAt: personalTime)
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let shared = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: groupTime)
    let karenPersonal = try store.addStandingSlot(clientID: karen.id, startingAt: try practice.time("2026-12-01"))

    let reopened = try practice.open()
    #expect(Set(try reopened.standingSlots(for: jack.id).map(\.id)) == [personal.id, shared.id])
    #expect(Set(try reopened.standingSlots(for: karen.id).map(\.id)) == [karenPersonal.id, shared.id])
    let personalBooking = try reopened.bookStandingVisit(slotID: personal.id, on: personalTime.start)
    let groupBooking = try reopened.bookStandingVisit(slotID: shared.id, on: groupTime.start)
    #expect(personalBooking.group == nil)
    #expect(personalBooking.participantIDs == [jack.id])
    #expect(groupBooking.group?.id == group.id)
    #expect(groupBooking.participantIDs == [jack.id, karen.id])
}

@Test func reversingAGroupEditRestoresMemberOrderAndRejectsAStaleRevision() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    try practice.setPricing(in: store)
    let first = try store.addClient(name: "Jack Example")
    let second = try store.addClient(name: "Karen Example")
    let third = try store.addClient(name: "Jamie Example")
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let transferred = try store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID, to: second.id)
    var captured: GroupEditReceipt?
    let saved = try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: transferred.revisionID,
                                              defaults: group.defaults, adding: [third.id], removing: first.id) {
        captured = $0
    }
    let edit = try #require(captured)
    #expect(saved.members == [second, third])

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_undo_outbox BEFORE INSERT ON client_group_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) { try store.restoreGroupEdit(edit.before, ifCurrent: edit.after) }
    #expect(try peer.clientGroups() == [saved])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_undo_outbox") }

    let undone = try store.restoreGroupEdit(edit.before, ifCurrent: edit.after)
    #expect(undone.group.members == [first, second])
    #expect(undone.group.revisionID != group.revisionID)
    #expect(throws: ClientGroupError.groupChanged) { try peer.restoreGroupEdit(edit.before, ifCurrent: edit.after) }
    let redone = try peer.restoreGroupEdit(edit.after, ifCurrent: undone.revision)
    #expect(redone.group.members == saved.members)
    #expect(try practice.open().clientGroups() == [redone.group])
}

@Test func groupVisitRechecksTheOtherMembersAbsenceAndBookingConflicts() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    try practice.setPricing(in: store, capacity: 2)
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let other = try store.addClient(name: "Pat Example")
    let time = try practice.time("2026-11-30")
    let existing = try store.book(clientID: other.id, at: time)
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let visit = try #require(slot.visit(on: time.start))
    #expect(throws: ScheduleError.overlap(client: other.name)) {
        try store.bookStandingVisits([visit])
    }
    try peer.cancel(appointmentID: existing.id, reason: "Cancelled")
    let absence = try peer.saveClientAbsence(clientID: second.id, firstDate: time.civilDate, lastDate: time.civilDate)
    #expect(try store.projectedStandingVisits(on: time.start).isEmpty)
    #expect(throws: ScheduleError.standingVisitUnavailable) {
        try store.bookStandingVisits([visit])
    }
    #expect(try store.bookingHistory(appointmentID: visit.id).isEmpty)
    try peer.withdrawClientAbsence(id: absence.id)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_booking_outbox BEFORE INSERT ON appointment_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.bookStandingVisits([visit])
    }
    #expect(try peer.bookingHistory(appointmentID: visit.id).isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_booking_outbox") }
    let booked = try #require(try store.bookStandingVisits([visit]).first)
    #expect(throws: ScheduleError.overlap(client: group.roster.name)) {
        try peer.book(clientID: other.id, at: time)
    }
    try peer.setBookingConfirmation(true, for: booked)
    let reopened = try practice.open()
    #expect(try reopened.appointments() == [booked])
}

@Test func datedGroupBookingUsesTheReviewedRosterAndSavesOnce() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    try practice.setPricing(in: store, capacity: 3)
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let third = try store.addClient(name: "Pat Example")
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let time = try practice.time("2026-11-30")
    let id = UUID()
    let personal = try store.book(clientID: second.id, at: practice.time(time.civilDate, minute: 840))
    #expect(personal.group == nil)

    let absence = try peer.saveClientAbsence(clientID: second.id, firstDate: time.civilDate, lastDate: time.civilDate)
    #expect(throws: ScheduleError.outsideClientAvailability) {
        try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time, id: id)
    }
    #expect(try peer.bookingHistory(appointmentID: id).isEmpty)
    try peer.withdrawClientAbsence(id: absence.id)

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_dated_group_outbox BEFORE INSERT ON appointment_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time, id: id)
    }
    #expect(try peer.bookingHistory(appointmentID: id).isEmpty)
    #expect(try peer.appointments() == [personal])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_dated_group_outbox") }

    let updated = try peer.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                               defaults: group.defaults, adding: [third.id])
    #expect(throws: ClientGroupError.groupChanged) {
        try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time, id: id)
    }
    let booked = try store.book(groupID: group.id, expectedRevisionID: updated.revisionID, at: time, id: id)
    #expect(booked.group == updated.roster)
    #expect(try peer.standingSlots().isEmpty)
    #expect(throws: ScheduleError.overlap(client: updated.roster.name)) {
        try peer.book(clientID: second.id, at: time)
    }

    _ = try peer.updateGroupDefaults(groupID: group.id, expectedRevisionID: updated.revisionID,
                                     defaults: group.defaults, removing: third.id)
    let reopened = try practice.open()
    #expect(try reopened.book(groupID: group.id, expectedRevisionID: updated.revisionID, at: time, id: id) == booked)
    #expect(try reopened.appointments(for: third.id) == [booked])
    let history = try reopened.bookingHistory(appointmentID: id)
    #expect(history.count == 1)
    #expect(history.first?.group == updated.roster)
    #expect(history.first?.standingSlotID == nil)
    #expect(try db.read {
        try Int.fetchOne($0, sql: """
            SELECT COUNT(*) FROM appointment_outbox JOIN appointment_op ON op_id = appointment_op.id
            WHERE appointment_id = ?
            """, arguments: [id])
    } == 1)
}

@Test func groupPackagesUseSharedOwnershipAndKeepTheirTaxInclusiveTerms() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let pricedPlan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 9_500),
        .init(duration: 60, people: 1, cents: 6_000),
        .init(duration: 60, people: 2, cents: 0),
    ])
    let discounts: [SessionPricing.DiscountBand] = [
        .init(maximumSessions: 9, basisPoints: 0),
        .init(maximumSessions: 19, basisPoints: 1_000),
        .init(maximumSessions: 29, basisPoints: 1_200),
        .init(maximumSessions: nil, basisPoints: 1_500),
    ]
    let initialPricing = SessionPricing(durations: [60, 90], maximumPeople: 4, plans: [pricedPlan],
                                        discounts: discounts, taxBasisPoints: 1_200)
    let pricingID = try store.saveSessionPricing(initialPricing, expectedRevisionID: nil)
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let offer = try store.groupPurchaseOffer(for: jack.id)
    #expect(try store.groupPurchaseOffer(for: karen.id) == offer)
    let date = "2026-11-26"
    let doubles = GroupPackage(duration: 90, people: 2)
    let singles = GroupPackage(duration: 60, people: 1)
    let doublesQuote = try #require(offer.quote(doubles, sessions: 30, date: date))
    let singlesQuote = try #require(offer.quote(singles, sessions: 10, date: date))
    #expect(offer.quote(doubles, sessions: 29, date: date)?.discountBasisPoints == 1_200)
    #expect(doublesQuote.discountBasisPoints == 1_500)
    #expect(doublesQuote.subtotal == 285_000)
    #expect(doublesQuote.discount == 42_750)
    #expect(doublesQuote.charge == 242_250)
    #expect(doublesQuote.includedTax == 25_955)
    #expect(doublesQuote.beforeTax == 216_295)
    #expect(singlesQuote.charge == 54_000)
    #expect(offer.quote(.init(duration: 90, people: 1), sessions: 1, date: date) == nil)
    #expect(offer.quote(.init(duration: 60, people: 2), sessions: 1, date: date)?.charge == 0)
    #expect(try store.groupPurchaseHistory(groupID: group.id).isEmpty)

    let doublesID = UUID()
    let singlesID = UUID()
    #expect(try store.recordGroupPurchase(doublesQuote, for: jack.id, id: doublesID) == .recorded)
    #expect(try store.recordGroupPurchase(singlesQuote, for: karen.id, id: singlesID) == .recorded)
    let changedPlan = SessionPricing.Plan(id: pricedPlan.id, name: "Renamed Example")
    try store.saveSessionPricing(SessionPricing(durations: [60, 90], maximumPeople: 4, plans: [changedPlan]),
                                 expectedRevisionID: pricingID)

    let reopened = try practice.open()
    #expect(try reopened.recordGroupPurchase(doublesQuote, for: jack.id, id: doublesID) == .recorded)
    let history = try reopened.groupPurchaseHistory(groupID: group.id)
    #expect(Set(history.map(\.id)) == [doublesID, singlesID])
    #expect(history.first { $0.id == doublesID }?.purchase == doublesQuote)
    #expect(history.first { $0.id == singlesID }?.purchase == singlesQuote)
    #expect(try reopened.dailyValue(on: date).paymentsCollected == 296_250)
    #expect(try reopened.sessionBalance(for: jack.id).purchased == 0)
    #expect(try reopened.sessionBalance(for: karen.id).purchased == 0)
}

@Test func soloPackagesPreserveEarlierPurchasesAndUseTheSameTaxAndQuoteRules() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let solo = try store.addClient(name: "Jamie Example")
    let other = try store.addClient(name: "Robin Example")
    let first = try store.book(clientID: solo.id, at: practice.time("2026-11-24"))
    let second = try store.book(clientID: solo.id, at: practice.time("2026-11-25"))
    let oldPurchase = SessionPurchase(date: "2026-11-24", sessions: 4, amount: 25_000)
    let oldID = try store.recordPurchase(oldPurchase, clientID: solo.id)
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: first.id)
    _ = try store.refundPurchase(oldID, on: "2026-11-25", sessions: 1, amount: 6_000)
    let originalLog = try store.sessionLog(for: solo.id)
    let originalBalance = try store.sessionBalance(for: solo.id)
    #expect(originalBalance.remainingQuarterUnits == 8)

    let duration = 60
    let package = GroupPackage(duration: duration, people: 1)
    let plan = SessionPricing.Plan(name: "Solo Example", prices: [.init(duration: duration, people: 1, cents: 12_500)])
    let alternate = SessionPricing.Plan(name: "Alternative Example", prices: [.init(duration: duration, people: 1, cents: 20_000)])
    let discounts = [SessionPricing.DiscountBand(maximumSessions: nil, basisPoints: 2_000)]
    let included = SessionPricing(durations: [duration], maximumPeople: 2, plans: [plan, alternate],
                                  discounts: discounts, taxBasisPoints: 1_200)
    let excluded = SessionPricing(durations: [duration], maximumPeople: 2, plans: [plan, alternate],
                                  discounts: discounts, taxBasisPoints: 1_200, taxIncludedInPrice: false)
    let pricingID = try store.saveSessionPricing(included, expectedRevisionID: nil)
    let date = "2026-11-26"
    let offer = try store.groupPurchaseOffer(for: solo.id)
    #expect(offer.defaultPeople == 1)
    #expect(offer.defaultDuration == duration)
    #expect(offer.quote(package, sessions: 1, date: date, planID: alternate.id)?.charge == 16_000)
    let inclusive = try #require(offer.quote(package, sessions: 1, date: date))
    #expect(inclusive.beforeTax == 8_929)
    #expect(inclusive.includedTax == 1_071)
    #expect(inclusive.charge == 10_000)
    let inclusiveID = UUID()
    try store.recordGroupPurchase(inclusive, for: solo.id, id: inclusiveID)
    let peer = try practice.open()
    try peer.saveSessionPricing(excluded, expectedRevisionID: pricingID)

    let exclusiveID = UUID()
    guard case .review(let updated) = try store.recordGroupPurchase(inclusive, for: solo.id, id: exclusiveID) else {
        Issue.record("Changing the tax mode did not require review.")
        return
    }
    #expect(try store.soloPackages(clientID: solo.id).history.map(\.id) == [inclusiveID])
    let exclusive = try #require(updated.quote(package, sessions: 1, date: date))
    #expect(exclusive.beforeTax == 10_000)
    #expect(exclusive.includedTax == 1_200)
    #expect(exclusive.charge == 11_200)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_solo_purchase_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.recordGroupPurchase(exclusive, for: solo.id, id: exclusiveID)
    }
    #expect(try peer.soloPackages(clientID: solo.id).history.map(\.id) == [inclusiveID])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_solo_purchase_outbox") }
    #expect(try store.recordGroupPurchase(exclusive, for: solo.id, id: exclusiveID) == .recorded)

    let reopened = try practice.open()
    #expect(try reopened.sessionPricing().settings == excluded)
    #expect(try reopened.recordGroupPurchase(exclusive, for: solo.id, id: exclusiveID) == .recorded)
    #expect(try reopened.soloPackages(clientID: other.id).history.isEmpty)
    #expect(try reopened.groupPackages(groupID: solo.id).history.isEmpty)
    #expect(try reopened.soloPackages(clientID: solo.id).balances == [package: 2])
    #expect(try reopened.dailyValue(on: date).paymentsCollected == 21_200)

    try reopened.recordAttendance(AttendanceInput(.attended), appointmentID: second.id)
    let review = try reopened.attendanceReview(appointmentID: second.id)
    #expect(review.decision?.packagePayment?.purchaseID != nil)
    #expect(try reopened.soloPackages(clientID: solo.id).balances == [package: 1])
    #expect(try reopened.sessionBalance(for: solo.id) == originalBalance)
    let log = try reopened.sessionLog(for: solo.id)
    #expect(originalLog.allSatisfy(log.contains))
    #expect(log.contains { $0.id == .transaction(inclusiveID) && $0.activity == .packagePurchase(inclusive) })
    #expect(log.contains { $0.id == .transaction(exclusiveID) && $0.activity == .packagePurchase(exclusive) })
    try reopened.correctAttendance(appointmentID: second.id, expectedHeads: review.headIDs,
                                   replacement: nil, note: "Cleared attendance")
    #expect(try practice.open().soloPackages(clientID: solo.id).balances == [package: 2])
    #expect(try reopened.sessionBalance(for: solo.id) == originalBalance)
}

@Test func changingCurrencyReviewsTheQuoteAndPreservesPurchaseCurrencies() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let solo = try store.addClient(name: "Jamie Example")
    let yen = try #require(BillingCurrency(code: "JPY"))
    let dinar = try #require(BillingCurrency(code: "BHD"))
    #expect(yen.fractionDigits == 0)
    #expect(dinar.fractionDigits == 3)
    let package = GroupPackage(duration: 60, people: 1)
    let id = UUID()
    let date = "2026-11-26"
    func pricing(in currency: BillingCurrency) -> SessionPricing {
        let plan = SessionPricing.Plan(id: id, name: "Example", prices: [
            .init(duration: package.duration, people: package.people, cents: 80 * currency.unitsPerWhole)
        ])
        return SessionPricing(durations: [package.duration], plans: [plan], taxBasisPoints: 1_200, currency: currency)
    }
    let revision = try store.saveSessionPricing(pricing(in: .canadianDollar), expectedRevisionID: nil)
    let cadOffer = try store.groupPurchaseOffer(for: solo.id)
    let cadQuote = try #require(cadOffer.quote(package, sessions: 1, date: date))
    let paid = UUID()
    try store.recordGroupPurchase(cadQuote, for: solo.id, id: paid)

    let peer = try practice.open()
    try peer.saveSessionPricing(pricing(in: yen), expectedRevisionID: revision)
    #expect(try store.recordGroupPurchase(cadQuote, for: solo.id, id: paid) == .recorded)
    let pending = UUID()
    guard case .review(let yenOffer) = try store.recordGroupPurchase(cadQuote, for: solo.id, id: pending) else {
        Issue.record("A currency change must require review.")
        return
    }
    let yenQuote = try #require(yenOffer.quote(package, sessions: 1, date: date))
    #expect(yenQuote.charge == 80)
    #expect(yenQuote.includedTax == 9)
    #expect(try store.recordGroupPurchase(yenQuote, for: solo.id, id: pending) == .recorded)
    let reopened = try practice.open()
    #expect(try reopened.sessionPricing().settings.currency == yen)
    let purchases = try reopened.soloPackages(clientID: solo.id).history
    #expect(purchases.first { $0.id == paid }?.purchase == cadQuote)
    #expect(purchases.first { $0.id == pending }?.purchase == yenQuote)
    #expect(try reopened.dailyValue(on: date).paymentsByCurrency == [.canadianDollar: 8_000, yen: 80])
}

@Test func remainingGroupSessionsMatchTheVisitLengthAndCoverTheRoster() {
    let balances: [GroupPackage: Int] = [
        .init(duration: 60, people: 1): 10,
        .init(duration: 60, people: 2): 4,
        .init(duration: 60, people: 3): 2,
        .init(duration: 45, people: 2): 7,
    ]
    #expect(GroupPackage.remainingSessions(duration: 60, headcount: 2, balances: balances) == 6)
    #expect(GroupPackage.remainingSessions(duration: 60, headcount: 3, balances: balances) == 2)
    #expect(GroupPackage.remainingSessions(duration: 45, headcount: 2, balances: balances) == 7)
    #expect(GroupPackage.remainingSessions(duration: 75, headcount: 2, balances: balances) == 0)
}

@Test func weeklyDurationPrefersTheNearestPrepaidLengthThatCoversTheRoster() {
    let short = GroupPackage(duration: 45, people: 2)
    let long = GroupPackage(duration: 75, people: 3)
    let tooFewPeople = GroupPackage(duration: 60, people: 1)
    let preferred = GroupPackage(duration: 60, people: 2)
    var balances = [short: 1, long: 1, tooFewPeople: 5, preferred: 0]
    #expect(GroupPackage.preferredWeeklyDuration(defaultMinutes: 60, headcount: 2, balances: balances) == 45)
    #expect(GroupPackage.preferredWeeklyDuration(defaultMinutes: 60, headcount: 3, balances: balances) == 75)
    #expect(GroupPackage.preferredWeeklyDuration(defaultMinutes: 60, headcount: 4, balances: balances) == 60)
    balances[preferred] = 1
    #expect(GroupPackage.preferredWeeklyDuration(defaultMinutes: 60, headcount: 2, balances: balances) == 60)
}

@Test func soloAttendanceUsesEarlierCreditAndCanApplyALaterPurchase() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let solo = try store.addClient(name: "Jamie Example")
    let first = try store.book(clientID: solo.id, at: practice.time("2026-11-24"))
    let second = try store.book(clientID: solo.id, at: practice.time("2026-11-25"))
    try store.recordPurchase(SessionPurchase(date: "2026-11-24", sessions: 1, amount: 7_500), clientID: solo.id)
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 7_500)])
    try practice.setPricing(in: store, plans: [plan])
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: first.id)
    #expect(try store.sessionBalance(for: solo.id).remainingQuarterUnits == 0)
    let actual = try practice.time("2026-11-25", minute: 915)
    try store.recordAttendance(AttendanceInput(.attended, actual: actual), appointmentID: second.id)
    let unpaid = try store.attendanceReview(appointmentID: second.id)
    #expect(unpaid.decision?.packagePayment == .needsPayment)

    let package = GroupPackage(duration: 60, people: 1)
    let guest = try store.addClient(name: "Robin Example")
    let group = try store.createClientGroup(memberIDs: [solo.id, guest.id],
                                            defaults: GroupDefaults(planID: plan.id, duration: 60))
    let line = try #require(try store.reviewVisitPayment(for: second).first)
    #expect(line.account == .personal(solo.id))
    #expect(line.required == package)
    #expect(line.status == .needsPayment && line.settlement == nil)
    let offer = try store.packagePurchaseOffer(for: line.account)
    let quote = try #require(offer.quote(package, sessions: 1, date: "2026-11-26"))
    let purchaseID = UUID()
    try store.recordPackagePurchase(quote, for: line.account, id: purchaseID)
    #expect(try store.attendanceReview(appointmentID: second.id) == unpaid)
    let available = try #require(try store.reviewVisitPayment(for: second).first)
    #expect(available.available == package)
    guard case .solo(let preview) = available.settlement else {
        Issue.record("Expected an explicit payment for the saved solo attendance.")
        return
    }
    let requestID = UUID()
    for connection in [store, try practice.open()] {
        try connection.correctAttendance(appointmentID: preview.appointmentID, expectedHeads: preview.outcomeHeads,
                                         replacement: preview.replacement, note: "Applied prepaid session",
                                         expectedBookingHeads: preview.bookingHeads, expectedImpact: preview.impact, id: requestID)
    }
    #expect(try store.soloPackages(clientID: solo.id).balances == [package: 0])
    #expect(try store.groupPackages(groupID: group.id).balances.isEmpty)
    #expect(try store.sessionBalance(for: solo.id).remainingQuarterUnits == 0)
    #expect(try store.attendanceReview(appointmentID: second.id).decision?.packagePayment == .prepaid(purchaseID))
    #expect(try store.attendanceReview(appointmentID: second.id).decision?.actual == actual)
    #expect(try store.sessionLog(for: solo.id).filter { $0.id == .visit(second.id) }.count == 1)
}

@Test func competingSoloVisitsCannotSilentlySpendTheSamePackageSession() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let solo = try store.addClient(name: "Jamie Example")
    let first = try store.book(clientID: solo.id, at: practice.time("2026-11-23"))
    let second = try store.book(clientID: solo.id, at: practice.time("2026-11-24"))
    let third = try store.book(clientID: solo.id, at: practice.time("2026-11-25"))
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 7_500)])
    try practice.setPricing(in: store, plans: [plan])
    let package = GroupPackage(duration: 60, people: 1)
    let quote = try #require(try store.groupPurchaseOffer(for: solo.id).quote(package, sessions: 1, date: "2026-11-26"))
    let purchaseID = UUID()
    try store.recordGroupPurchase(quote, for: solo.id, id: purchaseID)

    let attended = AttendanceInput(.attended)
    try store.reconcileAttendance([first.id: attended, second.id: attended])
    let firstTwo = [first.id, second.id]
    let reviews = try store.attendanceReviews()
    let coveredID = try #require(firstTwo.first { reviews[$0]?.decision?.packagePayment == .prepaid(purchaseID) })
    let unpaidID = try #require(firstTwo.first { $0 != coveredID })
    #expect(reviews[unpaidID]?.decision?.packagePayment == .needsPayment)
    #expect(try store.soloPackages(clientID: solo.id).balances == [package: 0])

    let competing = AttendanceDecision(input: attended, scheduled: third.time, regularValue: 0, guestValue: 0,
                                       guestUsage: .none, policyRevision: nil, packagePayment: .prepaid(purchaseID))
    let operation = OutcomeOperation(appointmentID: third.id, decision: competing)
    let entry = LedgerEntry(clientID: solo.id, recordedAt: try practice.time("2026-11-26").start, fact: .outcome(operation))
    try store.replayLedgerEntries([entry, entry])
    let reopened = try practice.open()
    #expect(try reopened.attendanceReview(appointmentID: coveredID).hasLedgerConflict)
    #expect(try reopened.attendanceReview(appointmentID: third.id).hasLedgerConflict)
    #expect(try reopened.soloPackages(clientID: solo.id).balances == [package: 0])
    try reopened.correctAttendance(appointmentID: third.id, expectedHeads: [entry.id], replacement: nil,
                                   note: "Cleared attendance")
    #expect(try !reopened.attendanceReview(appointmentID: coveredID).hasLedgerConflict)
    #expect(try reopened.attendanceReview(appointmentID: third.id).decision == nil)
    #expect(try reopened.soloPackages(clientID: solo.id).balances == [package: 0])
}

@Test func groupPurchaseRequotesStalePricingAndRollsBackAnInterruptedOutboxWrite() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    let oldPlan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 10_000),
    ])
    let dated = "2026-11-26"
    let oldPricing = SessionPricing(durations: [90], maximumPeople: 2, plans: [oldPlan])
    let pricingID = try store.saveSessionPricing(oldPricing, expectedRevisionID: nil)
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let package = GroupPackage(duration: 90, people: 2)
    let original = try #require(try store.groupPurchaseOffer(for: first.id).quote(package, sessions: 1, date: dated))
    let newerPlan = SessionPricing.Plan(id: oldPlan.id, name: oldPlan.name, prices: [
        .init(duration: 90, people: 2, cents: 8_100),
    ])
    try peer.saveSessionPricing(SessionPricing(durations: [90], maximumPeople: 2, plans: [newerPlan], taxBasisPoints: 1_200),
                                expectedRevisionID: pricingID)
    let id = UUID()
    let result = try store.recordGroupPurchase(original, for: first.id, id: id)
    guard case .review(let updated) = result else {
        Issue.record("The stale quote was recorded.")
        return
    }
    #expect(try peer.groupPurchaseHistory(groupID: group.id).isEmpty)
    let confirmed = try #require(updated.quote(package, sessions: 10, date: dated))
    #expect(confirmed.charge == 81_000)
    #expect(confirmed.includedTax == 8_679)
    #expect(confirmed.beforeTax == 72_321)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_purchase_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.recordGroupPurchase(confirmed, for: first.id, id: id)
    }
    #expect(try peer.groupPurchaseHistory(groupID: group.id).isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_purchase_outbox") }
    #expect(try store.recordGroupPurchase(confirmed, for: first.id, id: id) == .recorded)
    #expect(try peer.recordGroupPurchase(confirmed, for: second.id, id: id) == .recorded)
    let history = try peer.groupPurchaseHistory(groupID: group.id)
    #expect(history.map(\.id) == [id])
    #expect(history.map(\.purchase) == [confirmed])
    #expect(try db.read {
        try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_outbox WHERE op_id = ?", arguments: [id])
    } == 1)
}

@Test func addingMembersKeepsBookedRostersAndSharesTheScheduleAndPackages() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 9_500), .init(duration: 90, people: 3, cents: 12_000),
    ])
    try practice.setPricing(in: store, capacity: 3, plans: [plan])
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let third = try store.addClient(name: "Sam Example")
    let fourth = try store.addClient(name: "Pat Example")
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let bookedTime = try practice.time("2026-11-30", duration: 60)
    let nextTime = try practice.time("2026-12-07", duration: 60)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: bookedTime)
    let booked = try store.bookStandingVisit(slotID: slot.id, on: bookedTime.start)
    let stale = try #require(slot.visit(on: nextTime.start))
    let offer = try store.groupPurchaseOffer(for: first.id)
    let purchase = try #require(offer.quote(.init(duration: 90, people: 2), sessions: 10, date: "2026-11-26"))
    try store.recordGroupPurchase(purchase, for: first.id)

    let peer = try practice.open()
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_roster_outbox BEFORE INSERT ON client_group_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                      defaults: group.defaults, adding: [third.id])
    }
    #expect(try peer.clientGroups() == [group])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_roster_outbox") }
    let updated = try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                                defaults: group.defaults, adding: [third.id])
    #expect(try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                          defaults: group.defaults, adding: [third.id]) == updated)
    #expect(try practice.groupOutboxCount() == 3)
    #expect(throws: ClientGroupError.groupChanged) {
        try peer.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                     defaults: group.defaults, adding: [fourth.id])
    }
    #expect(throws: ClientGroupError.capacityExceeded) {
        try peer.updateGroupDefaults(groupID: group.id, expectedRevisionID: updated.revisionID,
                                     defaults: group.defaults, adding: [fourth.id])
    }

    let reopened = try practice.open()
    #expect(try reopened.appointments(for: third.id).isEmpty)
    #expect(try reopened.appointments(for: first.id) == [booked])
    #expect(try reopened.standingSlots(for: third.id).first?.group?.members == [first, second, third])
    #expect(throws: BookingError.appointmentChanged) { try reopened.bookStandingVisits([stale]) }
    let current = try #require(try reopened.projectedStandingVisits(on: nextTime.start).first)
    #expect(current.id == stale.id)
    #expect(current.time == stale.time)
    #expect(try reopened.bookStandingVisits([current]).first?.group == updated.roster)
    let updatedOffer = try reopened.groupPurchaseOffer(for: third.id)
    #expect(updatedOffer.group?.members.count == 3)
    #expect(updatedOffer.group?.defaults.duration == 90)
    #expect(try reopened.groupPurchaseHistory(groupID: updated.id).map(\.purchase) == [purchase])

    let root = try #require(try reopened.bookingHistory(appointmentID: booked.id).first)
    let historicalConfirmation = BookingOperation(appointmentID: booked.id, clientID: first.id, kind: .confirm,
                                                  time: booked.time, predecessors: [root.id], standingSlotID: slot.id,
                                                  occurrenceDate: bookedTime.civilDate, recordedAt: bookedTime.start,
                                                  group: booked.group)
    try reopened.replayBookingOperations([historicalConfirmation])
    #expect(try reopened.bookingStates().first { $0.id == booked.id }?.phase == .confirmed)
    #expect(try reopened.appointments(for: first.id).first?.group == group.roster)
}

@Test func removingFirstGroupMemberKeepsBookedRostersTheSeriesAndThePackages() throws {
    let practice = GroupPractice()
    let original = try practice.open(asOf: "2026-12-15")
    let doubles = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 9_500),
    ])
    try practice.setPricing(in: original, plans: [plan])
    let departing = try original.addClient(name: "Jamie Example")
    let remaining = try original.addClient(name: "Robin Example")
    let group = try original.createClientGroup(memberIDs: [departing.id, remaining.id], defaults: practice.defaults)
    let time = try practice.time("2026-11-30", duration: 90)
    let next = try practice.time("2026-12-07", duration: 90)
    let slot = try original.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let booked = try original.bookStandingVisit(slotID: slot.id, on: time.start)
    try original.setBookingConfirmation(true, for: booked)
    let oldProposal = try #require(original.projectedStandingVisits(on: next.start).first)
    let offer = try original.groupPurchaseOffer(for: departing.id)
    let purchase = try #require(offer.quote(doubles, sessions: 3, date: "2026-11-26"))
    try original.recordGroupPurchase(purchase, for: departing.id)

    let db = try DatabaseQueue(path: practice.database.path)
    // Reopen these records with the migration that first supports removal.
    try db.write { try $0.execute(sql: """
        DROP TABLE client_group_revision_member;
        DELETE FROM grdb_migrations WHERE identifier = 'client-group-revision-rosters';
        """) }
    let store = try practice.open(asOf: "2026-12-15")
    let peer = try practice.open(asOf: "2026-12-15")
    #expect(throws: ClientGroupError.transferGroupOwnershipFirst) {
        try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                      defaults: group.defaults, removing: departing.id)
    }
    let transferred = try store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID, to: remaining.id)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_removal_outbox BEFORE INSERT ON client_group_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    func remove() throws -> ClientGroup {
        try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: transferred.revisionID,
                                      defaults: group.defaults, removing: departing.id)
    }
    #expect(throws: DatabaseError.self) { try remove() }
    #expect(try peer.clientGroups() == [transferred])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_removal_outbox") }
    let saved = try remove()
    #expect(try remove() == saved)
    #expect(try practice.groupOutboxCount() == 4)
    #expect(throws: ClientGroupError.groupChanged) {
        try peer.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                     defaults: group.defaults, removing: remaining.id)
    }
    #expect(throws: ClientGroupError.keepGroupMember) {
        try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: saved.revisionID,
                                      defaults: group.defaults, removing: remaining.id)
    }

    let reopened = try practice.open(asOf: "2026-12-15")
    #expect(try reopened.clientGroups() == [saved])
    #expect(saved.members == [remaining])
    #expect(try reopened.appointments(for: departing.id) == [booked])
    #expect(try reopened.appointments(for: remaining.id) == [booked])
    #expect(try reopened.bookingStates().first { $0.id == booked.id }?.phase == .confirmed)
    #expect(try reopened.standingSlots(for: departing.id).isEmpty)
    #expect(try reopened.standingSlots(for: remaining.id).map(\.id) == [slot.id])
    #expect(try reopened.groupPurchaseOffer(for: remaining.id).group?.id == group.id)
    #expect(try reopened.groupPackages(groupID: group.id).balances == [doubles: 3])
    #expect(try reopened.groupPurchaseHistory(groupID: group.id).map(\.purchase) == [purchase])
    #expect(throws: BookingError.appointmentChanged) { try reopened.bookStandingVisits([oldProposal]) }
    let proposal = try #require(reopened.projectedStandingVisits(on: next.start).first)
    #expect(proposal.id == oldProposal.id)
    #expect(proposal.time == next)
    let single = try #require(reopened.bookStandingVisits([proposal]).first)
    #expect(single.group == saved.roster)

    try reopened.movePackageCredit(from: .group(group.id), to: remaining.id, package: doubles, sessions: 3, expectedBalance: 3)
    let historical = try reopened.groupAttendanceSession(for: booked)
    let both = try reopened.previewGroupAttendance([departing.id, remaining.id], in: historical)
    try reopened.saveGroupAttendance(both, in: historical)
    #expect(try reopened.sessionLog(for: departing.id).map(\.activity) == [.groupVisit(both.operation)])
    let solo = try reopened.groupAttendanceSession(for: single)
    let one = try reopened.previewGroupAttendance([remaining.id], in: solo)
    #expect(one.selectedPackage == doubles)
    try reopened.saveGroupAttendance(one, in: solo)
    #expect(try reopened.soloPackages(clientID: remaining.id).balances == [doubles: 1])
    #expect(try reopened.attendanceLog(for: remaining.id).map(\.activity) == [.groupVisit(one.operation), .groupVisit(both.operation)])
}

@Test func soloScheduleHandoverKeepsBookedMovedAndSkippedOccurrences() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    try practice.setPricing(in: store)
    let solo = try store.addClient(name: "Jamie Example")
    let partner = try store.addClient(name: "Robin Example")
    let members = [solo.id, partner.id]
    let today = try practice.time("2026-11-26")
    let confirmedDay = try practice.time("2026-12-03")
    let movedDay = try practice.time("2026-12-10")
    let movedTime = try practice.time("2026-12-10", minute: 1_020)
    let skippedDay = try practice.time("2026-12-17")
    let later = try practice.time("2026-12-24")
    let slot = try store.addStandingSlot(clientID: solo.id, startingAt: today)
    let confirmed = try store.bookStandingVisit(slotID: slot.id, on: confirmedDay.start)
    try store.setBookingConfirmation(true, for: confirmed)
    let moved = try store.moveStandingVisit(slotID: slot.id, on: movedDay.start, to: movedTime)
    let skipped = try #require(slot.visit(on: skippedDay.start))
    try store.cancelStandingVisit(slotID: slot.id, on: skippedDay.start, reason: "Skipped for testing")
    let previousProposal = try #require(slot.visit(on: later.start))

    let stale = try #require(try store.groupScheduleHandover(for: solo.id))
    let nextDay = try practice.time("2026-11-27", minute: 600)
    let secondSlot = try peer.addStandingSlot(clientID: solo.id, startingAt: nextDay)
    #expect(throws: ClientGroupError.scheduleHandoverChanged) {
        try store.createClientGroup(memberIDs: members, defaults: practice.defaults, handingOver: stale)
    }
    let handover = try #require(try store.groupScheduleHandover(for: solo.id))
    #expect(handover.effectiveDate == nextDay.civilDate)
    #expect(handover.slots == [slot, secondSlot])
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_schedule_handover BEFORE INSERT ON client_group_schedule_handover
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    func createGroup() throws -> ClientGroup {
        try store.createClientGroup(memberIDs: members, defaults: practice.defaults, handingOver: handover)
    }
    #expect(throws: DatabaseError.self) { try createGroup() }
    #expect(try peer.clientGroups().isEmpty)
    #expect(try peer.standingSlots(for: solo.id) == [slot, secondSlot])
    #expect(try practice.groupOutboxCount() == 0)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_schedule_handover") }
    let group = try createGroup()
    #expect(throws: ClientGroupError.scheduleHandoverChanged) { try createGroup() }
    #expect(try practice.groupOutboxCount() == 1)
    #expect(try db.read {
        try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM client_group_schedule_handover WHERE revision_id = ?",
                         arguments: [group.revisionID])
    } == 2)

    let reopened = try practice.open()
    #expect(try reopened.standingSlots(for: partner.id).map(\.id) == [slot.id, secondSlot.id])
    #expect(try reopened.standingSlots(for: solo.id).map(\.groupStartsOn) == [handover.effectiveDate, handover.effectiveDate])
    let todayProposal = try #require(slot.visit(on: today.start))
    #expect(try reopened.projectedStandingVisits(on: today.start) == [todayProposal])
    #expect(try reopened.projectedStandingVisits(on: nextDay.start).map { $0.slot.group?.id } == [group.id])
    #expect(try reopened.appointments(for: solo.id) == [confirmed, moved])
    #expect(try reopened.appointments(for: partner.id).isEmpty)
    #expect(try reopened.bookingStates().first { $0.id == confirmed.id }?.phase == .confirmed)
    #expect(try reopened.bookingStates().first { $0.id == skipped.id }?.phase == .cancelled)
    for day in [confirmedDay, movedDay, skippedDay] {
        #expect(try reopened.projectedStandingVisits(on: day.start).isEmpty)
    }
    #expect(throws: BookingError.appointmentChanged) { try reopened.bookStandingVisits([previousProposal]) }
    let proposals = try reopened.projectedStandingVisits(on: later.start)
    #expect(proposals.map(\.id) == [previousProposal.id])
    let next = try #require(proposals.first)
    #expect(next.time == later)
    #expect(next.slot.group?.roster == group.roster)
    let newBooking = try #require(reopened.bookStandingVisits([next]).first)
    #expect(newBooking.group == group.roster)

    let historical = BookingOperation(appointmentID: newBooking.id, clientID: solo.id, kind: .create, time: later,
                                      standingSlotID: slot.id, occurrenceDate: later.civilDate, recordedAt: today.start)
    try reopened.replayBookingOperations([historical])
    let conflict = try #require(reopened.bookingStates().first { $0.id == next.id })
    #expect(conflict.phase == .conflict)
    #expect(conflict.heldTimes == [later])
    try reopened.resolveBookingConflict(appointmentID: conflict.id, expectedHeads: conflict.headIDs,
                                        choosing: historical.id)
    #expect(try reopened.appointments().last?.id == historical.appointmentID)
    #expect(try reopened.appointments().last?.group == nil)
}

@Test func weekBookingRechecksHandedOverAndAlreadyBookedRostersAtomically() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    try practice.setPricing(in: store)
    let solo = try store.addClient(name: "Jamie Example")
    let partner = try store.addClient(name: "Robin Example")
    let first = try practice.time("2026-11-26")
    let next = try practice.time("2026-11-27")
    let last = try practice.time("2026-12-02")
    let firstSlot = try store.addStandingSlot(clientID: solo.id, startingAt: first)
    let nextSlot = try store.addStandingSlot(clientID: solo.id, startingAt: next)
    let original = try store.previewStandingBookings(firstDate: first.start, lastDate: last.start)
    #expect(original.map(\.visit.slot.id) == [firstSlot.id, nextSlot.id])
    #expect(original.allSatisfy { $0.issue == nil && $0.visit.slot.group == nil })

    let handover = try #require(try peer.groupScheduleHandover(for: solo.id))
    let group = try peer.createClientGroup(memberIDs: [solo.id, partner.id], defaults: practice.defaults,
                                          handingOver: handover)
    #expect(throws: BookingError.appointmentChanged) { try store.bookStandingVisits(original.map(\.visit)) }
    #expect(try store.bookingStates().isEmpty)

    let reviewed = try store.previewStandingBookings(firstDate: first.start, lastDate: last.start)
    #expect(reviewed.map(\.visit.id) == original.map(\.visit.id))
    #expect(reviewed.map { $0.visit.slot.group?.roster } == [nil, group.roster])
    let sharedVisit = try #require(reviewed.last?.visit)
    // A peer saved the original solo visit before learning about the handover.
    let historical = BookingOperation(appointmentID: sharedVisit.id, clientID: solo.id, kind: .create,
                                      time: next, standingSlotID: nextSlot.id, occurrenceDate: next.civilDate,
                                      recordedAt: first.start)
    try peer.replayBookingOperations([historical])
    #expect(throws: BookingError.appointmentChanged) { try store.bookStandingVisits(reviewed.map(\.visit)) }
    #expect(try store.bookingStates().map(\.id) == [historical.appointmentID])
    let refreshed = try store.previewStandingBookings(firstDate: first.start, lastDate: last.start)
    #expect(refreshed.map(\.visit.id) == [reviewed[0].visit.id])
    let booked = try store.bookStandingVisits(refreshed.map(\.visit))
    #expect(booked.count == 1)
    #expect(try store.bookStandingVisits(refreshed.map(\.visit)) == booked)
    #expect(try practice.open().appointments().map(\.group) == [nil, nil])
}

@Test func projectedGroupNoShowOpensAtTheScheduledStart() throws {
    let practice = GroupPractice()
    let date = "2026-11-30"
    let early = try practice.open(asOf: date, minute: 899)
    let start = try practice.open(asOf: date, minute: 900)
    try practice.setPricing(in: early)
    let a = try early.addClient(name: "Avery Example")
    let b = try early.addClient(name: "Robin Example")
    let group = try early.createClientGroup(memberIDs: [a.id, b.id], defaults: practice.defaults)
    let time = try practice.time(date)
    let slot = try early.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let visit = try #require(slot.visit(on: time.start, includingEnded: false))
    let arrival = try early.groupAttendanceSession(for: visit)
    #expect(throws: AttendanceError.noShowBeforeStart) { try early.previewGroupAttendance([], in: arrival) }
    #expect(try early.appointments().isEmpty)

    let session = try start.groupAttendanceSession(for: visit)
    let preview = try start.previewGroupAttendance([], in: session)
    let id = UUID()
    _ = try start.saveGroupAttendance(preview, in: session, id: id)
    _ = try start.saveGroupAttendance(preview, in: session, id: id)
    #expect(try start.appointments().map(\.id) == [visit.id])
    let entries = try start.ledgerHistory().filter { $0.id == id }
    #expect(entries.map(\.recordedAt) == [time.start])
    #expect(preview.operation.decision?.headcount == 0 && preview.operation.decision?.purchaseID == nil)
}

@Test func groupAttendanceChoosesExactLengthAndHeadcountAndCorrectsBothLogsAndLedger() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let singles = GroupPackage(duration: 90, people: 1)
    let doubles = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 1, cents: 7_500), .init(duration: 90, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: jack.id)
    let offer = try store.packagePurchaseOffer(for: account)
    let newer = try #require(offer.quote(singles, sessions: 1, date: "2026-11-20"))
    let older = try #require(offer.quote(singles, sessions: 1, date: "2026-11-10"))
    let shared = try #require(offer.quote(doubles, sessions: 2, date: "2026-11-20"))
    let earlyID = UUID()
    let doubleID = UUID()
    try store.recordPackagePurchase(newer, for: account)
    try store.recordPackagePurchase(older, for: account, id: earlyID)
    try store.recordPackagePurchase(shared, for: account, id: doubleID)

    let time = try practice.time("2026-11-30", duration: 90)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let booked = try store.bookStandingVisit(slotID: slot.id, on: time.start)
    let session = try store.groupAttendanceSession(for: booked)
    let preview = try store.previewGroupAttendance([jack.id], in: session)
    #expect(try store.soloPackages(clientID: jack.id).balances == [singles: 2, doubles: 2])
    #expect(preview.operation.decision?.purchaseID == earlyID)
    #expect(preview.selectedPackage == singles)
    #expect(try store.attendanceLog(for: jack.id).isEmpty)
    try store.saveGroupAttendance(preview, in: session)
    #expect(try store.soloPackages(clientID: jack.id).balances == [singles: 1, doubles: 2])
    #expect(try store.attendanceLog(for: jack.id).map(\.activity) == [.groupVisit(preview.operation)])
    #expect(try store.attendanceLog(for: karen.id).isEmpty)
    #expect(throws: BookingError.visitHasRecordedOutcome) {
        try store.cancel(appointmentID: booked.id, reason: "Checked attended lock")
    }

    let edit = try store.groupAttendanceSession(for: booked)
    let both = try store.previewGroupAttendance([jack.id, karen.id], in: edit)
    #expect(both.previousPackage == singles)
    #expect(both.operation.decision?.purchaseID == doubleID)
    try store.saveGroupAttendance(both, in: edit)
    let reopened = try practice.open(asOf: "2026-12-15")
    #expect(try reopened.soloPackages(clientID: jack.id).balances == [singles: 2, doubles: 1])
    #expect(try reopened.attendanceLog(for: jack.id).map(\.activity) == [.groupVisit(both.operation)])
    #expect(try reopened.attendanceLog(for: karen.id).map(\.activity) == [.groupVisit(both.operation)])
    #expect(try reopened.sessionBalance(for: jack.id).usedQuarterUnits == 0)

    let unmatchedTime = try practice.time("2026-12-02", duration: 60)
    let unmatchedSlot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID,
                                                       startingAt: unmatchedTime)
    let unmatched = try store.bookStandingVisit(slotID: unmatchedSlot.id, on: unmatchedTime.start)
    let uncovered = try reopened.groupAttendanceSession(for: unmatched)
    let uncoveredPreview = try reopened.previewGroupAttendance([karen.id], in: uncovered)
    #expect(uncoveredPreview.operation.decision?.needsPayment == true)
    try reopened.saveGroupAttendance(uncoveredPreview, in: uncovered)
    #expect(try reopened.soloPackages(clientID: jack.id).balances == [singles: 2, doubles: 1])
    #expect(try reopened.attendanceLog(for: karen.id).first?.activity == .groupVisit(uncoveredPreview.operation))
    #expect(try reopened.attendanceLog(for: jack.id).count == 1)

    let clearSession = try reopened.groupAttendanceSession(for: booked)
    let clear = try reopened.previewGroupAttendance(nil, in: clearSession)
    try reopened.saveGroupAttendance(clear, in: clearSession)
    #expect(try reopened.soloPackages(clientID: jack.id).balances == [singles: 2, doubles: 2])
    #expect(try reopened.attendanceLog(for: jack.id).isEmpty)
    #expect(try reopened.attendanceLog(for: karen.id).count == 1)

    let groupChange = try reopened.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                                        defaults: group.defaults, removing: karen.id)
    #expect(groupChange.members == [jack])
    let afterRemoval = try practice.open(asOf: "2026-12-15")
    #expect(try afterRemoval.attendanceLog(for: jack.id).isEmpty)
    let history = try afterRemoval.attendanceLog(for: karen.id)
    #expect(history.map(\.activity) == [.groupVisit(uncoveredPreview.operation)])
    guard case .groupVisit(let visit) = try #require(history.first).activity else {
        Issue.record("Expected a saved group visit in the former member’s log")
        return
    }
    #expect(visit.roster.name == group.roster.name)
    #expect(visit.roster.name != groupChange.roster.name)
}

@Test(arguments: [false, true])
func settlingGroupPaymentBeforeTheScheduledEnd(usesSmallerPackage: Bool) throws {
    let practice = GroupPractice()
    let date = "2026-12-03"
    let store = try practice.open(asOf: date, minute: 890)
    let single = GroupPackage(duration: 90, people: 1)
    let pair = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 1, cents: 7_500), .init(duration: 90, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let owner = try store.addClient(name: "Jamie Example")
    let partner = try store.addClient(name: "Robin Example")
    let group = try store.createClientGroup(memberIDs: [owner.id, partner.id], defaults: practice.defaults)
    let time = try practice.time(date, duration: 90)
    let visit = try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
    #expect(try store.reviewVisitPayment(for: visit).isEmpty)

    let account = PackagePurchaseAccount.personal(owner.id)
    let offer = try store.packagePurchaseOffer(for: account)
    if usesSmallerPackage {
        let purchase = try #require(offer.quote(single, sessions: 1, date: date))
        try store.recordPackagePurchase(purchase, for: account)
    }
    let people: Set<UUID> = [owner.id, partner.id]
    let attendance = try store.groupAttendanceSession(for: visit)
    let preview = try store.previewGroupAttendance(people, useSmallerPackage: usesSmallerPackage, in: attendance)
    _ = try store.saveGroupAttendance(preview, in: attendance)

    let due = try #require(store.reviewVisitPayment(for: visit).first)
    #expect(due.account == account && due.required == pair)
    #expect(due.status == (usesSmallerPackage ? .overage : .needsPayment) && due.settlement == nil)
    let purchase = try #require(offer.quote(pair, sessions: 1, date: date))
    try store.recordPackagePurchase(purchase, for: account)

    let ready = try #require(store.reviewVisitPayment(for: visit).first)
    #expect(ready.available == pair)
    switch try #require(ready.settlement) {
    case let .shared(session, apply):
        let requestID = UUID()
        _ = try store.saveGroupAttendance(apply, in: session, id: requestID)
        _ = try store.saveGroupAttendance(apply, in: session, id: requestID)
    case .overage(let apply):
        try store.saveGroupOverages(apply)
        try store.saveGroupOverages(apply)
    case .solo:
        Issue.record("Expected a group payment settlement.")
    }
    let covered = try #require(store.reviewVisitPayment(for: visit).first)
    #expect(covered.status == .covered && covered.used == pair && covered.settlement == nil)
    #expect(try store.groupAttendanceReviews()[visit.id]?.decision?.attendeeIDs == people)
    #expect(try store.soloPackages(clientID: owner.id).balances == (usesSmallerPackage ? [pair: 0, single: 1] : [pair: 0]))
}

@Test func applyingPrepaidSessionKeepsTheAttendanceAndDebitsOnce() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let peer = try practice.open(asOf: "2026-12-15")
    let doubles = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let absent = try store.addClient(name: "Casey Example")
    let attendees: Set<UUID> = [first.id, second.id]
    let group = try store.createClientGroup(memberIDs: [first.id, second.id, absent.id], defaults: practice.defaults)
    let time = try practice.time("2026-11-30", duration: 90)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let booking = try store.bookStandingVisit(slotID: slot.id, on: time.start)
    let initial = try store.groupAttendanceSession(for: booking)
    let unpaid = try store.previewGroupAttendance(attendees, in: initial)
    try store.saveGroupAttendance(unpaid, in: initial)
    let session = try store.groupAttendanceSession(for: booking)
    let originalLog = try #require(store.attendanceLog(for: first.id).first)
    let withoutCredit = try store.previewGroupPrepaidSession(in: session)
    #expect(withoutCredit.selectedPackage == nil)
    #expect(try store.saveGroupAttendance(withoutCredit, in: session) == .review(withoutCredit))
    #expect(try store.groupAttendanceSession(for: booking) == session)

    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: first.id)
    let offer = try store.packagePurchaseOffer(for: account)
    let laterPurchase = try #require(offer.quote(doubles, sessions: 1, date: "2026-12-08"))
    try store.recordPackagePurchase(laterPurchase, for: account)
    let preview = try store.previewGroupPrepaidSession(in: session)
    #expect(preview.selectedPackage == doubles)
    #expect(preview.operation.decision?.attendeeIDs == attendees)
    #expect(try store.previewGroupAttendance(attendees, in: session).selectedPackage == nil)

    let olderPurchase = try #require(offer.quote(doubles, sessions: 1, date: "2026-12-01"))
    let purchaseID = UUID()
    try peer.recordPackagePurchase(olderPurchase, for: account, id: purchaseID)
    let requestID = UUID()
    guard case .review(let updated) = try store.saveGroupAttendance(preview, in: session, id: requestID) else {
        Issue.record("The changed purchase was applied without review.")
        return
    }
    #expect(updated.operation.decision?.purchaseID == purchaseID)
    #expect(try store.soloPackages(clientID: first.id).balances[doubles] == 2)
    #expect(try store.groupAttendanceReviews()[booking.id]?.decision?.needsPayment == true)

    let saved = try store.saveGroupAttendance(updated, in: session, id: requestID)
    let reopened = try practice.open(asOf: "2026-12-15")
    #expect(try reopened.saveGroupAttendance(updated, in: session, id: requestID) == saved)
    #expect(throws: AttendanceError.outcomeChanged) {
        try peer.saveGroupAttendance(updated, in: session)
    }
    #expect(try reopened.groupAttendanceReviews()[booking.id]?.decision?.needsPayment == false)
    #expect(try reopened.soloPackages(clientID: first.id).balances[doubles] == 1)
    for attendee in attendees {
        let log = try reopened.attendanceLog(for: attendee)
        #expect(log.map(\.id) == [originalLog.id])
        #expect(log.map(\.date) == [originalLog.date])
        #expect(log.map(\.activity) == [.groupVisit(updated.operation)])
    }
    #expect(try reopened.attendanceLog(for: absent.id).isEmpty)
    #expect(try DatabaseQueue(path: practice.database.path).read {
        try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_outbox WHERE op_id = ?", arguments: [requestID])
    } == 1)
}

@Test func groupAttendanceRechecksCreditsAndSavesOnceAfterOutboxFailure() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let peer = try practice.open(asOf: "2026-12-15")
    let double = GroupPackage(duration: 90, people: 2)
    let triple = GroupPackage(duration: 90, people: 3)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 10_000), .init(duration: 90, people: 3, cents: 13_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: first.id)
    let offer = try store.packagePurchaseOffer(for: account)
    for package in [triple, double] {
        try store.recordPackagePurchase(#require(offer.quote(package, sessions: 1, date: "2026-11-20")), for: account)
    }

    let monday = try practice.time("2026-11-30", duration: 90)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: monday)
    let a = try store.bookStandingVisit(slotID: slot.id, on: monday.start)
    let b = try store.bookStandingVisit(slotID: slot.id, on: practice.time("2026-12-07").start)
    let sessionA = try store.groupAttendanceSession(for: a)
    let sessionB = try peer.groupAttendanceSession(for: b)
    let previewA = try store.previewGroupAttendance([first.id], in: sessionA)
    let previewB = try peer.previewGroupAttendance([first.id], in: sessionB)
    #expect(previewA.selectedPackage == double)
    #expect(previewB.selectedPackage == double)
    try store.saveGroupAttendance(previewA, in: sessionA)
    let requestID = UUID()
    guard case .review(let updated) = try peer.saveGroupAttendance(previewB, in: sessionB, id: requestID) else {
        Issue.record("A stale package was recorded.")
        return
    }
    #expect(updated.selectedPackage == triple)
    #expect(try peer.groupAttendanceReviews()[b.id] == nil)

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_group_attendance_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) { try peer.saveGroupAttendance(updated, in: sessionB, id: requestID) }
    #expect(try store.soloPackages(clientID: first.id).balances == [double: 0, triple: 1])
    #expect(try store.attendanceLog(for: first.id).count == 1)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_group_attendance_outbox") }
    let saved = try peer.saveGroupAttendance(updated, in: sessionB, id: requestID)
    #expect(try peer.saveGroupAttendance(updated, in: sessionB, id: requestID) == saved)
    #expect(try store.soloPackages(clientID: first.id).balances == [double: 0, triple: 0])
    #expect(try store.attendanceLog(for: first.id).count == 2)
    #expect(try db.read {
        try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_outbox WHERE op_id = ?", arguments: [requestID])
    } == 1)
}

@Test func attendanceCanOverrideAPlannedDropInPayerAndCorrectItWithoutChangingThePlan() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let solo = GroupPackage(duration: 60, people: 1)
    let pair = GroupPackage(duration: 60, people: 2)
    try practice.setPricing(in: store, plans: [
        .init(id: practice.plan.id, name: practice.plan.name, prices: [
            .init(duration: 60, people: 1, cents: 7_500), .init(duration: 60, people: 2, cents: 10_000),
        ]),
    ])
    let host = try store.addClient(name: "Robin Example")
    let dropIn = try store.addClient(name: "Meghan Example")
    let time = try practice.time("2026-11-30")
    for (client, package) in [(host, pair), (host, solo), (dropIn, solo)] {
        let quote = try #require(try store.groupPurchaseOffer(for: client.id).quote(package, sessions: 1, date: time.civilDate))
        try store.recordGroupPurchase(quote, for: client.id)
    }
    let booking = try store.book(clientID: host.id, at: time)
    let plan = try store.reviewPlannedAttendees(for: .booking(booking))
    let guest = PlannedDropIn(person: .client(dropIn.id), usesOwnSessions: true)
    try store.savePlannedAttendees([], oneTimeDropIns: [guest], review: plan, id: UUID())

    let attendees: Set<UUID> = [host.id, dropIn.id]
    let session = try store.groupAttendanceSession(for: booking)
    let hostDraft = try store.previewDayGroupAttendance(attendees, guestCount: 0, useSmallerPackage: nil,
        selfChargingMembers: nil, selfChargingDropIns: [], in: session)
    #expect(hostDraft.matchingCredit[host.id]?.quarterUnits == 4)
    #expect(hostDraft.matchingCredit[host.id]?.headcount == 2)
    #expect(hostDraft.matchingCredit[dropIn.id]?.quarterUnits == 4)
    #expect(hostDraft.matchingCredit[dropIn.id]?.headcount == 1)
    let hostPays = hostDraft.preview
    #expect(hostPays.operation.decision?.attendeePayments.isEmpty == true)
    let initialID = UUID()
    let saved = try store.saveGroupAttendance(hostPays, in: session, id: initialID)
    #expect(try store.saveGroupAttendance(hostPays, in: session, id: initialID) == saved)
    #expect(try store.soloPackages(clientID: host.id).balances[pair] == 0)
    #expect(try store.soloPackages(clientID: dropIn.id).balances[solo] == 1)

    let recorded = try store.groupAttendanceSession(for: booking)
    let correction = try store.previewDayGroupAttendance(attendees, guestCount: 0, useSmallerPackage: nil,
        selfChargingMembers: nil, selfChargingDropIns: [dropIn.id], in: recorded)
    #expect(correction.matchingCredit[host.id]?.quarterUnits == 8)
    #expect(correction.matchingCredit[host.id]?.headcount == 1)
    #expect(correction.matchingCredit[dropIn.id] == hostDraft.matchingCredit[dropIn.id])
    let selfPay = correction.preview
    #expect(selfPay.operation.decision?.attendeePayments[dropIn.id]?.purchaseID != nil)
    _ = try store.saveGroupAttendance(selfPay, in: recorded)
    let corrected = try store.groupAttendanceSession(for: booking)
    #expect(corrected.scheduledDropIns == [guest])
    let reopened = try store.previewDayGroupAttendance(attendees, guestCount: 0, useSmallerPackage: nil,
        selfChargingMembers: nil, selfChargingDropIns: [dropIn.id], in: corrected)
    #expect(reopened.matchingCredit == correction.matchingCredit)
    #expect(try store.soloPackages(clientID: dropIn.id).balances[solo] == 0)
    #expect(try store.groupAttendanceReviews()[booking.id]?.decision?.attendeeIDs == attendees)
}

@Test func replayedGroupAttendanceKeepsCompetingLastCreditClaimsForReview() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let package = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let first = try store.addClient(name: "Jamie Example")
    let second = try store.addClient(name: "Robin Example")
    let third = try store.addClient(name: "Sam Example")
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: practice.defaults)
    let otherGroup = try store.createClientGroup(memberIDs: [first.id, third.id], defaults: practice.defaults)
    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: first.id)
    let offer = try store.packagePurchaseOffer(for: account)
    try store.recordPackagePurchase(#require(offer.quote(package, sessions: 1, date: "2026-11-20")), for: account)
    let monday = try practice.time("2026-11-30", duration: 90)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: monday)
    let a = try store.bookStandingVisit(slotID: slot.id, on: monday.start)
    let b = try store.book(groupID: otherGroup.id, expectedRevisionID: otherGroup.revisionID,
                           at: practice.time("2026-12-08", duration: 90))
    let aSession = try store.groupAttendanceSession(for: a)
    let bSession = try store.groupAttendanceSession(for: b)
    let aPreview = try store.previewGroupAttendance([first.id], in: aSession)
    let bPreview = try store.previewGroupAttendance([third.id], in: bSession)
    let time = try practice.time("2026-12-15").start
    let aEntry = LedgerEntry(clientID: nil, recordedAt: time, fact: .groupAttendance(aPreview.operation))
    let bEntry = LedgerEntry(clientID: nil, recordedAt: time, fact: .groupAttendance(bPreview.operation))
    try store.replayLedgerEntries([bEntry, aEntry])
    #expect(try store.groupAttendanceReviews()[a.id]?.hasPackageConflict == true)
    #expect(try store.groupAttendanceReviews()[b.id]?.hasPackageConflict == true)
    #expect(try store.soloPackages(clientID: first.id).balances[package] == 0)
    #expect(try store.attendanceLog(for: first.id).first?.activity == .groupVisit(aPreview.operation))
    #expect(try store.attendanceLog(for: third.id).first?.activity == .groupVisit(bPreview.operation))

    let review = try store.groupAttendanceSession(for: b)
    let resolve = try store.previewGroupAttendance([third.id], in: review)
    #expect(resolve.operation.decision?.needsPayment == true)
    try store.saveGroupAttendance(resolve, in: review)
    #expect(try store.groupAttendanceReviews()[a.id]?.needsReview == false)
    #expect(try store.groupAttendanceReviews()[b.id]?.decision?.needsPayment == true)
    #expect(try store.soloPackages(clientID: first.id).balances[package] == 0)
}

@Test func dropInsAndOveragesSettleFromGroupPackagesWithoutChangingAttendance() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let doubles = GroupPackage(duration: 90, people: 2)
    let triples = GroupPackage(duration: 90, people: 3)
    let otherDuration = GroupPackage(duration: 60, people: 3)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 10_000),
        .init(duration: 90, people: 3, cents: 12_000),
        .init(duration: 60, people: 3, cents: 8_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let meghan = try store.addClient(name: "Meghan Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: jack.id)
    let offer = try store.packagePurchaseOffer(for: account)
    for (package, count) in [(doubles, 5), (triples, 1), (otherDuration, 10)] {
        let purchase = try #require(offer.quote(package, sessions: count, date: "2026-11-26"))
        try store.recordPackagePurchase(purchase, for: account)
    }
    let first = try practice.time("2026-11-30", duration: 90)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    let visits = try ["2026-11-30", "2026-12-07", "2026-12-14", "2026-12-21", "2026-12-28"].map {
        try store.bookStandingVisit(slotID: slot.id, on: practice.time($0).start)
    }
    let all: Set<UUID> = [jack.id, karen.id, meghan.id]
    let firstSession = try store.groupAttendanceSession(for: visits[0])
    let absentMember = try store.previewGroupAttendance([jack.id, meghan.id], in: firstSession)
    #expect(absentMember.selectedPackage == doubles)
    let exact = try store.previewGroupAttendance(all, in: firstSession)
    #expect(exact.selectedPackage == triples)
    try store.saveGroupAttendance(exact, in: firstSession)

    for visit in visits[1...3] {
        let session = try store.groupAttendanceSession(for: visit)
        let unpaid = try store.previewGroupAttendance(all, in: session)
        #expect(unpaid.operation.decision?.needsPayment == true)
        #expect(unpaid.smallerPackage == doubles)
        let overage = try store.previewGroupAttendance(all, useSmallerPackage: true, in: session)
        #expect(overage.operation.decision?.overage == .open(coveredPeople: 2))
        try store.saveGroupAttendance(overage, in: session)
    }

    let guestSession = try store.groupAttendanceSession(for: visits[4])
    let guest = try store.previewGroupAttendance([jack.id, karen.id], guestCount: 1,
                                                 useSmallerPackage: true, in: guestSession)
    #expect(guest.operation.decision?.headcount == 3)
    try store.saveGroupAttendance(guest, in: guestSession)
    let waiver = try store.previewGroupOverages(groupID: group.id, resolution: .waive, selecting: [visits[4].id])
    try store.saveGroupOverages(waiver)
    #expect(try store.groupAttendanceReviews()[visits[4].id]?.decision?.overage == .waived(coveredPeople: 2))
    let finances = try store.groupFinances(groupID: group.id)
    #expect(finances.purchases.isEmpty)
    #expect(finances.openOverages == 3)
    #expect(finances.adjustments.map(\.visitTime) == [visits[4].time])
    #expect(try store.groupOverageSummary(groupID: group.id).openCount == 3)
    #expect(try store.soloPackages(clientID: jack.id).balances == [doubles: 1, triples: 0, otherDuration: 10])
    #expect(try store.attendanceLog(for: meghan.id).count == 4)
    let unavailable = try store.previewGroupOverages(groupID: group.id, resolution: .applyPrepaidSession)
    #expect(unavailable.resolvedIDs.isEmpty)

    let one = try #require(offer.quote(triples, sessions: 1, date: "2026-12-29"))
    try store.recordPackagePurchase(one, for: account)
    let limited = try store.previewGroupOverages(groupID: group.id, resolution: .applyPrepaidSession)
    #expect(limited.resolvedIDs == [visits[1].id])
    let nine = try #require(offer.quote(triples, sessions: 9, date: "2026-12-30"))
    try store.recordPackagePurchase(nine, for: account)
    #expect(throws: AttendanceError.outcomeChanged) { try store.saveGroupOverages(limited) }
    let replacement = try store.previewGroupOverages(groupID: group.id, resolution: .applyPrepaidSession)
    #expect(replacement.resolvedIDs == Set(visits[1...3].map(\.id)))
    #expect(replacement.balancesAfter == [doubles: 4, triples: 7])

    let db = try DatabaseQueue(path: practice.database.path)
    let peerURL = practice.directory.appending(path: "Peer.sqlite")
    try db.backup(to: DatabaseQueue(path: peerURL.path))
    let entryCount = try store.ledgerHistory().count
    try db.write {
        try $0.execute(sql: """
            CREATE TRIGGER fail_second_overage BEFORE INSERT ON ledger_outbox
            WHEN (SELECT COUNT(*) FROM ledger_outbox) = (\(entryCount) + 1)
            BEGIN SELECT RAISE(ABORT, 'interrupted settlement'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.saveGroupOverages(replacement) }
    #expect(try store.ledgerHistory().count == entryCount)
    #expect(try store.groupOverageSummary(groupID: group.id).openCount == 3)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_second_overage") }
    try store.saveGroupOverages(replacement)

    let reopened = try practice.open(asOf: "2026-12-31")
    try reopened.saveGroupOverages(replacement)
    #expect(try reopened.soloPackages(clientID: jack.id).balances == [doubles: 4, triples: 7, otherDuration: 10])
    #expect(try reopened.ledgerHistory().count == entryCount + 3)
    #expect(try reopened.appointments() == visits)
    let meghanLog = try reopened.attendanceLog(for: meghan.id)
    #expect(meghanLog.count == 7)
    #expect(Set(meghanLog.compactMap { row in
        if case .visit(let id) = row.id { return id }
        return nil
    }) == Set(visits[0...3].map(\.id)))
    let summary = try reopened.groupOverageSummary(groupID: group.id)
    #expect(summary.openCount == 0)
    #expect(summary.history.count == 4)
    #expect(summary.history.filter { $0.replacement == triples }.count == 3)
    #expect(summary.history.filter { $0.replacement == nil }.count == 1)

    let savedIDs = Set(summary.history.filter { $0.replacement != nil }.map(\.id))
    let settlement = try reopened.ledgerHistory().filter { savedIDs.contains($0.id) }
    let peer = try PracticeStore(url: peerURL, initialTimeZone: .gmt, now: { Date.distantFuture })
    try peer.replayLedgerEntries(settlement.reversed())
    try peer.replayLedgerEntries(settlement)
    #expect(try peer.soloPackages(clientID: jack.id).balances == reopened.soloPackages(clientID: jack.id).balances)
    #expect(try peer.attendanceLog(for: meghan.id) == meghanLog)
}

@Test(arguments: [false, true])
func deletingWeeklyAppointmentCancelsDatedBookingsButKeepsAttendance(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let peer = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try practice.time("2026-11-19", minute: 540)
    let slot: StandingSlot
    if isGroup {
        try practice.setPricing(in: store)
        let partner = try store.addClient(name: "Robin Example")
        let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: practice.defaults)
        slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    } else {
        slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    }
    let prior = try store.bookStandingVisit(slotID: slot.id, on: first.start)
    let today = try practice.time("2026-11-26", minute: 540)
    let attended = try store.bookStandingVisit(slotID: slot.id, on: today.start)
    if isGroup {
        let session = try store.groupAttendanceSession(for: attended)
        let preview = try store.previewGroupAttendance([client.id], in: session)
        _ = try store.saveGroupAttendance(preview, in: session)
    } else {
        try store.recordAttendance(AttendanceInput(.attended), appointmentID: attended.id)
    }
    let movedToday = try store.bookStandingVisit(slotID: slot.id, on: practice.time("2026-12-03").start)
    let rescheduled = try store.move(appointmentID: movedToday.id, to: practice.time("2026-11-26", minute: 660),
                                     acceptSameDayVisit: true)
    let movedBack = try store.bookStandingVisit(slotID: slot.id, on: practice.time("2026-12-10").start)
    let pastBooking = try store.move(appointmentID: movedBack.id, to: practice.time("2026-11-25"))
    let revisedTime = try practice.time("2026-12-17", minute: 600)
    let selected = try #require(slot.visit(on: revisedTime.start))
    let revision = try store.previewStandingRevision(from: selected, startingAt: revisedTime)
    let newSlotID = UUID()
    _ = try store.saveStandingRevision(revision, id: newSlotID)
    let future = try store.bookStandingVisit(slotID: newSlotID, on: revisedTime.start)
    let next = try practice.time("2026-12-24")
    let otherClient = try store.addClient(name: "Avery Example")
    let other = try store.addStandingSlot(clientID: otherClient.id, startingAt: practice.time("2026-11-27", minute: 600))
    let log = try store.sessionLog(for: client.id)

    let stale = try store.previewStandingDeletion(slotID: slot.id)
    #expect(stale.cancelledIDs == [rescheduled.id, future.id])
    try peer.confirm(appointmentID: future.id)
    let request = UUID()
    #expect(throws: BookingError.appointmentChanged) { try store.saveStandingDeletion(stale, id: request) }
    let preview = try store.previewStandingDeletion(slotID: slot.id)
    #expect(preview.visits.first { $0.id == future.id }?.isConfirmed == true)
    #expect(preview.visits.first { $0.id == attended.id }?.disposition == .keepAttendance)
    #expect(preview.visits.first { $0.id == rescheduled.id }?.times == [rescheduled.time])

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write {
        try $0.execute(sql: """
            CREATE TRIGGER reject_weekly_deletion BEFORE INSERT ON standing_series_deletion_outbox
            BEGIN SELECT RAISE(ABORT, 'interrupted deletion'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.saveStandingDeletion(preview, id: request) }
    #expect(try peer.previewStandingDeletion(slotID: slot.id) == preview)
    #expect(try peer.appointments().contains(rescheduled))
    #expect(try peer.appointments().contains(future))
    try db.write { try $0.execute(sql: "DROP TRIGGER reject_weekly_deletion") }

    _ = try store.saveStandingDeletion(preview, id: request)
    let reopened = try practice.open()
    let rows = try reopened.saveStandingDeletion(preview, id: request)
    #expect(rows.filter { $0.deletedOn == nil }.map(\.id) == [other.id])
    #expect(rows.filter { $0.deletedOn == today.civilDate }.count == 2)
    #expect(try reopened.appointments() == [prior, pastBooking, attended])
    #expect(try reopened.sessionLog(for: client.id) == log)
    #expect(try reopened.bookingStates().filter { preview.cancelledIDs.contains($0.id) }.allSatisfy { $0.phase == .cancelled })
    #expect(try reopened.projectedStandingVisits(on: next.start).isEmpty)
    #expect(try reopened.previewStandingBookings(firstDate: next.start, lastDate: next.start).isEmpty)
    let cancelledHistory = try reopened.bookingHistory(appointmentID: future.id)
    #expect(cancelledHistory.filter { $0.kind == .cancel }.count == 1)
    guard case .noCancellation = try reopened.previewStandingReinstatement(slotID: newSlotID, inWeekOf: revisedTime.start)
    else { Issue.record("A deleted weekly appointment offered to restore a future booking"); return }
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM standing_series_deletion_outbox") } == 1)
}

@Test func deletingAnAlreadyEndedWeeklyAppointmentRemovesItsRow() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try practice.time("2026-11-30")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    let visit = try #require(slot.visit(on: first.start))
    let ended = try store.endStandingSlot(from: visit)
    #expect(ended.endsBefore == first.civilDate)
    let preview = try store.previewStandingDeletion(slotID: ended.id)
    #expect(preview.visits.isEmpty)
    let rows = try store.saveStandingDeletion(preview, id: UUID())
    #expect(rows.first?.deletedOn == "2026-11-26")
    #expect(try store.projectedStandingVisits(on: first.start).isEmpty)
}

@Test func weeklyDeletionKeepsAnUnresolvedBookingConflictForReview() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let first = try practice.time("2026-11-30")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: first)
    let visit = try store.bookStandingVisit(slotID: slot.id, on: first.start)
    let original = try #require(try store.bookingHistory(appointmentID: visit.id).first)
    _ = try store.move(appointmentID: visit.id, to: practice.time("2026-11-30", minute: 600))
    let competing = BookingOperation(appointmentID: visit.id, clientID: client.id, kind: .move,
                                     time: try practice.time("2026-11-30", minute: 660),
                                     predecessors: [original.id], standingSlotID: slot.id,
                                     occurrenceDate: first.civilDate, recordedAt: first.start)
    try store.replayBookingOperations([competing])

    let preview = try store.previewStandingDeletion(slotID: slot.id)
    #expect(preview.visits.first?.disposition == .needsReview)
    #expect(!preview.canDelete)
    #expect(throws: BookingError.unresolvedConflict) { try store.saveStandingDeletion(preview, id: UUID()) }
    #expect(try store.standingSlots().first?.deletedOn == nil)
    #expect(try store.bookingStates().first?.phase == .conflict)
}

@Test func scheduledDropInsCountVisitsAndFollowMovedBookings() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let doubles = GroupPackage(duration: 60, people: 2)
    let triples = GroupPackage(duration: 60, people: 3)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 60, people: 2, cents: 10_000), .init(duration: 60, people: 3, cents: 12_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let meghan = try store.addClient(name: "Meghan Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let first = try practice.time("2026-11-26")
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    let requestID = UUID()
    let original = try store.previewScheduledDropIn(slotID: slot.id, person: .client(meghan.id),
        startDate: first.civilDate, ending: .visits(3), id: requestID)
    #expect(original.visits.map(\.occurrenceDate) == ["2026-11-26", "2026-12-03", "2026-12-10"])
    #expect(try store.plannedDropIns().isEmpty)
    let skipped = try #require(slot.visit(on: practice.time("2026-12-03").start))
    try store.cancelStandingVisit(slotID: slot.id, on: practice.time("2026-12-03").start, reason: "Skipped",
                                  expectedProposal: skipped)
    #expect(throws: ScheduledDropInError.scheduleChanged) { try store.saveScheduledDropIn(original) }
    let refreshed = try store.previewScheduledDropIn(slotID: slot.id, person: .client(meghan.id),
        startDate: first.civilDate, ending: .visits(3), id: requestID)
    #expect(refreshed.visits.map(\.occurrenceDate) == ["2026-11-26", "2026-12-10", "2026-12-17"])

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write {
        try $0.execute(sql: """
            CREATE TRIGGER fail_scheduled_drop_in BEFORE INSERT ON scheduled_drop_in_outbox
            BEGIN SELECT RAISE(ABORT, 'interrupted drop-in'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.saveScheduledDropIn(refreshed) }
    #expect(try store.plannedDropIns().isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_scheduled_drop_in") }
    try store.saveScheduledDropIn(refreshed)
    try practice.open().saveScheduledDropIn(refreshed)

    let guest = try store.previewScheduledDropIn(slotID: slot.id, person: .guest,
        startDate: "2026-12-01", ending: .through("2026-12-10"), id: UUID())
    #expect(guest.visits.map(\.occurrenceDate) == ["2026-12-10"])
    try store.saveScheduledDropIn(guest)
    let scheduled = try practice.time("2026-12-10")
    let booked = try store.bookStandingVisit(slotID: slot.id, on: scheduled.start)
    let moved = try store.move(appointmentID: booked.id, to: practice.time("2026-12-23", minute: 600))
    let cancelled = try store.bookStandingVisit(slotID: slot.id, on: practice.time("2026-12-17").start)
    try store.cancel(appointmentID: cancelled.id, reason: "Cancelled")

    let peer = try practice.open(asOf: "2026-12-31")
    let calendarStart = try #require(try peer.standingBookingStarts(for: [moved.id, cancelled.id])[moved.id])
    #expect(calendarStart.slot.id == slot.id)
    #expect(AppointmentTime.dayKey(calendarStart.date, in: StandingSlot.weekCalendar(in: .gmt)) == scheduled.civilDate)
    #expect(try peer.standingBookingStarts(for: [cancelled.id]).isEmpty)
    let plans = try peer.scheduledDropInPlans(for: slot.seriesID)
    let named = try #require(plans.first { $0.schedule.person == .client(meghan.id) })
    #expect(named.visits.map(\.occurrenceDate) == ["2026-11-26", "2026-12-10", "2026-12-24"])
    let guestPlan = try #require(plans.first { $0.schedule.person == .guest })
    #expect(guestPlan.visits.map(\.time) == [moved.time])
    let session = try peer.groupAttendanceSession(for: moved)
    #expect(session.scheduledDropIns.map(\.person) == [.client(meghan.id), .guest])
    #expect(moved.group == group.roster)
    #expect(try peer.attendanceLog(for: meghan.id).isEmpty)
    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: jack.id)
    let offer = try peer.packagePurchaseOffer(for: account)
    for package in [doubles, triples] {
        let purchase = try #require(offer.quote(package, sessions: 1, date: first.civilDate))
        try peer.recordPackagePurchase(purchase, for: account)
    }
    let regulars: Set<UUID> = [jack.id, karen.id]
    let withoutDropIn = try peer.previewGroupAttendance(regulars, in: session)
    #expect(withoutDropIn.selectedPackage == doubles)
    let withDropIn = try peer.previewGroupAttendance(regulars.union([meghan.id]), in: session)
    #expect(withDropIn.selectedPackage == triples)
    _ = try peer.saveGroupAttendance(withDropIn, in: session)
    #expect(try peer.soloPackages(clientID: jack.id).balances == [doubles: 1, triples: 0])
    #expect(try peer.attendanceLog(for: meghan.id).count == 1)
}

@Test func endingScheduledDropInPreservesEarlierPlansAndAttendance() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-01")
    try practice.setPricing(in: store)
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let first = try practice.time("2026-11-26")
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    let draft = try store.previewScheduledDropIn(slotID: slot.id, person: .guest,
        startDate: first.civilDate, ending: .through("2026-12-17"), id: UUID())
    #expect(draft.visits.count == 4)
    try store.saveScheduledDropIn(draft)
    let early = try store.bookStandingVisit(slotID: slot.id, on: first.start)
    let bookedLater = try store.bookStandingVisit(slotID: slot.id, on: practice.time("2026-12-10").start)
    let movedEarlier = try store.move(appointmentID: bookedLater.id, to: practice.time("2026-11-27"))
    let session = try store.groupAttendanceSession(for: early)
    #expect(session.scheduledDropIns.map(\.person) == [.guest])
    let attendance = try store.previewGroupAttendance([jack.id, karen.id], guestCount: 1, in: session)
    _ = try store.saveGroupAttendance(attendance, in: session)
    try store.endScheduledDropIn(draft.schedule)
    let reopened = try practice.open(asOf: "2026-12-01")
    try reopened.endScheduledDropIn(draft.schedule)
    let saved = try #require(try reopened.scheduledDropInPlans(for: slot.seriesID).first)
    #expect(saved.visits.map(\.id) == [early.id, movedEarlier.id])
    #expect(saved.schedule.stoppedBefore == "2026-12-01")
    #expect(try reopened.groupAttendanceSession(for: early).review?.decision?.headcount == 3)
    let db = try DatabaseQueue(path: practice.database.path)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM scheduled_drop_in_stop_outbox") } == 1)
}

@Test(arguments: [false, true])
func recurringPlanAndStopCanBeDeliveredAndAcknowledgedIndependently(acknowledgeStopFirst: Bool) throws {
    let source = GroupPractice()
    let sender = try source.open()
    let host = try sender.addClient(name: "Taylor Example")
    let first = try source.time("2026-12-03")
    let slot = try sender.addStandingSlot(clientID: host.id, startingAt: first)
    let baseline = source.directory.appending(path: "Baseline.json")
    _ = try sender.exportBackup(to: baseline)
    let target = GroupPractice()
    let receiver = try target.open()
    try receiver.restoreBackup(receiver.previewRestore(from: baseline))

    let plan = try sender.previewScheduledDropIn(slotID: slot.id, person: .guest, startDate: first.civilDate,
                                                ending: .visits(3), id: UUID())
    try sender.saveScheduledDropIn(plan)
    let queue = try DatabaseQueue(path: source.database.path)
    try queue.write { try $0.execute(sql: """
        CREATE TRIGGER interrupt_stop BEFORE INSERT ON scheduled_drop_in_stop_outbox
        BEGIN SELECT RAISE(ABORT, 'interrupted stop'); END
        """) }
    #expect(throws: DatabaseError.self) { try sender.endScheduledDropIn(plan) }
    #expect(try sender.scheduledDropInPlans(for: slot.seriesID) == [plan])
    try queue.write { try $0.execute(sql: "DROP TRIGGER interrupt_stop") }
    let stopped = try sender.endScheduledDropIn(plan)
    #expect(try source.open().endScheduledDropIn(plan) == stopped)
    let stopID = try #require(try queue.read { try UUID.fetchOne($0, sql: """
        SELECT stop.id FROM scheduled_drop_in_stop stop
        JOIN scheduled_drop_in_stop_outbox pending ON pending.op_id = stop.id
        WHERE stop.schedule_id = ?
        """, arguments: [plan.id]) })
    #expect(stopID != plan.id)
    #expect(try queue.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM scheduled_drop_in_outbox") } == [plan.id])

    // Stage the immutable records themselves on the receiver, without copying either local outbox.
    let received = try DatabaseQueue(path: target.database.path)
    try received.write { db in
        try db.execute(sql: "ATTACH DATABASE ? AS sender", arguments: [source.database.path])
        try db.execute(sql: "INSERT INTO scheduled_drop_in SELECT * FROM sender.scheduled_drop_in")
    }
    #expect(try receiver.scheduledDropInPlans(for: slot.seriesID) == [plan])
    try received.write { db in
        try db.execute(sql: "INSERT INTO scheduled_drop_in_stop SELECT * FROM sender.scheduled_drop_in_stop")
    }
    #expect(try receiver.scheduledDropInPlans(for: slot.seriesID) == [stopped])
    #expect(try receiver.plannedDropIns().isEmpty)
    let firstAck = acknowledgeStopFirst ? stopID : plan.id
    let secondAck = acknowledgeStopFirst ? plan.id : stopID
    try queue.write { db in
        for id in [firstAck, secondAck] {
            try db.execute(sql: "DELETE FROM scheduled_drop_in_outbox WHERE op_id = ?", arguments: [id])
            try db.execute(sql: "DELETE FROM scheduled_drop_in_stop_outbox WHERE op_id = ?", arguments: [id])
            let pending = try UUID.fetchAll(db, sql: """
                SELECT op_id FROM scheduled_drop_in_outbox UNION ALL SELECT op_id FROM scheduled_drop_in_stop_outbox
                """)
            #expect(pending == (id == firstAck ? [secondAck] : []))
        }
    }
    #expect(try sender.endScheduledDropIn(plan) == stopped)
}

@Test func plannedAttendeesCanEndPlansOutsideTheSelectedVisit() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-01")
    let peer = try practice.open(asOf: "2026-12-01")
    try practice.setPricing(in: store)
    let host = try store.addClient(name: "Robin Example")
    let attendee = try store.addClient(name: "Meghan Example")
    let first = try practice.time("2026-11-26")
    let next = try practice.time("2026-12-03")
    let later = try practice.time("2026-12-10")
    let slot = try store.addStandingSlot(clientID: host.id, startingAt: first)
    let regular = try store.previewScheduledDropIn(slotID: slot.id, person: .client(attendee.id),
        startDate: first.civilDate, ending: .visits(3), id: UUID(), usesOwnSessions: true)
    try store.saveScheduledDropIn(regular)
    let futureGuest = try store.previewScheduledDropIn(slotID: slot.id, person: .guest,
        startDate: later.civilDate, ending: .visits(2), id: UUID())
    try store.saveScheduledDropIn(futureGuest)
    let finished = try store.bookStandingVisit(slotID: slot.id, on: first.start)
    let attendance = try store.groupAttendanceSession(for: finished)
    let outcome = try store.previewGroupAttendance([host.id, attendee.id], in: attendance)
    _ = try store.saveGroupAttendance(outcome, in: attendance)
    let visit = try #require(slot.visit(on: next.start))
    let target = PlannedAttendeesTarget.proposal(visit)
    let stale = try store.reviewPlannedAttendees(for: target)
    #expect(Set(stale.recurringPlans.map(\.id)) == [regular.id, futureGuest.id])
    #expect(stale.dropIns.map(\.id) == [regular.id])
    let savedFuture = try #require(stale.recurringPlans.first { $0.id == futureGuest.id })
    let edited = try peer.previewScheduledDropInEdit(savedFuture, from: later.civilDate, ending: .visits(1), id: UUID())
    try peer.saveScheduledDropIn(edited)
    #expect(throws: ScheduledDropInError.scheduleChanged) { try store.endScheduledDropIn(savedFuture) }
    #expect(throws: PlannedAttendeesError.visitChanged) {
        try store.savePlannedAttendees([], endingRecurring: [futureGuest.id], review: stale, id: UUID())
    }

    let fresh = try store.reviewPlannedAttendees(for: target)
    let oneTime = PlannedDropIn(person: .client(attendee.id))
    let request = UUID()
    let endings: Set<UUID> = [regular.id, futureGuest.id]
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_combined_plan_outbox BEFORE INSERT ON planned_attendees_outbox
        BEGIN SELECT RAISE(ABORT, 'interrupted'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.savePlannedAttendees([], oneTimeDropIns: [oneTime], endingRecurring: endings, review: fresh, id: request)
    }
    #expect(try peer.reviewPlannedAttendees(for: target) == fresh)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM scheduled_drop_in_stop_outbox") } == 0)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_combined_plan_outbox") }

    try store.savePlannedAttendees([], oneTimeDropIns: [oneTime], endingRecurring: endings, review: fresh, id: request)
    let reopened = try practice.open(asOf: "2026-12-01")
    try reopened.savePlannedAttendees([], oneTimeDropIns: [oneTime], endingRecurring: endings, review: fresh, id: request)
    let saved = try reopened.scheduledDropInPlans(for: slot.seriesID)
    #expect(saved.first { $0.id == regular.id }?.visits.map(\.id) == [finished.id])
    #expect(saved.first { $0.id == futureGuest.id }?.visits.isEmpty == true)
    #expect(try reopened.reviewPlannedAttendees(for: target).dropIns == [oneTime])
    #expect(try reopened.appointments().map(\.id) == [finished.id])
    #expect(try reopened.groupAttendanceSession(for: finished).review?.decision?.attendeeIDs == [host.id, attendee.id])
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM scheduled_drop_in_stop_outbox") } == 2)
}

@Test(arguments: [true, false])
func absentDropInKeepsThePlannedDatesAndUsesTheActualHeadcount(byCount: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let doubles = GroupPackage(duration: 60, people: 2)
    let triples = GroupPackage(duration: 60, people: 3)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 60, people: 2, cents: 10_000), .init(duration: 60, people: 3, cents: 12_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let meghan = try store.addClient(name: "Meghan Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let first = try practice.time("2026-12-03")
    let second = try practice.time("2026-12-10")
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: jack.id)
    let offer = try store.packagePurchaseOffer(for: account)
    for package in [doubles, triples] {
        let purchase = try #require(offer.quote(package, sessions: 1, date: first.civilDate))
        try store.recordPackagePurchase(purchase, for: account)
    }
    let ending: ScheduledDropIn.Ending = byCount ? .visits(2) : .through(second.civilDate)
    let planned = try store.previewScheduledDropIn(slotID: slot.id, person: .client(meghan.id),
        startDate: first.civilDate, ending: ending, id: UUID())
    try store.saveScheduledDropIn(planned)
    let booked = try store.bookStandingVisit(slotID: slot.id, on: first.start)
    try store.confirm(appointmentID: booked.id)
    let history = try store.bookingHistory(appointmentID: booked.id)
    let session = try store.groupAttendanceSession(for: booked)
    #expect(session.scheduledDropIns.map(\.person) == [.client(meghan.id)])
    let regulars: Set<UUID> = [jack.id, karen.id]
    let attendance = try store.previewGroupAttendance(regulars, in: session)
    #expect(attendance.selectedPackage == doubles)
    _ = try store.saveGroupAttendance(attendance, in: session)

    let reopened = try practice.open(asOf: "2026-12-31")
    #expect(try reopened.scheduledDropInPlans(for: slot.seriesID) == [planned])
    #expect(planned.visits.map(\.occurrenceDate) == [first.civilDate, second.civilDate])
    #expect(try reopened.bookingHistory(appointmentID: booked.id) == history)
    #expect(try reopened.groupAttendanceSession(for: booked).review?.decision?.attendeeIDs == regulars)
    #expect(try reopened.soloPackages(clientID: jack.id).balances == [doubles: 0, triples: 1])
    #expect(try reopened.attendanceLog(for: meghan.id).isEmpty)
}

@Test func previouslySavedDropInSkipKeepsItsPlannedDates() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    try practice.setPricing(in: store)
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let first = try practice.time("2026-12-03")
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    let plan = try store.previewScheduledDropIn(slotID: slot.id, person: .guest,
        startDate: first.civilDate, ending: .visits(2), id: UUID())
    try store.saveScheduledDropIn(plan)

    let db = try DatabaseQueue(path: practice.database.path)
    let skipID = UUID()
    let skipped = try #require(plan.visits.first)
    try db.write {
        try $0.execute(sql: "INSERT INTO scheduled_drop_in_skip VALUES (?, ?, ?)",
                       arguments: [skipID, plan.id, skipped.id])
        try $0.execute(sql: "INSERT INTO scheduled_drop_in_skip_outbox VALUES (?)", arguments: [skipID])
    }
    let reopened = try practice.open()
    let saved = try #require(try reopened.scheduledDropInPlans(for: slot.seriesID).first)
    #expect(saved.visits.map(\.occurrenceDate) == ["2026-12-10", "2026-12-17"])
    #expect(try reopened.plannedDropIns()[skipped.id] == nil)
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM scheduled_drop_in_skip_outbox") } == 1)
}

@Test func plannedAttendeesKeepConfirmedBookingsAndChargeForActualAttendance() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let singles = GroupPackage(duration: 60, people: 1)
    let doubles = GroupPackage(duration: 60, people: 2)
    let pricing = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 60, people: 1, cents: 7_500), .init(duration: 60, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [pricing])
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let time = try practice.time("2026-12-03")
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let visit = try store.bookStandingVisit(slotID: slot.id, on: time.start)
    try store.confirm(appointmentID: visit.id)
    let bookingHistory = try store.bookingHistory(appointmentID: visit.id)
    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: jack.id)
    let offer = try store.packagePurchaseOffer(for: account)
    for package in [singles, doubles] {
        let purchase = try #require(offer.quote(package, sessions: 1, date: time.civilDate))
        try store.recordPackagePurchase(purchase, for: account)
    }
    let ledgerBefore = try store.ledgerHistory()

    let target = PlannedAttendeesTarget.booking(visit)
    let original = try store.reviewPlannedAttendees(for: target)
    let karenAway: Set<PlannedAttendeeID> = [.client(karen.id)]
    let request = UUID()
    try store.savePlannedAttendees(karenAway, review: original, id: request)
    let reopened = try practice.open(asOf: "2026-12-31")
    try reopened.savePlannedAttendees(karenAway, review: original, id: request)
    #expect(try reopened.plannedAttendeeAbsences() == [visit.id: karenAway])
    #expect(try reopened.bookingHistory(appointmentID: visit.id) == bookingHistory)
    #expect(try reopened.bookingStates().first?.phase == .confirmed)
    #expect(try reopened.ledgerHistory() == ledgerBefore)
    #expect(throws: PlannedAttendeesError.visitChanged) {
        try reopened.savePlannedAttendees([.client(jack.id)], review: original, id: UUID())
    }

    let marked = try reopened.reviewPlannedAttendees(for: target)
    #expect(marked.group == group.roster)
    #expect(marked.away == karenAway)
    try reopened.savePlannedAttendees([], review: marked, id: UUID())
    #expect(try reopened.plannedAttendeeAbsences().isEmpty)
    let restored = try reopened.reviewPlannedAttendees(for: target)
    #expect(restored.away.isEmpty)
    let staleAttendance = try reopened.groupAttendanceSession(for: visit)
    try reopened.savePlannedAttendees(karenAway, review: restored, id: UUID())
    #expect(throws: AttendanceError.outcomeChanged) {
        try reopened.previewGroupAttendance([jack.id, karen.id], in: staleAttendance)
    }
    let session = try reopened.groupAttendanceSession(for: visit)
    #expect(session.plannedAway == karenAway)
    #expect(try reopened.previewGroupAttendance([jack.id], in: session).selectedPackage == singles)
    let actual = try reopened.previewGroupAttendance([jack.id, karen.id], in: session)
    #expect(actual.selectedPackage == doubles)
    _ = try reopened.saveGroupAttendance(actual, in: session)
    #expect(try reopened.soloPackages(clientID: jack.id).balances == [singles: 1, doubles: 0])
    #expect(try reopened.attendanceLog(for: karen.id).count == 1)
    #expect(throws: BookingError.visitHasRecordedOutcome) { try reopened.reviewPlannedAttendees(for: target) }
}

@Test func aPlannedAwayDropInFollowsTheProposalThroughBookingAndMoves() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    try practice.setPricing(in: store)
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let meghan = try store.addClient(name: "Meghan Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let time = try practice.time("2026-12-03")
    let next = try practice.time("2026-12-10")
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    for person in [DropInPerson.client(meghan.id), .guest] {
        let plan = try store.previewScheduledDropIn(slotID: slot.id, person: person, startDate: time.civilDate,
                                                  ending: .visits(2), id: UUID())
        try store.saveScheduledDropIn(plan)
    }
    let proposal = try #require(slot.visit(on: time.start))
    let before = try store.scheduledDropInPlans(for: slot.seriesID)
    let review = try store.reviewPlannedAttendees(for: .proposal(proposal))
    let away = Set(review.dropIns.map(\.attendeeID))
    #expect(away.count == 2)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write {
        try $0.execute(sql: """
            CREATE TRIGGER fail_planned_attendees BEFORE INSERT ON planned_attendees_outbox
            BEGIN SELECT RAISE(ABORT, 'interrupted planning save'); END
            """)
    }
    let request = UUID()
    #expect(throws: DatabaseError.self) { try store.savePlannedAttendees(away, review: review, id: request) }
    #expect(try store.plannedAttendeeAbsences().isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_planned_attendees") }
    try store.savePlannedAttendees(away, review: review, id: request)
    #expect(try store.appointments().isEmpty)
    let booked = try store.bookStandingVisit(slotID: slot.id, on: time.start)
    let moved = try store.move(appointmentID: booked.id, to: practice.time("2026-12-04"))

    let reopened = try practice.open(asOf: "2026-12-31")
    let movedReview = try reopened.reviewPlannedAttendees(for: .booking(moved))
    #expect(movedReview.away == away)
    #expect(try reopened.groupAttendanceSession(for: moved).plannedAway == away)
    #expect(try reopened.plannedAttendeeAbsences() == [booked.id: away])
    let later = try #require(slot.visit(on: next.start))
    #expect(try reopened.reviewPlannedAttendees(for: .proposal(later)).away.isEmpty)
    let after = try reopened.scheduledDropInPlans(for: slot.seriesID)
    #expect(before.map { $0.visits.map(\.id) } == after.map { $0.visits.map(\.id) })
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM planned_attendees_outbox") } == 1)
}

@Test func oneTimeDropInsFollowOneVisitAndOnlyChargeForActualAttendance() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let three = GroupPackage(duration: 60, people: 3)
    let pricing = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name,
                                      prices: [.init(duration: 60, people: 3, cents: 12_000)])
    try practice.setPricing(in: store, plans: [pricing])
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let meghan = try store.addClient(name: "Meghan Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let first = try practice.time("2026-11-30")
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    let proposal = try #require(slot.visit(on: first.start))
    let next = try #require(slot.visit(on: practice.time("2026-12-07").start))
    let target = PlannedAttendeesTarget.proposal(proposal)
    let review = try store.reviewPlannedAttendees(for: target)
    let named = PlannedDropIn(person: .client(meghan.id))
    let guest = PlannedDropIn(person: .guest)
    let away: Set<PlannedAttendeeID> = [.client(karen.id)]
    #expect(throws: PlannedAttendeesError.invalidAttendee) {
        try store.savePlannedAttendees([], oneTimeDropIns: [.init(person: .client(jack.id))], review: review, id: UUID())
    }
    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: jack.id)
    let purchase = try #require(try store.packagePurchaseOffer(for: account).quote(three, sessions: 1, date: first.civilDate))
    try store.recordPackagePurchase(purchase, for: account)
    let ledgerBefore = try store.ledgerHistory()
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write {
        try $0.execute(sql: """
            CREATE TRIGGER fail_one_time_drop_in BEFORE INSERT ON planned_attendees_outbox
            BEGIN SELECT RAISE(ABORT, 'interrupted planning save'); END
            """)
    }
    let request = UUID()
    #expect(throws: DatabaseError.self) {
        try store.savePlannedAttendees(away, oneTimeDropIns: [named, guest], review: review, id: request)
    }
    #expect(try store.reviewPlannedAttendees(for: target) == review)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_one_time_drop_in") }
    try store.savePlannedAttendees(away, oneTimeDropIns: [named, guest], review: review, id: request)
    let peer = try practice.open(asOf: "2026-12-12")
    try peer.savePlannedAttendees(away, oneTimeDropIns: [named, guest], review: review, id: request)
    #expect(throws: PlannedAttendeesError.visitChanged) {
        try peer.savePlannedAttendees([], oneTimeDropIns: [guest], review: review, id: UUID())
    }
    #expect(try peer.plannedDropIns() == [proposal.id: [named, guest]])
    #expect(try peer.reviewPlannedAttendees(for: .proposal(next)).dropIns.isEmpty)
    #expect(try peer.appointments().isEmpty)
    #expect(try peer.ledgerHistory() == ledgerBefore)

    let booked = try store.bookStandingVisit(slotID: slot.id, on: first.start)
    try store.confirm(appointmentID: booked.id)
    let moved = try store.move(appointmentID: booked.id, to: practice.time("2026-12-02"))
    let movedReview = try peer.reviewPlannedAttendees(for: .booking(moved))
    #expect(movedReview.id == proposal.id)
    #expect(movedReview.oneTimeDropIns == [named, guest])
    #expect(movedReview.away == away)
    #expect(moved.group == group.roster)
    let session = try peer.groupAttendanceSession(for: moved)
    #expect(session.scheduledDropIns == [named, guest])
    try peer.savePlannedAttendees(away, oneTimeDropIns: [named], review: movedReview, id: UUID())
    #expect(throws: AttendanceError.outcomeChanged) {
        try peer.previewGroupAttendance([jack.id, meghan.id], guestCount: 1, in: session)
    }
    let refreshed = try peer.groupAttendanceSession(for: moved)
    #expect(refreshed.scheduledDropIns == [named])
    let actual = try peer.previewGroupAttendance([jack.id, karen.id, meghan.id], in: refreshed)
    #expect(actual.selectedPackage == three)
    _ = try peer.saveGroupAttendance(actual, in: refreshed)
    #expect(try peer.attendanceLog(for: meghan.id).count == 1)
    #expect(try peer.soloPackages(clientID: jack.id).balances == [three: 0])
    #expect(throws: BookingError.visitHasRecordedOutcome) {
        try peer.reviewPlannedAttendees(for: .booking(moved))
    }
}

@Test func weeklyGroupAttendanceSavesTheVisitAndOutcomeTogether() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    try practice.setPricing(in: store)
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let guestClient = try store.addClient(name: "Meghan Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let time = try practice.time("2026-11-30")
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let visit = try #require(slot.visit(on: time.start))
    let plan = try store.reviewPlannedAttendees(for: .proposal(visit))
    let dropIn = PlannedDropIn(person: .client(guestClient.id))
    try store.savePlannedAttendees([.client(karen.id)], oneTimeDropIns: [dropIn], review: plan, id: UUID())
    let session = try store.groupAttendanceSession(for: visit)
    #expect(session.scheduledDropIns == [dropIn])
    #expect(session.plannedAway == [.client(karen.id)])
    let preview = try store.previewGroupAttendance([jack.id, guestClient.id], in: session)
    #expect(try store.appointments().isEmpty)
    #expect(try store.sessionLog(for: guestClient.id).isEmpty)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write {
        try $0.execute(sql: """
            CREATE TRIGGER fail_direct_attendance BEFORE INSERT ON ledger_outbox
            BEGIN SELECT RAISE(ABORT, 'interrupted attendance save'); END
            """)
    }
    let request = UUID()
    #expect(throws: DatabaseError.self) { try store.saveGroupAttendance(preview, in: session, id: request) }
    #expect(try store.bookingHistory(appointmentID: visit.id).isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_direct_attendance") }
    _ = try store.saveGroupAttendance(preview, in: session, id: request)
    let reopened = try practice.open(asOf: "2026-12-15")
    _ = try reopened.saveGroupAttendance(preview, in: session, id: request)
    let saved = try #require(try reopened.groupAttendanceReviews()[visit.id]?.settled)
    #expect(saved.decision?.attendeeIDs == [jack.id, guestClient.id])
    #expect(saved.bookingHeads.count == 1)
    #expect(try reopened.bookingHistory(appointmentID: visit.id).map(\.id) == Array(saved.bookingHeads))
    #expect(try reopened.sessionLog(for: guestClient.id).count == 1)
    #expect(try reopened.sessionLog(for: karen.id).isEmpty)
    let next = try #require(slot.visit(on: practice.time("2026-12-07").start))
    #expect(try reopened.bookingHistory(appointmentID: next.id).isEmpty)
    #expect(try reopened.reviewPlannedAttendees(for: .proposal(next)).dropIns.isEmpty)
}

@Test func weeklySoloVisitsCanMoveSkipLockAndRecordAttendanceDirectly() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let client = try store.addClient(name: "Robin Example")
    let other = try store.addClient(name: "Jamie Example")
    let start = try practice.time("2026-11-30")
    let slot = try store.addStandingSlot(clientID: client.id, startingAt: start)
    let first = try #require(slot.visit(on: start.start))
    let second = try #require(slot.visit(on: practice.time("2026-12-07").start))
    let third = try #require(slot.visit(on: practice.time("2026-12-14").start))
    let fourth = try #require(slot.visit(on: practice.time("2026-12-21").start))
    let target = try practice.time("2026-11-30", minute: 960)
    let displaced = try store.book(clientID: other.id, at: target)
    let move = try store.previewStandingVisitMove(first, to: target)
    #expect(move.changes.map(\.appointment.id) == [first.id, displaced.id])
    #expect(try store.bookingHistory(appointmentID: first.id).isEmpty)
    try store.confirm(appointmentID: displaced.id)
    #expect(throws: BookingError.confirmedVisitLocked) { try store.saveBookingMove(move) }
    try store.setBookingConfirmation(false, for: displaced)
    let refreshed = try store.previewStandingVisitMove(first, to: target)
    #expect(try store.saveBookingMove(refreshed).first?.time == target)
    try store.cancelStandingVisit(slotID: slot.id, on: try #require(second.time?.start), reason: "Skipped",
                                  expectedProposal: second)
    let locked = try store.lockStandingVisit(third)
    #expect(try store.bookingStates().first(where: { $0.id == locked.id })?.phase == .confirmed)
    try store.setBookingConfirmation(false, for: locked)
    #expect(try store.bookingStates().first(where: { $0.id == locked.id })?.phase == .scheduled)
    let request = UUID()
    let input = AttendanceInput(.attended)
    let recorded = try store.recordStandingAttendance(input, for: fourth, id: request)
    let reopened = try practice.open(asOf: "2026-12-31")
    #expect(try reopened.recordStandingAttendance(input, for: fourth, id: request) == recorded)
    #expect(try reopened.sessionLog(for: client.id).count == 1)
    #expect(try reopened.bookingHistory(appointmentID: second.id).first?.isCancelled == true)
    #expect(try reopened.bookingHistory(appointmentID: first.id).first?.occurrenceDate == first.civilDate)
    let later = try #require(slot.visit(on: practice.time("2026-12-28").start))
    #expect(try reopened.bookingHistory(appointmentID: later.id).isEmpty)
}

@Test func plannedAttendeesCanStageEditAndRemoveOneOccurrenceOfARecurringGuest() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-11-26")
    try practice.setPricing(in: store)
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let meghan = try store.addClient(name: "Meghan Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id], defaults: practice.defaults)
    let start = try practice.time("2026-11-30")
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: start)
    let first = try #require(slot.visit(on: start.start))
    let second = try #require(slot.visit(on: practice.time("2026-12-07").start))
    let third = try #require(slot.visit(on: practice.time("2026-12-14").start))
    let fourth = try #require(slot.visit(on: practice.time("2026-12-21").start))
    let initial = try store.reviewPlannedAttendees(for: .proposal(first))
    let recurring = try store.previewScheduledDropIn(slotID: slot.id, person: .guest, startDate: first.civilDate,
                                                     ending: .visits(3), id: UUID())
    #expect(try store.plannedDropIns().isEmpty)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write {
        try $0.execute(sql: """
            CREATE TRIGGER fail_attendee_plan BEFORE INSERT ON planned_attendees_outbox
            BEGIN SELECT RAISE(ABORT, 'interrupted planned attendee save'); END
            """)
    }
    let create = UUID()
    #expect(throws: DatabaseError.self) {
        try store.savePlannedAttendees([], recurringChanges: [recurring], review: initial, id: create)
    }
    #expect(try store.scheduledDropInPlans(for: slot.seriesID).isEmpty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_attendee_plan") }
    try store.savePlannedAttendees([], recurringChanges: [recurring], review: initial, id: create)
    try store.savePlannedAttendees([], recurringChanges: [recurring], review: initial, id: create)

    let booked = try store.bookStandingVisit(slotID: slot.id, on: try #require(second.time?.start))
    let moved = try store.move(appointmentID: booked.id, to: practice.time("2026-12-08"))
    let review = try store.reviewPlannedAttendees(for: .booking(moved))
    let original = try #require(review.recurringPlans.first)
    let edit = try store.previewScheduledDropInEdit(original, from: second.civilDate,
                                                     ending: .through(fourth.civilDate), id: UUID())
    #expect(edit.visits.map(\.id) == [second.id, third.id, fourth.id])
    #expect(edit.visits.first?.time == moved.time)
    let named = PlannedDropIn(person: .client(meghan.id))
    let request = UUID()
    try store.savePlannedAttendees([], oneTimeDropIns: [named], recurringChanges: [edit], removedRecurring: [original.id],
                                   review: review, id: request)
    let reopened = try practice.open(asOf: "2026-12-09")
    try reopened.savePlannedAttendees([], oneTimeDropIns: [named], recurringChanges: [edit], removedRecurring: [original.id],
                                      review: review, id: request)
    #expect(throws: PlannedAttendeesError.visitChanged) {
        try reopened.savePlannedAttendees([], recurringChanges: [edit], review: review, id: UUID())
    }
    let saved = try #require(try reopened.scheduledDropInPlans(for: slot.seriesID).first)
    #expect(saved.id == original.id)
    #expect(saved.visits.map(\.id) == [first.id, second.id, third.id, fourth.id])
    let projected = try reopened.plannedDropIns()
    #expect(projected[second.id] == [named])
    for visit in [first, third, fourth] {
        #expect(projected[visit.id] == [.init(id: original.id, person: .guest)])
    }
    #expect(try reopened.groupAttendanceSession(for: moved).scheduledDropIns == [named])
    #expect(try db.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM scheduled_drop_in_revision_outbox") } == 1)
}

@Test func attendeeShortfallsStayPersonalAndCanBeSettledWithoutChargingTheGroupAgain() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 60, people: 1, cents: 7_500), .init(duration: 60, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let host = try store.addClient(name: "Jack Example")
    let free = try store.addClientProfile(name: "Karen Example", details: .init(noCharge: true))
    let attendee = try store.addClient(name: "Meghan Example")
    let partner = try store.addClient(name: "Robin Example")
    let group = try store.createClientGroup(memberIDs: [host.id, free.client.id], defaults: practice.defaults)
    let attendeeGroup = try store.createClientGroup(memberIDs: [attendee.id, partner.id], defaults: practice.defaults)
    let first = try practice.time("2026-11-30")
    let second = try practice.time("2026-12-07")
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
    let package = GroupPackage(duration: 60, people: 1)
    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: host.id)
    let hostOffer = try store.packagePurchaseOffer(for: account)
    let hostPurchase = try #require(hostOffer.quote(package, sessions: 2, date: first.civilDate))
    try store.recordPackagePurchase(hostPurchase, for: account)
    let personalOffer = try store.groupPurchaseOffer(for: attendee.id, personal: true)
    #expect(personalOffer.group == nil)
    #expect(try store.groupPurchaseOffer(for: attendee.id).group == attendeeGroup)
    let personalPurchase = try #require(personalOffer.quote(package, sessions: 1, date: first.civilDate))
    let personalID = UUID()
    try store.recordGroupPurchase(personalPurchase, for: attendee.id, id: personalID, personal: true)

    let visit = try #require(slot.visit(on: first.start))
    let planned = try store.reviewPlannedAttendees(for: .proposal(visit))
    let dropIn = PlannedDropIn(person: .client(attendee.id), usesOwnSessions: true)
    try store.savePlannedAttendees([], oneTimeDropIns: [dropIn], review: planned, id: UUID())
    let recurring = try store.previewScheduledDropIn(slotID: slot.id, person: .client(attendee.id), startDate: second.civilDate,
                                                      ending: .visits(2), id: UUID(), usesOwnSessions: true)
    try store.saveScheduledDropIn(recurring)
    #expect(try store.soloPackages(clientID: attendee.id).balances == [package: 1])
    let session = try store.groupAttendanceSession(for: visit)
    let people: Set<UUID> = [host.id, free.client.id, attendee.id]
    let use = try store.previewGroupAttendance(people, in: session)
    #expect(use.operation.decision?.headcount == 3)
    #expect(use.operation.decision?.billedHeadcount == 1)
    #expect(use.operation.decision?.attendeePayments == [free.client.id: .noCharge, attendee.id: .prepaid(personalID)])
    let request = UUID()
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write {
        try $0.execute(sql: """
            CREATE TRIGGER fail_attendee_billing BEFORE INSERT ON ledger_outbox
            BEGIN SELECT RAISE(ABORT, 'interrupted attendance save'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.saveGroupAttendance(use, in: session, id: request) }
    #expect(try store.bookingHistory(appointmentID: visit.id).isEmpty)
    #expect(try store.soloPackages(clientID: attendee.id).balances == [package: 1])
    #expect(try store.soloPackages(clientID: host.id).balances == [package: 2])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_attendee_billing") }
    _ = try store.saveGroupAttendance(use, in: session, id: request)
    _ = try store.saveGroupAttendance(use, in: session, id: request)
    #expect(try store.soloPackages(clientID: attendee.id).balances == [package: 0])
    #expect(try store.soloPackages(clientID: host.id).balances == [package: 1])

    let booked = try store.bookStandingVisit(slotID: slot.id, on: second.start)
    let withShortfall = try store.groupAttendanceSession(for: booked)
    #expect(withShortfall.scheduledDropIns.first?.usesOwnSessions == true)
    let short = try store.previewGroupAttendance(people, in: withShortfall)
    #expect(short.operation.decision?.billedHeadcount == 1)
    #expect(short.operation.decision?.attendeesNeedingPayment == [attendee.id])
    _ = try store.saveGroupAttendance(short, in: withShortfall)
    let reopened = try practice.open(asOf: "2026-12-31")
    let unpaid = try reopened.groupAttendanceSession(for: booked)
    #expect(try reopened.previewGroupPersonalSession(for: attendee.id, in: unpaid).appliesAvailablePersonalSession == false)
    let laterID = UUID()
    let laterPurchase = try #require(personalOffer.quote(package, sessions: 1, date: "2026-12-08"))
    try reopened.recordGroupPurchase(laterPurchase, for: attendee.id, id: laterID, personal: true)
    let apply = try reopened.previewGroupPersonalSession(for: attendee.id, in: unpaid)
    #expect(apply.appliesAvailablePersonalSession)
    #expect(apply.operation.decision?.purchaseID == short.operation.decision?.purchaseID)
    _ = try reopened.saveGroupAttendance(apply, in: unpaid)
    #expect(try reopened.soloPackages(clientID: host.id).balances == [package: 0])
    #expect(try reopened.groupPackages(groupID: attendeeGroup.id).balances.isEmpty)
    #expect(try reopened.soloPackages(clientID: attendee.id).balances == [package: 0])
    let correction = try reopened.groupAttendanceSession(for: booked)
    let withoutAttendee = try reopened.previewGroupAttendance(people.subtracting([attendee.id]), in: correction)
    #expect(withoutAttendee.operation.decision?.purchaseID == short.operation.decision?.purchaseID)
    _ = try reopened.saveGroupAttendance(withoutAttendee, in: correction)
    #expect(try reopened.soloPackages(clientID: attendee.id).balances == [package: 1])
    #expect(try reopened.soloPackages(clientID: host.id).balances == [package: 0])
    #expect(try reopened.attendanceLog(for: free.client.id).count == 2)
}

@Test func noChargeSoloAttendanceKeepsItsTermsThroughProfileChangesAndCorrections() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let pricing = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name,
                                       prices: [.init(duration: 60, people: 1, cents: 7_500)])
    try practice.setPricing(in: store, plans: [pricing])
    let client = try store.addClientProfile(name: "Robin Example", details: .init(noCharge: true))
    let time = try practice.time("2026-12-07")
    let package = GroupPackage(duration: 60, people: 1)
    let purchase = try #require(try store.groupPurchaseOffer(for: client.client.id).quote(package, sessions: 1, date: time.civilDate))
    try store.recordGroupPurchase(purchase, for: client.client.id)
    let booking = try store.book(clientID: client.client.id, at: time)
    try store.recordAttendance(.init(.attended), appointmentID: booking.id)
    let saved = try #require(try store.attendanceReview(appointmentID: booking.id).decision)
    #expect(saved.noCharge == true)
    #expect(saved.quarterUnits == 0)
    #expect(saved.value == 0)
    #expect(try store.soloPackages(clientID: client.client.id).balances == [package: 1])
    try store.updateClientProfile(clientID: client.client.id, expectedRevisionID: client.revisionID,
                                  name: client.client.name, details: .init())
    let correction = try #require(try store.previewAttendanceCorrections(for: booking, replacements: [.init(.attended)]).first)
    #expect(correction.impact.proposed?.noCharge == true)
    let next = try store.book(clientID: client.client.id, at: practice.time("2026-12-14"))
    try store.recordAttendance(.init(.attended), appointmentID: next.id)
    #expect(try store.attendanceReview(appointmentID: next.id).decision?.packagePayment?.purchaseID != nil)
    #expect(try store.attendanceReview(appointmentID: booking.id).decision == saved)
}

@Test func paymentTrackingOffSupportsBookingGroupsAndGuestsWithoutConfiguredPricing() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    #expect(try store.tracksPayments())
    try store.setTracksPayments(false)
    #expect(try !store.tracksPayments())
    #expect(try store.sessionPricing().revisionID == nil)
    let host = try store.addClient(name: "Avery Example")
    let member = try store.addClient(name: "Robin Example")
    let dropIn = try store.addClient(name: "Cameron Example")
    #expect(try store.groupSchedulingOptions(clientID: host.id, groupID: nil).defaultDuration == 60)
    let group = try store.createClientGroup(memberIDs: [host.id, member.id], defaults: .init(duration: 45))
    let start = try practice.time("2026-12-01", duration: 45)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: start)
    let booking = try store.bookStandingVisit(slotID: slot.id, on: start.start)
    let solo = try store.book(clientID: host.id, at: practice.time("2026-12-02"))
    let missed = try store.book(clientID: member.id, at: practice.time("2026-12-03"))
    let cancelled = try store.book(clientID: member.id, at: practice.time("2026-12-04"))
    try store.recordAttendance(.init(.attended), appointmentID: solo.id)
    try store.recordAttendance(.init(.noShow), appointmentID: missed.id)
    let cancellation = try store.bookingStates().first { $0.id == cancelled.id }
    try store.cancelBookingRecordingOutcome(appointmentID: cancelled.id, reason: "Client cancelled",
        outcome: .init(.lateCancellation), expectedBookingHeads: #require(cancellation).headIDs)
    let session = try store.groupAttendanceSession(for: booking)
    let selected: Set<UUID> = [host.id, member.id, dropIn.id]
    let preview = try store.previewGroupAttendance(selected, guestCount: 2, additionalOwnSessions: [dropIn.id], in: session)
    _ = try store.saveGroupAttendance(preview, in: session)
    let decision = try #require(try store.groupAttendanceReviews()[booking.id]?.decision)
    #expect(decision.attendeeIDs == selected)
    #expect(decision.guestCount == 2 && decision.noChargeGuestCount == 2)
    #expect(decision.billedHeadcount == 0 && decision.purchaseID == nil)
    #expect(try store.attendanceLog(for: dropIn.id).count == 1)
    for visit in [solo, missed, cancelled] {
        let result = try #require(try store.attendanceReview(appointmentID: visit.id).decision)
        #expect(result.noCharge == true && result.quarterUnits == 0 && result.value == 0)
    }
    #expect(try store.sessionAttentionSummary().clientIDs.isEmpty)
    #expect(try store.sessionPricing().revisionID == nil)

    let reopened = try practice.open(asOf: "2026-12-31")
    #expect(try !reopened.tracksPayments())
    try reopened.setTracksPayments(true)
    let correction = try reopened.groupAttendanceSession(for: booking)
    let corrected = try reopened.previewGroupAttendance(selected, guestCount: 3, in: correction)
    #expect(corrected.operation.decision?.billedHeadcount == 0)
    #expect(corrected.operation.decision?.noChargeGuestCount == 3)
    _ = try reopened.saveGroupAttendance(corrected, in: correction)
    #expect(try reopened.groupAttendanceReviews()[booking.id]?.decision?.wasRecordedWithPaymentsOff == true)
}

@Test func paymentTrackingOffPreservesPaidHistoryAndSeparatesOldPaymentIssues() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 8_000)])
    try practice.setPricing(in: store, plans: [plan])
    let client = try store.addClient(name: "Avery Example")
    let package = GroupPackage(duration: 60, people: 1)
    let account = PackagePurchaseAccount.personal(client.id)
    let receipt = try #require(try store.packagePurchaseOffer(for: account).quote(package, sessions: 1, date: "2026-12-01"))
    let receiptID = UUID()
    try store.recordPackagePurchase(receipt, for: account, id: receiptID)
    let paid = try store.book(clientID: client.id, at: practice.time("2026-12-03"))
    let unpaid = try store.book(clientID: client.id, at: practice.time("2026-12-04"))
    let bookedBeforeSwitch = try store.book(clientID: client.id, at: practice.time("2026-12-05"))
    let soloMissed = try store.book(clientID: client.id, at: practice.time("2026-12-06"))
    try store.recordAttendance(.init(.noShow), appointmentID: soloMissed.id)
    let partner = try store.addClient(name: "Robin Example")
    let roster: Set<UUID> = [client.id, partner.id]
    let group = try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: .init(duration: 60))
    let groupMissed = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                     at: practice.time("2026-12-07"))
    let initialGroupAttendance = try store.groupAttendanceSession(for: groupMissed)
    let noShow = try store.previewGroupAttendance([], in: initialGroupAttendance)
    _ = try store.saveGroupAttendance(noShow, in: initialGroupAttendance)
    let input = AttendanceInput(.attended)
    for visit in [paid, unpaid] { try store.recordAttendance(input, appointmentID: visit.id) }
    let stale = try #require(try store.previewAttendance(input, appointmentID: bookedBeforeSwitch.id).proposed)
    #expect(stale.packagePayment == .needsPayment)

    try store.setTracksPayments(false)
    let heads = try #require(try store.bookingStates().first { $0.id == bookedBeforeSwitch.id }).headIDs
    #expect(throws: AttendanceError.outcomeChanged) {
        try store.recordAttendance(input, appointmentID: bookedBeforeSwitch.id, expectedBookingHeads: heads,
                                   expectedDecision: stale, id: UUID())
    }
    try store.recordAttendance(input, appointmentID: bookedBeforeSwitch.id)
    let soloReview = try store.attendanceReview(appointmentID: soloMissed.id)
    try store.correctAttendance(appointmentID: soloMissed.id, expectedHeads: soloReview.headIDs, replacement: input,
                                note: "Corrected the no-show")
    #expect(try store.attendanceReview(appointmentID: soloMissed.id).decision?.noCharge == true)
    let groupReview = try store.groupAttendanceSession(for: groupMissed)
    let correctedGroupAttendance = try store.previewGroupAttendance(roster, guestCount: 1, in: groupReview)
    #expect(correctedGroupAttendance.operation.decision?.billedHeadcount == 0)
    _ = try store.saveGroupAttendance(correctedGroupAttendance, in: groupReview)
    #expect(try store.sessionAttentionSummary().clientIDs.isEmpty)
    let billingHistory = try store.sessionVisits(for: client.id, projecting: [], includingBilling: true)
    #expect(billingHistory.first { $0.id == unpaid.id }?.issues.contains(.needsPayment) == true)
    #expect(try store.hasBillingHistory(for: client.id))
    #expect(try store.attendanceReview(appointmentID: paid.id).decision?.packagePayment == .prepaid(receiptID))
    #expect(try store.soloPackages(clientID: client.id).balances[package] == 0)

    try store.setTracksPayments(true)
    #expect(try store.sessionAttentionSummary().clientIDs == [client.id])
    #expect(try store.attendanceReview(appointmentID: bookedBeforeSwitch.id).decision?.noCharge == true)
    #expect(try store.clientProfile(id: client.id).details.soloPricingPlanID == plan.id)
}

@Test func personalCreditsAreSharedBetweenSoloAndGroupAttendanceClaims() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let pricing = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name,
                                       prices: [.init(duration: 60, people: 1, cents: 7_500)])
    try practice.setPricing(in: store, plans: [pricing])
    let host = try store.addClientProfile(name: "Jack Example", details: .init(noCharge: true)).client
    let partner = try store.addClient(name: "Karen Example")
    let attendee = try store.addClient(name: "Meghan Example")
    let group = try store.createClientGroup(memberIDs: [host.id, partner.id], defaults: practice.defaults)
    let time = try practice.time("2026-11-30")
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    let visit = try #require(slot.visit(on: time.start))
    let plan = try store.reviewPlannedAttendees(for: .proposal(visit))
    try store.savePlannedAttendees([], oneTimeDropIns: [.init(person: .client(attendee.id), usesOwnSessions: true)],
                                   review: plan, id: UUID())
    let booked = try store.bookStandingVisit(slotID: slot.id, on: time.start)
    let solo = try store.book(clientID: attendee.id, at: practice.time("2026-12-01"))
    let package = GroupPackage(duration: 60, people: 1)
    let purchase = try #require(try store.groupPurchaseOffer(for: attendee.id).quote(package, sessions: 1, date: time.civilDate))
    try store.recordGroupPurchase(purchase, for: attendee.id)
    let session = try store.groupAttendanceSession(for: booked)
    let people: Set<UUID> = [host.id, attendee.id]
    let beforeSolo = try store.previewGroupAttendance(people, in: session)
    #expect(beforeSolo.operation.decision?.attendeePayments[attendee.id]?.purchaseID != nil)
    try store.recordAttendance(.init(.attended), appointmentID: solo.id)
    guard case .review(let updated) = try store.saveGroupAttendance(beforeSolo, in: session) else {
        Issue.record("A stale personal balance must require review.")
        return
    }
    #expect(updated.operation.decision?.attendeePayments[attendee.id] == .needsPayment)
    #expect(updated.operation.decision?.needsPayment == false)
    #expect(try store.groupAttendanceReviews()[booked.id] == nil)

    let competing = LedgerEntry(clientID: nil, recordedAt: try practice.time("2026-12-31").start,
                                fact: .groupAttendance(beforeSolo.operation))
    try store.replayLedgerEntries([competing, competing])
    #expect(try store.groupAttendanceReviews()[booked.id]?.hasPackageConflict == true)
    #expect(try store.attendanceReview(appointmentID: solo.id).hasLedgerConflict)
    let disputed = try store.groupAttendanceSession(for: booked)
    let correction = try store.previewGroupAttendance(people, in: disputed)
    #expect(correction.operation.decision?.attendeePayments[attendee.id] == .needsPayment)
    _ = try store.saveGroupAttendance(correction, in: disputed)
    #expect(try store.groupAttendanceReviews()[booked.id]?.needsReview == false)
    #expect(try !store.attendanceReview(appointmentID: solo.id).hasLedgerConflict)
    #expect(try store.soloPackages(clientID: attendee.id).balances == [package: 0])
}

@Test func dropInsOnAnExistingSoloBookingBillTheHostAndKeepPersonalShortfallsSeparate() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 60, people: 1, cents: 7_500), .init(duration: 60, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let host = try store.addClient(name: "Robin Example")
    let dropIn = try store.addClient(name: "Meghan Example")
    let time = try practice.time("2026-11-30")
    let booking = try store.book(clientID: host.id, at: time)
    let initial = try store.bookingHistory(appointmentID: booking.id)
    let doubles = GroupPackage(duration: 60, people: 2)
    let hostPurchase = try #require(try store.groupPurchaseOffer(for: host.id).quote(doubles, sessions: 1, date: time.civilDate))
    let hostPurchaseID = UUID()
    try store.recordGroupPurchase(hostPurchase, for: host.id, id: hostPurchaseID)
    let review = try store.reviewPlannedAttendees(for: .booking(booking))
    #expect(review.group.members.map(\.id) == [host.id])
    let named = PlannedDropIn(person: .client(dropIn.id), usesOwnSessions: true)
    try store.savePlannedAttendees([], oneTimeDropIns: [named], review: review, id: UUID())
    #expect(try store.bookingHistory(appointmentID: booking.id) == initial)
    let session = try store.groupAttendanceSession(for: booking)
    let preview = try store.previewGroupAttendance([host.id, dropIn.id], guestCount: 1, in: session)
    #expect(preview.operation.decision?.headcount == 3)
    #expect(preview.operation.decision?.billedHeadcount == 2)
    #expect(preview.operation.decision?.purchaseID == hostPurchaseID)
    #expect(preview.operation.decision?.attendeesNeedingPayment == [dropIn.id])
    let requestID = UUID()
    _ = try store.saveGroupAttendance(preview, in: session, id: requestID)
    let reopened = try practice.open(asOf: "2026-12-31")
    _ = try reopened.saveGroupAttendance(preview, in: session, id: requestID)
    #expect(try reopened.soloPackages(clientID: host.id).balances == [doubles: 0])
    #expect(try reopened.soloPackages(clientID: dropIn.id).balances.isEmpty)
    #expect(try reopened.sessionLog(for: dropIn.id).first?.activity == .groupVisit(preview.operation))
    #expect(try reopened.clientGroups().isEmpty)
    #expect(throws: AttendanceError.outcomeNeedsReview) {
        try reopened.recordAttendance(.init(.attended), appointmentID: booking.id)
    }
    #expect(throws: BookingError.visitHasRecordedOutcome) {
        try reopened.move(appointmentID: booking.id, to: practice.time("2026-12-01"))
    }
    let corrected = try reopened.groupAttendanceSession(for: booking)
    let clear = try reopened.previewGroupAttendance(nil, in: corrected)
    _ = try reopened.saveGroupAttendance(clear, in: corrected)
    #expect(try reopened.soloPackages(clientID: host.id).balances == [doubles: 1])
    let cleared = try #require(try reopened.groupAttendanceReviews()[booking.id])
    #expect(!cleared.blocksBookingEdit)

    try reopened.savePlannedAttendees([], oneTimeDropIns: [],
                                     review: reopened.reviewPlannedAttendees(for: .booking(booking)), id: UUID())
    _ = try reopened.recordAttendance(.init(.noShow), for: booking)
    let restored = try practice.open(asOf: "2026-12-31")
    #expect(try restored.attendanceReview(appointmentID: booking.id).decision?.kind == .noShow)
    #expect(try restored.groupAttendanceReviews()[booking.id] == cleared)
    #expect(try restored.soloPackages(clientID: host.id).balances == [doubles: 1])

    let competing = GroupAttendanceOperation(appointmentID: booking.id, roster: session.roster, scheduled: time,
        bookingHeads: session.bookingHeads, predecessors: cleared.headIDs,
        decision: preview.operation.decision, soloHostID: host.id)
    try restored.replayLedgerEntries([
        LedgerEntry(clientID: nil, recordedAt: try practice.time("2026-12-30").start, fact: .groupAttendance(competing)),
    ])
    #expect(try restored.groupAttendanceReviews()[booking.id]?.hasPendingOperations == true)
    #expect(try restored.soloPackages(clientID: host.id).balances == [doubles: 1])
}

@Test(arguments: [false, true])
func quickSoloAttendanceRechecksThePlannedRosterBeforeCharging(booked: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let peer = try practice.open(asOf: "2026-12-31")
    let plan = SessionPricing.Plan(id: practice.plan.id, name: "Regular Example", prices: [
        .init(duration: 60, people: 1, cents: 7_500), .init(duration: 60, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let host = try store.addClient(name: "Robin Example")
    let time = try practice.time("2026-11-30")
    let slot = try store.addStandingSlot(clientID: host.id, startingAt: time)
    let visit = try #require(slot.visit(on: time.start))
    let single = GroupPackage(duration: 60, people: 1)
    let double = GroupPackage(duration: 60, people: 2)
    let offer = try store.groupPurchaseOffer(for: host.id)
    try store.recordGroupPurchase(#require(offer.quote(single, sessions: 1, date: time.civilDate)), for: host.id)
    try store.recordGroupPurchase(#require(offer.quote(double, sessions: 1, date: time.civilDate)), for: host.id)
    let initialSessionLog = try store.sessionLog(for: host.id).map(\.activity)

    let appointment = booked ? try store.bookStandingVisit(slotID: slot.id, on: time.start) : nil
    let originalHistory = try store.bookingHistory(appointmentID: visit.id)
    let staleWeek = try store.reviewStandingWeek(slotID: slot.id, inWeekOf: time.start)
    if booked {
        guard case .booked(let review) = staleWeek.visit else {
            Issue.record("Expected a booked visit")
            return
        }
        #expect(!review.hasAttendeePlan)
    } else {
        guard case .proposal(nil, false) = staleWeek.visit else {
            Issue.record("Expected a proposal without attendance plans")
            return
        }
    }

    let target = appointment.map(PlannedAttendeesTarget.booking) ?? .proposal(visit)
    let review = try peer.reviewPlannedAttendees(for: target)
    if booked {
        try peer.savePlannedAttendees([], oneTimeDropIns: [.init(person: .guest)], review: review, id: UUID())
    } else {
        let schedule = try peer.previewScheduledDropIn(slotID: slot.id, person: .guest, startDate: time.civilDate,
                                                       ending: .visits(2), id: UUID())
        try peer.savePlannedAttendees([], recurringChanges: [schedule], review: review, id: UUID())
    }
    let week = try store.reviewStandingWeek(slotID: slot.id, inWeekOf: time.start)
    if let appointment {
        guard case .booked(let review) = week.visit else {
            Issue.record("Expected the same booked visit")
            return
        }
        #expect(review.hasAttendeePlan)
        #expect(throws: AttendanceError.attendeesNeedReview) {
            try store.recordAttendance(.init(.attended), appointmentID: appointment.id)
        }
    } else {
        guard case .proposal(nil, true) = week.visit else {
            Issue.record("Expected a proposal with its recurring guest")
            return
        }
        #expect(throws: AttendanceError.attendeesNeedReview) {
            try store.recordStandingAttendance(.init(.attended), for: visit)
        }
    }
    #expect(try store.bookingHistory(appointmentID: visit.id) == originalHistory)
    #expect(try store.soloPackages(clientID: host.id).balances == [single: 1, double: 1])
    #expect(try store.sessionLog(for: host.id).map(\.activity) == initialSessionLog)

    let session = try appointment.map { try store.groupAttendanceSession(for: $0) }
        ?? store.groupAttendanceSession(for: visit)
    #expect(session.scheduledDropIns.count == 1)
    let attendance = try store.previewGroupAttendance([host.id], guestCount: 1, in: session)
    _ = try store.saveGroupAttendance(attendance, in: session)
    #expect(try store.soloPackages(clientID: host.id).balances == [single: 1, double: 0])
}

@Test(arguments: [false, true])
func soloRecurringGuestsFollowOccurrencesAndCanUseTheHostsSmallerPackage(waive: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-31")
    let pricing = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name,
                                       prices: [.init(duration: 60, people: 1, cents: 7_500),
                                                .init(duration: 60, people: 2, cents: 10_000)])
    try practice.setPricing(in: store, plans: [pricing])
    let host = try store.addClient(name: "Robin Example")
    let time = try practice.time("2026-11-30")
    let slot = try store.addStandingSlot(clientID: host.id, startingAt: time)
    let first = try #require(slot.visit(on: time.start))
    let second = try #require(slot.visit(on: practice.time("2026-12-07").start))
    let plan = try store.previewScheduledDropIn(slotID: slot.id, person: .guest, startDate: time.civilDate,
                                               ending: .visits(2), id: UUID())
    let review = try store.reviewPlannedAttendees(for: .proposal(first))
    try store.savePlannedAttendees([], recurringChanges: [plan], review: review, id: UUID())
    let booked = try store.bookStandingVisit(slotID: slot.id, on: try #require(second.time?.start))
    let moved = try store.move(appointmentID: booked.id, to: practice.time("2026-12-08"))
    let peer = try practice.open(asOf: "2026-12-31")
    #expect(try peer.reviewPlannedAttendees(for: .booking(moved)).dropIns == [.init(id: plan.id, person: .guest)])
    let package = GroupPackage(duration: 60, people: 1)
    let offer = try peer.groupPurchaseOffer(for: host.id)
    try peer.recordGroupPurchase(#require(offer.quote(package, sessions: 1, date: time.civilDate)), for: host.id)
    let session = try peer.groupAttendanceSession(for: first)
    let initial = try peer.previewGroupAttendance([host.id], guestCount: 1, in: session)
    #expect(initial.operation.decision?.needsPayment == true)
    #expect(initial.smallerPackage == package)
    let overage = try peer.previewGroupAttendance([host.id], guestCount: 1, useSmallerPackage: true, in: session)
    _ = try peer.saveGroupAttendance(overage, in: session)
    #expect(try peer.soloPackages(clientID: host.id).balances == [package: 0])
    let double = GroupPackage(duration: 60, people: 2)
    try peer.recordGroupPurchase(#require(offer.quote(double, sessions: 1, date: "2026-12-01")), for: host.id)
    let firstBooking = try #require(try peer.appointments().first { $0.id == first.id })
    let payment = try #require(try peer.reviewVisitPayment(for: firstBooking).first)
    #expect(payment.account == .personal(host.id) && payment.used == package && payment.available == double)
    if waive {
        try peer.saveGroupOverages(#require(payment.waiver))
        #expect(try peer.soloPackages(clientID: host.id).balances == [package: 0, double: 1])
        #expect(try peer.reviewVisitPayment(for: firstBooking).first?.status == .waived)
    } else {
        guard case .overage(let settle) = payment.settlement else {
            Issue.record("Expected eligible credit on the solo host balance.")
            return
        }
        try peer.saveGroupOverages(settle)
        #expect(try peer.soloPackages(clientID: host.id).balances == [package: 1, double: 0])
        #expect(try peer.reviewVisitPayment(for: firstBooking).first?.status == .covered)
    }
}

@Test func visitPaymentSettlesHistoricalGroupAndPersonalBalancesIndependently() throws {
    let practice = GroupPractice()
    let store = try practice.open()
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 60, people: 1, cents: 7_500), .init(duration: 60, people: 2, cents: 10_000),
    ])
    try practice.setPricing(in: store, plans: [plan])
    let former = try store.addClient(name: "Jamie Example")
    let remaining = try store.addClient(name: "Robin Example")
    let attendee = try store.addClient(name: "Sam Example")
    let group = try store.createClientGroup(memberIDs: [former.id, remaining.id], defaults: practice.defaults)
    let time = try practice.time("2026-11-25")
    let appointment = try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
    let single = GroupPackage(duration: 60, people: 1)
    let double = GroupPackage(duration: 60, people: 2)
    let account = PackagePurchaseAccount.personal(former.id)
    let offer = try store.packagePurchaseOffer(for: account)
    try store.recordPackagePurchase(#require(offer.quote(single, sessions: 1, date: time.civilDate)), for: account)
    let session = try store.groupAttendanceSession(for: appointment)
    let names: Set<UUID> = [former.id, remaining.id, attendee.id]
    let overage = try store.previewGroupAttendance(names, useSmallerPackage: true,
                                                   additionalOwnSessions: [attendee.id], in: session)
    _ = try store.saveGroupAttendance(overage, in: session)

    let transferred = try store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID, to: remaining.id)
    _ = try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: transferred.revisionID,
                                      defaults: group.defaults, removing: former.id)
    let otherGroup = try store.createClientGroup(memberIDs: [former.id, attendee.id], defaults: practice.defaults)
    let peer = try practice.open()
    let initial = try peer.reviewVisitPayment(for: appointment)
    let host = try #require(initial.first { $0.isHost })
    let personal = try #require(initial.first { !$0.isHost })
    #expect(host.account == account && host.required == double && host.used == single)
    #expect(host.status == .overage && host.settlement == nil && host.waiver != nil)
    #expect(personal.account == .personal(attendee.id) && personal.required == single)
    #expect(personal.status == .needsPayment && personal.settlement == nil)

    let groupQuote = try #require(try peer.packagePurchaseOffer(for: host.account).quote(double, sessions: 1, date: time.civilDate))
    #expect(throws: ClientGroupError.groupChanged) {
        try peer.recordPackagePurchase(groupQuote, for: .group(otherGroup.id))
    }
    try peer.recordPackagePurchase(groupQuote, for: host.account)
    let personalQuote = try #require(try peer.packagePurchaseOffer(for: personal.account).quote(single, sessions: 1,
                                                                                                date: time.civilDate))
    try peer.recordPackagePurchase(personalQuote, for: personal.account)
    #expect(try store.groupAttendanceReviews()[appointment.id]?.decision == overage.operation.decision)

    let ready = try store.reviewVisitPayment(for: appointment)
    guard case .overage(let staleGroup) = ready.first(where: \.isHost)?.settlement,
          case .shared(let personalSession, let personalCredit) = ready.first(where: { !$0.isHost })?.settlement
    else {
        Issue.record("Expected both balances to have eligible credit.")
        return
    }
    let paymentID = UUID()
    _ = try peer.saveGroupAttendance(personalCredit, in: personalSession, id: paymentID)
    _ = try store.saveGroupAttendance(personalCredit, in: personalSession, id: paymentID)
    #expect(throws: AttendanceError.outcomeChanged) { try store.saveGroupOverages(staleGroup) }
    let refreshed = try store.reviewVisitPayment(for: appointment)
    guard case .overage(let groupCredit) = refreshed.first(where: \.isHost)?.settlement else {
        Issue.record("Expected group credit to remain available.")
        return
    }
    try store.saveGroupOverages(groupCredit)
    try peer.saveGroupOverages(groupCredit)
    #expect(try peer.soloPackages(clientID: former.id).balances == [single: 1, double: 0])
    #expect(try peer.groupPackages(groupID: otherGroup.id).balances.isEmpty)
    #expect(try peer.soloPackages(clientID: attendee.id).balances == [single: 0])
    let completed = try #require(try peer.groupAttendanceReviews()[appointment.id]?.settled)
    #expect(completed.roster == appointment.group)
    #expect(completed.decision?.attendeeIDs == names && completed.decision?.overage == nil)
    #expect(try peer.reviewVisitPayment(for: appointment).map(\.status) == [.covered, .covered])
}

private enum DropInSettlement: CaseIterable, Sendable {
    case upgrade, purchase, noCharge
}

@Test(arguments: [false, true], DropInSettlement.allCases)
private func reviewPaymentSettlesAttendedDropInsUsingTheRecordedPayer(hadOverage: Bool, action: DropInSettlement) throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 10_000), .init(duration: 90, people: 3, cents: 12_000),
        .init(duration: 90, people: 4, cents: 14_000)
    ])
    let pricing = SessionPricing(durations: [90], maximumPeople: 4, plans: [plan],
                                 taxBasisPoints: 500, taxIncludedInPrice: false)
    try store.saveSessionPricing(pricing, expectedRevisionID: nil)
    let owner = try store.addClient(name: "Alex Example")
    let member = try store.addClient(name: "Blair Example")
    let dropIn = try store.addClient(name: "Casey Example")
    let selfPayer = try store.addClient(name: "Jamie Example")
    let group = try store.createClientGroup(memberIDs: [owner.id, member.id], defaults: practice.defaults)
    let account = PackagePurchaseAccount.personal(owner.id)
    let smaller = GroupPackage(duration: 90, people: 2)
    let credit = try #require(store.packagePurchaseOffer(for: account).quote(smaller, sessions: 3, date: "2026-12-01",
        overrides: .init(sessionPrice: 8_000)))
    try store.recordPackagePurchase(credit, for: account)
    let appointment = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                     at: practice.time("2026-12-10", duration: 90))
    let people: Set<UUID> = [owner.id, member.id, dropIn.id, selfPayer.id]
    let guests = action == .noCharge ? 1 : 0
    let attendance = try store.groupAttendanceSession(for: appointment)
    let initial = try store.previewGroupAttendance(people, guestCount: guests, useSmallerPackage: hadOverage,
                                                   additionalOwnSessions: [selfPayer.id], in: attendance)
    _ = try store.saveGroupAttendance(initial, in: attendance)
    _ = try store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID, to: member.id)

    let lines = try store.reviewVisitPayment(for: appointment)
    let host = lines.first(where: \.isHost)
    let line = try #require(host)
    #expect(line.status == (hadOverage ? .overage : .needsPayment))
    let review = try #require(line.dropInPayment)
    #expect(review.account == account)
    #expect(review.base == smaller && review.used == (hadOverage ? smaller : nil))
    #expect(review.dropIns.map(\.id) == [dropIn.id] && review.billableGuests == guests)
    let exact = GroupPackage(duration: 90, people: 3 + guests)
    #expect(review.required == exact)
    let upgrade = try #require(review.upgrade)
    #expect(upgrade.baseRate == 10_000)
    #expect(upgrade.fullRate == (guests == 0 ? 12_000 : 14_000))
    #expect(upgrade.quote.charge == (guests == 0 ? 2_100 : 4_200))

    let choice: VisitDropInPayment.Choice
    let collected: Int
    switch action {
    case .upgrade:
        choice = .upgrade
        collected = 2_100
    case .purchase:
        let fullPurchase = try #require(review.offer.quote(exact, sessions: 2, date: "2026-12-15"))
        choice = .purchase(fullPurchase)
        collected = 25_200
    case .noCharge:
        #expect(throws: AttendanceError.invalidEntry) {
            try store.saveDropInPayment(.noCharge(clients: [member.id, dropIn.id], guests: 0), from: review, id: UUID())
        }
        choice = .noCharge(clients: [dropIn.id], guests: guests)
        collected = 0
    }

    let request = UUID()
    try store.saveDropInPayment(choice, from: review, id: request)
    let reopened = try practice.open(asOf: "2026-12-15")
    try reopened.saveDropInPayment(choice, from: review, id: request)
    #expect(throws: VisitDropInPaymentError.reviewChanged) {
        try reopened.saveDropInPayment(choice, from: review, id: UUID())
    }
    let settled = try #require(reopened.groupAttendanceReviews()[appointment.id]?.decision)
    #expect(settled.attendeeIDs == people && settled.guestCount ?? 0 == guests)
    #expect(settled.payerID == owner.id && settled.overage == nil && !settled.needsPayment)
    #expect(settled.attendeePayments[selfPayer.id] == .needsPayment)
    let rows = try reopened.sessionVisits(for: dropIn.id, projecting: [])
    #expect(rows.first?.attendedDropIns == 2 + guests && rows.first?.attended == true)
    #expect(try reopened.sessionAttentionSummary().clientIDs == [selfPayer.id])
    let balances = try reopened.soloPackages(clientID: owner.id).balances
    #expect(balances[smaller] == (action == .purchase ? 3 : 2))
    #expect(balances[exact, default: 0] == (action == .purchase ? 1 : 0))
    #expect(try reopened.dailyValue(on: "2026-12-15").paymentsCollected == collected)
    #expect(try reopened.soloPackages(clientID: member.id).balances.isEmpty)
    if action == .upgrade {
        #expect(settled.upgrade == upgrade)
        let history = try reopened.sessionLog(for: owner.id).map(\.activity)
        #expect(history.filter { $0 == .sessionUpgrade(upgrade) }.count == 1)
        let current = try reopened.groupAttendanceSession(for: appointment)
        let edit = try reopened.previewGroupAttendance(people.subtracting([selfPayer.id]), in: current)
        _ = try reopened.saveGroupAttendance(edit, in: current)
        #expect(try reopened.groupAttendanceReviews()[appointment.id]?.decision?.upgrade == upgrade)
        #expect(try reopened.dailyValue(on: "2026-12-15").paymentsCollected == collected)
    } else if action == .noCharge {
        #expect(settled.attendeePayments[dropIn.id] == .noCharge)
        #expect(settled.noChargeGuestCount == guests && settled.billedHeadcount == 2)
        let current = try reopened.groupAttendanceSession(for: appointment)
        let edit = try reopened.previewGroupAttendance(people, guestCount: guests, in: current)
        #expect(edit.operation.decision == settled)
    }
}

@Test func reviewPaymentRechecksUpgradeRatesAndRollsBackAnInterruptedPurchase() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    func pricing(_ full: Int) -> SessionPricing {
        let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
            .init(duration: 90, people: 2, cents: 10_000), .init(duration: 90, people: 3, cents: full)
        ])
        return SessionPricing(durations: [90], maximumPeople: 3, plans: [plan])
    }
    let pricingID = try store.saveSessionPricing(pricing(12_000), expectedRevisionID: nil)
    let owner = try store.addClient(name: "Alex Example")
    let member = try store.addClient(name: "Blair Example")
    let group = try store.createClientGroup(memberIDs: [owner.id, member.id], defaults: practice.defaults)
    let account = PackagePurchaseAccount.personal(owner.id)
    let offer = try store.packagePurchaseOffer(for: account)
    let smaller = GroupPackage(duration: 90, people: 2)
    try store.recordPackagePurchase(#require(offer.quote(smaller, sessions: 1, date: "2026-12-01")), for: account)
    let appointment = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                     at: practice.time("2026-12-10", duration: 90))
    let attendance = try store.groupAttendanceSession(for: appointment)
    let recorded = try store.previewGroupAttendance([owner.id, member.id], guestCount: 1, in: attendance)
    _ = try store.saveGroupAttendance(recorded, in: attendance)
    let stale = try #require(try store.reviewVisitPayment(for: appointment).first?.dropInPayment)
    let peer = try practice.open(asOf: "2026-12-15")
    try peer.saveSessionPricing(pricing(13_000), expectedRevisionID: pricingID)
    #expect(throws: VisitDropInPaymentError.reviewChanged) {
        try store.saveDropInPayment(.upgrade, from: stale, id: UUID())
    }
    let live = try #require(try store.reviewVisitPayment(for: appointment).first?.dropInPayment)
    #expect(live.upgrade?.quote.charge == 3_000)
    let purchase = try #require(live.offer.quote(live.required, sessions: 1, date: "2026-12-15"))
    let saved = try store.ledgerHistory()
    let request = UUID()
    let database = try DatabaseQueue(path: practice.database.path)
    let outboxCount = try database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_outbox") }
    try database.write { db in
        try db.execute(sql: """
            CREATE TRIGGER interrupt_purchase_application BEFORE INSERT ON ledger_outbox
            WHEN (SELECT client_id FROM ledger_op WHERE id = NEW.op_id) IS NULL
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) {
        try store.saveDropInPayment(.purchase(purchase), from: live, id: request)
    }
    #expect(try peer.ledgerHistory() == saved)
    #expect(try database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM ledger_outbox") } == outboxCount)
    #expect(try peer.soloPackages(clientID: owner.id).balances == [smaller: 1])
    try database.write { try $0.execute(sql: "DROP TRIGGER interrupt_purchase_application") }
    try store.saveDropInPayment(.purchase(purchase), from: live, id: request)
    #expect(try peer.soloPackages(clientID: owner.id).balances == [smaller: 1, live.required: 0])
}

private final class GroupPractice {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let plan = SessionPricing.Plan(name: "Regular Example")
    var database: URL { directory.appending(path: "Practice.sqlite") }
    var defaults: GroupDefaults { GroupDefaults(planID: plan.id, duration: 90) }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func open(asOf date: String = "2026-11-26", minute: Int = 900) throws -> PracticeStore {
        let now = try time(date, minute: minute).start
        return try PracticeStore(url: database, initialTimeZone: .gmt, now: { now })
    }

    func time(_ date: String, minute: Int = 900, duration: Int = 60) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: duration)
    }

    func setPricing(in store: PracticeStore, capacity: Int = 4, plans: [SessionPricing.Plan]? = nil) throws {
        let pricing = SessionPricing(durations: [60, 90], maximumPeople: capacity, plans: plans ?? [plan])
        try store.saveSessionPricing(pricing, expectedRevisionID: nil)
    }

    func groupOutboxCount() throws -> Int {
        try DatabaseQueue(path: database.path).read {
            try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM client_group_outbox") ?? 0
        }
    }
}

@Test func groupFinancesKeepThePaidUpgradeWithTheGroupReceipt() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 2, cents: 10_000), .init(duration: 90, people: 3, cents: 12_000)
    ])
    try practice.setPricing(in: store, plans: [plan])
    let owner = try store.addClient(name: "Alex Example")
    let member = try store.addClient(name: "Blair Example")
    let group = try store.createClientGroup(memberIDs: [owner.id, member.id], defaults: practice.defaults)
    let account = PackagePurchaseAccount.group(group.id)
    let package = GroupPackage(duration: 90, people: 2)
    let receipt = try #require(store.packagePurchaseOffer(for: account).quote(package, sessions: 1, date: "2026-12-01"))
    let id = UUID()
    try store.recordPackagePurchase(receipt, for: account, id: id)
    let visit = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                               at: practice.time("2026-12-10", duration: 90))
    let session = try store.groupAttendanceSession(for: visit)
    let decision = GroupAttendanceDecision(attendeeIDs: [owner.id, member.id], purchaseID: id, guestCount: 1,
                                           overage: .open(coveredPeople: 2))
    let operation = GroupAttendanceOperation(appointmentID: visit.id, roster: session.roster, scheduled: visit.time,
                                             bookingHeads: session.bookingHeads, decision: decision)
    try store.replayLedgerEntries([LedgerEntry(clientID: nil, recordedAt: visit.time.end, fact: .groupAttendance(operation))])
    let payment = try #require(store.reviewVisitPayment(for: visit).first(where: \.isHost)?.dropInPayment)
    let upgrade = try #require(payment.upgrade)
    try store.saveDropInPayment(.upgrade, from: payment, id: UUID())
    try store.setTracksPayments(false)
    let finances = try store.groupFinances(groupID: group.id)
    #expect(finances.purchases.map(\.activity) == [.sessionUpgrade(upgrade), .packagePurchase(receipt)])
    #expect(finances.balances[package] == 0)
    #expect(finances.openOverages == 0)
    #expect(try !store.sessionLog(for: owner.id).contains { $0.activity == .sessionUpgrade(upgrade) })
}

@Test func peopleOwnGroupCreditAndCanAssignAndTransferOnlyUnusedSessions() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let package = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name,
                                   prices: [.init(duration: 90, people: 2, cents: 10_000)])
    try practice.setPricing(in: store, plans: [plan])
    let jack = try store.addClient(name: "Jack Example")
    let dianne = try store.addClient(name: "Dianne Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, dianne.id], defaults: practice.defaults)

    let legacyAccount = PackagePurchaseAccount.group(group.id)
    let oldOffer = try store.packagePurchaseOffer(for: legacyAccount)
    let oldPurchase = try #require(oldOffer.quote(package, sessions: 3, date: "2026-11-25"))
    let oldPurchaseID = UUID()
    try store.recordPackagePurchase(oldPurchase, for: legacyAccount, id: oldPurchaseID)
    let firstTime = try practice.time("2026-11-30", duration: 90)
    let first = try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: firstTime)
    let firstSession = try store.groupAttendanceSession(for: first)
    try store.replayLegacyAttendance(in: firstSession, purchaseID: oldPurchaseID)

    let assignmentID = UUID()
    try store.movePackageCredit(from: legacyAccount, to: jack.id, package: package,
                                sessions: 2, expectedBalance: 2, id: assignmentID)
    #expect(try store.groupPackages(groupID: group.id).balances == [package: 0])
    #expect(try store.groupPurchaseHistory(groupID: group.id).map(\.purchase) == [oldPurchase])
    #expect(try store.soloPackages(clientID: jack.id).balances == [package: 2])

    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: jack.id)
    let offer = try store.packagePurchaseOffer(for: account)
    let purchase = try #require(offer.quote(package, sessions: 40, date: "2026-11-27"))
    let purchaseID = UUID()
    #expect(purchase.groupID == jack.id && purchase.sharedGroupID == group.id)
    #expect(try store.recordPackagePurchase(purchase, for: account, id: purchaseID) == .recorded)
    #expect(try store.recordPackagePurchase(purchase, for: account, id: purchaseID) == .recorded)
    #expect(try store.groupPackageBalances(groupID: group.id) == [package: 42])

    let later = try practice.time("2026-12-01", duration: 90)
    let booked = try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: later)
    let session = try store.groupAttendanceSession(for: booked)
    let debit = try store.previewGroupAttendance([jack.id, dianne.id], in: session)
    #expect(debit.operation.decision?.purchaseID == purchaseID)
    #expect(debit.selectedOwnerName == jack.name)
    _ = try store.saveGroupAttendance(debit, in: session)
    #expect(try store.soloPackages(clientID: jack.id).balances == [package: 41])
    #expect(try store.reviewVisitPayment(for: booked).first?.name == jack.name)

    let transferred = try store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID, to: dianne.id)
    _ = try store.updateGroupDefaults(groupID: group.id, expectedRevisionID: transferred.revisionID,
                                      defaults: group.defaults, removing: jack.id)
    let reopened = try practice.open(asOf: "2026-12-15")
    #expect(try reopened.groupPackageBalances(groupID: group.id).isEmpty)
    #expect(try reopened.soloPackages(clientID: jack.id).balances == [package: 41])

    let transferID = UUID()
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_transfer_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    func transfer(expected: Int) throws {
        try reopened.movePackageCredit(from: .personal(jack.id), to: dianne.id, package: package,
                                       sessions: 20, expectedBalance: expected, id: transferID)
    }
    #expect(throws: AttendanceError.outcomeChanged) { try transfer(expected: 42) }
    #expect(throws: DatabaseError.self) { try transfer(expected: 41) }
    #expect(try reopened.soloPackages(clientID: dianne.id).balances.isEmpty)
    #expect(try reopened.sessionLog(for: jack.id).allSatisfy { $0.id != .transaction(transferID) })
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_transfer_outbox") }
    try transfer(expected: 41)
    try transfer(expected: 41)
    let verified = try practice.open(asOf: "2026-12-15")
    #expect(try verified.soloPackages(clientID: jack.id).balances == [package: 21])
    #expect(try verified.soloPackages(clientID: dianne.id).balances == [package: 20])
    #expect(try verified.soloPackages(clientID: jack.id).history.map(\.purchase) == [purchase])
    #expect(try verified.soloPackages(clientID: dianne.id).history.isEmpty)
    let sourceRow = try #require(verified.sessionLog(for: jack.id).first { $0.id == .transaction(transferID) })
    let receivedRow = try #require(verified.sessionLog(for: dianne.id).first { $0.id == .transaction(transferID) })
    #expect(sourceRow == receivedRow)
    guard case .packageCreditMove(let transfer, applied: true) = receivedRow.activity else {
        Issue.record("Expected the settled transfer in both histories")
        return
    }
    #expect(transfer.sessions == 20 && transfer.package == package)
    let newPartner = try verified.addClient(name: "New Partner Example")
    let newGroup = try verified.createClientGroup(memberIDs: [jack.id, newPartner.id], defaults: practice.defaults)
    #expect(try verified.groupPackageBalances(groupID: newGroup.id) == [package: 21])
    #expect(try verified.dailyValue(on: "2026-12-15").paymentsCollected == 0)
    #expect(try verified.dailyValue(on: oldPurchase.date).paymentsCollected == oldPurchase.charge)
    #expect(try verified.dailyValue(on: purchase.date).paymentsCollected == purchase.charge)
    #expect(try verified.groupAttendanceReviews()[first.id]?.decision?.purchaseID == oldPurchaseID)
    #expect(try verified.groupAttendanceReviews()[booked.id]?.decision?.purchaseID == purchaseID)
}

@Test func replayedTransfersCannotSpendSessionsClaimedByAttendanceOrDuplicateCredit() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let package = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name,
                                   prices: [.init(duration: 90, people: 2, cents: 10_000)])
    try practice.setPricing(in: store, plans: [plan])
    let owner = try store.addClient(name: "Owner Example")
    let partner = try store.addClient(name: "Partner Example")
    let other = try store.addClient(name: "Other Example")
    let group = try store.createClientGroup(memberIDs: [owner.id, partner.id], defaults: practice.defaults)
    let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: owner.id)
    let offer = try store.packagePurchaseOffer(for: account)
    let purchase = try #require(offer.quote(package, sessions: 2, date: "2026-11-26"))
    let purchaseID = UUID()
    try store.recordPackagePurchase(purchase, for: account, id: purchaseID)
    let visit = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                              at: practice.time("2026-11-30", duration: 90))
    let session = try store.groupAttendanceSession(for: visit)
    let preview = try store.previewGroupAttendance([owner.id, partner.id], in: session)
    _ = try store.saveGroupAttendance(preview, in: session)
    #expect(preview.operation.decision?.purchaseID == purchaseID)

    func remoteMove(_ count: Int, recipient: Client, on day: String) throws -> LedgerEntry {
        let moved = PackageCreditMove(sourceID: owner.id, sourceGroupID: nil, recipientID: recipient.id,
                                      date: day, package: package, allocations: [purchaseID: count],
                                      sourceName: owner.name, recipientName: recipient.name)
        return try LedgerEntry(clientID: recipient.id, recordedAt: practice.time(day).start, fact: .packageCreditMove(moved))
    }
    let full = try remoteMove(2, recipient: partner, on: "2026-12-03")
    let partial = try remoteMove(1, recipient: other, on: "2026-12-05")
    try store.replayLedgerEntries([partial, full])
    try store.replayLedgerEntries([full, partial])
    #expect(try store.soloPackages(clientID: owner.id).balances == [package: 0])
    #expect(try store.soloPackages(clientID: partner.id).balances.isEmpty)
    #expect(try store.soloPackages(clientID: other.id).balances == [package: 1])
    #expect(try store.groupAttendanceReviews()[visit.id]?.needsReview == false)
    for (entry, applied) in [(full, false), (partial, true)] {
        guard case .packageCreditMove(let move) = entry.fact else { continue }
        let log = try store.sessionLog(for: move.recipientID).first { $0.id == .transaction(entry.id) }
        #expect(log?.activity == .packageCreditMove(move, applied: applied))
        #expect(try store.sessionLog(for: owner.id).contains { $0 == log })
    }

    let transferredVisit = try store.book(clientID: other.id, at: practice.time("2026-12-09", duration: 90))
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: transferredVisit.id)
    #expect(try store.attendanceReview(appointmentID: transferredVisit.id).decision?.packagePayment == .prepaid(partial.id))
    #expect(try store.soloPackages(clientID: other.id).balances == [package: 0])
}

@Test func disbandingReviewsFutureVisitsAndKeepsHistoryAndPersonalCredit() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let otherConnection = try practice.open(asOf: "2026-12-15")
    let package = GroupPackage(duration: 90, people: 2)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name,
                                   prices: [.init(duration: 90, people: 2, cents: 10_000)])
    try practice.setPricing(in: store, plans: [plan])
    let jack = try store.addClient(name: "Jack Disband Example")
    let dianne = try store.addClient(name: "Dianne Disband Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, dianne.id], defaults: practice.defaults)
    let legacy = PackagePurchaseAccount.group(group.id)
    let buyer = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: jack.id)
    let old = try #require(try store.packagePurchaseOffer(for: legacy).quote(package, sessions: 3, date: "2026-11-20"))
    let owned = try #require(try store.packagePurchaseOffer(for: buyer).quote(package, sessions: 4, date: "2026-11-21"))
    let oldID = UUID()
    try store.recordPackagePurchase(old, for: legacy, id: oldID)
    try store.recordPackagePurchase(owned, for: buyer)

    let morning = try practice.time("2026-12-08", minute: 600, duration: 90)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: morning)
    let past = try store.bookStandingVisit(slotID: slot.id, on: morning.start)
    let attendance = try store.groupAttendanceSession(for: past)
    let attended = try store.replayLegacyAttendance(in: attendance, purchaseID: oldID)

    let alreadyStarted = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                        at: practice.time("2026-12-15", minute: 885, duration: 30))
    let locked = try store.bookStandingVisit(slotID: slot.id, on: practice.time("2026-12-22").start)
    try store.setBookingConfirmation(true, for: locked)
    let solo = try store.book(clientID: jack.id, at: practice.time("2026-12-16", minute: 600))

    let owing = try store.previewGroupDisband(groupID: group.id)
    #expect(owing.unassigned == [package: 2])
    #expect(owing.visits.map(\.id) == [locked.id])
    #expect(owing.visits.first?.isLocked == true)
    #expect(owing.repeats.map(\.firstRemovedDate) == ["2026-12-22"])
    #expect(throws: ClientGroupError.groupDisbandNeedsReview) { try store.disbandGroup(owing) }
    try store.movePackageCredit(from: legacy, to: dianne.id, package: package, sessions: 2, expectedBalance: 2)

    let stale = try store.previewGroupDisband(groupID: group.id)
    let future = try otherConnection.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                          at: practice.time("2026-12-15", minute: 1_020, duration: 90))
    #expect(throws: BookingError.appointmentChanged) { try store.disbandGroup(stale) }
    let preview = try store.previewGroupDisband(groupID: group.id)
    #expect(preview.canDisband)
    #expect(preview.visits.map(\.id) == [future.id, locked.id])

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_disband_outbox BEFORE INSERT ON client_group_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    let request = UUID()
    #expect(throws: DatabaseError.self) { try store.disbandGroup(preview, id: request) }
    #expect(try otherConnection.previewGroupDisband(groupID: group.id) == preview)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_disband_outbox") }
    try store.disbandGroup(preview, id: request)
    try otherConnection.disbandGroup(preview, id: request)

    let reopened = try practice.open(asOf: "2026-12-15")
    #expect(try reopened.clientGroups().isEmpty)
    #expect(try reopened.disbandedClientGroups() == [group])
    #expect(Set(try reopened.appointments().map(\.id)) == [past.id, alreadyStarted.id, solo.id])
    #expect(Set(try reopened.bookingStates().filter { $0.phase == .cancelled }.map(\.id)) == [future.id, locked.id])
    #expect(try reopened.projectedStandingVisits(on: practice.time("2026-12-15").start).contains {
        $0.slot.id == slot.id && $0.slot.group?.id == group.id
    })
    #expect(try reopened.projectedStandingVisits(on: practice.time("2026-12-29").start).isEmpty)
    #expect(try reopened.soloPackages(clientID: jack.id).balances == [package: 4])
    #expect(try reopened.soloPackages(clientID: dianne.id).balances == [package: 2])
    #expect(try reopened.groupPurchaseHistory(groupID: group.id).map(\.purchase) == [old])
    for member in [jack, dianne] {
        #expect(try reopened.sessionLog(for: member.id).contains { $0.activity == .groupVisit(attended) })
    }
    let cancellation = try #require(try reopened.bookingStates().first { $0.id == future.id })
    #expect(throws: BookingError.appointmentChanged) {
        try reopened.restoreCancelledOneOff(future, expectedHeads: cancellation.headIDs)
    }

    let recorded = try reopened.groupAttendanceSession(for: past)
    let clear = try reopened.previewGroupAttendance(nil, in: recorded)
    _ = try reopened.saveGroupAttendance(clear, in: recorded)
    #expect(try reopened.groupPackages(groupID: group.id).balances == [package: 1])
    try reopened.movePackageCredit(from: legacy, to: dianne.id, package: package, sessions: 1, expectedBalance: 1)
    #expect(try reopened.soloPackages(clientID: dianne.id).balances == [package: 3])
    #expect(try reopened.soloPackages(clientID: jack.id).balances == [package: 4])
}

@Test func groupOwnershipFollowsTheGroupAndAnUnpaidVisitMovesOnlyOnRequest() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let peer = try practice.open(asOf: "2026-12-15")
    let pair = GroupPackage(duration: 90, people: 2)
    try practice.setPricing(in: store, plans: [
        .init(id: practice.plan.id, name: practice.plan.name, prices: [.init(duration: 90, people: 2, cents: 10_000)])
    ])
    let a = try store.addClient(name: "Alex Example")
    let b = try store.addClient(name: "Blair Example")
    let c = try store.addClient(name: "Casey Example")
    let named = GroupDefaults(planID: practice.plan.id, duration: 90, name: "  Morning Partners  ")
    let ab = try store.createClientGroup(memberIDs: [a.id, b.id], defaults: named)
    let bc = try store.createClientGroup(memberIDs: [b.id, c.id], defaults: practice.defaults)
    #expect(ab.ownerID == a.id && bc.ownerID == b.id)
    #expect(ab.roster.name == "Morning Partners" && bc.roster.name == "Blair Example & Casey Example")

    for (client, count) in [(a, 1), (b, 4)] {
        let account = PackagePurchaseAccount.personal(client.id)
        let offer = try store.packagePurchaseOffer(for: account)
        let quote = try #require(offer.quote(pair, sessions: count, date: "2026-11-26"))
        try store.recordPackagePurchase(quote, for: account)
    }

    func book(_ group: ClientGroup, _ day: String) throws -> Appointment {
        try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: practice.time(day, duration: 90))
    }
    let covered = try book(ab, "2026-12-01")
    let selfPaid = try book(ab, "2026-12-02")
    let unpaid = try book(ab, "2026-12-03")
    let bookedBeforeTransfer = try book(ab, "2026-12-04")
    let otherGroup = try book(bc, "2026-12-05")

    let coveredSession = try store.groupAttendanceSession(for: covered)
    let paidByAbsentOwner = try store.previewGroupAttendance([b.id], in: coveredSession)
    #expect(paidByAbsentOwner.operation.decision?.payerID == a.id && paidByAbsentOwner.selectedPackage == pair)
    _ = try store.saveGroupAttendance(paidByAbsentOwner, in: coveredSession)
    #expect(try store.attendanceLog(for: a.id).isEmpty)
    #expect(try store.sessionLog(for: a.id, includingCharges: true).contains { $0.id == .payment(covered.id, isGroupPayer: true) })

    let selfSession = try store.groupAttendanceSession(for: selfPaid)
    let selfPreview = try store.previewGroupAttendance([b.id], selfChargingMembers: [b.id], in: selfSession)
    #expect(selfPreview.operation.decision?.billedHeadcount == 0)
    #expect(selfPreview.operation.decision?.attendeePayments[b.id]?.purchaseID != nil)
    _ = try store.saveGroupAttendance(selfPreview, in: selfSession)
    let unpaidSession = try store.groupAttendanceSession(for: unpaid)
    let shortfall = try store.previewGroupAttendance([a.id, b.id], in: unpaidSession)
    #expect(shortfall.operation.decision?.needsPayment == true && shortfall.selectedOwnerName == a.name)
    _ = try store.saveGroupAttendance(shortfall, in: unpaidSession)
    #expect(try store.soloPackages(clientID: b.id).balances == [pair: 3])

    let stillOpen = try store.groupAttendanceSession(for: bookedBeforeTransfer)
    let stale = try store.previewGroupAttendance([a.id, b.id], in: stillOpen)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER interrupt_owner_outbox BEFORE INSERT ON client_group_outbox
        BEGIN SELECT RAISE(ABORT, 'owner change interrupted'); END
        """) }
    let transferID = UUID()
    func transfer() throws -> ClientGroup {
        try peer.transferGroupOwnership(groupID: ab.id, expectedRevisionID: ab.revisionID, to: b.id, id: transferID)
    }
    #expect(throws: DatabaseError.self) { try transfer() }
    #expect(try store.clientGroups().first { $0.id == ab.id }?.ownerID == a.id)
    try db.write { try $0.execute(sql: "DROP TRIGGER interrupt_owner_outbox") }
    let updated = try transfer()
    #expect(try transfer() == updated)
    #expect(updated.ownerID == b.id)
    let profile = try store.clientProfile(id: b.id)
    #expect(throws: ClientGroupError.transferGroupOwnershipFirst) {
        try store.setClientArchived(true, clientID: b.id, expectedRevisionID: profile.revisionID)
    }
    guard case .review(let refreshed) = try store.saveGroupAttendance(stale, in: stillOpen) else {
        Issue.record("Saving an old preview should ask for review after the payer changes.")
        return
    }
    #expect(refreshed.selectedOwnerName == b.name && refreshed.selectedPackage == pair)
    _ = try store.saveGroupAttendance(refreshed, in: stillOpen)
    let bcSession = try peer.groupAttendanceSession(for: otherGroup)
    let bcPreview = try peer.previewGroupAttendance([b.id, c.id], in: bcSession)
    #expect(bcPreview.operation.decision?.payerID == b.id)
    _ = try peer.saveGroupAttendance(bcPreview, in: bcSession)
    let review = try #require(try store.reviewVisitPayment(for: unpaid).first)
    #expect(review.account == .personal(a.id) && review.available == nil && review.alternatePayers == [b])
    #expect(review.pricingPlanID == practice.plan.id)
    let movedSession = try #require(review.payerChangeSession)
    let move = try store.previewGroupPayerChange(to: b.id, in: movedSession)
    #expect(move.operation.decision?.payerID == b.id && move.operation.decision?.needsPayment == true)

    try db.write { try $0.execute(sql: """
        CREATE TRIGGER interrupt_payer_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'payer change interrupted'); END
        """) }
    let moveID = UUID()
    #expect(throws: DatabaseError.self) { try store.saveGroupAttendance(move, in: movedSession, id: moveID) }
    #expect(try peer.reviewVisitPayment(for: unpaid).first?.account == .personal(a.id))
    try db.write { try $0.execute(sql: "DROP TRIGGER interrupt_payer_outbox") }
    let recorded = try store.saveGroupAttendance(move, in: movedSession, id: moveID)
    #expect(try peer.saveGroupAttendance(move, in: movedSession, id: moveID) == recorded)
    #expect(try peer.soloPackages(clientID: b.id).balances == [pair: 1])
    let movedReview = try #require(try peer.reviewVisitPayment(for: unpaid).first)
    #expect(movedReview.account == .personal(b.id) && movedReview.available == pair)
    guard case .shared(let applySession, let apply)? = movedReview.settlement else {
        Issue.record("Expected the new payer's available credit in Review Payment.")
        return
    }
    _ = try store.saveGroupAttendance(apply, in: applySession)
    let renamed = try store.updateGroupDefaults(groupID: ab.id, expectedRevisionID: updated.revisionID,
        defaults: .init(planID: practice.plan.id, duration: 90, name: "   "))
    #expect(renamed.roster.name == "Alex Example & Blair Example")
    let later = try book(renamed, "2026-12-06")
    let reopened = try practice.open(asOf: "2026-12-15")
    #expect(try reopened.appointments().first { $0.id == unpaid.id }?.displayName == "Morning Partners")
    #expect(try reopened.appointments().first { $0.id == later.id }?.displayName == renamed.roster.name)
    #expect(try reopened.reviewVisitPayment(for: unpaid).first?.status == .covered)
    #expect(try reopened.reviewVisitPayment(for: covered).first?.account == .personal(a.id))
    #expect(try reopened.soloPackages(clientID: b.id).balances == [pair: 0])
}

@Test(arguments: [false, true])
func migratedGroupsKeepBookingsAndRequireAConfirmedOwnerBeforeCharging(disbanded: Bool) throws {
    let practice = GroupPractice()
    let original = try practice.open(asOf: "2026-12-15")
    try practice.setPricing(in: original)
    let founder = try original.addClient(name: "Alex Example")
    let member = try original.addClient(name: "Blair Example")
    let group = try original.createClientGroup(memberIDs: [founder.id, member.id], defaults: practice.defaults)
    let booking = try original.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                    at: practice.time("2026-12-03", duration: 90))
    if disbanded { try original.disbandGroup(original.previewGroupDisband(groupID: group.id)) }
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        ALTER TABLE client_group_revision DROP COLUMN owner_id;
        ALTER TABLE client_group_member RENAME TO ownership_members;
        CREATE TABLE client_group_member (
            client_id TEXT PRIMARY KEY NOT NULL REFERENCES client_revision(client_id),
            group_id TEXT NOT NULL REFERENCES client_group(id),
            position INTEGER NOT NULL,
            added_revision_id TEXT REFERENCES client_group_revision(id),
            UNIQUE (group_id, position)
        );
        INSERT INTO client_group_member SELECT client_id, group_id, position, added_revision_id FROM ownership_members;
        DROP TABLE ownership_members;
        DELETE FROM grdb_migrations WHERE identifier = 'group-ownership-and-overlapping-memberships';
        """) }
    let migrated = try practice.open(asOf: "2026-12-15")
    let groups = try disbanded ? migrated.disbandedClientGroups() : migrated.clientGroups()
    let current = try #require(groups.first)
    #expect(current.ownerID == nil && current.members == group.members)
    #expect(try migrated.appointments() == [booking])
    #expect(try migrated.suggestedGroupOwnerID(for: current.id) == founder.id)
    let session = try migrated.groupAttendanceSession(for: booking)
    #expect(throws: ClientGroupError.chooseGroupOwner) {
        try migrated.previewGroupAttendance([founder.id, member.id], in: session)
    }
    let confirmed = try migrated.transferGroupOwnership(groupID: current.id, expectedRevisionID: current.revisionID, to: founder.id)
    if disbanded {
        #expect(try migrated.clientGroups().isEmpty)
        #expect(try migrated.disbandedClientGroups() == [confirmed])
    }
    let preview = try migrated.previewGroupAttendance([founder.id, member.id], in: session)
    #expect(preview.operation.decision?.payerID == confirmed.ownerID)
    #expect(preview.operation.decision?.needsPayment == true)
}

private extension PracticeStore {
    func attendanceLog(for clientID: UUID) throws -> [SessionLogEntry] {
        try sessionLog(for: clientID).filter { entry in
            switch entry.activity {
            case .visit, .groupVisit, .groupOverageAdjustment: true
            default: false
            }
        }
    }

    @discardableResult
    func replayLegacyAttendance(in session: GroupAttendanceSession, purchaseID: UUID) throws -> GroupAttendanceOperation {
        let decision = GroupAttendanceDecision(attendeeIDs: Set(session.roster.members.map(\.id)), purchaseID: purchaseID)
        let operation = GroupAttendanceOperation(appointmentID: session.id, roster: session.roster, scheduled: session.appointment.time,
                                                 bookingHeads: session.bookingHeads, decision: decision)
        try replayLedgerEntries([LedgerEntry(clientID: nil, recordedAt: session.appointment.time.end, fact: .groupAttendance(operation))])
        return operation
    }
}

@Test func sessionVisitsJoinAttendanceChargesAndPlansWithoutCreatingBookings() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let pair = GroupPackage(duration: 90, people: 2)
    let single = GroupPackage(duration: 90, people: 1)
    let plan = SessionPricing.Plan(id: practice.plan.id, name: practice.plan.name, prices: [
        .init(duration: 90, people: 1, cents: 7_500), .init(duration: 90, people: 2, cents: 10_000)
    ])
    try practice.setPricing(in: store, plans: [plan])
    let owner = try store.addClient(name: "Alex Example")
    let partner = try store.addClient(name: "Blair Example")
    let free = try store.addClientProfile(name: "Casey Example", details: .init(noCharge: true)).client
    let dropIn = try store.addClient(name: "Dana Example")
    let unrelated = try store.addClient(name: "Jamie Example")
    let group = try store.createClientGroup(memberIDs: [owner.id, partner.id, free.id],
        defaults: .init(planID: plan.id, duration: 90, name: "Morning Partners"))

    for (client, package) in [(owner, pair), (dropIn, single)] {
        let account = PackagePurchaseAccount.personal(client.id)
        let quote = try #require(store.packagePurchaseOffer(for: account).quote(package, sessions: 1, date: "2026-11-26"))
        try store.recordPackagePurchase(quote, for: account)
    }

    let paid = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                              at: practice.time("2026-12-01", duration: 90))
    let planForPaid = try store.reviewPlannedAttendees(for: .booking(paid))
    let selfPayingDropIn = PlannedDropIn(person: .client(dropIn.id), usesOwnSessions: true)
    try store.savePlannedAttendees([], oneTimeDropIns: [selfPayingDropIn], review: planForPaid, id: UUID())
    let attended = try store.groupAttendanceSession(for: paid)
    let preview = try store.previewGroupAttendance([owner.id, partner.id, free.id, dropIn.id], in: attended)
    _ = try store.saveGroupAttendance(preview, in: attended)

    let unpaid = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                at: practice.time("2026-12-02", duration: 90))
    let paymentDue = try store.groupAttendanceSession(for: unpaid)
    let unpaidPreview = try store.previewGroupAttendance([partner.id], in: paymentDue)
    _ = try store.saveGroupAttendance(unpaidPreview, in: paymentDue)

    let transferred = try store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID, to: partner.id)
    let elapsed = try practice.time("2026-12-03", duration: 90)
    let bookedTime = try practice.time("2026-12-10", duration: 90)
    let upcoming = try practice.time("2026-12-17", duration: 90)
    let slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: transferred.revisionID, startingAt: elapsed)
    let elapsedProposal = try #require(slot.visit(on: elapsed.start))
    let finishedBooking = try store.bookStandingVisit(slotID: slot.id, on: bookedTime.start)
    let proposal = try #require(slot.visit(on: upcoming.start))
    let upcomingPlan = try store.reviewPlannedAttendees(for: .proposal(proposal))
    try store.savePlannedAttendees([.client(owner.id)], oneTimeDropIns: [selfPayingDropIn, .init(person: .guest)],
                                   review: upcomingPlan, id: UUID())
    let bookings = try store.bookingStates()
    let ledger = try store.ledgerHistory()

    func row(_ id: UUID, for client: Client) throws -> SessionVisit {
        try #require(store.sessionVisits(for: client.id, projecting: [upcoming.start]).first { $0.id == id })
    }

    let paidOwner = try row(paid.id, for: owner)
    #expect(paidOwner.attended && paidOwner.groupName == "Morning Partners")
    #expect(paidOwner.attendeeNames == [owner.name, partner.name, free.name, dropIn.name])
    #expect(paidOwner.charges.map(\.package) == [pair])
    #expect(try row(paid.id, for: partner).charges.isEmpty)
    #expect(try row(paid.id, for: free).charges.isEmpty)
    #expect(try row(paid.id, for: dropIn).charges.map(\.package) == [single])

    let unpaidOwner = try row(unpaid.id, for: owner)
    #expect(!unpaidOwner.attended && unpaidOwner.charges.isEmpty)
    #expect(unpaidOwner.issues == [.needsPayment])
    #expect(try row(unpaid.id, for: partner).issues.isEmpty)

    let past = try store.sessionVisits(for: partner.id, projecting: [elapsed.start, bookedTime.start])
    #expect(past.allSatisfy { $0.id != elapsedProposal.id })
    let finished = try #require(past.first { $0.id == finishedBooking.id })
    #expect(finished.source == .booking(try #require(bookings.first { $0.id == finishedBooking.id })))
    #expect(finished.outcome == nil && finished.isRepeating && finished.time == bookedTime)

    let forecast = try row(proposal.id, for: partner)
    #expect(forecast.isRepeating && forecast.charges.isEmpty)
    #expect(forecast.expectedCharges.map(\.package) == [pair])
    #expect(forecast.attendeeNames == [partner.name, free.name, dropIn.name])
    #expect(forecast.guestCount == 1)
    #expect(try row(proposal.id, for: owner).expectedCharges.isEmpty)
    #expect(try row(proposal.id, for: dropIn).expectedCharges.map(\.package) == [single])
    #expect(try store.sessionVisits(for: unrelated.id, projecting: [upcoming.start]).isEmpty)
    #expect(try store.bookingStates() == bookings)
    #expect(try store.ledgerHistory() == ledger)
}

@Test func sleepingGroupAttendanceKeepsTheAttentionTrailCurrentAcrossRelaunchAndWake() throws {
    let practice = GroupPractice()
    let zone = try #require(TimeZone(identifier: "America/Vancouver"))
    func time(_ day: String, _ minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: day, minuteOfDay: minute, zone: zone, duration: 60)
    }
    var clock = try time("2026-12-15", 840).start
    func open() throws -> PracticeStore {
        try PracticeStore(url: practice.database, initialTimeZone: zone, now: { clock })
    }
    let store = try open()
    try practice.setPricing(in: store)
    let owner = try store.addClient(name: "Alex Example")
    let partner = try store.addClient(name: "Blair Example")
    let solo = try store.addClient(name: "Casey Example")
    let group = try store.createClientGroup(memberIDs: [owner.id, partner.id], defaults: practice.defaults)
    let visit = try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time("2026-12-10", 900))
    let next = try store.book(clientID: solo.id, at: time("2026-12-15", 900))
    let wakeDay = try time("2026-12-17", 720).start
    let wakeTime = try time("2026-12-17", 0).start
    let bookings = try store.bookingStates()
    let ledger = try store.ledgerHistory()

    func attention(in store: PracticeStore, for client: Client) throws -> (SessionVisit, SessionAttention) {
        let row = try #require(store.sessionVisits(for: client.id, projecting: []).first { $0.id == visit.id })
        return (row, try #require(row.attentionIssues(at: clock).first))
    }
    let (row, issue) = try attention(in: store, for: owner)
    #expect(issue.kind == .needsAttendance)
    #expect(try store.sessionAttentionSummary().clientIDs == [owner.id, partner.id])
    #expect(try store.sessionAttentionSummary().refreshAt == next.time.end)
    #expect(throws: SessionAttentionError.chooseFutureDate) {
        try store.setSessionAttention(issue, for: owner.id, on: row, sleepUntil: clock)
    }
    try store.setSessionAttention(issue, for: owner.id, on: row, sleepUntil: wakeDay)
    #expect(try store.bookingStates() == bookings)
    #expect(try store.ledgerHistory() == ledger)

    let reopened = try open()
    #expect(try reopened.sessionAttentionSummary().clientIDs.isEmpty)
    let (partnerRow, sleeping) = try attention(in: reopened, for: partner)
    #expect(sleeping.sleepUntil == wakeTime)
    #expect(sleeping.isSleeping(at: clock))
    #expect(throws: SessionAttentionError.issueChanged) {
        try reopened.setSessionAttention(issue, for: owner.id, on: row, sleepUntil: wakeDay)
    }
    try reopened.setSessionAttention(sleeping, for: partner.id, on: partnerRow, sleepUntil: nil)
    #expect(try store.sessionAttentionSummary().clientIDs == [owner.id, partner.id])
    let (refreshedRow, awake) = try attention(in: store, for: owner)
    try store.setSessionAttention(awake, for: owner.id, on: refreshedRow, sleepUntil: wakeDay)

    clock = next.time.end
    #expect(try store.sessionAttentionSummary().clientIDs == [solo.id])
    try store.recordAttendance(.init(.noShow), appointmentID: next.id)
    clock = wakeTime.addingTimeInterval(-1)
    #expect(try store.sessionAttentionSummary().clientIDs.isEmpty)
    #expect(try store.sessionAttentionSummary().refreshAt == wakeTime)
    clock = wakeTime
    #expect(try store.sessionAttentionSummary().clientIDs == [owner.id, partner.id])

    let (wokenRow, woken) = try attention(in: store, for: owner)
    try store.setSessionAttention(woken, for: owner.id, on: wokenRow, sleepUntil: time("2026-12-21", 720).start)
    let attendance = try store.groupAttendanceSession(for: visit)
    let preview = try store.previewGroupAttendance([partner.id], in: attendance)
    _ = try store.saveGroupAttendance(preview, in: attendance)
    #expect(try store.sessionAttentionSummary().clientIDs == [owner.id])
    let (_, payment) = try attention(in: store, for: owner)
    #expect(payment.kind == .needsPayment)
    #expect(!payment.isSleeping(at: clock))
}

@Test func interruptedAttentionSaveRollsBackAndCanBeRetried() throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let client = try store.addClient(name: "Jamie Example")
    _ = try store.book(clientID: client.id, at: practice.time("2026-12-14"))
    let row = try #require(store.sessionVisits(for: client.id, projecting: []).first)
    let now = try practice.time("2026-12-15").start
    let issue = try #require(row.attentionIssues(at: now).first)
    let date = try practice.time("2026-12-17").start
    let database = try DatabaseQueue(path: practice.database.path)
    try database.write { db in
        try db.execute(sql: """
            CREATE TRIGGER reject_sleep BEFORE INSERT ON session_attention_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) {
        try store.setSessionAttention(issue, for: client.id, on: row, sleepUntil: date)
    }
    #expect(try store.sessionAttentionSummary().clientIDs == [client.id])
    #expect(try database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM session_attention_op") } == 0)
    try database.write { try $0.execute(sql: "DROP TRIGGER reject_sleep") }
    try store.setSessionAttention(issue, for: client.id, on: row, sleepUntil: date)
    #expect(try store.sessionAttentionSummary().clientIDs.isEmpty)
    #expect(try database.read { try Int.fetchOne($0, sql: "SELECT COUNT(*) FROM session_attention_outbox") } == 1)
}

@Test(arguments: [false, true])
func savingRepeatingAppointmentBooksItsFirstVisitAtomically(isGroup: Bool) throws {
    let practice = GroupPractice()
    let store = try practice.open(asOf: "2026-12-15")
    let peer = try practice.open(asOf: "2026-12-15")
    try practice.setPricing(in: store)
    let client = try store.addClient(name: "Jamie Example")
    let partner = try store.addClient(name: "Robin Example")
    let group = isGroup ? try store.createClientGroup(memberIDs: [client.id, partner.id], defaults: practice.defaults) : nil
    let first = try practice.time("2026-12-14")
    let next = try practice.time(isGroup ? "2026-12-28" : "2026-12-21")
    let recurrence: StandingRecurrence = isGroup ? .everyOtherWeek : .weekly
    let requestID = UUID()

    func save(in target: PracticeStore, capture: ((StandingEditReceipt) -> Void)? = nil)
        throws -> (slot: StandingSlot, firstVisit: Appointment) {
        if let group {
            return try target.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
                                                       startingAt: first, recurrence: recurrence, id: requestID, capture: capture)
        }
        return try target.bookRepeatingAppointment(clientID: client.id, startingAt: first, recurrence: recurrence,
                                                   id: requestID, capture: capture)
    }

    let other = try store.addClient(name: "Avery Example")
    let occupied = try peer.book(clientID: other.id, at: first)
    #expect(throws: ScheduleError.overlap(client: other.name)) { try save(in: store) }
    #expect(try peer.standingSlots().isEmpty)
    #expect(try peer.appointments() == [occupied])
    try peer.cancel(appointmentID: occupied.id, reason: "Test reservation")

    let db = try DatabaseQueue(path: practice.database.path)
    let outboxTable = isGroup ? "client_group_outbox" : "personal_standing_slot_outbox"
    func outboxCounts() throws -> [Int] {
        try db.read { db in
            try [outboxTable, "appointment_outbox"].map { table in
                try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM \(table)") ?? 0
            }
        }
    }
    let before = try outboxCounts()
    try db.write {
        try $0.execute(sql: """
            CREATE TRIGGER reject_first_repeat_booking BEFORE INSERT ON appointment_outbox
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try save(in: store) }
    #expect(try peer.standingSlots().isEmpty)
    #expect(try peer.appointments().isEmpty)
    #expect(try outboxCounts() == before)
    try db.write { try $0.execute(sql: "DROP TRIGGER reject_first_repeat_booking") }

    let ledgerBefore = try peer.ledgerHistory()
    var receipt: StandingEditReceipt?
    let saved = try save(in: store) { receipt = $0 }
    let retry = try save(in: peer) { _ in Issue.record("A retry must not register a second edit.") }
    #expect(retry.firstVisit == saved.firstVisit)
    #expect(try peer.standingSlots() == [saved.slot])
    #expect(try peer.appointments() == [saved.firstVisit])
    #expect(saved.firstVisit.time == first)
    #expect(saved.firstVisit.group == group?.roster)
    #expect(try peer.bookingHistory(appointmentID: saved.firstVisit.id).map(\.kind) == [.create])
    #expect(try peer.projectedStandingVisits(on: first.start).isEmpty)
    #expect(try peer.projectedStandingVisits(on: next.start).compactMap(\.time) == [next])
    #expect(try outboxCounts() == before.map { $0 + 1 })
    #expect(try peer.ledgerHistory() == ledgerBefore)

    let participants = group?.members ?? [client]
    for member in participants {
        let pending = try #require(try peer.sessionVisits(for: member.id, projecting: []).first)
        #expect(pending.id == saved.firstVisit.id && pending.time == first)
        #expect(pending.isRepeating && pending.isParticipant && pending.outcome == nil)
        #expect(pending.charges.isEmpty)
    }

    let undone = try store.restoreStandingEdit(#require(receipt), undo: true)
    #expect(try peer.standingSlots().isEmpty)
    #expect(try peer.appointments().isEmpty)
    let redone = try store.restoreStandingEdit(undone, undo: false)
    #expect(try peer.standingSlots() == [saved.slot])
    #expect(try peer.appointments() == [saved.firstVisit])

    let session = try peer.groupAttendanceSession(for: saved.firstVisit)
    let attendance = try peer.previewGroupAttendance(Set(participants.map(\.id)), in: session)
    _ = try peer.saveGroupAttendance(attendance, in: session)
    #expect(try peer.sessionVisits(for: client.id, projecting: []).first?.attended == true)
    #expect(throws: SavedBookingEditError.recordedAttendance(saved.firstVisit.id)) {
        try store.restoreStandingEdit(redone, undo: true)
    }
    #expect(try peer.standingSlots() == [saved.slot])
    #expect(try peer.appointments() == [saved.firstVisit])
}
