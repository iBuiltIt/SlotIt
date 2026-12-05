import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
@testable import SlotItSync
import Testing

private extension DevelopmentProfileCloudFixture.Peer {
    @MainActor init(withoutTrialStreams peer: Self, binding: PracticeSyncBinding) {
        store = peer.store
        adapter = DevelopmentPracticeSyncStore(store: store, binding: binding, includesClientProfiles: false,
                                               observedWriteAccess: { _ in }, hasAccess: { true })
    }
}

@MainActor
struct DevelopmentPlannedAttendeeSyncTests {
    @Test(arguments: [false, true])
    func endingARepeatWhileAddingAGuestKeepsTheExactSaveUndoAndRedo(planEnvelopeFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = planEnvelopeFirst ? fixture.first : fixture.second
        let peer = planEnvelopeFirst ? fixture.second : fixture.first
        let time = try AppointmentTime(civilDate: "2026-12-07", minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let draft = try author.store.previewScheduledDropIn(slotID: slot.id, person: .client(fixture.recipientID),
            startDate: time.civilDate, ending: .visits(3), id: UUID(), usesOwnSessions: true)
        try author.store.saveScheduledDropIn(draft)
        let roots = try await fixture.upload(author)
        try await fixture.fetch(roots.map(\.operation.id), on: peer)
        let visit = try #require(slot.visit(on: time.start))
        let target = PlannedAttendeesTarget.proposal(visit)
        let original = try author.store.reviewPlannedAttendees(for: target)
        let guest = PlannedDropIn(person: .guest)
        let saveID = UUID()
        let history = try #require(try author.store.savePlannedAttendees([], oneTimeDropIns: [guest],
            endingRecurring: [draft.id], review: original, id: saveID))
        let afterSave = try author.store.reviewPlannedAttendees(for: target)
        let date = try #require(afterSave.recurringPlans.first?.schedule.stoppedBefore)
        let stop = PracticeRecurringAttendeeWire.Stop(planID: draft.id, effectiveDate: date)
        let saved = try await fixture.pending(author)
        #expect(Set(saved.map(\.operation.id)) == [saveID, stop.id])
        let savedGuest = try PracticePlannedAttendeeSync.Revision.decode(#require(saved.first { $0.operation.id == saveID }))
        #expect(savedGuest.visitID == visit.id && savedGuest.parents.isEmpty && savedGuest.dropIns == [guest])
        let savedStop = try #require(saved.first { $0.operation.id == stop.id })
        #expect(try PracticeRecurringAttendeeWire.decode(savedStop, in: .gmt) == .stop(stop))
        #expect(try fixture.restoreLocal(from: author.store).reviewPlannedAttendees(for: target) == afterSave)
        #expect(try await fixture.upload(author) == saved)
        try await deliver([saveID, stop.id], planEnvelopeFirst: planEnvelopeFirst, on: peer, in: fixture)
        #expect(try peer.store.reviewPlannedAttendees(for: target) == afterSave)

        let undone = try author.store.restorePlannedAttendees(history.before, ifCurrent: history.after)
        let afterUndo = try author.store.reviewPlannedAttendees(for: target)
        #expect(afterUndo.oneTimeDropIns.isEmpty && afterUndo.recurringPlans == original.recurringPlans)
        let undo = try await fixture.pending(author)
        let undoPlan = try #require(undo.first { $0.operation.recordType == PracticePlannedAttendeeSync.recordType })
        let undoStop = try #require(undo.first { $0.operation.recordType == PracticeRecurringAttendeeChanges.Kind.history.rawValue })
        #expect(undo.count == 2)
        #expect(try PracticePlannedAttendeeSync.Revision.decode(undoPlan).predecessorID == saveID)
        let reopened = try PracticeRecurringAttendeeChanges.Change.decode(undoStop, kind: .history, zone: .gmt)
        #expect(reopened.subject == "stop" && reopened.schedule == draft.id && reopened.endDate == nil && reopened.previous == nil)
        #expect(try fixture.restoreLocal(from: author.store).reviewPlannedAttendees(for: target) == afterUndo)
        #expect(try await fixture.upload(author) == undo)
        try await deliver([undoPlan.operation.id, undoStop.operation.id], planEnvelopeFirst: !planEnvelopeFirst, on: peer, in: fixture)
        #expect(try peer.store.reviewPlannedAttendees(for: target) == afterUndo)

        _ = try author.store.restorePlannedAttendees(history.after, ifCurrent: undone)
        let afterRedo = try author.store.reviewPlannedAttendees(for: target)
        #expect(afterRedo.oneTimeDropIns == [guest] && afterRedo.recurringPlans == afterSave.recurringPlans)
        let redo = try await fixture.pending(author)
        let redoPlan = try #require(redo.first { $0.operation.recordType == PracticePlannedAttendeeSync.recordType })
        let redoStop = try #require(redo.first { $0.operation.recordType == PracticeRecurringAttendeeChanges.Kind.history.rawValue })
        #expect(redo.count == 2)
        #expect(try PracticePlannedAttendeeSync.Revision.decode(redoPlan).predecessorID == undoPlan.operation.id)
        let reclosed = try PracticeRecurringAttendeeChanges.Change.decode(redoStop, kind: .history, zone: .gmt)
        #expect(reclosed.subject == "stop" && reclosed.schedule == draft.id && reclosed.endDate == date)
        #expect(reclosed.previous == undoStop.operation.id)
        #expect(try fixture.restoreLocal(from: author.store).reviewPlannedAttendees(for: target) == afterRedo)
        let restored = try await fixture.restore(from: author.store)
        #expect(try await fixture.upload(author) == redo)
        try await deliver([redoPlan.operation.id, redoStop.operation.id], planEnvelopeFirst: planEnvelopeFirst, on: peer, in: fixture)
        #expect(try peer.store.reviewPlannedAttendees(for: target) == afterRedo)
        try await fixture.checkCaughtUp()

        let restoredReview = try restored.second.store.reviewPlannedAttendees(for: target)
        #expect(restoredReview == afterRedo)
        let nextID = UUID()
        let away: Set<PlannedAttendeeID> = [.client(fixture.clientID)]
        try restored.second.store.savePlannedAttendees(away, review: restoredReview, id: nextID)
        let further = try await restored.upload(restored.second)
        #expect(further.map(\.operation.id) == [nextID])
        #expect(try PracticePlannedAttendeeSync.Revision.decode(#require(further.first)).predecessorID == redoPlan.operation.id)
        try await restored.fetch([nextID], on: restored.first)
        let final = try restored.first.store.reviewPlannedAttendees(for: target)
        #expect(final.away == away && final.oneTimeDropIns == [guest] && final.recurringPlans == afterSave.recurringPlans)
        #expect(try restored.first.store.plannedAttendeeFieldConflicts(for: visit.id).isEmpty)
        #expect(try restored.second.store.plannedAttendeeFieldConflicts(for: visit.id).isEmpty)
        try await restored.checkCaughtUp()
    }

