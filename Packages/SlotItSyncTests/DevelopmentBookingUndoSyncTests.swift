import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentBookingUndoSyncTests {
    enum VisitKind: CaseIterable, Sendable { case solo, group, standing, standingGroup }

    @Test(arguments: [false, true], [false, true])
    func unlockingOneAgreementKeepsAnUnobservedAgreementFromTheOtherPeer(groupBooking: Bool, unlockOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: groupBooking ? 2 : 1)
        let first = fixture.first
        let second = fixture.second
        let time = try Self.time(540)
        let visit: Appointment
        if groupBooking {
            let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                defaults: .init(duration: 60, name: "Example booking partners"))
            visit = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        } else {
            visit = try first.store.book(clientID: fixture.clientID, at: time)
        }
        let root = try await fixture.upload(first)
        let initial = try #require(root.first { PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType) })
        let created = try PracticeBookingSyncWire.booking(initial)
        try await fixture.fetch(root.map(\.operation.id), on: second)
        let unlocking = unlockOnFirst ? first : second
        let keeping = unlockOnFirst ? second : first
        try unlocking.store.setBookingConfirmation(true, for: visit, expectedRevisionIDs: [created.id])
        try keeping.store.setBookingConfirmation(true, for: visit, expectedRevisionIDs: [created.id])
        let unlockingChanges = try await fixture.upload(unlocking)
        let independentChanges = try await fixture.upload(keeping)
        let lock = try PracticeBookingSyncWire.booking(#require(unlockingChanges.first))
        let independent = try PracticeBookingSyncWire.booking(#require(independentChanges.first))
        #expect(unlockingChanges.count == 1 && independentChanges.count == 1 && lock.id != independent.id)
        #expect([lock, independent].allSatisfy { $0.kind == .confirm && $0.predecessors == [created.id] && $0.time == time })
        try unlocking.store.setBookingConfirmation(false, for: visit, expectedRevisionIDs: [created.id, lock.id])
        let queued = try await fixture.pending(unlocking)
        let unlock = try PracticeBookingSyncWire.booking(#require(queued.first))
        #expect(queued.count == 1 && unlock.kind == .unconfirm && unlock.predecessors == [lock.id])
        let pending = try fixture.restoreLocal(from: unlocking.store)
        let pendingIDs = try await pending.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM appointment_outbox") }
        #expect(pendingIDs == [unlock.id])
        #expect(try pending.bookingStates().first?.phase == .scheduled)
        #expect(try await fixture.upload(unlocking) == queued)
        try await fixture.fetch([unlock.id], on: keeping)
        #expect(try keeping.store.bookingStates().first?.confirmationIDs == [independent.id])
        try await fixture.fetch([lock.id], on: keeping)
        try await fixture.fetch([independent.id], on: unlocking)
        for peer in [unlocking, keeping] {
            let state = try #require(try peer.store.bookingStates().first)
            #expect(state.phase == .confirmed && state.confirmationIDs == [independent.id])
            #expect(state.headIDs == [created.id] && state.heldTimes.isEmpty && state.group == visit.group)
            #expect(Set(try peer.store.bookingHistory(appointmentID: visit.id).map(\.id)) == [created.id, lock.id, independent.id, unlock.id])
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: keeping.store)
        try restored.second.store.setBookingConfirmation(false, for: visit, expectedRevisionIDs: [created.id, independent.id])
        let next = try await restored.upload(restored.second)
        let final = try PracticeBookingSyncWire.booking(#require(next.first))
        #expect(next.count == 1 && final.kind == .unconfirm && final.predecessors == [independent.id])
        try await restored.fetch([final.id], on: restored.first)
        #expect(try restored.first.store.bookingStates().first?.phase == .scheduled)
        #expect(try restored.first.store.appointments() == [visit])
        try await restored.checkCaughtUp()
    }

    @Test(arguments: VisitKind.allCases)
    func lockAndUnlockUndoAndRedoKeepTheirExactParentsAndRecoverPendingWork(kind: VisitKind) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: kind == .group || kind == .standingGroup ? 2 : 1)
        let author = fixture.first
        let peer = fixture.second
        let time = try Self.time(540)
        let visit: Appointment
        let standingID: UUID?
        switch kind {
        case .solo:
            visit = try author.store.book(clientID: fixture.clientID, at: time)
            standingID = nil
        case .group:
            let group = try author.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                defaults: .init(duration: 60, name: "Example partners"))
            visit = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
            standingID = nil
        case .standing:
            let slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
            visit = try author.store.bookStandingVisit(slotID: slot.id, on: time.start)
            standingID = slot.id
        case .standingGroup:
            let slot = try groupRepeat(startingAt: time, in: fixture)
            visit = try author.store.bookStandingVisit(slotID: slot.id, on: time.start)
            standingID = slot.id
        }
        let initial = try await fixture.upload(author)
        try await fixture.fetch(initial.map(\.operation.id), on: peer)
        let decoded = try initial.filter { PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType) }
            .map(PracticeBookingSyncWire.booking)
        let created = try #require(decoded.first)
        #expect(decoded.count == 1 && created.kind == .create)
        #expect(created.standingSlotID == standingID)
        let latePeer = try await fixture.anotherPeer()

        var captured: BookingEditReceipt?
        try author.store.setBookingConfirmation(true, for: visit, expectedRevisionIDs: [created.id], recording: { captured = $0 })
        let lockReceipt = try #require(captured)
        let (locked, _) = try await deliver(.confirm, after: [created.id], visit: visit, standingID: standingID,
            phase: .confirmed, author: author, peer: peer, in: fixture)
        let lockUndone = try author.store.restoreBookingEdit(lockReceipt.before, ifCurrent: lockReceipt.after)
        let (lockReversed, _) = try await deliver(.unconfirm, after: [locked.id], visit: visit, standingID: standingID,
            phase: .scheduled, author: author, peer: peer, in: fixture)
        try await fixture.fetch([lockReversed.id], on: latePeer)
        #expect(try latePeer.store.bookingHistory(appointmentID: visit.id) == [created])
        try await fixture.fetch([locked.id], on: latePeer)
        #expect(Set(try latePeer.store.bookingHistory(appointmentID: visit.id).map(\.id)) == [created.id, locked.id, lockReversed.id])
        #expect(try latePeer.store.bookingStates().first?.phase == .scheduled)
        _ = try author.store.restoreBookingEdit(lockReceipt.after, ifCurrent: lockUndone)
        let (lockRedone, _) = try await deliver(.confirm, after: [created.id], visit: visit, standingID: standingID,
            phase: .confirmed, author: author, peer: peer, in: fixture)

        captured = nil
        try peer.store.setBookingConfirmation(false, for: visit, expectedRevisionIDs: [created.id, lockRedone.id],
            recording: { captured = $0 })
        let unlockReceipt = try #require(captured)
        _ = try await deliver(.unconfirm, after: [lockRedone.id], visit: visit, standingID: standingID,
            phase: .scheduled, author: peer, peer: author, in: fixture)
        let unlockUndone = try peer.store.restoreBookingEdit(unlockReceipt.before, ifCurrent: unlockReceipt.after)
        let (unlockReversed, _) = try await deliver(.confirm, after: [created.id], visit: visit, standingID: standingID,
            phase: .confirmed, author: peer, peer: author, in: fixture)
        _ = try peer.store.restoreBookingEdit(unlockReceipt.after, ifCurrent: unlockUndone)
        let (_, pendingRedo) = try await deliver(.unconfirm, after: [unlockReversed.id], visit: visit, standingID: standingID,
            phase: .scheduled, author: peer, peer: author, in: fixture)
        try await fixture.checkCaughtUp()
        #expect(try author.store.bookingHistory(appointmentID: visit.id) == peer.store.bookingHistory(appointmentID: visit.id))

        let recovered = try await fixture.restore(from: pendingRedo)
        let later = try Self.time(660)
        _ = try recovered.second.store.move(appointmentID: visit.id, to: later)
        let updates = try await recovered.upload(recovered.second)
        let moved = try PracticeBookingSyncWire.booking(#require(updates.first))
        #expect(updates.count == 1 && moved.kind == .move)
        #expect(moved.predecessors == [created.id] && moved.time == later)
        try await recovered.fetch([moved.id], on: recovered.first)
        #expect(try recovered.first.store.bookingStates().first?.time == later)
        #expect(try recovered.first.store.bookingStates().first?.phase == .scheduled)
        try await recovered.checkCaughtUp()
    }

    @Test func skipAndRestoreUndoAndRedoKeepTheOccurrenceAndExactSkipParents() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let time = try Self.time(540)
        let slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let root = try await fixture.upload(author)
        try await fixture.fetch(root.map(\.operation.id), on: peer)
        let proposal = try #require(slot.visit(on: time.start))
        let visit = Appointment(id: proposal.id, client: slot.client, time: time)
        var captured: BookingEditReceipt?
        try author.store.cancelStandingVisit(slotID: slot.id, on: time.start, reason: "Fake dated absence", expectedProposal: proposal,
            recording: { captured = $0 })
        let skipReceipt = try #require(captured)
        let (skip, _) = try await deliver(.cancel, after: [], visit: visit, standingID: slot.id,
            phase: .cancelled, author: author, peer: peer, in: fixture)
        let skipUndone = try author.store.restoreBookingEdit(skipReceipt.before, ifCurrent: skipReceipt.after)
        _ = try await deliver(.restoreProposal, after: [skip.id], visit: visit, standingID: slot.id,
            phase: nil, author: author, peer: peer, in: fixture)
        _ = try author.store.restoreBookingEdit(skipReceipt.after, ifCurrent: skipUndone)
        let (skippedAgain, _) = try await deliver(.cancel, after: [], visit: visit, standingID: slot.id,
            phase: .cancelled, author: author, peer: peer, in: fixture)
        #expect(skippedAgain.reason == skip.reason)

        captured = nil
        try peer.store.restoreSkippedStandingVisit(proposal, expectedHeads: [skippedAgain.id], recording: { captured = $0 })
        let restorationReceipt = try #require(captured)
        _ = try await deliver(.restoreProposal, after: [skippedAgain.id], visit: visit, standingID: slot.id,
            phase: nil, author: peer, peer: author, in: fixture)
        let restorationUndone = try peer.store.restoreBookingEdit(restorationReceipt.before, ifCurrent: restorationReceipt.after)
        let (restorationReversed, _) = try await deliver(.cancel, after: [], visit: visit, standingID: slot.id,
            phase: .cancelled, author: peer, peer: author, in: fixture)
        #expect(restorationReversed.reason == skip.reason)
        _ = try peer.store.restoreBookingEdit(restorationReceipt.after, ifCurrent: restorationUndone)
        let (_, pendingRedo) = try await deliver(.restoreProposal, after: [restorationReversed.id], visit: visit,
            standingID: slot.id, phase: nil, author: peer, peer: author, in: fixture)
        #expect(try author.store.projectedStandingVisits(on: time.start) == [proposal])
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pendingRedo)
        let booked = try recovered.second.store.bookStandingVisit(slotID: slot.id, on: time.start)
        let updates = try await recovered.upload(recovered.second)
        let created = try PracticeBookingSyncWire.booking(#require(updates.first))
        #expect(updates.count == 1 && created.kind == .create)
        #expect(created.predecessors.isEmpty && booked.id == visit.id)
        try await recovered.fetch([created.id], on: recovered.first)
        #expect(try recovered.first.store.appointments() == [booked])
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func undoAndRedoLockingAProposalWithdrawAndRecreateItsConfirmedBooking(groupBooking: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: groupBooking ? 2 : 1)
        let author = fixture.first
        let peer = fixture.second
        let time = try Self.time(540)
        let slot = try groupBooking ? groupRepeat(startingAt: time, in: fixture)
            : author.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let root = try await fixture.upload(author)
        try await fixture.fetch(root.map(\.operation.id), on: peer)
        let proposal = try #require(slot.visit(on: time.start))
        var captured: BookingEditReceipt?
        let visit = try author.store.lockStandingVisit(proposal, recording: { captured = $0 })
        let receipt = try #require(captured)
        let initial = try await fixture.upload(author).map(PracticeBookingSyncWire.booking)
        let created = try #require(initial.first { $0.kind == .create })
        let locked = try #require(initial.first { $0.kind == .confirm })
        #expect(initial.count == 2 && locked.predecessors == [created.id])
        #expect(initial.allSatisfy { $0.group == slot.group?.roster && $0.occurrenceDate == time.civilDate })
        try await fixture.fetch([locked.id, created.id], on: peer)
        #expect(try peer.store.bookingStates().first?.confirmationIDs == [locked.id])

        let undone = try author.store.restoreBookingEdit(receipt.before, ifCurrent: receipt.after)
        let (withdrawn, _) = try await deliver(.withdraw, after: [created.id], visit: visit, standingID: slot.id,
            phase: nil, author: author, peer: peer, in: fixture)
        #expect(try peer.store.projectedStandingVisits(on: time.start) == [proposal])
        _ = try author.store.restoreBookingEdit(receipt.after, ifCurrent: undone)
        let pending = try await fixture.pending(author)
        let operations = try pending.map(PracticeBookingSyncWire.booking)
        let recreated = try #require(operations.first { $0.kind == .create })
        let relocked = try #require(operations.first { $0.kind == .confirm })
        #expect(operations.count == 2 && recreated.predecessors == [withdrawn.id] && relocked.predecessors == [recreated.id])
        #expect(operations.allSatisfy { $0.standingSlotID == slot.id && $0.appointmentID == visit.id })
        let copy = try fixture.restoreLocal(from: author.store)
        let pendingIDs = try await copy.db.read { try Set(UUID.fetchAll($0, sql: "SELECT op_id FROM appointment_outbox")) }
        #expect(pendingIDs == [recreated.id, relocked.id])
        #expect(try copy.bookingStates().first?.confirmationIDs == [relocked.id])
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([relocked.id, recreated.id], on: peer)
        #expect(try peer.store.appointments() == [visit])
        #expect(try peer.store.bookingStates().first?.confirmationIDs == [relocked.id])
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: copy)
        try recovered.second.store.setBookingConfirmation(false, for: visit, expectedRevisionIDs: [recreated.id, relocked.id])
        let updates = try await recovered.upload(recovered.second)
        let unlocked = try PracticeBookingSyncWire.booking(#require(updates.first))
        #expect(updates.count == 1 && unlocked.kind == .unconfirm && unlocked.predecessors == [relocked.id])
        try await recovered.fetch([unlocked.id], on: recovered.first)
        #expect(try recovered.first.store.bookingStates().first?.phase == .scheduled)
        #expect(try recovered.first.store.appointments() == [visit])
        try await recovered.checkCaughtUp()
    }

    private func groupRepeat(startingAt time: AppointmentTime, in fixture: DevelopmentProfileCloudFixture) throws -> StandingSlot {
        let store = fixture.first.store
        let group = try store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
            defaults: .init(duration: 60, name: "Example repeat partners"))
        return try store.addGroupStandingSlot(groupID: group.id, expectedRevisionID: group.revisionID, startingAt: time)
    }

    @Test func undoAndRedoACompoundMoveAndRestoreBothPendingBookingChanges() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = try fixture.first.store.book(clientID: fixture.clientID, at: Self.time(540))
        let second = try fixture.first.store.book(clientID: fixture.recipientID, at: Self.time(600))
        let initial = try await fixture.upload(fixture.first)
        try await fixture.fetch(initial.map(\.operation.id), on: fixture.second)
        let roots = try initial.map(PracticeBookingSyncWire.booking)
        #expect(roots.count == 2 && roots.allSatisfy { $0.kind == .create })
        let originalTimes = [first.id: first.time, second.id: second.time]
        let movedFirst = try Self.time(570)
        let movedTimes = try [first.id: movedFirst, second.id: Self.time(630)]
        let preview = try fixture.first.store.previewBookingMove(appointmentID: first.id, to: movedFirst)
        #expect(preview.changes.map(\.appointment.id) == [first.id, second.id])
        var captured: BookingEditReceipt?
        _ = try fixture.first.store.saveBookingMove(preview, recording: { captured = $0 })
        let receipt = try #require(captured)
        #expect(Set(receipt.before.keys) == [first.id, second.id])

        func deliverMoves(to times: [UUID: AppointmentTime], after parents: [BookingOperation]) async throws
            -> ([BookingOperation], PracticeStore) {
            let pending = try await fixture.pending(fixture.first)
            let operations = try pending.map(PracticeBookingSyncWire.booking)
            #expect(operations.count == 2)
            for operation in operations {
                let predecessor = try #require(parents.first { $0.appointmentID == operation.appointmentID })
                #expect(operation.kind == .move && operation.predecessors == [predecessor.id])
                #expect(operation.time == times[operation.appointmentID])
            }
            let recovered = try fixture.restoreLocal(from: fixture.first.store)
            let ids = try await recovered.db.read { try Set(UUID.fetchAll($0, sql: "SELECT op_id FROM appointment_outbox")) }
            #expect(ids == Set(operations.map(\.id)))
            #expect(try Dictionary(uniqueKeysWithValues: recovered.appointments().map { ($0.id, $0.time) }) == times)
            #expect(try await fixture.upload(fixture.first) == pending)
            try await fixture.fetch(operations.reversed().map(\.id), on: fixture.second)
            #expect(try Dictionary(uniqueKeysWithValues: fixture.second.store.appointments().map { ($0.id, $0.time) }) == times)
            #expect(try fixture.second.store.bookingStates().allSatisfy { $0.phase == .scheduled && $0.overlappingBookingIDs.isEmpty })
            try await fixture.checkCaughtUp()
            return (operations, recovered)
        }

        let (moved, _) = try await deliverMoves(to: movedTimes, after: roots)
        let undone = try fixture.first.store.restoreBookingEdit(receipt.before, ifCurrent: receipt.after)
        let (reversed, _) = try await deliverMoves(to: originalTimes, after: moved)
        _ = try fixture.first.store.restoreBookingEdit(receipt.after, ifCurrent: undone)
        let (redone, pendingRedo) = try await deliverMoves(to: movedTimes, after: reversed)
        let recovered = try await fixture.restore(from: pendingRedo)
        let later = try Self.time(720)
        _ = try recovered.second.store.move(appointmentID: second.id, to: later)
        let updates = try await recovered.upload(recovered.second)
        let next = try PracticeBookingSyncWire.booking(#require(updates.first))
        let previous = try #require(redone.first { $0.appointmentID == second.id })
        #expect(updates.count == 1 && next.predecessors == [previous.id])
        try await recovered.fetch([next.id], on: recovered.first)
        #expect(try recovered.first.store.appointments().map(\.time) == [movedFirst, later])
        try await recovered.checkCaughtUp()
    }

    @Test func undoAndRedoRestoringACancelledOneOffKeepsTheDatedIdentity() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let visit = try author.store.book(clientID: fixture.clientID, at: Self.time(540))
        let initial = try await fixture.upload(author)
        let created = try PracticeBookingSyncWire.booking(#require(initial.first))
        #expect(initial.count == 1 && created.kind == .create)
        try await fixture.fetch([created.id], on: peer)
        try author.store.cancelUnrecordedBooking(visit, expectedRevisionIDs: [created.id], reason: "Fake cancellation")
        let (cancellation, _) = try await deliver(.cancel, after: [created.id], visit: visit, standingID: nil,
            phase: .cancelled, author: author, peer: peer, in: fixture)
        var captured: BookingEditReceipt?
        _ = try peer.store.restoreCancelledOneOff(visit, expectedHeads: [cancellation.id], recording: { captured = $0 })
        let receipt = try #require(captured)
        let (restored, _) = try await deliver(.reinstate, after: [cancellation.id], visit: visit, standingID: nil,
            phase: .scheduled, author: peer, peer: author, in: fixture)
        let undone = try peer.store.restoreBookingEdit(receipt.before, ifCurrent: receipt.after)
        let (cancelledAgain, _) = try await deliver(.cancel, after: [restored.id], visit: visit, standingID: nil,
            phase: .cancelled, author: peer, peer: author, in: fixture)
        #expect(cancelledAgain.reason == cancellation.reason)
        _ = try peer.store.restoreBookingEdit(receipt.after, ifCurrent: undone)
        let (redone, pendingRedo) = try await deliver(.reinstate, after: [cancelledAgain.id], visit: visit, standingID: nil,
            phase: .scheduled, author: peer, peer: author, in: fixture)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pendingRedo)
        try recovered.second.store.setBookingConfirmation(true, for: visit, expectedRevisionIDs: [redone.id])
        let updates = try await recovered.upload(recovered.second)
        let confirmed = try PracticeBookingSyncWire.booking(#require(updates.first))
        #expect(updates.count == 1 && confirmed.kind == .confirm && confirmed.predecessors == [redone.id])
        try await recovered.fetch([confirmed.id], on: recovered.first)
        #expect(try recovered.first.store.appointments() == [visit])
        #expect(try recovered.first.store.bookingStates().first?.confirmationIDs == [confirmed.id])
        try await recovered.checkCaughtUp()
    }

    private func deliver(_ kind: BookingOperation.Kind, after parents: Set<UUID>, visit: Appointment, standingID: UUID?,
                         phase: BookingState.Phase?, author: DevelopmentProfileCloudFixture.Peer,
                         peer: DevelopmentProfileCloudFixture.Peer, in fixture: DevelopmentProfileCloudFixture)
        async throws -> (BookingOperation, PracticeStore) {
        let pending = try await fixture.pending(author)
        let envelope = try #require(pending.first)
        let operation = try PracticeBookingSyncWire.booking(envelope)
        #expect(pending.count == 1)
        #expect(envelope.operation.recordType == (visit.group == nil ? PracticeBookingSyncWire.recordType : PracticeBookingSyncWire.groupRecordType))
        #expect(operation.kind == kind && operation.predecessors == parents)
        #expect(operation.appointmentID == visit.id && operation.time == visit.time && operation.group == visit.group)
        #expect(operation.standingSlotID == standingID)
        let recovered = try fixture.restoreLocal(from: author.store)
        let pendingIDs = try await recovered.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM appointment_outbox") }
        #expect(pendingIDs == [operation.id])
        #expect(try recovered.bookingHistory(appointmentID: visit.id).contains(operation))
        #expect(try recovered.bookingStates().first?.phase == phase)

        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([operation.id], on: peer)
        for endpoint in [author, peer] {
            let state = try endpoint.store.bookingStates().first
            #expect(state?.phase == phase)
            if phase == .confirmed { #expect(state?.confirmationIDs == [operation.id]) }
            if phase == .scheduled { #expect(state?.confirmationIDs.isEmpty == true) }
            #expect(try endpoint.store.bookingHistory(appointmentID: visit.id).contains(operation))
        }
        return (operation, recovered)
    }

    private static func time(_ minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: "2026-12-08", minuteOfDay: minute, zone: .gmt, duration: 60)
    }
}
