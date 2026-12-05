import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

private extension DevelopmentProfileCloudFixture.Peer {
    @MainActor init(ordinaryOnly peer: Self, binding: PracticeSyncBinding) {
        store = peer.store
        adapter = DevelopmentPracticeSyncStore(store: store, binding: binding, includesClientProfiles: false,
                                               observedWriteAccess: { _ in }, hasAccess: { true })
    }
}

@MainActor
struct DevelopmentCompoundRecurringEditSyncTests {
    enum Target: CaseIterable, Sendable {
        case soloProposal, soloBooking, groupProposal, groupBooking

        var hasGroup: Bool { self == .groupProposal || self == .groupBooking }
        var isBooked: Bool { self == .soloBooking || self == .groupBooking }
    }

    @Test(arguments: Target.allCases, [false, true])
    func oneTimeGuestAndAnExistingRecurringEditSaveUndoAndRedoTogether(target kind: Target, rosterFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let author = DevelopmentProfileCloudFixture.Peer(ordinaryOnly: rosterFirst ? fixture.first : fixture.second, binding: fixture.binding)
        let peer = DevelopmentProfileCloudFixture.Peer(ordinaryOnly: rosterFirst ? fixture.second : fixture.first, binding: fixture.binding)
        let firstTime = try AppointmentTime(civilDate: "2026-12-07", minuteOfDay: 540, zone: .gmt, duration: 60)
        let editedTime = try AppointmentTime(civilDate: "2026-12-14", minuteOfDay: 540, zone: .gmt, duration: 60)
        let namedAttendee = try kind.hasGroup ? #require(fixture.thirdClientID) : fixture.recipientID
        let repeating: (slot: StandingSlot, firstVisit: Appointment)
        if kind.hasGroup {
            let group = try author.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                defaults: .init(duration: 60, name: "Example repeat partners"))
            repeating = try author.store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
                                                                  startingAt: firstTime)
        } else {
            repeating = try author.store.bookRepeatingAppointment(clientID: fixture.clientID, startingAt: firstTime)
        }
        let seriesRoot = try await fixture.upload(author)
        try await fixture.fetch(seriesRoot.map(\.operation.id), on: peer)
        let slot = repeating.slot
        let proposal = try #require(slot.visit(on: editedTime.start))
        let booked: Appointment?
        if kind.isBooked {
            booked = try #require(author.store.bookStandingVisits([proposal]).first)
        } else { booked = nil }
        let target = booked.map(PlannedAttendeesTarget.booking) ?? .proposal(proposal)
        let rawBookingHistory = try author.store.bookingHistory(appointmentID: target.id)
        let originalBooking = try author.store.bookingHistory(appointmentID: repeating.firstVisit.id)
        let exactTarget: PracticePlannedAttendeeSync.Target = if kind.isBooked {
            .booking(heads: rawBookingHistory.map(\.id))
        } else {
            .proposal(slotID: slot.id, civilDate: proposal.civilDate)
        }

        let planID = UUID()
        let initial = try author.store.previewScheduledDropIn(slotID: slot.id, person: .client(namedAttendee),
            startDate: firstTime.civilDate, ending: .visits(3), id: planID, usesOwnSessions: false)
        try author.store.saveScheduledDropIn(initial)
        let roots = try await fixture.upload(author)
        try await fixture.fetch(roots.map(\.operation.id), on: peer)

        let before = try author.store.reviewPlannedAttendees(for: target)
        #expect(try peer.store.reviewPlannedAttendees(for: target) == before)
        let originalPlan = try #require(before.recurringPlans.first)
        #expect(originalPlan.id == planID && originalPlan.visits.count == 3)
        let guest = PlannedDropIn(person: .guest)
        let datedID = UUID(), recurringID = UUID()
        let edit = try author.store.previewScheduledDropInEdit(originalPlan, from: editedTime.civilDate, ending: .visits(4),
                                                              id: recurringID, usesOwnSessions: true)
        let captured = try #require(try author.store.savePlannedAttendees([], oneTimeDropIns: [guest], recurringChanges: [edit],
                                                                        review: before, id: datedID))
        let edited = try author.store.reviewPlannedAttendees(for: target)
        let actualPlan = try #require(edited.recurringPlans.first)
        #expect(edited.oneTimeDropIns == [guest] && actualPlan.visits.count == 5)
        #expect(!actualPlan.usesOwnSessions(on: firstTime.civilDate))
        #expect(actualPlan.usesOwnSessions(on: editedTime.civilDate))

        let saved = try await fixture.pending(author)
        #expect(Set(saved.map(\.operation.id)) == [datedID, recurringID])
        let saveRoster = try datedEnvelope(in: saved, target: exactTarget, visitID: target.id, parents: [], guests: [guest])
        #expect(saveRoster.operation.id == datedID)
        let recurring = try #require(saved.first { $0.operation.id == recurringID })
        #expect(recurring.operation.recordType == PracticeRecurringAttendeeChanges.Kind.revision.rawValue)
        let scheduled = try PracticeRecurringAttendeeChanges.Change.decode(recurring, kind: .revision, zone: .gmt)
        #expect(scheduled == .init(schedule: planID, previous: nil, fromDate: editedTime.civilDate, visitCount: 4, ownSessions: true))
        _ = try await deliver(saved, roster: saveRoster, result: edited, rosterFirst: rosterFirst, author: author, peer: peer, in: fixture)

        let undone = try author.store.restorePlannedAttendees(captured.before, ifCurrent: captured.after)
        let afterUndo = try author.store.reviewPlannedAttendees(for: target)
        #expect(afterUndo.oneTimeDropIns.isEmpty && afterUndo.recurringPlans == before.recurringPlans)
        let undo = try await fixture.pending(author)
        let undoRoster = try datedEnvelope(in: undo, target: exactTarget, visitID: target.id, parents: [datedID], guests: [])
        let undoEffect = try recurrenceHistory(in: undo, scheduleID: planID, subject: recurringID, visible: false, previous: nil)
        _ = try await deliver(undo, roster: undoRoster, result: afterUndo, rosterFirst: !rosterFirst, author: author, peer: peer, in: fixture)

        _ = try author.store.restorePlannedAttendees(captured.after, ifCurrent: undone)
        let afterRedo = try author.store.reviewPlannedAttendees(for: target)
        #expect(afterRedo.oneTimeDropIns == [guest] && afterRedo.recurringPlans == edited.recurringPlans)
        let redo = try await fixture.pending(author)
        let redoRoster = try datedEnvelope(in: redo, target: exactTarget, visitID: target.id,
                                           parents: [undoRoster.operation.id], guests: [guest])
        _ = try recurrenceHistory(in: redo, scheduleID: planID, subject: recurringID, visible: true, previous: undoEffect.operation.id)
        let copy = try await deliver(redo, roster: redoRoster, result: afterRedo, rosterFirst: rosterFirst, author: author, peer: peer, in: fixture)
        for device in [author, peer] {
            try fixture.checkRetained(saved + undo + redo, on: device)
            #expect(try device.store.bookingHistory(appointmentID: target.id) == rawBookingHistory)
            #expect(try device.store.bookingHistory(appointmentID: repeating.firstVisit.id) == originalBooking)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: copy)
        let resumed = try restored.second.store.reviewPlannedAttendees(for: target)
        let reviewPlan = try #require(resumed.recurringPlans.first)
        let furtherRecurringID = UUID(), furtherRosterID = UUID()
        let furtherEdit = try restored.second.store.previewScheduledDropInEdit(reviewPlan, from: editedTime.civilDate,
            ending: .visits(2), id: furtherRecurringID)
        let away: Set<PlannedAttendeeID> = [.client(fixture.clientID)]
        try restored.second.store.savePlannedAttendees(away, recurringChanges: [furtherEdit], review: resumed, id: furtherRosterID)
        let further = try await restored.upload(restored.second)
        #expect(Set(further.map(\.operation.id)) == [furtherRosterID, furtherRecurringID])
        let dated = try datedEnvelope(in: further, target: exactTarget, visitID: target.id, parents: [redoRoster.operation.id], guests: [guest])
        #expect(try PracticePlannedAttendeeSync.Revision.decode(dated).away == Array(away))
        let next = try #require(further.first { $0.operation.id == furtherRecurringID })
        let exact = try PracticeRecurringAttendeeChanges.Change.decode(next, kind: .revision, zone: .gmt)
        #expect(exact.schedule == planID && exact.previous == recurringID && exact.visitCount == 2)
        try await restored.fetch([furtherRecurringID, furtherRosterID], on: restored.first)
        let final = try restored.first.store.reviewPlannedAttendees(for: target)
        #expect(final.away == away && final.oneTimeDropIns == [guest])
        #expect(final.recurringPlans.first?.visits.count == 3)
        #expect(final.recurringPlans.first?.usesOwnSessions(on: editedTime.civilDate) == true)
        #expect(try restored.first.store.bookingHistory(appointmentID: target.id) == rawBookingHistory)
        #expect(try restored.first.store.recurringAttendeeEditConflicts().isEmpty)
        #expect(try restored.first.store.plannedAttendeeFieldConflicts(for: target.id).isEmpty)
        try await restored.checkCaughtUp()
    }

    private func datedEnvelope(in entries: [PracticeSyncStoredOperation], target: PracticePlannedAttendeeSync.Target,
                               visitID: UUID, parents: Set<UUID>, guests: [PlannedDropIn]) throws -> PracticeSyncStoredOperation {
        let envelope = try #require(entries.first { $0.operation.recordType == PracticePlannedAttendeeSync.recordType })
        let exact = try PracticePlannedAttendeeSync.Revision.decode(envelope)
        #expect(exact.target == target && exact.visitID == visitID && exact.parents == parents)
        #expect(exact.dropIns == guests && exact.removedRecurring.isEmpty)
        return envelope
    }

    private func recurrenceHistory(in entries: [PracticeSyncStoredOperation], scheduleID: UUID, subject: UUID,
                                   visible: Bool, previous: UUID?) throws -> PracticeSyncStoredOperation {
        let envelope = try #require(entries.first { $0.operation.recordType == PracticeRecurringAttendeeChanges.Kind.history.rawValue })
        let effect = try PracticeRecurringAttendeeChanges.Change.decode(envelope, kind: .history, zone: .gmt)
        #expect(effect == .init(schedule: scheduleID, previous: previous, subject: subject.uuidString, visible: visible))
        return envelope
    }

    private func deliver(_ batch: [PracticeSyncStoredOperation], roster: PracticeSyncStoredOperation,
                         result: PlannedAttendeesReview, rosterFirst: Bool,
                         author: DevelopmentProfileCloudFixture.Peer, peer: DevelopmentProfileCloudFixture.Peer,
                         in fixture: DevelopmentProfileCloudFixture) async throws -> PracticeStore {
        #expect(batch.count == 2)
        let copy = try fixture.restoreLocal(from: author.store)
        #expect(try copy.reviewPlannedAttendees(for: result.target) == result)
        let localIDs = try await copy.db.read { db in
            try Set(UUID.fetchAll(db, sql: """
                SELECT op_id FROM planned_attendees_outbox
                UNION ALL SELECT op_id FROM scheduled_drop_in_revision_outbox
                UNION ALL SELECT op_id FROM scheduled_drop_in_history_outbox
                """))
        }
        #expect(localIDs == Set(batch.map(\.operation.id)))
        #expect(try await fixture.upload(author) == batch)
        let related = try #require(batch.first { $0.operation.id != roster.operation.id })
        let ids = rosterFirst ? [roster.operation.id, related.operation.id] : [related.operation.id, roster.operation.id]
        for id in ids { try await fixture.fetch([id], on: peer) }
        #expect(try peer.store.reviewPlannedAttendees(for: result.target) == result)
        return copy
    }
}