    private func deliver(_ ids: [UUID], planEnvelopeFirst: Bool, on peer: DevelopmentProfileCloudFixture.Peer,
                         in fixture: DevelopmentProfileCloudFixture) async throws {
        for id in planEnvelopeFirst ? ids : Array(ids.reversed()) {
            try await fixture.fetch([id], on: peer)
        }
    }

    enum CompoundTarget: CaseIterable, Sendable {
        case soloProposal, soloBooking, groupProposal, groupBooking

        var hasGroup: Bool { self == .groupProposal || self == .groupBooking }
        var isBooked: Bool { self == .soloBooking || self == .groupBooking }
    }

    struct CompoundCreation: Sendable {
        let target: CompoundTarget
        let named: Bool

        static let cases = CompoundTarget.allCases.flatMap { target in
            [CompoundCreation(target: target, named: false), CompoundCreation(target: target, named: true)]
        }
    }

    @Test(arguments: CompoundCreation.cases, [false, true])
    func aCombinedAttendeeSaveAndItsHistoryCarryEachExactRecurringEffect(creation: CompoundCreation,
                                                                          planEnvelopeFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let author = DevelopmentProfileCloudFixture.Peer(withoutTrialStreams: planEnvelopeFirst ? fixture.first : fixture.second,
                                                        binding: fixture.binding)
        let receiving = DevelopmentProfileCloudFixture.Peer(withoutTrialStreams: planEnvelopeFirst ? fixture.second : fixture.first,
                                                           binding: fixture.binding)
        let third = try #require(fixture.thirdClientID)
        let time = try AppointmentTime(civilDate: "2026-12-07", minuteOfDay: 540, zone: .gmt, duration: 60)
        let recurringClient = creation.target.hasGroup ? third : fixture.recipientID
        let repeating: (slot: StandingSlot, firstVisit: Appointment)
        if creation.target.hasGroup {
            let group = try author.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                           defaults: .init(duration: time.duration))
            repeating = try author.store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
                                                                   startingAt: time)
        } else {
            repeating = try author.store.bookRepeatingAppointment(clientID: fixture.clientID, startingAt: time)
        }
        let repeatSlot = repeating.slot
        let root = try await fixture.upload(author)
        try await fixture.fetch(root.map(\.operation.id), on: receiving)
        let originalBooking = try author.store.bookingHistory(appointmentID: repeating.firstVisit.id)
        let target: PlannedAttendeesTarget
        let exactTarget: PracticePlannedAttendeeSync.Target
        let targetDate: String
        let projectedDates: [String]
        let fourthDate: String
        if creation.target.isBooked {
            let booked = try #require(originalBooking.first)
            #expect(booked.kind == .create && booked.standingSlotID == repeatSlot.id && booked.group == repeatSlot.group?.roster)
            target = .booking(repeating.firstVisit)
            exactTarget = .booking(heads: [booked.id])
            targetDate = time.civilDate
            projectedDates = ["2026-12-07", "2026-12-14", "2026-12-21"]
            fourthDate = "2026-12-28"
        } else {
            let secondTime = try AppointmentTime(civilDate: "2026-12-14", minuteOfDay: 540, zone: .gmt, duration: 60)
            let occurrence = try #require(repeatSlot.visit(on: secondTime.start))
            target = .proposal(occurrence)
            exactTarget = .proposal(slotID: repeatSlot.id, civilDate: occurrence.civilDate)
            targetDate = occurrence.civilDate
            projectedDates = ["2026-12-14", "2026-12-21", "2026-12-28"]
            fourthDate = "2027-01-04"
        }
        let before = try author.store.reviewPlannedAttendees(for: target)
        #expect(try receiving.store.reviewPlannedAttendees(for: target) == before)
        let recurringID = UUID()
        let person: DropInPerson = creation.named ? .client(recurringClient) : .guest
        let endDate = creation.named ? nil : projectedDates.last
        let ending = endDate.map(ScheduledDropIn.Ending.through) ?? .visits(3)
        let recurring = try author.store.previewScheduledDropIn(slotID: repeatSlot.id, person: person,
            startDate: targetDate, ending: ending, id: recurringID, usesOwnSessions: creation.named)
        let single = PlannedDropIn(person: creation.target.hasGroup && creation.named ? .guest : .client(third))
        let planID = UUID()
        let away: Set<PlannedAttendeeID> = [PlannedDropIn(id: recurringID, person: person).attendeeID]
        let history = try #require(try author.store.savePlannedAttendees(away, oneTimeDropIns: [single],
            recurringChanges: [recurring], review: before, id: planID))
        let after = try author.store.reviewPlannedAttendees(for: target)
        let initial = try await fixture.pending(author)
        #expect(Set(initial.map(\.operation.id)) == [planID, recurringID])
        let plan = try PracticePlannedAttendeeSync.Revision.decode(#require(initial.first { $0.operation.id == planID }))
        #expect(plan.visitID == target.id && plan.target == exactTarget && plan.parents.isEmpty && plan.restoration == nil)
        #expect(Set(plan.away) == away && plan.dropIns == [single] && plan.removedRecurring.isEmpty)
        let envelope = try #require(initial.first { $0.operation.id == recurringID })
        let savedRoot = PracticeRecurringAttendeeWire.Plan(seriesID: repeatSlot.id, groupID: repeatSlot.group?.id,
            soloHostID: creation.target.hasGroup ? nil : fixture.clientID, clientID: creation.named ? recurringClient : nil,
            startDate: targetDate, visitCount: creation.named ? 3 : nil, endDate: endDate, usesOwnSessions: creation.named)
        #expect(try PracticeRecurringAttendeeWire.decode(envelope, in: .gmt) == .plan(savedRoot))
        #expect(after.recurringPlans.map(\.id) == [recurringID] && after.away == away && after.oneTimeDropIns == [single])
        #expect(after.recurringPlans.first?.visits.map(\.occurrenceDate) == projectedDates)
        let pendingCopy = try fixture.restoreLocal(from: author.store)
        try checkCompoundPending(pendingCopy, initial)
        #expect(try pendingCopy.reviewPlannedAttendees(for: target) == after)
        #expect(try await fixture.upload(author) == initial)
        try await deliver([planID, recurringID], planEnvelopeFirst: planEnvelopeFirst, on: receiving, in: fixture)
        #expect(try receiving.store.reviewPlannedAttendees(for: target) == after)
        try await fixture.checkCaughtUp()

        let undone = try author.store.restorePlannedAttendees(history.before, ifCurrent: history.after)
        let afterUndo = try author.store.reviewPlannedAttendees(for: target)
        let undo = try await fixture.pending(author)
        let undoPlan = try #require(undo.first { $0.operation.recordType == PracticePlannedAttendeeSync.recordType })
        let undoRecurring = try #require(undo.first { $0.operation.recordType == PracticeRecurringAttendeeChanges.Kind.history.rawValue })
        #expect(undo.count == 2)
        let undoneRoster = try PracticePlannedAttendeeSync.Revision.decode(undoPlan)
        #expect(undoneRoster.target == exactTarget && undoneRoster.parents == [planID])
        #expect(undoneRoster.away.isEmpty && undoneRoster.dropIns.isEmpty && undoneRoster.restoration == .init(restoredID: nil))
        let hidden = try PracticeRecurringAttendeeChanges.Change.decode(undoRecurring, kind: .history, zone: .gmt)
        #expect(hidden == .init(schedule: recurringID, previous: nil, subject: "plan", visible: false))
        #expect(undone == history.before && afterUndo.away == before.away)
        #expect(afterUndo.oneTimeDropIns == before.oneTimeDropIns && afterUndo.recurringPlans == before.recurringPlans)
        let undoCopy = try fixture.restoreLocal(from: author.store)
        try checkCompoundPending(undoCopy, undo)
        #expect(try undoCopy.reviewPlannedAttendees(for: target) == afterUndo)
        #expect(try await fixture.upload(author) == undo)
        try await deliver([undoPlan.operation.id, undoRecurring.operation.id], planEnvelopeFirst: !planEnvelopeFirst,
                          on: receiving, in: fixture)
        #expect(try receiving.store.reviewPlannedAttendees(for: target) == afterUndo)

        _ = try author.store.restorePlannedAttendees(history.after, ifCurrent: undone)
        let afterRedo = try author.store.reviewPlannedAttendees(for: target)
        let redo = try await fixture.pending(author)
        let redoPlan = try #require(redo.first { $0.operation.recordType == PracticePlannedAttendeeSync.recordType })
        let redoRecurring = try #require(redo.first { $0.operation.recordType == PracticeRecurringAttendeeChanges.Kind.history.rawValue })
        #expect(redo.count == 2)
        let redoneRoster = try PracticePlannedAttendeeSync.Revision.decode(redoPlan)
        #expect(redoneRoster.target == exactTarget && redoneRoster.parents == [undoPlan.operation.id])
        #expect(Set(redoneRoster.away) == away && redoneRoster.dropIns == [single] && redoneRoster.restoration == .init(restoredID: planID))
        let visible = try PracticeRecurringAttendeeChanges.Change.decode(redoRecurring, kind: .history, zone: .gmt)
        #expect(visible == .init(schedule: recurringID, previous: undoRecurring.operation.id, subject: "plan", visible: true))
        let redoCopy = try fixture.restoreLocal(from: author.store)
        try checkCompoundPending(redoCopy, redo)
        #expect(try redoCopy.reviewPlannedAttendees(for: target) == afterRedo)
        #expect(try await fixture.upload(author) == redo)
        try await deliver([redoPlan.operation.id, redoRecurring.operation.id], planEnvelopeFirst: planEnvelopeFirst,
                          on: receiving, in: fixture)
        #expect(try receiving.store.reviewPlannedAttendees(for: target) == afterRedo)
        for peer in [author, receiving] {
            try fixture.checkRetained(initial + undo + redo, on: peer)
            #expect(try peer.store.bookingHistory(appointmentID: repeating.firstVisit.id) == originalBooking)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: redoCopy)
        let recoveredAuthor = DevelopmentProfileCloudFixture.Peer(withoutTrialStreams: restored.second, binding: restored.binding)
        let recoveredReader = DevelopmentProfileCloudFixture.Peer(withoutTrialStreams: restored.first, binding: restored.binding)
        let resumed = try recoveredAuthor.store.reviewPlannedAttendees(for: target)
        let resumedID = UUID()
        let revisionID = UUID()
        let restoredPlan = try #require(resumed.recurringPlans.first)
        let next = try recoveredAuthor.store.previewScheduledDropInEdit(restoredPlan, from: targetDate, ending: .visits(4),
                                                                         id: revisionID)
        try recoveredAuthor.store.savePlannedAttendees([], recurringChanges: [next], review: resumed, id: resumedID)
        let further = try await restored.upload(recoveredAuthor)
        #expect(Set(further.map(\.operation.id)) == [resumedID, revisionID])
        let renewedRoster = try PracticePlannedAttendeeSync.Revision.decode(#require(further.first { $0.operation.id == resumedID }))
        #expect(renewedRoster.target == exactTarget && renewedRoster.parents == [redoPlan.operation.id])
        #expect(renewedRoster.away.isEmpty && renewedRoster.dropIns == [single] && renewedRoster.removedRecurring.isEmpty)
        let renewedSchedule = try PracticeRecurringAttendeeChanges.Change.decode(
            #require(further.first { $0.operation.id == revisionID }), kind: .revision, zone: .gmt)
        #expect(renewedSchedule == .init(schedule: recurringID, previous: nil, fromDate: targetDate,
                                         visitCount: 4, ownSessions: creation.named))
        try await deliver([resumedID, revisionID], planEnvelopeFirst: !planEnvelopeFirst, on: recoveredReader, in: restored)
        for peer in [recoveredAuthor, recoveredReader] {
            let final = try peer.store.reviewPlannedAttendees(for: target)
            #expect(final.recurringPlans.map(\.id) == [recurringID] && final.oneTimeDropIns == [single] && final.away.isEmpty)
            #expect(final.recurringPlans.first?.visits.map(\.occurrenceDate) == projectedDates + [fourthDate])
            #expect(final.recurringDropIns.first?.usesOwnSessions == creation.named)
            #expect(try peer.store.bookingHistory(appointmentID: repeating.firstVisit.id) == originalBooking)
            #expect(try peer.store.recurringAttendeeEditConflicts().isEmpty)
            #expect(try peer.store.plannedAttendeeFieldConflicts(for: target.id).isEmpty)
        }
        try await restored.checkCaughtUp()
    }

    private func checkCompoundPending(_ store: PracticeStore, _ expected: [PracticeSyncStoredOperation]) throws {
        let ids = try store.db.read { db in
            try Set(UUID.fetchAll(db, sql: """
                SELECT op_id FROM planned_attendees_outbox
                UNION ALL SELECT op_id FROM scheduled_drop_in_outbox
                UNION ALL SELECT op_id FROM scheduled_drop_in_history_outbox
                """))
        }
        #expect(ids == Set(expected.map(\.operation.id)))
    }

    @Test(arguments: [false, true])
    func choosingOneDropInKeepsTheOtherDisputeAcrossRestore(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true)
        let author = fixture.first
        let peer = fixture.second
        let third = try #require(fixture.thirdClientID)
        let fourth = try author.store.addClientProfile(name: "Jordan Example").client.id
        let fifth = try author.store.addClientProfile(name: "Quinn Example").client.id
        let time = try AppointmentTime(civilDate: "2026-12-06", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try author.store.book(clientID: fixture.clientID, at: time)
        let setup = try await fixture.upload(author)
        try await fixture.fetch(setup.map(\.operation.id), on: peer)

        let firstSlot = UUID()
        let secondSlot = UUID()
        let original = [PlannedDropIn(id: firstSlot, person: .guest), PlannedDropIn(id: secondSlot, person: .guest)]
        let baseline = UUID()
        let target = PlannedAttendeesTarget.booking(visit)
        try author.store.savePlannedAttendees([], oneTimeDropIns: original,
            review: author.store.reviewPlannedAttendees(for: target), id: baseline)
        #expect(try await fixture.upload(author).map(\.operation.id) == [baseline])
        try await fixture.fetch([baseline], on: peer)

        let leftID = UUID()
        let rightID = UUID()
        let left = [PlannedDropIn(id: firstSlot, person: .client(fixture.recipientID)), PlannedDropIn(id: secondSlot, person: .client(third))]
        let right = [PlannedDropIn(id: firstSlot, person: .client(fourth)), PlannedDropIn(id: secondSlot, person: .client(fifth))]
        try author.store.savePlannedAttendees([.client(fixture.clientID)], oneTimeDropIns: left,
            review: author.store.reviewPlannedAttendees(for: target), id: leftID)
        try peer.store.savePlannedAttendees([], oneTimeDropIns: right,
            review: peer.store.reviewPlannedAttendees(for: target), id: rightID)
        #expect(try await fixture.upload(author).map(\.operation.id) == [leftID])
        #expect(try await fixture.upload(peer).map(\.operation.id) == [rightID])
        try await fixture.fetch([rightID], on: author)
        try await fixture.fetch([leftID], on: peer)

        let choices = try author.store.plannedAttendeeFieldConflicts(for: visit.id)
        #expect(try peer.store.plannedAttendeeFieldConflicts(for: visit.id) == choices)
        #expect(Set(choices.map(\.id)) == [.dropIn(firstSlot), .dropIn(secondSlot)])
        let first = try #require(choices.first { $0.id == .dropIn(firstSlot) })
        #expect(first.observedHeads == [leftID, rightID])
        #expect(Set(first.options.map(\.id)) == [leftID, rightID])

        let chooser = chooseOnFirst ? author : peer
        let other = chooseOnFirst ? peer : author
        let saved = UUID()
        let selected = chooseOnFirst ? rightID : leftID
        try chooser.store.resolvePlannedAttendeeField(first, for: visit.id, keeping: selected, id: saved)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [saved])
        let proof = try PracticePlannedAttendeeSync.Revision.decode(#require(pending.first))
        #expect(proof.parents == [leftID, rightID])
        #expect(proof.choice == .init(field: .dropIn(firstSlot), source: selected))
        let outstanding = try chooser.store.plannedAttendeeFieldConflicts(for: visit.id)
        #expect(outstanding.map(\.id) == [.dropIn(secondSlot)])
        #expect(outstanding.first?.observedHeads == [saved])
        let local = try fixture.restoreLocal(from: chooser.store)
        #expect(try local.plannedAttendeeFieldConflicts(for: visit.id) == outstanding)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([saved], on: other)
        #expect(try other.store.plannedAttendeeFieldConflicts(for: visit.id) == outstanding)
        for destination in [author, peer] {
            #expect(throws: PracticeRevisionConflict.attendees(visit.id)) {
                try destination.store.reviewPlannedAttendees(for: target)
            }
        }

        let restored = try await fixture.restore(from: chooser.store)
        #expect(try restored.first.store.plannedAttendeeFieldConflicts(for: visit.id) == outstanding)
        #expect(try restored.second.store.plannedAttendeeFieldConflicts(for: visit.id) == outstanding)
        let remaining = try #require(outstanding.first)
        let secondDecision = UUID()
        let otherSource = chooseOnFirst ? leftID : rightID
        try restored.second.store.resolvePlannedAttendeeField(remaining, for: visit.id, keeping: otherSource, id: secondDecision)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [secondDecision])
        try await restored.fetch([secondDecision], on: restored.first)
        for destination in [restored.first, restored.second] {
            let plan = try destination.store.reviewPlannedAttendees(for: target)
            let expected = chooseOnFirst ? [right[0], left[1]] : [left[0], right[1]]
            #expect(plan.away == [.client(fixture.clientID)])
            #expect(plan.oneTimeDropIns.sorted { $0.id.uuidString < $1.id.uuidString } == expected.sorted { $0.id.uuidString < $1.id.uuidString })
            #expect(try destination.store.plannedAttendeeFieldConflicts(for: visit.id).isEmpty)
        }
        try await fixture.checkCaughtUp()
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func movingAndAddingADropInKeepBothChangesAcrossRestore(reverseFetch: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let original = try AppointmentTime(civilDate: "2026-12-06", minuteOfDay: 540, zone: .gmt, duration: 60)
        let newTime = try AppointmentTime(civilDate: original.civilDate, minuteOfDay: 660, zone: .gmt, duration: 60)
        let visit = try author.store.book(clientID: fixture.clientID, at: original)
        let created = try await fixture.upload(author)
        try await fixture.fetch(created.map(\.operation.id), on: peer)

        let guest = PlannedDropIn(person: .guest)
        let reviewed = try peer.store.reviewPlannedAttendees(for: .booking(visit))
        let planningID = UUID()
        try peer.store.savePlannedAttendees([], oneTimeDropIns: [guest], review: reviewed, id: planningID)
        let source = try fixture.restoreLocal(from: peer.store)
        #expect(try source.reviewPlannedAttendees(for: .booking(visit)).oneTimeDropIns == [guest])
        _ = try author.store.move(appointmentID: visit.id, to: newTime)
        let move = try await fixture.upload(author)
        let plan = try await fixture.upload(peer)
        #expect(plan.map(\.operation.id) == [planningID])
        let envelope = try #require(plan.first)
        let wire = try PracticePlannedAttendeeSync.Revision.decode(envelope)
        #expect(wire.visitID == visit.id)
        #expect(wire.dropIns == [guest])
        if reverseFetch {
            try await fixture.fetch([planningID], on: author)
            try await fixture.fetch(move.map(\.operation.id), on: peer)
        } else {
            try await fixture.fetch(move.map(\.operation.id), on: peer)
            try await fixture.fetch([planningID], on: author)
        }
        for destination in [author, peer] {
            let current = try #require(try destination.store.appointments().first)
            #expect(current.time == newTime)
            #expect(try destination.store.reviewPlannedAttendees(for: .booking(current)).oneTimeDropIns == [guest])
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: author.store)
        let current = try #require(try restored.second.store.appointments().first)
        let restoredReview = try restored.second.store.reviewPlannedAttendees(for: .booking(current))
        #expect(current.time == newTime)
        #expect(restoredReview.oneTimeDropIns == [guest])
        let further = UUID()
        try restored.second.store.savePlannedAttendees([.client(fixture.clientID)], review: restoredReview, id: further)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [further])
        try await restored.fetch([further], on: restored.first)
        let applied = try restored.first.store.reviewPlannedAttendees(for: .booking(current))
        #expect(applied.away == [.client(fixture.clientID)])
        #expect(applied.oneTimeDropIns == [guest])
        try await restored.checkCaughtUp()
    }

    @Test func independentAwayAndDropInFieldsMergeOnOneVisit() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let time = try AppointmentTime(civilDate: "2026-12-06", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try fixture.first.store.book(clientID: fixture.clientID, at: time)
        let creation = try await fixture.upload(fixture.first)
        try await fixture.fetch(creation.map(\.operation.id), on: fixture.second)

        let awayID = UUID()
        let guestID = UUID()
        let guest = PlannedDropIn(person: .guest)
        try fixture.first.store.savePlannedAttendees([.client(fixture.clientID)],
            review: fixture.first.store.reviewPlannedAttendees(for: .booking(visit)), id: awayID)
        try fixture.second.store.savePlannedAttendees([], oneTimeDropIns: [guest],
            review: fixture.second.store.reviewPlannedAttendees(for: .booking(visit)), id: guestID)
        _ = try await fixture.upload(fixture.first)
        _ = try await fixture.upload(fixture.second)
        try await fixture.fetch([awayID], on: fixture.second)
        try await fixture.fetch([guestID], on: fixture.first)
        for peer in [fixture.first, fixture.second] {
            let current = try peer.store.reviewPlannedAttendees(for: .booking(visit))
            #expect(current.away == [.client(fixture.clientID)])
            #expect(current.oneTimeDropIns == [guest])
        }

        let restored = try await fixture.restore(from: fixture.first.store)
        let review = try restored.second.store.reviewPlannedAttendees(for: .booking(visit))
        let cleared = UUID()
        try restored.second.store.savePlannedAttendees([], review: review, id: cleared)
        let orders = try await restored.upload(restored.second)
        let envelope = try #require(orders.first)
        #expect(orders.map(\.operation.id) == [cleared])
        #expect(try PracticePlannedAttendeeSync.Revision.decode(envelope).parents == [awayID, guestID])
        try await restored.fetch([cleared], on: restored.first)
        let final = try restored.first.store.reviewPlannedAttendees(for: .booking(visit))
        #expect(final.away.isEmpty)
        #expect(final.oneTimeDropIns == [guest])
        try await fixture.checkCaughtUp()
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func attendeeUndoAndRedoSurvivePendingBackup(restoreRedo: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-06", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try author.store.book(clientID: fixture.clientID, at: time)
        let created = try await fixture.upload(author)
        try await fixture.fetch(created.map(\.operation.id), on: peer)

        let editID = UUID()
        let guest = PlannedDropIn(person: .guest)
        let target = PlannedAttendeesTarget.booking(visit)
        let review = try author.store.reviewPlannedAttendees(for: target)
        let saved = try author.store.savePlannedAttendees([.client(fixture.clientID)], oneTimeDropIns: [guest],
                                                         review: review, id: editID)
        let edit = try #require(saved)
        #expect(try await fixture.upload(author).map(\.operation.id) == [editID])
        try await fixture.fetch([editID], on: peer)

        let undo = try author.store.restorePlannedAttendees(edit.before, ifCurrent: edit.after)
        #expect(undo == edit.before)
        let undoOperations = try await author.adapter.pendingOperations(for: fixture.binding)
        #expect(undoOperations.count == 1)
        let undoEnvelope = try #require(undoOperations.first)
        let undoWire = try PracticePlannedAttendeeSync.Revision.decode(undoEnvelope)
        #expect(undoWire.parents == [editID])
        #expect(undoWire.away.isEmpty)
        #expect(undoWire.dropIns.isEmpty)
        if restoreRedo {
            #expect(try await fixture.upload(author) == undoOperations)
            try await fixture.fetch([undoEnvelope.operation.id], on: peer)
            #expect(try peer.store.reviewPlannedAttendees(for: target).oneTimeDropIns.isEmpty)
            #expect(try author.store.restorePlannedAttendees(edit.after, ifCurrent: undo) == edit.after)
        }

        let pending = try await author.adapter.pendingOperations(for: fixture.binding)
        #expect(pending.count == 1)
        let pendingEnvelope = try #require(pending.first)
        let wire = try PracticePlannedAttendeeSync.Revision.decode(pendingEnvelope)
        #expect(wire.parents == [restoreRedo ? undoEnvelope.operation.id : editID])
        #expect(wire.away == (restoreRedo ? [.client(fixture.clientID)] : []))
        #expect(wire.dropIns == (restoreRedo ? [guest] : []))

        let local = try fixture.restoreLocal(from: author.store)
        let localReview = try local.reviewPlannedAttendees(for: target)
        #expect(localReview.away == Set(wire.away))
        #expect(localReview.oneTimeDropIns == wire.dropIns)
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([pendingEnvelope.operation.id], on: peer)
        let peerReview = try peer.store.reviewPlannedAttendees(for: target)
        #expect(peerReview.away == Set(wire.away))
        #expect(peerReview.oneTimeDropIns == wire.dropIns)
        #expect(try peer.store.dayAttendeePlans().conflicts.isEmpty)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: author.store)
        let further = UUID()
        let next = try restored.second.store.reviewPlannedAttendees(for: target)
        try restored.second.store.savePlannedAttendees(next.away, oneTimeDropIns: restoreRedo ? [] : [guest], review: next, id: further)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [further])
        try await restored.fetch([further], on: restored.first)
        #expect(try restored.first.store.reviewPlannedAttendees(for: target).oneTimeDropIns == (restoreRedo ? [] : [guest]))
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanSaveTheOtherAttendeePlan(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true)
        let third = try #require(fixture.thirdClientID)
        let author = fixture.first
        let peer = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-06", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try author.store.book(clientID: fixture.clientID, at: time)
        let created = try await fixture.upload(author)
        try await fixture.fetch(created.map(\.operation.id), on: peer)
        let original = PlannedDropIn(person: .guest)
        let baseID = UUID()
        try author.store.savePlannedAttendees([], oneTimeDropIns: [original],
            review: author.store.reviewPlannedAttendees(for: .booking(visit)), id: baseID)
        _ = try await fixture.upload(author)
        try await fixture.fetch([baseID], on: peer)

        let leftID = UUID()
        let rightID = UUID()
        let firstGuest = PlannedDropIn(id: original.id, person: .client(fixture.recipientID))
        let secondGuest = PlannedDropIn(id: original.id, person: .client(third))
        try author.store.savePlannedAttendees([.client(fixture.clientID)], oneTimeDropIns: [firstGuest],
            review: author.store.reviewPlannedAttendees(for: .booking(visit)), id: leftID)
        try peer.store.savePlannedAttendees([], oneTimeDropIns: [secondGuest],
            review: peer.store.reviewPlannedAttendees(for: .booking(visit)), id: rightID)
        _ = try await fixture.upload(author)
        _ = try await fixture.upload(peer)
        try await fixture.fetch([rightID], on: author)
        try await fixture.fetch([leftID], on: peer)
        let heads: Set<UUID> = [leftID, rightID]
        for destination in [author, peer] {
            #expect(Set(try destination.store.plannedAttendeeHeads(for: visit.id).map(\.id)) == heads)
            #expect(throws: PracticeRevisionConflict.attendees(visit.id)) {
                try destination.store.reviewPlannedAttendees(for: .booking(visit))
            }
        }
        let chooser = chooseOnFirst ? author : peer
        let other = chooseOnFirst ? peer : author
        let selected = chooseOnFirst ? rightID : leftID
        let decision = UUID()
        try chooser.store.resolvePlannedAttendees(visit.id, choosing: selected, observedHeads: heads, id: decision)
        let sent = try await fixture.upload(chooser)
        #expect(sent.map(\.operation.id) == [decision])
        #expect(try PracticePlannedAttendeeSync.Revision.decode(#require(sent.first)).parents == heads)
        try await fixture.fetch([decision], on: other)
        for destination in [author, peer] {
            let current = try destination.store.reviewPlannedAttendees(for: .booking(visit))
            #expect(current.away == [.client(fixture.clientID)])
            #expect(current.oneTimeDropIns == [chooseOnFirst ? secondGuest : firstGuest])
        }
        try await fixture.checkCaughtUp()
    }
}
