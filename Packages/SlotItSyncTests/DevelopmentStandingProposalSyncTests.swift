import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentStandingProposalSyncTests {
    @Test(arguments: [false, true])
    func eitherPeerCanChooseTheOtherConfirmedCommitmentOverASkip(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let chooser = chooseOnFirst ? fixture.first : fixture.second
        let booker = chooseOnFirst ? fixture.second : fixture.first
        let original = try AppointmentTime(civilDate: "2026-12-08", minuteOfDay: 540, zone: .gmt, duration: 60)
        let moved = try AppointmentTime(civilDate: original.civilDate, minuteOfDay: 660, zone: .gmt, duration: 60)
        let slot = try chooser.store.addStandingSlot(clientID: fixture.clientID, startingAt: original)
        let root = try await fixture.upload(chooser)
        try await fixture.fetch(root.map(\.operation.id), on: booker)
        let proposal = try #require(slot.visit(on: original.start))
        try chooser.store.cancelStandingVisit(slotID: slot.id, on: original.start,
            reason: "Fake client skipped this date", expectedProposal: proposal)
        _ = try booker.store.moveStandingVisit(slotID: slot.id, on: original.start, to: moved)
        let appointment = try #require(try booker.store.appointments().first)
        try booker.store.setBookingConfirmation(true, for: appointment)
        let skippedBatch = try await fixture.upload(chooser)
        let bookedBatch = try await fixture.upload(booker)
        let skip = try PracticeBookingSyncWire.booking(#require(skippedBatch.first))
        let bookedHistory = try bookedBatch.map(PracticeBookingSyncWire.booking)
        let booked = try #require(bookedHistory.first { $0.kind == .create })
        let locked = try #require(bookedHistory.first { $0.kind == .confirm })
        #expect(skippedBatch.count == 1 && bookedBatch.count == 2)
        #expect(skip.isStandingSkip && booked.appointmentID == skip.appointmentID && locked.predecessors == [booked.id])
        try await fixture.fetch([skip.id], on: booker)
        try await fixture.fetch(chooseOnFirst ? [locked.id, booked.id] : [booked.id], on: chooser)
        let competing: Set<UUID> = [skip.id, booked.id]
        for peer in [chooser, booker] {
            let state = try #require(try peer.store.bookingStates().first)
            #expect(state.phase == .conflict && state.headIDs == competing)
            #expect(Set(state.heldTimes.map(\.start)) == [original.start, moved.start])
        }

        try chooser.store.resolveBookingConflict(appointmentID: proposal.id, expectedHeads: competing, choosing: booked.id)
        let pending = try await fixture.pending(chooser)
        let decision = try PracticeBookingSyncWire.booking(#require(pending.first))
        #expect(pending.count == 1 && decision.kind == .resolve)
        #expect(decision.chosenOperationID == booked.id && decision.predecessors == competing)
        #expect(decision.standingSlotID == slot.id && decision.occurrenceDate == original.civilDate && decision.time == moved)
        let local = try #require(try chooser.store.bookingStates().first)
        #expect(local.phase == (chooseOnFirst ? .confirmed : .scheduled))
        if !chooseOnFirst { try await fixture.fetch([locked.id], on: chooser) }
        let copy = try fixture.restoreLocal(from: chooser.store)
        #expect(try copy.appointments() == [appointment])
        #expect(try copy.bookingStates().first?.headIDs == [decision.id])
        #expect(try copy.bookingStates().first?.confirmationIDs == [locked.id])
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([decision.id], on: booker)
        let complete: Set<UUID> = [booked.id, locked.id, skip.id, decision.id]
        for peer in [chooser, booker] {
            let state = try #require(try peer.store.bookingStates().first)
            #expect(state.phase == .confirmed && state.headIDs == [decision.id] && state.confirmationIDs == [locked.id])
            #expect(state.heldTimes.isEmpty && !state.canRestoreStandingProposal)
            #expect(Set(try peer.store.bookingHistory(appointmentID: appointment.id).map(\.id)) == complete)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: copy)
        try recovered.second.store.setBookingConfirmation(false, for: appointment, expectedRevisionIDs: [decision.id, locked.id])
        let updates = try await recovered.upload(recovered.second)
        let unlocked = try PracticeBookingSyncWire.booking(#require(updates.first))
        #expect(updates.count == 1 && unlocked.kind == .unconfirm && unlocked.predecessors == [locked.id])
        try await recovered.fetch([unlocked.id], on: recovered.first)
        #expect(try recovered.first.store.appointments() == [appointment])
        #expect(try recovered.first.store.bookingStates().first?.phase == .scheduled)
        #expect(try recovered.first.store.bookingStates().first?.headIDs == [decision.id])
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanChooseTheOtherSkipAndRestoreIt(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let chooser = chooseOnFirst ? fixture.first : fixture.second
        let skipper = chooseOnFirst ? fixture.second : fixture.first
        let original = try AppointmentTime(civilDate: "2026-12-08", minuteOfDay: 540, zone: .gmt, duration: 60)
        let moved = try AppointmentTime(civilDate: original.civilDate, minuteOfDay: 660, zone: .gmt, duration: 60)
        let slot = try chooser.store.addStandingSlot(clientID: fixture.clientID, startingAt: original)
        let root = try await fixture.upload(chooser)
        try await fixture.fetch(root.map(\.operation.id), on: skipper)
        let proposal = try #require(slot.visit(on: original.start))
        try skipper.store.cancelStandingVisit(slotID: slot.id, on: original.start,
            reason: "Fake client skipped this date", expectedProposal: proposal)
        try chooser.store.moveStandingVisit(slotID: slot.id, on: original.start, to: moved)
        let skippedBatch = try await fixture.upload(skipper)
        let bookedBatch = try await fixture.upload(chooser)
        #expect(skippedBatch.count == 1)
        #expect(bookedBatch.count == 1)
        let skip = try PracticeBookingSyncWire.booking(#require(skippedBatch.first))
        let booked = try PracticeBookingSyncWire.booking(#require(bookedBatch.first))
        #expect(skip.isStandingSkip)
        #expect(booked.kind == .create && booked.appointmentID == skip.appointmentID)
        try await fixture.fetch([booked.id], on: skipper)
        try await fixture.fetch([skip.id], on: chooser)
        let latePeer = try await fixture.anotherPeer()
        let expectedHeads: Set<UUID> = [skip.id, booked.id]
        let clientName = try chooser.store.clientProfile(id: fixture.clientID).client.name
        for peer in [chooser, skipper, latePeer] {
            let conflict = try #require(try peer.store.bookingStates().first)
            #expect(conflict.phase == .conflict)
            #expect(conflict.headIDs == expectedHeads)
            #expect(Set(conflict.heldTimes.map(\.start)) == [original.start, moved.start])
            #expect(!conflict.canRestoreStandingProposal)
            #expect(throws: ScheduleError.overlap(client: clientName)) {
                try peer.store.book(clientID: fixture.recipientID, at: moved)
            }
        }
        let openCopy = try fixture.restoreLocal(from: chooser.store)
        #expect(try openCopy.bookingStates().first?.headIDs == expectedHeads)
        #expect(try openCopy.bookingStates().first?.heldTimes.count == 2)

        try chooser.store.resolveBookingConflict(appointmentID: proposal.id, expectedHeads: expectedHeads, choosing: skip.id)
        let resolutionPending = try await fixture.pending(chooser)
        #expect(resolutionPending.count == 1)
        let decision = try PracticeBookingSyncWire.booking(#require(resolutionPending.first))
        #expect(decision.kind == .resolveCancellation)
        #expect(decision.chosenOperationID == skip.id)
        #expect(decision.predecessors == expectedHeads)
        #expect(decision.time == original)
        #expect(decision.reason == skip.reason)
        let choiceCopy = try fixture.restoreLocal(from: chooser.store)
        #expect(try choiceCopy.bookingStates().first?.canRestoreStandingProposal == true)
        _ = try await fixture.upload(chooser)
        try await fixture.fetch([decision.id], on: skipper)
        for peer in [chooser, skipper] {
            let state = try #require(try peer.store.bookingStates().first)
            #expect(state.phase == .cancelled)
            #expect(state.headIDs == [decision.id])
            #expect(state.canRestoreStandingProposal)
            #expect(state.heldTimes.isEmpty)
        }

        try skipper.store.restoreSkippedStandingVisit(proposal, expectedHeads: [decision.id])
        let restorationPending = try await fixture.pending(skipper)
        #expect(restorationPending.count == 1)
        let restoration = try PracticeBookingSyncWire.booking(#require(restorationPending.first))
        #expect(restoration.kind == .restoreProposal)
        #expect(restoration.predecessors == [decision.id])
        #expect(restoration.time == skip.time && restoration.standingSlotID == skip.standingSlotID)
        let restorationCopy = try fixture.restoreLocal(from: skipper.store)
        #expect(try restorationCopy.projectedStandingVisits(on: original.start) == [proposal])
        _ = try await fixture.upload(skipper)
        try await fixture.fetch([restoration.id], on: latePeer)
        #expect(try latePeer.store.bookingStates().first?.headIDs == expectedHeads)
        try await fixture.fetch([decision.id], on: latePeer)
        try await fixture.fetch([restoration.id], on: chooser)
        let completeHistory: Set<UUID> = [skip.id, booked.id, decision.id, restoration.id]
        for peer in [chooser, skipper, latePeer] {
            #expect(try peer.store.bookingStates().isEmpty)
            #expect(try peer.store.projectedStandingVisits(on: original.start) == [proposal])
            #expect(Set(try peer.store.bookingHistory(appointmentID: proposal.id).map(\.id)) == completeHistory)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: restorationCopy)
        let newBooking = try recovered.second.store.bookStandingVisit(slotID: slot.id, on: original.start)
        let update = try await recovered.upload(recovered.second)
        #expect(update.count == 1)
        #expect(newBooking.id == proposal.id)
        try await recovered.fetch(update.map(\.operation.id), on: recovered.first)
        #expect(try recovered.first.store.appointments() == [newBooking])
        try await recovered.checkCaughtUp()
    }

    @Test func aSelectedCancellationOfABookedVisitDoesNotBecomeARestorableSkip() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let original = try AppointmentTime(civilDate: "2026-12-08", minuteOfDay: 540, zone: .gmt, duration: 60)
        let moved = try AppointmentTime(civilDate: original.civilDate, minuteOfDay: 660, zone: .gmt, duration: 60)
        let slot = try fixture.first.store.addStandingSlot(clientID: fixture.clientID, startingAt: original)
        let visit = try fixture.first.store.bookStandingVisit(slotID: slot.id, on: original.start)
        let initial = try await fixture.upload(fixture.first)
        try await fixture.fetch(initial.map(\.operation.id), on: fixture.second)
        _ = try fixture.first.store.move(appointmentID: visit.id, to: moved)
        try fixture.second.store.cancel(appointmentID: visit.id, reason: "Fake client cancelled the booking")
        let changed = try await fixture.upload(fixture.first)
        let cancelled = try await fixture.upload(fixture.second)
        let cancelID = try #require(cancelled.first?.operation.id)
        try await fixture.fetch(changed.map(\.operation.id), on: fixture.second)
        try await fixture.fetch([cancelID], on: fixture.first)
        let conflict = try #require(try fixture.first.store.bookingStates().first)
        try fixture.first.store.resolveBookingConflict(appointmentID: visit.id, expectedHeads: conflict.headIDs, choosing: cancelID)
        let decision = try await fixture.upload(fixture.first)
        let decisionID = try #require(decision.first?.operation.id)
        try await fixture.fetch([decisionID], on: fixture.second)
        let proposal = try #require(slot.visit(on: original.start))
        let invalidRestore = BookingOperation(appointmentID: visit.id, clientID: fixture.clientID, kind: .restoreProposal,
            time: original, predecessors: [decisionID], standingSlotID: slot.id, occurrenceDate: original.civilDate,
            recordedAt: original.start)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.bookingStates().first?.canRestoreStandingProposal == false)
            #expect(throws: BookingError.appointmentChanged) {
                try peer.store.restoreSkippedStandingVisit(proposal, expectedHeads: [decisionID])
            }
            #expect(throws: BookingError.invalidOperation) { try peer.store.replayBookingOperations([invalidRestore]) }
        }
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func skipAndRestoreAProposalRoundTripThroughEitherPeer(restoreFromFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let day = try AppointmentTime(civilDate: "2026-12-08", minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: day)
        let root = try await fixture.upload(author)
        #expect(root.map(\.operation.id) == [slot.id])
        try await fixture.fetch([slot.id], on: peer)
        let proposal = try #require(slot.visit(on: day.start))
        let skipReason = "Fake client is away"
        try author.store.cancelStandingVisit(slotID: slot.id, on: day.start, reason: skipReason, expectedProposal: proposal)
        let pending = try await fixture.pending(author)
        #expect(pending.count == 1)
        let envelope = try #require(pending.first)
        let skip = try PracticeBookingSyncWire.booking(envelope)
        #expect(skip.kind == .cancel)
        #expect(skip.predecessors.isEmpty)
        #expect(skip.appointmentID == proposal.id)
        #expect(skip.standingSlotID == slot.id)
        #expect(skip.occurrenceDate == day.civilDate)
        #expect(skip.time == day)
        #expect(skip.reason == skipReason)
        let pendingSkip = try fixture.restoreLocal(from: author.store)
        #expect(try pendingSkip.bookingHistory(appointmentID: proposal.id) == [skip])
        #expect(try pendingSkip.bookingStates().first?.canRestoreStandingProposal == true)
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([skip.id], on: peer)
        #expect(try peer.store.bookingHistory(appointmentID: proposal.id) == [skip])
        #expect(try peer.store.bookingStates().first?.canRestoreStandingProposal == true)

        let chooser = restoreFromFirst ? author : peer
        let other = restoreFromFirst ? peer : author
        try chooser.store.restoreSkippedStandingVisit(proposal, expectedHeads: [skip.id])
        let pendingRestore = try await fixture.pending(chooser)
        #expect(pendingRestore.count == 1)
        let resumed = try PracticeBookingSyncWire.booking(#require(pendingRestore.first))
        #expect(resumed.kind == .restoreProposal)
        #expect(resumed.predecessors == [skip.id])
        #expect(resumed.time == day)
        #expect(resumed.standingSlotID == slot.id)
        let copy = try fixture.restoreLocal(from: chooser.store)
        let copied = try copy.bookingHistory(appointmentID: proposal.id)
        #expect(copied.count == 2 && copied.contains(skip) && copied.contains(resumed))
        #expect(try copy.bookingStates().isEmpty)
        #expect(try await fixture.upload(chooser) == pendingRestore)
        try await fixture.fetch([resumed.id], on: other)
        #expect(try other.store.bookingStates().isEmpty)
        let synced = try other.store.bookingHistory(appointmentID: proposal.id)
        #expect(synced.count == 2 && synced.contains(skip) && synced.contains(resumed))
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: chooser.store)
        let visit = try restored.second.store.bookStandingVisit(slotID: slot.id, on: day.start)
        #expect(visit.id == proposal.id)
        let further = try await restored.upload(restored.second)
        #expect(further.count == 1)
        let committed = try PracticeBookingSyncWire.booking(#require(further.first))
        #expect(committed.kind == .create)
        #expect(committed.predecessors.isEmpty)
        try await restored.fetch([committed.id], on: restored.first)
        #expect(try restored.first.store.appointments() == [visit])
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func skipAfterWithdrawalWaitsForItsPredecessorAndRestoresTheSameOccurrence(groupBooking: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let day = try AppointmentTime(civilDate: "2026-12-08", minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot: StandingSlot
        if groupBooking {
            let current = try author.store.sessionPricing()
            _ = try author.store.editSessionPricing(.init(durations: [60], maximumPeople: 2, plans: [fixture.originalPlan]),
                expectedRevisionID: current.revisionID)
            let pricing = try await fixture.upload(author)
            try await fixture.fetch(pricing.map(\.operation.id), on: peer)
            let group = try author.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                defaults: .init(duration: 60, name: "Example partners"))
            slot = try author.store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: day)
        } else {
            slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: day)
        }
        let root = try await fixture.upload(author)
        try await fixture.fetch(root.map(\.operation.id), on: peer)

        let proposal = try #require(slot.visit(on: day.start))
        var captured: BookingEditReceipt?
        _ = try author.store.lockStandingVisit(proposal, recording: { captured = $0 })
        let beforeUndo = try #require(captured)
        let lock = try await fixture.upload(author)
        #expect(lock.count == 2)
        try await fixture.fetch(lock.map(\.operation.id), on: peer)
        #expect(try peer.store.bookingStates().first?.phase == .confirmed)
        _ = try author.store.restoreBookingEdit(beforeUndo.before, ifCurrent: beforeUndo.after)
        let undo = try await fixture.upload(author)
        #expect(undo.count == 1)
        let withdrawn = try PracticeBookingSyncWire.booking(#require(undo.first))
        #expect(withdrawn.kind == .withdraw)
        #expect(withdrawn.appointmentID == proposal.id)

        let reason = "Fake client is away after Undo"
        try author.store.cancelStandingVisit(slotID: slot.id, on: day.start, reason: reason, expectedProposal: proposal)
        let skipPending = try await fixture.pending(author)
        let skipEntry = try #require(skipPending.first)
        let skip = try PracticeBookingSyncWire.booking(skipEntry)
        #expect(skipPending.count == 1)
        #expect(skipEntry.operation.recordType == (groupBooking ? PracticeBookingSyncWire.groupRecordType : PracticeBookingSyncWire.recordType))
        #expect(skip.kind == .skipProposal)
        #expect(skip.predecessors == [withdrawn.id])
        #expect(skip.standingSlotID == slot.id)
        #expect(skip.occurrenceDate == day.civilDate)
        #expect(skip.time == day)
        #expect(skip.reason == reason)
        #expect(skip.group == slot.group?.roster)
        let pendingSkip = try fixture.restoreLocal(from: author.store)
        #expect(try pendingSkip.bookingStates().first?.headIDs == [skip.id])
        #expect(try pendingSkip.bookingStates().first?.canRestoreStandingProposal == true)
        _ = try await fixture.upload(author)
        try await fixture.fetch([skip.id], on: peer)
        #expect(try peer.store.bookingStates().first?.phase == .confirmed)
        try await fixture.fetch([withdrawn.id], on: peer)
        #expect(try peer.store.bookingStates().first?.headIDs == [skip.id])
        #expect(try peer.store.bookingStates().first?.canRestoreStandingProposal == true)

        try peer.store.restoreSkippedStandingVisit(proposal, expectedHeads: [skip.id])
        let restorePending = try await fixture.pending(peer)
        let restoredProposal = try PracticeBookingSyncWire.booking(#require(restorePending.first))
        #expect(restorePending.count == 1)
        #expect(restoredProposal.kind == .restoreProposal)
        #expect(restoredProposal.predecessors == [skip.id])
        #expect(restoredProposal.appointmentID == proposal.id)
        let pendingRestore = try fixture.restoreLocal(from: peer.store)
        #expect(try pendingRestore.bookingHistory(appointmentID: proposal.id).contains(restoredProposal))
        #expect(try pendingRestore.projectedStandingVisits(on: day.start) == [proposal])
        _ = try await fixture.upload(peer)
        try await fixture.fetch([restoredProposal.id], on: author)
        #expect(try author.store.projectedStandingVisits(on: day.start) == [proposal])
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pendingRestore)
        let visit = try recovered.second.store.bookStandingVisit(slotID: slot.id, on: day.start)
        let committed = try await recovered.upload(recovered.second)
        #expect(committed.count == 1)
        #expect(try PracticeBookingSyncWire.booking(#require(committed.first)).predecessors.isEmpty)
        #expect(visit.id == proposal.id)
        try await recovered.fetch(committed.map(\.operation.id), on: recovered.first)
        #expect(try recovered.first.store.appointments() == [visit])
        try await recovered.checkCaughtUp()
    }
}
