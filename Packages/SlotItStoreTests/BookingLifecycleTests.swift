import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func weeklySelectionIsReadOnlyUntilCommitAndRevalidatesAtomically() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let first = try practice.time("2026-11-25", at: 720).start
    let lastTime = try practice.time("2026-12-01", at: 1020)
    let seventh = lastTime.start
    let lastSlot = try store.addStandingSlot(clientID: slots.moving.client.id, startingAt: lastTime)
    let eighth = try practice.time("2026-12-02", at: 720).start
    let preview = try store.previewStandingBookings(firstDate: first, lastDate: seventh)
    #expect(Set(preview.map(\.visit.slot.id)) == [slots.vacant.id, slots.moving.id, lastSlot.id])
    #expect(preview.allSatisfy { $0.issue == nil })
    #expect(try store.previewStandingBookings(firstDate: first, lastDate: seventh).map(\.visit) == preview.map(\.visit))
    #expect(try practice.operationCounts() == [0, 0])
    #expect(throws: BookingError.selectionExceedsSevenDays) {
        try store.previewStandingBookings(firstDate: first, lastDate: eighth)
    }
    let lateVisit = try #require(slots.moving.visit(on: eighth))
    let selection = preview.map(\.visit).sorted { $0.slot.firstTime.minuteOfDay < $1.slot.firstTime.minuteOfDay }
    #expect(throws: BookingError.selectionExceedsSevenDays) {
        try store.bookStandingVisits([selection[0], lateVisit])
    }

    let peer = try practice.open()
    let block = try peer.saveTrainerBlock(civilDate: "2026-11-25", localMinutes: 930..<960)
    let blocked = try store.previewStandingBookings(firstDate: first, lastDate: seventh)
    #expect(blocked.first { $0.visit.id == selection[1].id }?.issue == .trainerBlocked)
    #expect(throws: ScheduleError.trainerBlocked) { try store.bookStandingVisits(selection) }
    #expect(try practice.operationCounts() == [0, 0])
    try peer.withdrawTrainerBlock(id: block.id)

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { db in
        try db.execute(sql: """
            CREATE TRIGGER fail_second_outbox BEFORE INSERT ON appointment_outbox
            WHEN (SELECT COUNT(*) FROM appointment_outbox) = 1
            BEGIN SELECT RAISE(ABORT, 'test interruption'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try store.bookStandingVisits(selection) }
    #expect(try practice.operationCounts() == [0, 0])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_second_outbox") }
    let booked = try store.bookStandingVisits(selection)
    #expect(booked.map(\.id) == selection.map(\.id))
    #expect(try store.bookStandingVisits(selection) == booked)
    #expect(try practice.open().appointments() == booked)
    #expect(try practice.operationCounts() == [3, 3])
}

@Test func confirmationMoveCancellationAndReinstatementPreserveOccurrenceAndHistory() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let initial = try practice.time(practice.dates[0], at: 900)
    let destination = try practice.time("2026-11-26", at: 720)
    let occurrence = try #require(slots.moving.visit(on: initial.start))
    try store.confirmStandingVisit(slotID: slots.moving.id, on: initial.start)
    try store.confirmStandingVisit(slotID: slots.moving.id, on: initial.start)
    let confirmed = try #require(try store.bookingStates().first)
    #expect(confirmed.phase == .confirmed)
    #expect(try practice.operationCounts() == [2, 2])

    let peer = try practice.open()
    let moved = try peer.move(appointmentID: occurrence.id, to: destination, reason: "Client requested Thursday")
    #expect(throws: BookingError.appointmentChanged) {
        try store.confirm(appointmentID: occurrence.id, expectedHeads: confirmed.headIDs)
    }
    #expect(try store.bookingStates().first?.phase == .scheduled)
    #expect(try store.projectedStandingVisits(on: initial.start).allSatisfy { $0.id != occurrence.id })

    try store.confirm(appointmentID: occurrence.id)
    try store.cancel(appointmentID: occurrence.id, reason: "Client cancelled")
    try store.cancel(appointmentID: occurrence.id, reason: "Client cancelled")
    #expect(try peer.bookingStates().first?.phase == .cancelled)
    #expect(try peer.appointments().isEmpty)
    let alternate = try peer.book(clientID: slots.vacant.client.id, at: destination)
    #expect(throws: ScheduleError.overlap(client: alternate.client.name)) {
        try store.reinstate(appointmentID: occurrence.id, at: destination)
    }
    try peer.cancel(appointmentID: alternate.id, reason: "No longer needed")
    #expect(try store.reinstate(appointmentID: occurrence.id, at: destination) == moved)
    #expect(try store.reinstate(appointmentID: occurrence.id, at: destination) == moved)
    let reopened = try practice.open()
    #expect(try reopened.bookingStates().first { $0.id == occurrence.id }?.phase == .scheduled)
    let history = try reopened.bookingHistory(appointmentID: occurrence.id)
    #expect(history.count == 6)
    #expect(history.allSatisfy { $0.standingSlotID == slots.moving.id && $0.occurrenceDate == initial.civilDate })
    #expect(Set(history.filter { $0.kind == .confirm }.map(\.time.start)) == [initial.start, destination.start])
    #expect(history.first { $0.kind == .move }?.reason == "Client requested Thursday")
    #expect(history.first { $0.kind == .cancel }?.reason == "Client cancelled")
}

@Test func proposalCancellationFreesItsReservationAndCrossDateMovesRequireReview() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let noon = try practice.time(practice.dates[0], at: 720)
    #expect(throws: ScheduleError.standingOverlap(client: slots.vacant.client.name)) {
        try store.book(clientID: slots.moving.client.id, at: noon)
    }
    #expect(throws: BookingError.cancellationReasonRequired) {
        try store.cancelStandingVisit(slotID: slots.vacant.id, on: noon.start, reason: "  ")
    }
    try store.cancelStandingVisit(slotID: slots.vacant.id, on: noon.start, reason: "Client away")
    try store.cancelStandingVisit(slotID: slots.vacant.id, on: noon.start, reason: "Client away")
    #expect(try store.projectedStandingVisits(on: noon.start).map(\.slot.id) == [slots.moving.id])
    let booking = try store.book(clientID: slots.moving.client.id, at: noon)
    let next = try practice.time(practice.dates[1], at: 600)
    #expect(throws: BookingError.sameDayVisitNeedsReview) { try store.move(appointmentID: booking.id, to: next) }
    #expect(try store.move(appointmentID: booking.id, to: next, acceptSameDayVisit: true).time == next)

    let original = try practice.time(practice.dates[0], at: 900)
    let newTime = try practice.time("2026-11-26", at: 840)
    let moved = try store.moveStandingVisit(slotID: slots.moving.id, on: original.start, to: newTime)
    #expect(moved.id == slots.moving.visit(on: original.start)?.id)
    #expect(try store.projectedStandingVisits(on: original.start).isEmpty)
}

@Test func calendarDeletionRevalidatesTheSelectedProposal() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let peer = try practice.open()
    let slots = try practice.seed(in: store)
    let day = try practice.time(practice.dates[0], at: 720).start
    let nextWeek = try practice.time(practice.dates[1], at: 720).start
    let bookedElsewhere = try #require(slots.moving.visit(on: day))
    let booking = try peer.bookStandingVisit(slotID: slots.moving.id, on: day)
    #expect(throws: BookingError.appointmentChanged) {
        try store.cancelStandingVisit(slotID: slots.moving.id, on: day, reason: "Removed from calendar",
                                      expectedProposal: bookedElsewhere)
    }
    #expect(try store.appointments() == [booking])

    let proposal = try #require(slots.vacant.visit(on: day))
    try store.cancelStandingVisit(slotID: slots.vacant.id, on: day, reason: "Removed from calendar",
                                  expectedProposal: proposal)
    let reopened = try practice.open()
    #expect(try reopened.projectedStandingVisits(on: day).isEmpty)
    #expect(try reopened.projectedStandingVisits(on: nextWeek).contains { $0.slot.id == slots.vacant.id })
    #expect(try reopened.bookingHistory(appointmentID: proposal.id).map(\.kind) == [.cancel])
    #expect(try practice.operationCounts() == [2, 2])
}

@Test func savedConfirmationInvalidatesVacancySuggestionWhileScheduledVisitCanMove() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    try practice.saveAbsence(for: slots.vacant, in: store)
    try store.setWeeklyAvailability(WeeklyAvailability(weekday: 4, window: 720..<990), for: slots.moving.client.id)

    let days = try practice.dates.prefix(2).map { try practice.time($0, at: 900).start }
    let confirmed = try store.bookStandingVisit(slotID: slots.moving.id, on: days[0])
    let scheduled = try store.bookStandingVisit(slotID: slots.moving.id, on: days[1])
    let suggestions = try store.previewVacancyMoves(on: days, movingSlotID: slots.moving.id)
    try #require(suggestions.map(\.original.id) == [confirmed.id, scheduled.id])

    let peer = try practice.open()
    try peer.confirm(appointmentID: confirmed.id)
    #expect(try store.previewVacancyMoves(on: days, movingSlotID: slots.moving.id) == [suggestions[1]])
    #expect(throws: VacancyError.suggestionUnavailable) {
        try store.acceptVacancyMoves(suggestions.reversed(), movingSlotID: slots.moving.id)
    }
    #expect(try practice.open().appointments() == [confirmed, scheduled])
    #expect(try practice.operationCounts() == [3, 3])
    let moved = try store.acceptVacancyMoves([suggestions[1]], movingSlotID: slots.moving.id)
    #expect(moved.map(\.id) == [scheduled.id])
    #expect(moved.map(\.time) == [suggestions[1].destination])
}

@Test func moveAndCancellationReplayBothOrdersAndReleaseHoldsOnlyAfterResolution() throws {
    let origin = VacancyPractice()
    let store = try origin.open()
    let client = try store.addClient(name: "Jamie Example")
    let other = try store.addClient(name: "Robin Example")
    let noon = try origin.time(origin.dates[0], at: 720)
    let afternoon = try origin.time(origin.dates[0], at: 960)
    let booking = try store.book(clientID: client.id, at: noon)
    let root = try #require(try store.bookingHistory(appointmentID: booking.id).first)
    let mover = try bookingPeer(from: origin)
    let canceller = try bookingPeer(from: origin)
    let moveStore = try mover.open()
    let cancelStore = try canceller.open()
    try moveStore.move(appointmentID: booking.id, to: afternoon)
    try moveStore.confirm(appointmentID: booking.id)
    try cancelStore.cancel(appointmentID: booking.id, reason: "Client cancelled")
    let moveHistory = try moveStore.bookingHistory(appointmentID: booking.id)
    let move = try #require(moveHistory.first { $0.kind == .move })
    let confirm = try #require(moveHistory.first { $0.kind == .confirm })
    let cancel = try #require(try cancelStore.bookingHistory(appointmentID: booking.id).first { $0.kind == .cancel })

    let reversedPractice = try bookingPeer(from: origin)
    let reversed = try reversedPractice.open()
    for operation in [cancel, confirm, move] { try reversed.replayBookingOperations([operation]) }
    try store.replayBookingOperations([move, confirm, cancel, move])
    let conflict = try #require(try store.bookingStates().first)
    #expect(conflict == (try reversedPractice.open().bookingStates().first))
    #expect(conflict.phase == .conflict)
    #expect(conflict.headIDs == [move.id, cancel.id])
    #expect(Set(conflict.heldTimes.map(\.start)) == [noon.start, afternoon.start])
    #expect(try reversedPractice.operationCounts() == [4, 1])
    try reversed.resolveBookingConflict(appointmentID: booking.id, expectedHeads: conflict.headIDs, choosing: cancel.id)
    #expect(try reversed.bookingStates().first?.phase == .cancelled)
    #expect(try reversed.book(clientID: other.id, at: noon).time == noon)
    #expect(try reversed.book(clientID: other.id, at: afternoon).time == afternoon)
    for time in [noon, afternoon] {
        #expect(throws: ScheduleError.overlap(client: client.name)) {
            try store.book(clientID: other.id, at: time)
        }
    }
    #expect(throws: BookingError.appointmentChanged) {
        try store.resolveBookingConflict(appointmentID: booking.id, expectedHeads: [move.id], choosing: move.id)
    }
    let db = try DatabaseQueue(path: origin.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_resolution BEFORE INSERT ON appointment_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.resolveBookingConflict(appointmentID: booking.id, expectedHeads: conflict.headIDs, choosing: move.id)
    }
    #expect(try origin.open().bookingStates() == [conflict])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_resolution") }
    try store.resolveBookingConflict(appointmentID: booking.id, expectedHeads: conflict.headIDs, choosing: move.id)
    try store.resolveBookingConflict(appointmentID: booking.id, expectedHeads: conflict.headIDs, choosing: move.id)
    let history = try store.bookingHistory(appointmentID: booking.id)
    let resolution = try #require(history.first { $0.kind == .resolve })
    #expect(history.count == 5)
    #expect(resolution.chosenOperationID == move.id)
    #expect(resolution.predecessors == conflict.headIDs)
    #expect(try origin.open().bookingStates().first?.phase == .confirmed)
    #expect(try store.book(clientID: other.id, at: noon).time == noon)
    #expect(throws: ScheduleError.overlap(client: client.name)) {
        try store.book(clientID: other.id, at: afternoon)
    }

    // Deliver the complete chain to a store with the same clients and no appointment.
    let empty = try bookingPeer(from: origin)
    let emptyDB = try DatabaseQueue(path: empty.database.path)
    try emptyDB.write {
        try $0.execute(sql: "DELETE FROM appointment_outbox; DELETE FROM appointment_parent; DELETE FROM appointment_op;")
    }
    let receiver = try empty.open()
    try receiver.replayBookingOperations([resolution, confirm, move, cancel])
    #expect(try receiver.bookingStates().isEmpty)
    try receiver.replayBookingOperations([root])
    let settled = try #require(try store.bookingStates().first { $0.id == booking.id })
    #expect(try receiver.bookingStates() == [settled])
    #expect(try empty.operationCounts() == [5, 0])
}

@Test func competingBookingIDsStayVisibleAndIdenticalStandingCommitsCoalesce() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let slots = try practice.seed(in: store)
    let peer = try bookingPeer(from: practice)
    let other = try peer.open()
    let usual = try practice.time(practice.dates[0], at: 900)
    let localStanding = try store.bookStandingVisit(slotID: slots.moving.id, on: usual.start)
    let remoteStanding = try other.bookStandingVisit(slotID: slots.moving.id, on: usual.start)
    #expect(localStanding.id == remoteStanding.id)
    let slot = try practice.time(practice.dates[0], at: 540)
    let local = try store.book(clientID: slots.moving.client.id, at: slot)
    let remote = try other.book(clientID: slots.vacant.client.id, at: slot)
    let localOps = try store.bookingHistory(appointmentID: local.id) + store.bookingHistory(appointmentID: localStanding.id)
    let remoteOps = try other.bookingHistory(appointmentID: remote.id) + other.bookingHistory(appointmentID: remoteStanding.id)
    try store.replayBookingOperations(remoteOps)
    try other.replayBookingOperations(localOps.reversed())
    let results = try store.bookingStates()
    #expect(results == (try other.bookingStates()))
    #expect(results.first { $0.id == localStanding.id }?.heads.count == 2)
    #expect(results.first { $0.id == localStanding.id }?.phase == .scheduled)
    #expect(results.first { $0.id == local.id }?.overlappingBookingIDs == [remote.id])
    #expect(results.first { $0.id == remote.id }?.overlappingBookingIDs == [local.id])
    #expect(Set(try store.appointments().map(\.id)) == [localStanding.id, local.id, remote.id])
    #expect(throws: BookingError.unresolvedConflict) { try store.confirm(appointmentID: local.id) }
    let third = try store.addClient(name: "Morgan Example")
    #expect(throws: ScheduleError.self) { try store.book(clientID: third.id, at: slot) }
    try store.cancel(appointmentID: remote.id, reason: "Keep the other booking")
    #expect(try store.bookingStates().first { $0.id == local.id }?.overlappingBookingIDs.isEmpty == true)
}

@Test func divergingMovesHoldBothTargetsAndReturningToEarlierTimeNeedsFreshConfirmation() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let date = practice.dates[0]
    let original = try practice.time(date, at: 540)
    let midday = try practice.time(date, at: 720)
    let late = try practice.time(date, at: 900)
    let booking = try store.book(clientID: client.id, at: original)
    try store.confirm(appointmentID: booking.id)
    let peer = try bookingPeer(from: practice)
    let other = try peer.open()
    try store.move(appointmentID: booking.id, to: midday)
    try other.move(appointmentID: booking.id, to: late)
    let first = try #require(try store.bookingHistory(appointmentID: booking.id).first { $0.kind == .move })
    let second = try #require(try other.bookingHistory(appointmentID: booking.id).first { $0.kind == .move })
    try store.replayBookingOperations([second])
    try other.replayBookingOperations([first])
    let conflict = try #require(try store.bookingStates().first)
    #expect(try other.bookingStates() == [conflict])
    #expect(Set(conflict.heldTimes.map(\.start)) == [midday.start, late.start])
    try store.resolveBookingConflict(appointmentID: booking.id, expectedHeads: conflict.headIDs, choosing: first.id)
    #expect(try store.bookingStates().first?.phase == .scheduled)
    try store.move(appointmentID: booking.id, to: original)
    #expect(try store.bookingStates().first?.phase == .scheduled)
    #expect(try store.bookingHistory(appointmentID: booking.id).filter { $0.kind == .confirm }.count == 1)
}

@Test func overnightBookingChecksOnlyThePortionOnEachWeekday() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    try store.setPracticeHours(weekday: 2, windows: [0..<1440])
    try store.setPracticeHours(weekday: 3, windows: [0..<1440])
    let client = try store.addClient(name: "Jamie Example")
    let restrictedVisit = try practice.time("2026-11-30", at: 1410, duration: 60)
    try store.setWeeklyAvailability(WeeklyAvailability(weekday: 3, window: 600..<720), for: client.id)
    #expect(throws: ScheduleError.outsideClientAvailability) {
        try store.book(clientID: client.id, at: restrictedVisit)
    }
    #expect(try practice.operationCounts() == [0, 0])

    try store.setWeeklyAvailability(WeeklyAvailability(weekday: 2, window: 1410..<1440), for: client.id)
    let toMidnight = try practice.time("2026-12-07", at: 1410, duration: 30)
    let shortBooking = try store.book(clientID: client.id, at: toMidnight)
    #expect(shortBooking.time == toMidnight)

    try store.setWeeklyAvailability(WeeklyAvailability(weekday: 3, window: 0..<30), for: client.id)
    let overnight = try practice.time("2026-12-14", at: 1410, duration: 60)
    let fullBooking = try store.book(clientID: client.id, at: overnight)
    #expect(fullBooking.time == overnight)
    #expect(try practice.operationCounts() == [2, 2])
}

@Test func overnightGroupBookingChecksTheSecondMembersWindow() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    try store.setPracticeHours(weekday: 2, windows: [0..<1440])
    try store.setPracticeHours(weekday: 3, windows: [0..<1440])
    let first = try store.addClient(name: "Avery Example")
    let second = try store.addClient(name: "Blair Example")
    try store.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 2), expectedRevisionID: nil)
    let group = try store.createClientGroup(memberIDs: [first.id, second.id], defaults: .init(duration: 60))
    try store.setWeeklyAvailability(WeeklyAvailability(weekday: 3, window: 600..<720), for: second.id)
    let overnight = try practice.time("2026-11-30", at: 1410, duration: 60)
    #expect(throws: ScheduleError.outsideClientAvailability) {
        try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: overnight)
    }
    #expect(try practice.operationCounts() == [0, 0])
}

@Test func onlyAnExplicitOverrideCanBookOutsideTheClientWindow() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    try store.setWeeklyAvailability(WeeklyAvailability(weekday: 4, window: 720..<810), for: client.id)
    let date = practice.dates[0]
    let late = try practice.time(date, at: 780, duration: 60)
    #expect(throws: ScheduleError.outsideClientAvailability) { try store.book(clientID: client.id, at: late) }
    let booking = try store.book(clientID: client.id, at: late, overridingAvailability: true)
    #expect(booking.time == late)
    try store.saveClientAbsence(clientID: client.id, civilDate: date, localMinutes: 900..<990)
    let absent = try practice.time(date, at: 900)
    #expect(throws: ScheduleError.outsideClientAvailability) {
        try store.move(appointmentID: booking.id, to: absent, overridingAvailability: true)
    }
    #expect(try store.appointments() == [booking])
}

@Test func replayUnconfirmWaitsForItsConfirmationAndPreservesIndependentAgreement() throws {
    let practice = VacancyPractice()
    let store = try practice.open()
    let robin = try store.addClient(name: "Robin Example")
    let original = try practice.time(practice.dates[0], at: 660)
    let appointment = try store.book(clientID: robin.id, at: original)
    let peer = try bookingPeer(from: practice)
    let other = try peer.open()
    try store.setBookingConfirmation(true, for: appointment)
    try store.setBookingConfirmation(false, for: appointment)
    let history = try store.bookingHistory(appointmentID: appointment.id)
    let confirm = try #require(history.first { $0.kind == .confirm })
    let unconfirm = try #require(history.first { $0.kind == .unconfirm })
    let booking = try #require(history.first { $0.kind == .create })
    #expect(unconfirm.predecessors == [confirm.id])
    #expect(try store.bookingStates().first?.headIDs == [booking.id])

    let malformed = BookingOperation(appointmentID: appointment.id, clientID: robin.id, kind: .unconfirm,
                                     time: original, predecessors: [booking.id], recordedAt: original.start)
    #expect(throws: BookingError.invalidOperation) { try other.replayBookingOperations([malformed]) }
    try other.replayBookingOperations([unconfirm])
    #expect(try other.bookingStates().first?.phase == .scheduled)
    try other.setBookingConfirmation(true, for: appointment)
    let independent = try #require(try other.bookingStates().first?.confirmationIDs.first)
    try other.replayBookingOperations([confirm, unconfirm])
    #expect(try other.bookingStates().first?.confirmationIDs == [independent])
    let independentOp = try #require(try other.bookingHistory(appointmentID: appointment.id).first { $0.id == independent })
    try store.replayBookingOperations([independentOp])
    #expect(try store.bookingStates() == other.bookingStates())

    let destination = try practice.time(practice.dates[0], at: 840)
    try store.move(appointmentID: appointment.id, to: destination)
    #expect(throws: BookingError.appointmentChanged) { try store.setBookingConfirmation(false, for: appointment) }
    #expect(try store.bookingStates().first?.phase == .scheduled)
}

private func bookingPeer(from practice: VacancyPractice) throws -> VacancyPractice {
    let peer = VacancyPractice()
    try FileManager.default.createDirectory(at: peer.directory, withIntermediateDirectories: true)
    let source = try DatabaseQueue(path: practice.database.path)
    let target = try DatabaseQueue(path: peer.database.path)
    try source.backup(to: target)
    return peer
}
