import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentStandingMoveSyncTests {
    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanChooseTheOtherMoveOfAProjectedVisit(groupBooking: Bool, chooseOnFirst: Bool) async throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let scenario = try await setup(groupBooking: groupBooking, zone: zone)
        let fixture = scenario.fixture
        let first = fixture.first, second = fixture.second
        let late = try await fixture.anotherPeer()
        let winter = try AppointmentTime(civilDate: "2027-02-10", minuteOfDay: 645, zone: zone, duration: 45)
        let summer = try AppointmentTime(civilDate: "2027-07-14", minuteOfDay: 750, zone: zone, duration: 75)
        #expect(zone.secondsFromGMT(for: winter.start) != zone.secondsFromGMT(for: summer.start))
        let proposal = scenario.proposal
        #expect(try first.store.projectedStandingVisits(on: scenario.original.start) == [proposal])
        #expect(try second.store.projectedStandingVisits(on: scenario.original.start) == [proposal])
        #expect(try first.store.appointments().isEmpty && second.store.appointments().isEmpty)

        let chooser = chooseOnFirst ? first : second
        let other = chooseOnFirst ? second : first
        let note = "Independent calendar test profile note"
        let independent = try fixture.edit(other) { $0.notes = note }

        var moves: [BookingOperation] = []
        var batches: [[PracticeSyncStoredOperation]] = []
        for (device, destination) in [(first, winter), (second, summer)] {
            let preview = try device.store.previewStandingVisitMove(proposal, to: destination)
            #expect(preview.repeatingVisitID == proposal.id && preview.otherVisits.isEmpty)
            #expect(preview.changes.map(\.originalTime) == [scenario.original])
            let saved = try device.store.saveBookingMove(preview)
            #expect(saved.map(\.id) == [proposal.id] && saved.map(\.time) == [destination])
            let pending = try await fixture.pending(device)
            let move = try occurrenceOperation(pending, .create, to: destination, after: [], in: scenario)
            moves.append(move)
            batches.append(pending)
            let copy = try fixture.restoreLocal(from: device.store)
            #expect(try copy.bookingHistory(appointmentID: proposal.id) == [move])
            #expect(try copy.projectedStandingVisits(on: scenario.original.start).isEmpty)
            #expect(try await pendingBookingIDs(in: copy) == [move.id])
            #expect(try await fixture.upload(device) == pending)
        }

        try await fixture.fetch(batches[1].map(\.operation.id), on: first)
        try await fixture.fetch(batches[0].map(\.operation.id), on: second)
        let heads = Set(moves.map(\.id))
        for device in [first, second] {
            try checkOpen(in: device.store, scenario: scenario, moves: moves)
            #expect(try device.store.clientProfile(id: fixture.clientID).details.notes == note)
        }
        let open = try fixture.restoreLocal(from: chooser.store)
        try checkOpen(in: open, scenario: scenario, moves: moves)

        let kept = moves[chooseOnFirst ? 1 : 0]
        try chooser.store.resolveBookingConflict(appointmentID: proposal.id, expectedHeads: heads, choosing: kept.id)
        let pending = try await fixture.pending(chooser)
        let choice = try occurrenceOperation(pending, .resolve, to: kept.time, after: heads, in: scenario)
        #expect(pending.map(\.operation.id) == [choice.id] && choice.chosenOperationID == kept.id)
        let copy = try fixture.restoreLocal(from: chooser.store)
        #expect(try await pendingBookingIDs(in: copy) == [choice.id])
        try checkSettled(in: copy, scenario: scenario, history: moves + [choice], choice: choice)
        #expect(try await fixture.upload(chooser, acknowledge: false) == pending)
        try await fixture.fetch([choice.id], on: late)
        #expect(try late.store.bookingHistory(appointmentID: proposal.id).isEmpty)
        try await fixture.fetch([kept.id, independent], on: late)
        #expect(try late.store.bookingHistory(appointmentID: proposal.id) == [kept])
        try await fixture.fetch([moves[chooseOnFirst ? 0 : 1].id], on: late)
        try await fixture.fetch([choice.id, choice.id], on: other)
        #expect(try await fixture.upload(chooser) == pending)
        for device in [first, second, late] {
            try checkSettled(in: device.store, scenario: scenario, history: moves + [choice], choice: choice)
            #expect(try device.store.clientProfile(id: fixture.clientID).details.notes == note)
            try fixture.checkRetained(batches.flatMap { $0 } + pending, on: device)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: other.store)
        let after = try AppointmentTime(civilDate: kept.time.civilDate, minuteOfDay: 875, zone: zone, duration: 60)
        let preview = try recovered.second.store.previewBookingMove(appointmentID: proposal.id, to: after)
        _ = try recovered.second.store.saveBookingMove(preview)
        let later = try await recovered.upload(recovered.second)
        let laterMove = try occurrenceOperation(later, .move, to: after, after: [choice.id], in: scenario)
        try await recovered.fetch([laterMove.id], on: recovered.first)
        try checkSettled(in: recovered.first.store, scenario: scenario, history: moves + [choice, laterMove], choice: laterMove)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func movingAProjectedVisitAndItsDisplacedBookingUndoAndRedoTogether(groupBooking: Bool) async throws {
        let scenario = try await setup(groupBooking: groupBooking, zone: .gmt)
        let fixture = scenario.fixture
        let author = fixture.first, peer = fixture.second
        let third = try #require(fixture.thirdClientID)
        let original = scenario.original
        let adjacent = try AppointmentTime(civilDate: original.civilDate, minuteOfDay: 600, zone: .gmt, duration: 60)
        let dated = try author.store.book(clientID: third, at: adjacent)
        let initial = try await fixture.upload(author)
        let datedRoot = try PracticeBookingSyncWire.booking(#require(initial.first))
        try await fixture.fetch([datedRoot.id], on: peer)
        let destination = try AppointmentTime(civilDate: original.civilDate, minuteOfDay: 570, zone: .gmt, duration: 60)
        let displaced = try AppointmentTime(civilDate: original.civilDate, minuteOfDay: 630, zone: .gmt, duration: 60)
        let preview = try author.store.previewStandingVisitMove(scenario.proposal, to: destination)
        #expect(preview.changes.map(\.appointment.time) == [destination, displaced])
        var captured: BookingEditReceipt?
        _ = try author.store.saveBookingMove(preview, recording: { captured = $0 })
        let edit = try #require(captured)
        let saved = try await fixture.pending(author)
        let committed = try occurrenceOperation(saved, .create, to: destination, after: [], in: scenario)
        let shifted = try datedOperation(saved, dated: dated, to: displaced, after: datedRoot.id)
        let savedCopy = try fixture.restoreLocal(from: author.store)
        #expect(try await pendingBookingIDs(in: savedCopy) == [committed.id, shifted.id])
        try checkMovedPair(in: savedCopy, scenario: scenario, standingTime: destination, datedID: dated.id, datedTime: displaced)
        #expect(try await fixture.upload(author) == saved)
        try await fixture.fetch([committed.id, shifted.id], on: peer)
        try checkMovedPair(in: peer.store, scenario: scenario, standingTime: destination, datedID: dated.id, datedTime: displaced)

        let undone = try author.store.restoreBookingEdit(edit.before, ifCurrent: edit.after)
        let undo = try await fixture.pending(author)
        let withdrawal = try occurrenceOperation(undo, .withdraw, to: destination, after: [committed.id], in: scenario)
        let unshift = try datedOperation(undo, dated: dated, to: adjacent, after: shifted.id)
        let undoCopy = try fixture.restoreLocal(from: author.store)
        #expect(try await pendingBookingIDs(in: undoCopy) == [withdrawal.id, unshift.id])
        try checkMovedPair(in: undoCopy, scenario: scenario, standingTime: nil, datedID: dated.id, datedTime: adjacent)
        #expect(try await fixture.upload(author) == undo)
        try await fixture.fetch([unshift.id, withdrawal.id], on: peer)
        try checkMovedPair(in: peer.store, scenario: scenario, standingTime: nil, datedID: dated.id, datedTime: adjacent)

        _ = try author.store.restoreBookingEdit(edit.after, ifCurrent: undone)
        let redo = try await fixture.pending(author)
        let recreated = try occurrenceOperation(redo, .create, to: destination, after: [withdrawal.id], in: scenario)
        let shiftedAgain = try datedOperation(redo, dated: dated, to: displaced, after: unshift.id)
        let redoCopy = try fixture.restoreLocal(from: author.store)
        #expect(try await pendingBookingIDs(in: redoCopy) == [recreated.id, shiftedAgain.id])
        try checkMovedPair(in: redoCopy, scenario: scenario, standingTime: destination, datedID: dated.id, datedTime: displaced)
        #expect(try await fixture.upload(author) == redo)
        try await fixture.fetch([recreated.id, shiftedAgain.id], on: peer)
        try checkMovedPair(in: peer.store, scenario: scenario, standingTime: destination, datedID: dated.id, datedTime: displaced)
        try fixture.checkRetained(saved + undo + redo, on: peer)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: redoCopy)
        let moved = try AppointmentTime(civilDate: original.civilDate, minuteOfDay: 765, zone: .gmt, duration: 60)
        let later = try recovered.second.store.previewBookingMove(appointmentID: scenario.proposal.id, to: moved)
        _ = try recovered.second.store.saveBookingMove(later)
        let updates = try await recovered.upload(recovered.second)
        let final = try occurrenceOperation(updates, .move, to: moved, after: [recreated.id], in: scenario)
        try await recovered.fetch([final.id], on: recovered.first)
        try checkMovedPair(in: recovered.first.store, scenario: scenario, standingTime: moved, datedID: dated.id, datedTime: displaced)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func aMoveToAnotherOccurrenceDayRequiresConsentAndKeepsBothOccurrences(groupBooking: Bool, otherBooked: Bool) async throws {
        let scenario = try await setup(groupBooking: groupBooking, zone: .gmt)
        let fixture = scenario.fixture
        let author = fixture.first, peer = fixture.second
        let nextTime = try AppointmentTime(civilDate: "2027-01-19", minuteOfDay: 540, zone: .gmt, duration: 60)
        let next = try #require(scenario.proposal.slot.visit(on: nextTime.start))
        #expect(next.id != scenario.proposal.id)
        let otherRoot: BookingOperation?
        if otherBooked {
            _ = try author.store.bookStandingVisits([next])
            let saved = try await fixture.upload(author)
            let exact = try PracticeBookingSyncWire.booking(#require(saved.first))
            #expect(saved.count == 1 && exact.appointmentID == next.id && exact.time == nextTime)
            try await fixture.fetch([exact.id], on: peer)
            otherRoot = exact
        } else { otherRoot = nil }
        let destination = try AppointmentTime(civilDate: next.civilDate, minuteOfDay: 780, zone: .gmt, duration: 60)
        let preview = try author.store.previewStandingVisitMove(scenario.proposal, to: destination)
        #expect(preview.repeatingVisitID == scenario.proposal.id && preview.needsReview)
        #expect(preview.otherVisits.map(\.id) == [next.id] && preview.otherVisits.map(\.time) == [nextTime])
        #expect(preview.otherVisits.map(\.isBooked) == [otherBooked])
        #expect(throws: BookingError.sameDayVisitNeedsReview) {
            try author.store.saveBookingMove(preview)
        }
        #expect(try await fixture.pending(author).isEmpty)
        #expect(try author.store.bookingHistory(appointmentID: scenario.proposal.id).isEmpty)

        _ = try author.store.saveBookingMove(preview, acceptingSameDayVisits: true)
        let pending = try await fixture.pending(author)
        let moved = try occurrenceOperation(pending, .create, to: destination, after: [], in: scenario)
        #expect(pending.count == 1)
        let copy = try fixture.restoreLocal(from: author.store)
        #expect(try await pendingBookingIDs(in: copy) == [moved.id])
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([moved.id], on: peer)
        for store in [copy, author.store, peer.store] {
            #expect(try store.bookingHistory(appointmentID: scenario.proposal.id) == [moved])
            #expect(try store.bookingHistory(appointmentID: next.id) == (otherRoot.map { [$0] } ?? []))
            #expect(try store.projectedStandingVisits(on: scenario.original.start).isEmpty)
            #expect(try store.projectedStandingVisits(on: nextTime.start) == (otherBooked ? [] : [next]))
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: copy)
        if let otherRoot {
            let booking = try #require(restored.second.store.appointments().first { $0.id == next.id })
            try restored.second.store.setBookingConfirmation(true, for: booking, expectedRevisionIDs: [otherRoot.id])
        } else {
            _ = try restored.second.store.bookStandingVisits([next])
        }
        let further = try await restored.upload(restored.second)
        let nextOp = try PracticeBookingSyncWire.booking(#require(further.first))
        #expect(further.count == 1 && nextOp.appointmentID == next.id && nextOp.time == nextTime)
        #expect(nextOp.kind == (otherBooked ? .confirm : .create))
        try await restored.fetch([nextOp.id], on: restored.first)
        #expect(try restored.first.store.appointments().map(\.id) == [next.id, moved.appointmentID])
        #expect(try restored.first.store.bookingHistory(appointmentID: scenario.proposal.id) == [moved])
        try await restored.checkCaughtUp()
    }

    private struct Scenario {
        let fixture: DevelopmentProfileCloudFixture
        let original: AppointmentTime
        let proposal: StandingVisit

        var roster: GroupRoster? { proposal.slot.group?.roster }
    }

    private func setup(groupBooking: Bool, zone: TimeZone) async throws -> Scenario {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: groupBooking ? 2 : 1, timeZone: zone)
        let store = fixture.first.store
        let pricing = try store.sessionPricing()
        _ = try store.editSessionPricing(.init(durations: [45, 60, 75], maximumPeople: groupBooking ? 2 : 1,
            plans: pricing.settings.plans), expectedRevisionID: pricing.revisionID)
        let original = try AppointmentTime(civilDate: "2027-01-12", minuteOfDay: 540, zone: zone, duration: 60)
        let slot: StandingSlot
        if groupBooking {
            let group = try store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                defaults: .init(duration: 60, name: "Example repeating partners"))
            slot = try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: original)
        } else {
            slot = try store.addStandingSlot(clientID: fixture.clientID, startingAt: original)
        }
        let setup = try await fixture.upload(fixture.first)
        try await fixture.fetch(setup.map(\.operation.id), on: fixture.second)
        return .init(fixture: fixture, original: original, proposal: try #require(slot.visit(on: original.start)))
    }

    private func occurrenceOperation(_ entries: [PracticeSyncStoredOperation], _ kind: BookingOperation.Kind,
                                     to destination: AppointmentTime, after parents: Set<UUID>,
                                     in scenario: Scenario) throws -> BookingOperation {
        let type = scenario.roster == nil ? PracticeBookingSyncWire.recordType : PracticeBookingSyncWire.groupRecordType
        let operations = try entries.filter { $0.operation.recordType == type }.map(PracticeBookingSyncWire.booking)
        let operation = try #require(operations.first { $0.appointmentID == scenario.proposal.id })
        #expect(operation.kind == kind && operation.time == destination && operation.predecessors == parents)
        #expect(operation.standingSlotID == scenario.proposal.slot.id && operation.occurrenceDate == scenario.original.civilDate)
        #expect(operation.clientID == scenario.proposal.slot.client.id && operation.group == scenario.roster)
        return operation
    }

    private func datedOperation(_ entries: [PracticeSyncStoredOperation], dated: Appointment,
                                to destination: AppointmentTime, after parent: UUID) throws -> BookingOperation {
        let operations = try entries.filter { $0.operation.recordType == PracticeBookingSyncWire.recordType }.map(PracticeBookingSyncWire.booking)
        let operation = try #require(operations.first { $0.appointmentID == dated.id })
        #expect(operation.kind == .move && operation.time == destination && operation.predecessors == [parent])
        #expect(operation.standingSlotID == nil && operation.occurrenceDate == nil && operation.group == nil)
        return operation
    }

    private func pendingBookingIDs(in store: PracticeStore) async throws -> Set<UUID> {
        try await store.db.read { try Set(UUID.fetchAll($0, sql: "SELECT op_id FROM appointment_outbox")) }
    }

    private func checkOpen(in store: PracticeStore, scenario: Scenario, moves: [BookingOperation]) throws {
        let state = try #require(store.bookingStates().first)
        #expect(state.id == scenario.proposal.id && state.phase == .conflict && state.headIDs == Set(moves.map(\.id)))
        #expect(state.heldTimes.count == 2 && moves.allSatisfy { state.heldTimes.contains($0.time) })
        #expect(try store.projectedStandingVisits(on: scenario.original.start).isEmpty)
        let third = try #require(scenario.fixture.thirdClientID)
        for move in moves {
            #expect(throws: ScheduleError.overlap(client: scenario.proposal.slot.displayName)) {
                try store.book(clientID: third, at: move.time)
            }
        }
    }

    private func checkSettled(in store: PracticeStore, scenario: Scenario, history: [BookingOperation],
                              choice: BookingOperation) throws {
        let state = try #require(store.bookingStates().first)
        #expect(state.phase == .scheduled && state.headIDs == [choice.id] && state.heldTimes.isEmpty)
        #expect(state.time == choice.time && state.group == scenario.roster)
        let actual = try store.bookingHistory(appointmentID: scenario.proposal.id)
        #expect(Dictionary(uniqueKeysWithValues: actual.map { ($0.id, $0) }) ==
                Dictionary(uniqueKeysWithValues: history.map { ($0.id, $0) }))
        #expect(try store.projectedStandingVisits(on: scenario.original.start).isEmpty)
    }

    private func checkMovedPair(in store: PracticeStore, scenario: Scenario, standingTime: AppointmentTime?,
                                datedID: UUID, datedTime: AppointmentTime) throws {
        let bookings = try store.appointments()
        #expect(bookings.count == (standingTime == nil ? 1 : 2))
        #expect(bookings.first { $0.id == scenario.proposal.id }?.time == standingTime)
        #expect(bookings.first { $0.id == datedID }?.time == datedTime)
        #expect(try store.projectedStandingVisits(on: scenario.original.start) == (standingTime == nil ? [scenario.proposal] : []))
        #expect(try store.bookingStates().allSatisfy { $0.phase == .scheduled && $0.overlappingBookingIDs.isEmpty })
    }
}
