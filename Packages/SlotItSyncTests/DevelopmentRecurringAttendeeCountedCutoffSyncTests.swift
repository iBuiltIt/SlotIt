import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentRecurringAttendeeCountedCutoffSyncTests {
    enum PayerEdit: CaseIterable, Sendable {
        case earlierCounted, laterCounted, earlierDated, laterDated

        var isEarlier: Bool { self == .earlierCounted || self == .earlierDated }
        var endsOnADate: Bool { self == .earlierDated || self == .laterDated }
    }

    @Test(arguments: PayerEdit.allCases, [false, true])
    func eitherPeerCanKeepAnExactCountAndPayerAtDifferentCutoffs(payerEdit: PayerEdit, keepLater: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 3)
        let first = fixture.first, second = fixture.second
        let earlierIsPayer = payerEdit.isEarlier
        let start = "2026-12-07", earlyDate = "2026-12-14", lateDate = "2026-12-21"
        let slot = try first.store.addStandingSlot(clientID: fixture.clientID, startingAt: time(start))
        try await fixture.fetch(try await fixture.upload(first).map(\.operation.id), on: second)
        let plan = try await publishPlan(.client(fixture.recipientID), on: slot, count: 6, fixture: fixture)
        let other = try await publishPlan(.guest, on: slot, count: 5, fixture: fixture)
        let skipper = try await fixture.anotherPeer()
        let skipped = try #require(slot.visit(on: time("2026-12-28").start))
        let skip = UUID()
        try skipper.store.savePlannedAttendees([], removedRecurring: [plan],
            review: skipper.store.reviewPlannedAttendees(for: .proposal(skipped)), id: skip)
        let omittedOccurrence = try #require(slot.visit(on: time("2027-01-04").start))
        _ = try skipper.store.cancelStandingVisit(slotID: slot.id, on: try time("2027-01-04").start,
            reason: "Fake skipped repeat", expectedProposal: omittedOccurrence)
        let skipBatch = try await fixture.upload(skipper)
        let skipReceipt = try PracticePlannedAttendeeSync.Revision.decode(#require(skipBatch.first { $0.operation.id == skip }))
        let occurrenceReceipt = try #require(skipBatch.first { $0.operation.id != skip })
        let occurrence = try PracticeBookingSyncWire.booking(occurrenceReceipt)
        #expect(skipBatch.count == 2 && skipReceipt.removedRecurring == [plan] && skipReceipt.visitID == skipped.id)
        #expect(occurrence.appointmentID == omittedOccurrence.id && occurrence.isStandingSkip)

        let earlyID = UUID(), lateID = UUID(), shorterGuest = UUID(), longerGuest = UUID()
        let earlyCount = earlierIsPayer ? 5 : 7
        let lateCount = earlierIsPayer ? 6 : 4
        let earlyEnd = earlierIsPayer && payerEdit.endsOnADate ? "2027-01-11" : nil
        let lateEnd = !earlierIsPayer && payerEdit.endsOnADate ? "2027-01-11" : nil
        let earlyEnding: ScheduledDropIn.Ending = earlyEnd.map(ScheduledDropIn.Ending.through) ?? .visits(earlyCount)
        let lateEnding: ScheduledDropIn.Ending = lateEnd.map(ScheduledDropIn.Ending.through) ?? .visits(lateCount)
        try edit(plan, on: first, slot: slot, from: earlyDate, ending: earlyEnding, own: earlierIsPayer, id: earlyID)
        try edit(plan, on: second, slot: slot, from: lateDate, ending: lateEnding, own: !earlierIsPayer, id: lateID)
        try edit(other, on: first, slot: slot, from: start, ending: .visits(4), own: false, id: shorterGuest)
        try edit(other, on: second, slot: slot, from: start, ending: .visits(6), own: false, id: longerGuest)
        let earlyBatch = try await fixture.upload(first), lateBatch = try await fixture.upload(second)
        #expect(Set(earlyBatch.map(\.operation.id)) == [earlyID, shorterGuest])
        #expect(Set(lateBatch.map(\.operation.id)) == [lateID, longerGuest])
        let exactEarly = try revision(#require(earlyBatch.first { $0.operation.id == earlyID }))
        let exactLate = try revision(#require(lateBatch.first { $0.operation.id == lateID }))
        #expect(exactEarly == .init(schedule: plan, previous: nil, fromDate: earlyDate,
                                   visitCount: earlyEnd == nil ? earlyCount : nil, endDate: earlyEnd, ownSessions: earlierIsPayer))
        #expect(exactLate == .init(schedule: plan, previous: nil, fromDate: lateDate,
                                  visitCount: lateEnd == nil ? lateCount : nil, endDate: lateEnd, ownSessions: !earlierIsPayer))
        try await fixture.fetch([skip, longerGuest, lateID, occurrence.id], on: first)
        try await fixture.fetch([occurrence.id, earlyID, shorterGuest, skip], on: second)

        let reviews = try first.store.recurringAttendeeEditConflicts()
        let review = try #require(reviews.first { $0.id == plan })
        let guest = try #require(reviews.first { $0.id == other })
        #expect(reviews.count == 2 && review.date == earlyDate)
        let firstOption = try #require(review.alternatives.first { $0.id == earlyID })
        let secondOption = try #require(review.alternatives.first { $0.id == lateID })
        #expect(firstOption.effectiveDate == earlyDate && firstOption.ending == earlyEnding)
        #expect(secondOption.effectiveDate == lateDate && secondOption.ending == lateEnding)
        #expect(firstOption.usesOwnSessions == earlierIsPayer && secondOption.usesOwnSessions != earlierIsPayer)
        #expect(try second.store.recurringAttendeeEditConflicts() == reviews)
        let chooser = keepLater ? first : second
        let receiver = keepLater ? second : first
        let selected = keepLater ? lateID : earlyID
        let exact = keepLater ? exactLate : exactEarly
        let selectedEnding = keepLater ? lateEnding : earlyEnding
        let restoredOpen = try await fixture.restore(from: chooser.store)
        #expect(try restoredOpen.second.store.recurringAttendeeEditConflicts() == reviews)
        try checkSkip(plan, skipped: skipped, in: restoredOpen.second.store)

        let choiceID = UUID()
        #expect(try chooser.store.resolveRecurringAttendeeEdit(review, choosing: selected, id: choiceID) == choiceID)
        #expect(try chooser.store.resolveRecurringAttendeeEdit(review, choosing: selected, id: choiceID) == choiceID)
        let queued = try await fixture.pending(chooser)
        let choice = try revision(#require(queued.first))
        #expect(queued.map(\.operation.id) == [choiceID])
        #expect(choice.selected == selected && Set([choice.previous, choice.mergedWith].compactMap { $0 }) == [earlyID, lateID])
        #expect(choice.fromDate == exact.fromDate && choice.visitCount == exact.visitCount && choice.endDate == exact.endDate)
        #expect(choice.ownSessions == exact.ownSessions)

        func checkChoice(_ store: PracticeStore) throws {
            let chosen = try current(plan, in: store, slot: slot)
            #expect(chosen.visits.first?.occurrenceDate == start)
            #expect(chosen.visits.last?.occurrenceDate == (exact.endDate ?? (exact.ownSessions == true ? "2027-01-18" : "2027-02-01")))
            #expect(chosen.ending(from: try #require(exact.fromDate)) == selectedEnding)
            #expect(!chosen.usesOwnSessions(on: start))
            #expect(chosen.usesOwnSessions(on: earlyDate) == (!keepLater && earlierIsPayer))
            #expect(chosen.usesOwnSessions(on: lateDate) == (exact.ownSessions == true))
            try checkSkip(plan, skipped: skipped, in: store)
            #expect(!chosen.visits.contains { $0.id == omittedOccurrence.id })
            #expect(chosen.visits.contains { $0.id == skipped.id })
        }
        let pending = try fixture.restoreLocal(from: chooser.store)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        try checkChoice(pending)
        #expect(try await fixture.upload(chooser) == queued)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        try await fixture.fetch([choiceID], on: skipper)
        try await fixture.fetch([lateID, shorterGuest], on: skipper)
        try await fixture.fetch([earlyID, longerGuest], on: skipper)
        for peer in [first, second, skipper] {
            try checkChoice(peer.store)
            #expect(try peer.store.recurringAttendeeEditConflicts() == [guest])
            try fixture.checkRetained(earlyBatch + lateBatch + skipBatch + queued, on: peer)
            #expect(try await fixture.pendingInventory(peer).isEmpty)
        }

        let recovered = try await fixture.restore(from: pending)
        try checkChoice(recovered.second.store)
        #expect(try recovered.second.store.recurringAttendeeEditConflicts() == [guest])
        let nextID = UUID()
        try edit(plan, on: recovered.second, slot: slot, from: lateDate, ending: .visits(3), own: exact.ownSessions == true, id: nextID)
        let next = try await recovered.upload(recovered.second)
        let following = try revision(#require(next.first))
        #expect(next.map(\.operation.id) == [nextID] && following.previous == choiceID && following.visitCount == 3)
        try await recovered.fetch([nextID], on: recovered.first)
        for peer in [recovered.first, recovered.second] {
            #expect(try current(plan, in: peer.store, slot: slot).visits.last?.occurrenceDate == "2027-01-11")
            #expect(try peer.store.recurringAttendeeEditConflicts() == [guest])
            try checkSkip(plan, skipped: skipped, in: peer.store)
        }
        let settleGuest = try recovered.first.store.resolveRecurringAttendeeEdit(guest, choosing: longerGuest)
        #expect(try await recovered.upload(recovered.first).map(\.operation.id) == [settleGuest])
        try await recovered.fetch([settleGuest], on: recovered.second)
        try await recovered.checkCaughtUp()
    }

    private func publishPlan(_ person: DropInPerson, on slot: StandingSlot, count: Int,
                             fixture: DevelopmentProfileCloudFixture) async throws -> UUID {
        let id = UUID()
        let plan = try fixture.first.store.previewScheduledDropIn(slotID: slot.id, person: person, startDate: slot.firstTime.civilDate,
                                                                  ending: .visits(count), id: id)
        try fixture.first.store.saveScheduledDropIn(plan)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [id])
        try await fixture.fetch([id], on: fixture.second)
        return id
    }

    private func edit(_ id: UUID, on peer: DevelopmentProfileCloudFixture.Peer, slot: StandingSlot, from date: String,
                      ending: ScheduledDropIn.Ending, own: Bool, id revisionID: UUID) throws {
        let prior = try current(id, in: peer.store, slot: slot)
        let change = try peer.store.previewScheduledDropInEdit(prior, from: date, ending: ending, id: revisionID, usesOwnSessions: own)
        try peer.store.saveScheduledDropIn(change)
    }

    private func current(_ id: UUID, in store: PracticeStore, slot: StandingSlot) throws -> ScheduledDropInPlan {
        try #require(try store.scheduledDropInPlans(for: slot.id).first { $0.id == id })
    }

    private func checkSkip(_ plan: UUID, skipped: StandingVisit, in store: PracticeStore) throws {
        let attendees = try store.plannedDropIns()[skipped.id] ?? []
        #expect(!attendees.contains { $0.id == plan })
    }

    private func revision(_ receipt: PracticeSyncStoredOperation) throws -> PracticeRecurringAttendeeChanges.Change {
        try PracticeRecurringAttendeeChanges.Change.decode(receipt, kind: .revision, zone: .gmt)
    }

    private func time(_ civilDate: String) throws -> AppointmentTime {
        try .init(civilDate: civilDate, minuteOfDay: 540, zone: .gmt, duration: 60)
    }
}
