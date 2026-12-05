import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

@MainActor
struct DevelopmentGroupBookingSyncTests {
    @Test(arguments: [false, true])
    func ordinaryStandingCommitAndCommitWithANoteShareTheBookingHistory(groupBooking: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = try Self.time(540)
        let author = fixture.first
        let peer = fixture.second
        let slot: StandingSlot
        if groupBooking {
            let group = try await createGroup(fixture)
            slot = try author.store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: first)
        } else {
            slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: first)
        }
        let roots = try await fixture.upload(author)
        try await fixture.fetch(roots.map(\.operation.id), on: peer)
        let proposal = try #require(slot.visit(on: first.start))
        var captured: BookingEditReceipt?
        let booked = try #require(try author.store.bookStandingVisits([proposal], recording: { captured = $0 }).first)
        let receipt = try #require(captured)
        let pending = try await fixture.pending(author)
        let create = try PracticeBookingSyncWire.booking(#require(pending.first))
        #expect(pending.count == 1 && create.kind == .create && create.predecessors.isEmpty)
        #expect(create.standingSlotID == slot.id && create.occurrenceDate == first.civilDate && create.group == slot.group?.roster)
        #expect(try bookingPendingIDs(in: fixture.restoreLocal(from: author.store)) == [create.id])
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([create.id], on: peer)
        #expect(try peer.store.appointments() == [booked] && booked.id == proposal.id)

        let undone = try author.store.restoreBookingEdit(receipt.before, ifCurrent: receipt.after)
        let undo = try await fixture.pending(author)
        let withdrawal = try PracticeBookingSyncWire.booking(#require(undo.first))
        #expect(undo.count == 1 && withdrawal.kind == .withdraw && withdrawal.predecessors == [create.id])
        #expect(try bookingPendingIDs(in: fixture.restoreLocal(from: author.store)) == [withdrawal.id])
        #expect(try await fixture.upload(author) == undo)
        try await fixture.fetch([withdrawal.id], on: peer)
        #expect(try peer.store.projectedStandingVisits(on: first.start) == [proposal])

        _ = try author.store.restoreBookingEdit(receipt.after, ifCurrent: undone)
        let redo = try await fixture.pending(author)
        let recreation = try PracticeBookingSyncWire.booking(#require(redo.first))
        #expect(redo.count == 1 && recreation.kind == .create && recreation.predecessors == [withdrawal.id])
        #expect(recreation.standingSlotID == slot.id && recreation.appointmentID == create.appointmentID)
        #expect(try bookingPendingIDs(in: fixture.restoreLocal(from: author.store)) == [recreation.id])
        #expect(try await fixture.upload(author) == redo)
        try await fixture.fetch([recreation.id], on: peer)
        #expect(try peer.store.appointments() == [booked])

        let following = try AppointmentTime(civilDate: "2026-12-27", minuteOfDay: first.minuteOfDay, zone: .gmt, duration: 60)
        let secondProposal = try #require(slot.visit(on: following.start))
        let text = "Fake note written directly on the standing proposal"
        let notedVisit = try peer.store.bookStandingVisit(secondProposal, withSessionNote: text, expectedRevisionID: nil)
        let pendingBooking = try await fixture.pending(peer)
        let commit = try PracticeBookingSyncWire.booking(#require(pendingBooking.first))
        #expect(pendingBooking.count == 1 && commit.kind == .create && commit.predecessors.isEmpty)
        #expect(commit.standingSlotID == slot.id && commit.occurrenceDate == following.civilDate && commit.group == slot.group?.roster)
        #expect(commit.appointmentID == notedVisit.id)
        let pendingNoteID = try #require(try peer.store.calendarSessionNotes(for: [notedVisit], proposals: []).current[notedVisit.id]?.revisionID)
        let pendingCopy = try fixture.restoreLocal(from: peer.store)
        #expect(try bookingPendingIDs(in: pendingCopy) == [commit.id])
        #expect(try pendingCopy.calendarSessionNotes(for: [notedVisit], proposals: []).current[notedVisit.id]?.revisionID == pendingNoteID)
        let restoredNotes = try await pendingCopy.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM session_note_outbox") }
        #expect(restoredNotes == [pendingNoteID])
        #expect(try await fixture.upload(peer) == pendingBooking)
        let pendingNote = try await fixture.pending(peer)
        let noteEnvelope = try #require(pendingNote.first)
        let note = try PracticeSessionNoteSyncWire.decode(noteEnvelope)
        #expect(pendingNote.map(\.operation.id) == [pendingNoteID])
        #expect(note.visitID == notedVisit.id && note.body == text && note.predecessorID == nil)
        #expect(try await fixture.upload(peer) == pendingNote)
        try await fixture.fetch([noteEnvelope.operation.id], on: author)
        #expect(try author.store.appointments() == [booked])
        try await fixture.fetch([commit.id], on: author)
        #expect(try author.store.appointments() == [booked, notedVisit])
        #expect(try author.store.calendarSessionNotes(for: [notedVisit], proposals: []).current[notedVisit.id]?.text == text)
        #expect(try author.store.sessionNoteSyncConflictVisitIDs(for: fixture.binding).isEmpty)
        #expect(try peer.store.sessionNoteSyncConflictVisitIDs(for: fixture.binding).isEmpty)
        try await checkQueues(fixture)

        let restored = try await fixture.restore(from: pendingCopy)
        let nextNote = "Fake follow-up after restoring the booked proposal"
        try restored.second.store.saveSessionNote(nextNote, for: notedVisit.id, expectedRevisionID: noteEnvelope.operation.id)
        let further = try await restored.upload(restored.second)
        let furtherEntry = try #require(further.first)
        let newRevision = try PracticeSessionNoteSyncWire.decode(furtherEntry)
        #expect(further.count == 1 && newRevision.predecessorID == noteEnvelope.operation.id)
        try await restored.fetch([furtherEntry.operation.id], on: restored.first)
        #expect(try restored.first.store.calendarSessionNotes(for: [notedVisit], proposals: []).current[notedVisit.id]?.text == nextNote)
        #expect(try restored.first.store.appointments() == [booked, notedVisit])
        try await checkQueues(restored)
    }

    @Test(arguments: [false, true])
    func repeatingRootAndFirstBookingSaveTogetherAndWaitForTheRoot(groupBooking: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let group: ClientGroup?
        if groupBooking { group = try await createGroup(fixture) }
        else { group = nil }
        let first = try Self.time(540)
        let series: (slot: StandingSlot, firstVisit: Appointment)
        if let group {
            series = try fixture.first.store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
                                                                      startingAt: first, recurrence: .weekends)
        } else {
            series = try fixture.first.store.bookRepeatingAppointment(clientID: fixture.clientID, startingAt: first,
                                                                      recurrence: .weekends)
        }
        let pending = try await fixture.pending(fixture.first)
        let root = try #require(pending.first { $0.operation.recordType == PracticeStandingRootSync.recordType })
        let visitEntry = try #require(pending.first { PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType) })
        let rootPayload = try #require(try JSONSerialization.jsonObject(with: Data(root.operation.payloadJSON.utf8)) as? [String: Any])
        #expect(root.operation.id == series.slot.id)
        #expect(rootPayload["clientID"] as? String == fixture.clientID.uuidString)
        #expect(rootPayload["groupID"] as? String == group?.id.uuidString)
        #expect(rootPayload["firstDate"] as? String == first.civilDate)
        #expect(rootPayload["startMinute"] as? Int == first.minuteOfDay)
        #expect(rootPayload["duration"] as? Int == first.duration)
        #expect(rootPayload["timeZone"] as? String == first.zone.identifier)
        #expect(rootPayload["recurrence"] as? String == "weekends")
        let visit = try PracticeBookingSyncWire.booking(visitEntry)
        #expect(visit.standingSlotID == series.slot.id)
        #expect(visit.appointmentID == series.firstVisit.id)
        #expect(visit.occurrenceDate == first.civilDate)
        #expect(visit.group == group?.roster)
        #expect(pending.count == (groupBooking ? 3 : 2))

        let localBackup = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try standingPendingIDs(in: localBackup) == [series.slot.id])
        #expect(try bookingPendingIDs(in: localBackup) == [visit.id])
        #expect(try localBackup.bookingHistory(appointmentID: visit.appointmentID) == [visit])

        #expect(try await fixture.upload(fixture.first) == pending)
        try await fixture.fetch([visit.id], on: fixture.second)
        #expect(try fixture.second.store.bookingStates().isEmpty)
        try await fixture.fetch([root.operation.id], on: fixture.second)
        if let group {
            #expect(try fixture.second.store.standingSlots().isEmpty)
            try await fixture.fetch([group.revisionID], on: fixture.second)
        }
        #expect(try fixture.second.store.standingSlots() == [series.slot])
        #expect(try fixture.second.store.bookingHistory(appointmentID: visit.appointmentID) == [visit])
        try await checkQueues(fixture)
        let restored = try await fixture.restore(from: fixture.second.store)
        let nextDay = try AppointmentTime(civilDate: "2026-12-26", minuteOfDay: 540, zone: .gmt, duration: 60)
        let nextVisit = try restored.second.store.bookStandingVisit(slotID: series.slot.id, on: nextDay.start)
        let further = try await restored.upload(restored.second)
        #expect(try further.map { try PracticeBookingSyncWire.booking($0).appointmentID } == [nextVisit.id])
        try await restored.fetch(further.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.appointments().map(\.id) == [series.firstVisit.id, nextVisit.id])
        try await checkQueues(restored)
    }

    @Test func datedGroupBookingWaitsForItsRosterAndKeepsExactLockAndUnlockHistoryAfterRestore() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let group = try await createGroup(fixture)
        let time = try Self.time(600)
        let visit = try fixture.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        try fixture.first.store.setBookingConfirmation(true, for: visit)
        let pending = try await fixture.pending(fixture.first)
        let history = try fixture.first.store.bookingHistory(appointmentID: visit.id)
        let booking = pending.filter { $0.operation.recordType == PracticeBookingSyncWire.groupRecordType }
        #expect(booking.count == 2)
        #expect(Set(try booking.map { try PracticeBookingSyncWire.booking($0).kind }) == [.create, .confirm])
        #expect(try booking.allSatisfy { try PracticeBookingSyncWire.booking($0).group == group.roster })
        let initial = try #require(try booking.first { try PracticeBookingSyncWire.booking($0).kind == .create })
        let lock = try #require(try booking.first { try PracticeBookingSyncWire.booking($0).kind == .confirm })
        #expect(try PracticeBookingSyncWire.booking(lock).predecessors == [initial.operation.id])

        _ = try await fixture.upload(fixture.first)
        try await fixture.fetch([lock.operation.id, initial.operation.id], on: fixture.second)
        #expect(try fixture.second.store.bookingStates().isEmpty)
        try await fixture.fetch([group.revisionID], on: fixture.second)
        #expect(try fixture.second.store.bookingStates().first?.phase == .confirmed)
        #expect(Set(try fixture.second.store.bookingHistory(appointmentID: visit.id).map(\.id)) == Set(history.map(\.id)))
        #expect(try fixture.second.store.appointments() == [visit])

        try fixture.second.store.setBookingConfirmation(false, for: visit)
        let unlocked = try await fixture.pending(fixture.second)
        let record = try #require(unlocked.first)
        let unlock = try PracticeBookingSyncWire.booking(record)
        #expect(unlocked.count == 1)
        #expect(unlock.kind == .unconfirm)
        #expect(unlock.predecessors == [lock.operation.id])
        #expect(unlock.group == group.roster)
        let pendingRestore = try fixture.restoreLocal(from: fixture.second.store)
        #expect(try bookingPendingIDs(in: pendingRestore) == [unlock.id])
        #expect(try pendingRestore.bookingStates().first?.phase == .scheduled)
        #expect(try pendingRestore.bookingHistory(appointmentID: visit.id).last { $0.id == unlock.id } == unlock)

        _ = try await fixture.upload(fixture.second)
        try await fixture.fetch([unlock.id], on: fixture.first)
        try await checkQueues(fixture)
        let restored = try await fixture.restore(from: fixture.first.store)
        #expect(try restored.second.store.bookingStates().first?.phase == .scheduled)
        let moved = try Self.time(720)
        _ = try restored.second.store.move(appointmentID: visit.id, to: moved)
        let further = try await restored.upload(restored.second)
        #expect(try further.map { try PracticeBookingSyncWire.booking($0).kind } == [.move])
        try await restored.fetch(further.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.bookingStates().first?.time == moved)
        #expect(try restored.first.store.bookingStates().first?.group == group.roster)
        try await checkQueues(restored)
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherMoveAndBothCandidateTimesStayHeldDuringReview(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let group = try await createGroup(fixture)
        let original = try Self.time(600)
        let visit = try fixture.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: original)
        let created = try await fixture.upload(fixture.first)
        try await fixture.fetch(created.map(\.operation.id), on: fixture.second)

        let firstTime = try Self.time(720)
        let secondTime = try Self.time(900)
        _ = try fixture.first.store.move(appointmentID: visit.id, to: firstTime)
        _ = try fixture.second.store.move(appointmentID: visit.id, to: secondTime)
        let left = try await fixture.upload(fixture.first)
        let right = try await fixture.upload(fixture.second)
        let leftID = try #require(left.first?.operation.id)
        let rightID = try #require(right.first?.operation.id)
        #expect(left.count == 1)
        #expect(right.count == 1)
        try await fixture.fetch([leftID], on: fixture.second)
        try await fixture.fetch([rightID], on: fixture.first)
        let bothHeads: Set<UUID> = [leftID, rightID]
        for peer in [fixture.first, fixture.second] {
            let state = try #require(peer.store.bookingStates().first)
            #expect(state.id == visit.id)
            #expect(state.phase == .conflict)
            #expect(state.headIDs == bothHeads)
            #expect(Set(state.heldTimes.map(\.start)) == [firstTime.start, secondTime.start])
            #expect(state.group == group.roster)
            #expect(throws: ScheduleError.self) {
                try peer.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: secondTime)
            }
        }

        let local = chooseOnFirst ? fixture.first : fixture.second
        let remote = chooseOnFirst ? fixture.second : fixture.first
        let selected = chooseOnFirst ? rightID : leftID
        let chosenTime = chooseOnFirst ? secondTime : firstTime
        try local.store.resolveBookingConflict(appointmentID: visit.id, expectedHeads: bothHeads, choosing: selected)
        let decision = try await fixture.upload(local)
        let result = try PracticeBookingSyncWire.booking(try #require(decision.first))
        #expect(decision.count == 1)
        #expect(result.predecessors == bothHeads)
        #expect(result.chosenOperationID == selected)
        #expect(result.kind == .resolve)
        #expect(result.group == group.roster)
        try await fixture.fetch(decision.map(\.operation.id), on: remote)
        for peer in [local, remote] {
            let state = try #require(peer.store.bookingStates().first)
            #expect(state.id == visit.id)
            #expect(state.phase == .scheduled)
            #expect(state.time == chosenTime)
            #expect(state.headIDs == [result.id])
        }
        try await checkQueues(fixture)
    }

    @Test func datedGroupCreateAndCancellationUndoAndRedoUseTheSameHistory() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let group = try await createGroup(fixture)
        let time = try Self.time(600)
        var recordedCreate: BookingEditReceipt?
        let visit = try fixture.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time,
                                                 recording: { recordedCreate = $0 })
        let create = try #require(recordedCreate)
        let initial = try await fixture.upload(fixture.first)
        try await fixture.fetch(initial.map(\.operation.id), on: fixture.second)
        #expect(try fixture.second.store.appointments() == [visit])

        let undoCreate = try fixture.first.store.restoreBookingEdit(create.before, ifCurrent: create.after)
        try await deliver(.withdraw, visit: visit, resultingPhase: nil, in: fixture)
        _ = try fixture.first.store.restoreBookingEdit(create.after, ifCurrent: undoCreate)
        try await deliver(.create, visit: visit, resultingPhase: .scheduled, in: fixture)

        let beforeCancellation = try #require(try fixture.first.store.bookingStates().first)
        var recordedCancellation: BookingEditReceipt?
        try fixture.first.store.cancelUnrecordedBooking(visit, expectedRevisionIDs: beforeCancellation.headIDs,
            reason: "Fake cancellation", recording: { recordedCancellation = $0 })
        let cancellation = try #require(recordedCancellation)
        try await deliver(.cancel, visit: visit, resultingPhase: .cancelled, in: fixture)
        let undoCancel = try fixture.first.store.restoreBookingEdit(cancellation.before, ifCurrent: cancellation.after)
        try await deliver(.reinstate, visit: visit, resultingPhase: .scheduled, in: fixture)
        _ = try fixture.first.store.restoreBookingEdit(cancellation.after, ifCurrent: undoCancel)
        let pending = try await fixture.pending(fixture.first)
        let restored = try fixture.restoreLocal(from: fixture.first.store)
        #expect(try bookingPendingIDs(in: restored) == Set(pending.map(\.operation.id)))
        try await deliver(.cancel, visit: visit, resultingPhase: .cancelled, in: fixture)
        try await checkQueues(fixture)
        #expect(try fixture.first.store.bookingHistory(appointmentID: visit.id) == fixture.second.store.bookingHistory(appointmentID: visit.id))
    }

    private func deliver(_ kind: BookingOperation.Kind, visit: Appointment, resultingPhase: BookingState.Phase?,
                         in fixture: DevelopmentProfileCloudFixture) async throws {
        let pending = try await fixture.upload(fixture.first)
        #expect(pending.count == 1)
        let operation = try PracticeBookingSyncWire.booking(try #require(pending.first))
        #expect(operation.kind == kind)
        #expect(operation.appointmentID == visit.id)
        #expect(operation.time == visit.time)
        #expect(operation.group == visit.group)
        #expect(operation.predecessors.count == 1)
        if kind == .cancel { #expect(operation.reason == "Fake cancellation") }
        try await fixture.fetch([operation.id], on: fixture.second)
        #expect(try fixture.second.store.bookingStates().first?.phase == resultingPhase)
    }

    private func createGroup(_ fixture: DevelopmentProfileCloudFixture) async throws -> ClientGroup {
        let current = try fixture.first.store.sessionPricing()
        _ = try fixture.first.store.editSessionPricing(.init(durations: [60], maximumPeople: 2, plans: [fixture.originalPlan]),
            expectedRevisionID: current.revisionID)
        let pricing = try await fixture.upload(fixture.first)
        try await fixture.fetch(pricing.map(\.operation.id), on: fixture.second)
        return try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                         defaults: .init(duration: 60, name: "Example partners"))
    }

    private func checkQueues(_ fixture: DevelopmentProfileCloudFixture) async throws {
        try await fixture.checkCaughtUp()
        for peer in [fixture.first, fixture.second] {
            #expect(try bookingPendingIDs(in: peer.store).isEmpty)
            #expect(try standingPendingIDs(in: peer.store).isEmpty)
        }
    }

    private func bookingPendingIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in
            try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM appointment_outbox"))
        }
    }

    private func standingPendingIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in
            try Set(UUID.fetchAll(db, sql: """
                SELECT standing_id FROM personal_standing_slot_outbox
                UNION SELECT standing_id FROM client_group_outbox WHERE standing_id IS NOT NULL
                """))
        }
    }

    private static func time(_ start: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: "2026-12-20", minuteOfDay: start, zone: .gmt, duration: 60)
    }
}
