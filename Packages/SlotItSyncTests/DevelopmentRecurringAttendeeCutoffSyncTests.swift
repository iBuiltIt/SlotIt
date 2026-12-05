import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentRecurringAttendeeCutoffSyncTests {
    @Test(arguments: [false, true])
    func earlierShorteningKeepsALaterPayerOnlyOnSurvivingVisits(endingArrivesFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let ending = fixture.first, paying = fixture.second
        let slot = try await makeSeries(fixture)
        let baseEnd = "2027-01-25", newEnd = "2027-01-18"
        let earlyDate = "2026-12-21", payerDate = "2026-12-28"
        let plan = try await publishPlan(in: fixture, slot: slot, person: .client(fixture.recipientID), ending: .through(baseEnd))
        let oldPayer = endingArrivesFirst
        let common: UUID?
        if oldPayer {
            let ancestor = UUID()
            try edit(plan, on: ending, slot: slot, from: "2026-12-14", ending: .through(baseEnd), id: ancestor, own: true)
            #expect(try await fixture.upload(ending).map(\.operation.id) == [ancestor])
            try await fixture.fetch([ancestor], on: paying)
            common = ancestor
        } else {
            common = nil
        }
        let late = try await fixture.anotherPeer()
        let skipped = try #require(slot.visit(on: Self.date("2027-01-04")))
        let removed = try #require(slot.visit(on: Self.date("2027-01-11")))
        try late.store.cancelStandingVisit(slotID: slot.id, on: Self.date(skipped.civilDate),
                                         reason: "Fake skipped repeat", expectedProposal: skipped)
        let removalID = UUID()
        try late.store.savePlannedAttendees([], removedRecurring: [plan],
            review: late.store.reviewPlannedAttendees(for: .proposal(removed)), id: removalID)
        let exceptions = try await fixture.upload(late)
        let skip = try PracticeBookingSyncWire.booking(#require(exceptions.first { $0.operation.id != removalID }))
        let removal = try PracticePlannedAttendeeSync.Revision.decode(#require(exceptions.first { $0.operation.id == removalID }))
        #expect(exceptions.count == 2 && skip.isStandingSkip && skip.appointmentID == skipped.id)
        #expect(removal.removedRecurring == [plan] && removal.visitID == removed.id)

        let endingID = UUID(), payerID = UUID()
        try edit(plan, on: ending, slot: slot, from: earlyDate, ending: .through(newEnd), id: endingID)
        try edit(plan, on: paying, slot: slot, from: payerDate, ending: .through(baseEnd), id: payerID, own: !oldPayer)
        let pendingEnding = try fixture.restoreLocal(from: ending.store)
        let pendingPayer = try fixture.restoreLocal(from: paying.store)
        #expect(try pendingEnding.prepareBackupExport().summary.pending == 1)
        #expect(try pendingPayer.prepareBackupExport().summary.pending == 1)
        #expect(try current(plan, in: pendingEnding, slot: slot).visits.last?.occurrenceDate == newEnd)
        #expect(try current(plan, in: pendingPayer, slot: slot).usesOwnSessions(on: payerDate) == !oldPayer)

        let endingBatch = try await fixture.upload(ending), payerBatch = try await fixture.upload(paying)
        let endingReceipt = try #require(endingBatch.first)
        let payerReceipt = try #require(payerBatch.first)
        #expect(endingBatch.map(\.operation.id) == [endingID] && payerBatch.map(\.operation.id) == [payerID])
        #expect(try command(endingReceipt) == .init(schedule: plan, previous: common, fromDate: earlyDate,
                                                  endDate: newEnd, ownSessions: oldPayer))
        #expect(try command(payerReceipt) == .init(schedule: plan, previous: common, fromDate: payerDate,
                                                 endDate: baseEnd, ownSessions: !oldPayer))
        try await fixture.fetch([skip.id, payerID, removalID], on: ending)
        try await fixture.fetch([endingID, removalID, skip.id], on: paying)
        let delivery = endingArrivesFirst ? [endingID, payerID] : [payerID, endingID]
        for arrival in delivery { try await fixture.fetch([arrival], on: late) }

        func checkMerged(_ store: PracticeStore, endsAt end: String) throws {
            let current = try current(plan, in: store, slot: slot)
            #expect(current.visits.first?.occurrenceDate == slot.firstTime.civilDate)
            #expect(current.visits.last?.occurrenceDate == end)
            #expect(!current.usesOwnSessions(on: slot.firstTime.civilDate))
            #expect(current.usesOwnSessions(on: earlyDate) == oldPayer)
            #expect(current.usesOwnSessions(on: payerDate) == !oldPayer && current.usesOwnSessions(on: end) == !oldPayer)
            #expect(!current.visits.contains { $0.id == skipped.id })
            #expect(current.visits.contains { $0.id == removed.id })
            let applied = try store.plannedDropIns()
            #expect(applied[removed.id] == nil && applied[skipped.id] == nil)
            let firstNewPayerVisit = try #require(current.visits.first { $0.occurrenceDate == payerDate })
            #expect(applied[firstNewPayerVisit.id]?.first?.usesOwnSessions == !oldPayer)
        }
        for peer in [ending, paying, late] {
            try checkMerged(peer.store, endsAt: newEnd)
            #expect(try peer.store.recurringAttendeeEditConflicts().isEmpty)
            try fixture.checkRetained(endingBatch + payerBatch + exceptions, on: peer)
            #expect(try await fixture.pendingInventory(peer).isEmpty)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: late.store)
        try checkMerged(recovered.second.store, endsAt: newEnd)
        let next = UUID()
        try edit(plan, on: recovered.second, slot: slot, from: removed.civilDate, ending: .through(removed.civilDate), id: next)
        let nextBatch = try await recovered.pending(recovered.second)
        let exact = try command(#require(nextBatch.first))
        let parents = [endingID, payerID].sorted { $0.uuidString < $1.uuidString }
        let combined = ScheduleIdentity.version5(namespace: plan,
            name: "recurring-attendee-merge-v1/" + parents.map(\.uuidString).joined(separator: "/"))
        #expect(nextBatch.map(\.operation.id) == [next] && exact.previous == combined)
        #expect(exact.endDate == removed.civilDate && exact.ownSessions == !oldPayer)
        let restoredPending = try recovered.restoreLocal(from: recovered.second.store)
        #expect(try restoredPending.prepareBackupExport().summary.pending == 1)
        try checkMerged(restoredPending, endsAt: removed.civilDate)
        #expect(try await recovered.upload(recovered.second) == nextBatch)
        try await recovered.fetch([next], on: recovered.first)
        try checkMerged(recovered.first.store, endsAt: removed.civilDate)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true], [false, true])
    func aLaterPayerCanChooseAnExactPlanWhenTheEndingExtendsOrRemovesTheirRange(extends: Bool, keepPayer: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let ending = fixture.first, paying = fixture.second
        let slot = try await makeSeries(fixture)
        let baseEnd = "2027-01-11"
        let earlyDate = "2026-12-14", payerDate = "2026-12-21"
        let changedEnd = extends ? "2027-01-25" : earlyDate
        let plan = try await publishPlan(in: fixture, slot: slot, person: .client(fixture.recipientID), ending: .through(baseEnd))
        let endingID = UUID(), payerID = UUID()
        try edit(plan, on: ending, slot: slot, from: earlyDate, ending: .through(changedEnd), id: endingID)
        try edit(plan, on: paying, slot: slot, from: payerDate, ending: .through(baseEnd), id: payerID, own: true)
        let endings = try await fixture.upload(ending)
        let payments = try await fixture.upload(paying)
        #expect(endings.map(\.operation.id) == [endingID] && payments.map(\.operation.id) == [payerID])
        try await fixture.fetch([payerID], on: ending)
        try await fixture.fetch([endingID], on: paying)
        let conflicts = try ending.store.recurringAttendeeEditConflicts()
        let review = try #require(conflicts.first)
        #expect(conflicts.count == 1 && review.id == plan && review.date == earlyDate)
        #expect(try paying.store.recurringAttendeeEditConflicts() == [review])
        let endingOption = try #require(review.alternatives.first { $0.id == endingID })
        let payerOption = try #require(review.alternatives.first { $0.id == payerID })
        #expect(endingOption.effectiveDate == earlyDate && endingOption.ending == .through(changedEnd) && !endingOption.usesOwnSessions)
        #expect(payerOption.effectiveDate == payerDate && payerOption.ending == .through(baseEnd) && payerOption.usesOwnSessions)

        let chooser = keepPayer ? ending : paying
        let receiver = keepPayer ? paying : ending
        let selected = keepPayer ? payerOption : endingOption
        let open = try await fixture.restore(from: chooser.store)
        #expect(try open.second.store.recurringAttendeeEditConflicts() == [review])
        let choiceID = try chooser.store.resolveRecurringAttendeeEdit(review, choosing: selected.id)
        let queued = try await fixture.pending(chooser)
        let saved = try command(#require(queued.first))
        #expect(queued.map(\.operation.id) == [choiceID] && saved.selected == selected.id)
        #expect(Set([saved.previous, saved.mergedWith].compactMap { $0 }) == [endingID, payerID])
        #expect(saved.fromDate == selected.effectiveDate && saved.ownSessions == selected.usesOwnSessions)
        #expect(saved.endDate == (keepPayer ? baseEnd : changedEnd))
        let pending = try fixture.restoreLocal(from: chooser.store)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(chooser) == queued)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        for store in [chooser.store, receiver.store, pending] {
            let chosen = try current(plan, in: store, slot: slot)
            #expect(chosen.visits.last?.occurrenceDate == saved.endDate)
            #expect(!chosen.usesOwnSessions(on: earlyDate) && chosen.usesOwnSessions(on: payerDate) == keepPayer)
        }
        for peer in [chooser, receiver] {
            #expect(try peer.store.recurringAttendeeEditConflicts().isEmpty)
            try fixture.checkRetained(endings + payments + queued, on: peer)
        }
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func earlierPayerAndLaterEndingCombineWithoutRestoringADatedSkip(shortening: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let payer = shortening ? fixture.second : fixture.first
        let ending = shortening ? fixture.first : fixture.second
        let slot = try await makeSeries(fixture)
        let plan = try await publishPlan(in: fixture, slot: slot, person: .client(fixture.recipientID),
                                         ending: .through("2027-01-04"))
        let earlier = "2026-12-14", later = "2026-12-21"
        let newEnd = shortening ? "2026-12-28" : "2027-01-18"
        let payerID = UUID(), endingID = UUID(), skipID = UUID()
        try edit(plan, on: payer, slot: slot, from: earlier, ending: .through("2027-01-04"), id: payerID, own: true)
        try edit(plan, on: ending, slot: slot, from: later, ending: .through(newEnd), id: endingID)
        let skipped = try #require(slot.visit(on: Self.date(later)))
        let planned = try ending.store.reviewPlannedAttendees(for: .proposal(skipped))
        try ending.store.savePlannedAttendees([], removedRecurring: [plan], review: planned, id: skipID)
        let sourceBackup = try fixture.restoreLocal(from: ending.store)
        #expect(try sourceBackup.plannedDropIns()[skipped.id] == nil)
        let payerBatch = try await fixture.upload(payer), endingBatch = try await fixture.upload(ending)
        #expect(payerBatch.map(\.operation.id) == [payerID] && Set(endingBatch.map(\.operation.id)) == [endingID, skipID])
        let exactPayer = try command(#require(payerBatch.first))
        let exactEnding = try command(#require(endingBatch.first { $0.operation.id == endingID }))
        #expect(exactPayer == .init(schedule: plan, previous: nil, fromDate: earlier, endDate: "2027-01-04", ownSessions: true))
        #expect(exactEnding == .init(schedule: plan, previous: nil, fromDate: later, endDate: newEnd, ownSessions: false))
        let skip = try PracticePlannedAttendeeSync.Revision.decode(#require(endingBatch.first { $0.operation.id == skipID }))
        #expect(skip.removedRecurring == [plan] && skip.visitID == skipped.id)
        try await fixture.fetch([skipID, endingID, endingID], on: payer)
        try await fixture.fetch([payerID], on: ending)
        for device in [payer, ending] {
            let result = try current(plan, in: device.store, slot: slot)
            #expect(result.visits.first?.occurrenceDate == "2026-12-07" && result.visits.last?.occurrenceDate == newEnd)
            #expect(!result.usesOwnSessions(on: "2026-12-07"))
            #expect(result.usesOwnSessions(on: earlier) && result.usesOwnSessions(on: later))
            #expect(try device.store.plannedDropIns()[skipped.id] == nil)
            #expect(try device.store.recurringAttendeeEditConflicts().isEmpty)
            try fixture.checkRetained(payerBatch + endingBatch, on: device)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: payer.store)
        let restored = try recovered.second.store.reviewPlannedAttendees(for: .proposal(skipped))
        let restoredID = UUID()
        try recovered.second.store.savePlannedAttendees([], removedRecurring: [], review: restored, id: restoredID)
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [restoredID])
        try await recovered.fetch([restoredID], on: recovered.first)
        #expect(try recovered.first.store.plannedDropIns()[skipped.id]?.first?.usesOwnSessions == true)
        let nextID = UUID()
        try edit(plan, on: recovered.first, slot: slot, from: later, ending: .through("2027-01-25"), id: nextID)
        let further = try await recovered.upload(recovered.first)
        let command = try command(#require(further.first))
        let parents = [payerID, endingID].sorted { $0.uuidString < $1.uuidString }
        let combined = ScheduleIdentity.version5(namespace: plan,
            name: "recurring-attendee-merge-v1/" + parents.map(\.uuidString).joined(separator: "/"))
        #expect(further.map(\.operation.id) == [nextID] && command.previous == combined)
        #expect(command.ownSessions == true)
        try await recovered.fetch([nextID], on: recovered.second)
        let result = try current(plan, in: recovered.second.store, slot: slot)
        #expect(result.visits.last?.occurrenceDate == "2027-01-25" && result.usesOwnSessions(on: earlier))
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanChooseTheOtherCutoffWhileAnotherPlanStaysInReview(keepLater: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 3)
        let earlier = fixture.first, later = fixture.second
        let slot = try await makeSeries(fixture)
        let plan = try await publishPlan(in: fixture, slot: slot, person: .client(fixture.recipientID),
                                         ending: .through("2027-01-04"), own: !keepLater)
        let other = try await publishPlan(in: fixture, slot: slot, person: .guest, ending: .visits(5))
        let earlyDate = "2026-12-14", lateDate = "2026-12-21"
        let earlyEnd = "2026-12-28", lateEnd = "2027-01-18"
        let earlyID = UUID(), lateID = UUID(), shorterGuest = UUID(), longerGuest = UUID()
        try edit(plan, on: earlier, slot: slot, from: earlyDate, ending: .through(earlyEnd), id: earlyID, own: true)
        try edit(plan, on: later, slot: slot, from: lateDate, ending: .through(lateEnd), id: lateID, own: true)
        try edit(other, on: earlier, slot: slot, from: slot.firstTime.civilDate, ending: .visits(4), id: shorterGuest)
        try edit(other, on: later, slot: slot, from: slot.firstTime.civilDate, ending: .visits(6), id: longerGuest)
        let earlyBatch = try await fixture.upload(earlier), lateBatch = try await fixture.upload(later)
        #expect(Set(earlyBatch.map(\.operation.id)) == [earlyID, shorterGuest])
        #expect(Set(lateBatch.map(\.operation.id)) == [lateID, longerGuest])
        try await fixture.fetch([longerGuest, lateID], on: earlier)
        try await fixture.fetch([earlyID, shorterGuest], on: later)
        let reviews = try earlier.store.recurringAttendeeEditConflicts()
        let review = try #require(reviews.first { $0.id == plan })
        let guest = try #require(reviews.first { $0.id == other })
        #expect(reviews.count == 2 && review.date == earlyDate)
        #expect(Set(review.alternatives.map(\.id)) == [earlyID, lateID])
        #expect(review.alternatives.first { $0.id == earlyID }?.effectiveDate == earlyDate)
        #expect(review.alternatives.first { $0.id == lateID }?.effectiveDate == lateDate)
        #expect(review.alternatives.first { $0.id == earlyID }?.ending == .through(earlyEnd))
        #expect(review.alternatives.first { $0.id == lateID }?.ending == .through(lateEnd))
        #expect(review.alternatives.allSatisfy { $0.usesOwnSessions })
        for device in [earlier, later] {
            #expect(try device.store.recurringAttendeeEditConflicts() == reviews)
            #expect(try await fixture.pendingInventory(device).isEmpty)
            try fixture.checkRetained(earlyBatch + lateBatch, on: device)
            let held = try await device.store.db.read {
                try PracticeRecurringAttendeeChanges.hasUnsettledChanges(for: [plan], on: earlyDate, zone: .gmt, in: $0)
            }
            #expect(held)
        }

        let chooser = keepLater ? earlier : later
        let receiver = keepLater ? later : earlier
        let selected = keepLater ? lateID : earlyID
        let open = try await fixture.restore(from: chooser.store)
        #expect(try open.first.store.recurringAttendeeEditConflicts() == reviews)
        #expect(try open.second.store.recurringAttendeeEditConflicts() == reviews)

        let choice = try chooser.store.resolveRecurringAttendeeEdit(review, choosing: selected)
        let queued = try await fixture.pending(chooser)
        let decision = try command(#require(queued.first))
        #expect(queued.map(\.operation.id) == [choice])
        #expect(Set([decision.previous, decision.mergedWith].compactMap { $0 }) == [earlyID, lateID])
        #expect(decision.selected == selected && decision.fromDate == (keepLater ? lateDate : earlyDate))
        #expect(decision.endDate == (keepLater ? lateEnd : earlyEnd) && decision.ownSessions == true)
        let pending = try fixture.restoreLocal(from: chooser.store)
        #expect(try current(plan, in: pending, slot: slot).visits.last?.occurrenceDate == decision.endDate)
        #expect(try await fixture.upload(chooser) == queued)
        try await fixture.fetch([choice, choice], on: receiver)
        for device in [chooser, receiver] {
            let result = try current(plan, in: device.store, slot: slot)
            #expect(result.visits.last?.occurrenceDate == decision.endDate && result.usesOwnSessions(on: lateDate))
            #expect(result.usesOwnSessions(on: earlyDate) == !keepLater)
            #expect(try device.store.recurringAttendeeEditConflicts() == [guest])
            #expect(try await fixture.pendingInventory(device).isEmpty)
            let held = try await device.store.db.read {
                try PracticeRecurringAttendeeChanges.hasUnsettledChanges(for: [plan], on: earlyDate, zone: .gmt, in: $0)
            }
            #expect(!held)
        }

        let recovered = try await fixture.restore(from: pending)
        #expect(try recovered.second.store.recurringAttendeeEditConflicts() == [guest])
        let editID = UUID()
        try edit(plan, on: recovered.second, slot: slot, from: lateDate, ending: .through("2027-01-25"), id: editID)
        let next = try await recovered.upload(recovered.second)
        let further = try command(#require(next.first))
        #expect(next.map(\.operation.id) == [editID] && further.previous == choice)
        try await recovered.fetch([editID], on: recovered.first)
        #expect(try current(plan, in: recovered.first.store, slot: slot).visits.last?.occurrenceDate == "2027-01-25")
        #expect(try recovered.first.store.recurringAttendeeEditConflicts() == [guest])
        let settled = try recovered.first.store.resolveRecurringAttendeeEdit(guest, choosing: longerGuest)
        #expect(try await recovered.upload(recovered.first).map(\.operation.id) == [settled])
        try await recovered.fetch([settled], on: recovered.second)
        for device in [recovered.first, recovered.second] {
            #expect(try device.store.recurringAttendeeEditConflicts().isEmpty)
            #expect(try current(other, in: device.store, slot: slot).visits.count == 6)
        }
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func skipVersusAnOfflineUndoOffersBothOccurrenceChoices(keepSkip: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first, second = fixture.second
        let slot = try await makeSeries(fixture)
        let plan = try await publishPlan(in: fixture, slot: slot, person: .client(fixture.recipientID), ending: .visits(3))
        let visit = try #require(slot.visit(on: slot.firstTime.start))
        let target = PlannedAttendeesTarget.proposal(visit)
        let away = Set([PlannedAttendeeID.client(fixture.clientID)])
        let firstSkip = UUID(), secondSkip = UUID()
        let initial = try first.store.reviewPlannedAttendees(for: target)
        let edit = try #require(try first.store.savePlannedAttendees([], removedRecurring: [plan], review: initial, id: firstSkip))
        _ = try first.store.restorePlannedAttendees(edit.before, ifCurrent: edit.after)
        try second.store.savePlannedAttendees(away, removedRecurring: [plan],
            review: second.store.reviewPlannedAttendees(for: target), id: secondSkip)
        let left = try await fixture.upload(first), right = try await fixture.upload(second)
        let undoEntry = try #require(left.first { $0.operation.id != firstSkip })
        let undoID = undoEntry.operation.id
        let undo = try PracticePlannedAttendeeSync.Revision.decode(undoEntry)
        #expect(Set(left.map(\.operation.id)) == [firstSkip, undoID] && right.map(\.operation.id) == [secondSkip])
        #expect(undo.parents == [firstSkip] && undo.removedRecurring.isEmpty)
        try await fixture.fetch([undoID], on: second)
        #expect(try second.store.plannedAttendeeFieldConflicts(for: visit.id).isEmpty)
        try await fixture.fetch([firstSkip], on: second)
        try await fixture.fetch([secondSkip], on: first)
        let field = try #require(try first.store.plannedAttendeeFieldConflicts(for: visit.id).first)
        #expect(field.id == .removedRecurring(plan) && field.observedHeads == [undoID, secondSkip])
        #expect(field.options.first { $0.id == undoID }?.value == .flag(false))
        #expect(field.options.first { $0.id == secondSkip }?.value == .flag(true))
        for device in [first, second] {
            #expect(try device.store.plannedAttendeeFieldConflicts(for: visit.id) == [field])
            let open = try fixture.restoreLocal(from: device.store)
            #expect(try open.plannedAttendeeFieldConflicts(for: visit.id) == [field])
        }
        let chooser = keepSkip ? first : second
        let receiver = keepSkip ? second : first
        let source = keepSkip ? secondSkip : undoID
        let choice = UUID()
        try chooser.store.resolvePlannedAttendeeField(field, for: visit.id, keeping: source, id: choice)
        let queued = try await fixture.pending(chooser)
        let proof = try PracticePlannedAttendeeSync.Revision.decode(#require(queued.first))
        #expect(queued.map(\.operation.id) == [choice] && proof.parents == [undoID, secondSkip])
        #expect(proof.choice == .init(field: .removedRecurring(plan), source: source))
        let pending = try fixture.restoreLocal(from: chooser.store)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(chooser) == queued)
        try await fixture.fetch([choice, choice], on: receiver)
        for store in [chooser.store, receiver.store, pending] {
            let resolved = try store.reviewPlannedAttendees(for: target)
            #expect(resolved.away == away && resolved.removedRecurring == (keepSkip ? [plan] : []))
            #expect(resolved.recurringDropIns.map(\.id) == (keepSkip ? [] : [plan]))
            #expect(try store.plannedAttendeeFieldConflicts(for: visit.id).isEmpty)
        }
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: pending)
        let followUp = UUID()
        try recovered.second.store.savePlannedAttendees([], review: recovered.second.store.reviewPlannedAttendees(for: target), id: followUp)
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [followUp])
        try await recovered.fetch([followUp], on: recovered.first)
        let final = try recovered.first.store.reviewPlannedAttendees(for: target)
        #expect(final.away.isEmpty && final.removedRecurring == (keepSkip ? [plan] : []))
        try await recovered.checkCaughtUp()
    }

    @Test func occurrenceSkipWaitsForItsRecurringRootAndRemainsEditableAfterRestore() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first, second = fixture.second
        let slot = try await makeSeries(fixture)
        let plan = UUID()
        try first.store.saveScheduledDropIn(first.store.previewScheduledDropIn(slotID: slot.id, person: .client(fixture.recipientID),
            startDate: slot.firstTime.civilDate, ending: .visits(3), id: plan, usesOwnSessions: true))
        let root = try await fixture.upload(first)
        #expect(root.map(\.operation.id) == [plan])
        let visit = try #require(slot.visit(on: slot.firstTime.start))
        let target = PlannedAttendeesTarget.proposal(visit)
        let skipped = UUID()
        try first.store.savePlannedAttendees([], removedRecurring: [plan],
            review: first.store.reviewPlannedAttendees(for: target), id: skipped)
        let local = try fixture.restoreLocal(from: first.store)
        #expect(try local.prepareBackupExport().summary.pending == 1)
        #expect(try local.reviewPlannedAttendees(for: target).removedRecurring == [plan])
        let saved = try await fixture.upload(first)
        #expect(saved.map(\.operation.id) == [skipped])
        let wire = try PracticePlannedAttendeeSync.Revision.decode(#require(saved.first))
        #expect(wire.removedRecurring == [plan] && wire.visitID == visit.id)
        try await fixture.fetch([skipped, skipped], on: second)
        try fixture.checkRetained(saved, on: second)
        let held = try await second.store.db.read {
            try UUID.fetchOne($0, sql: "SELECT id FROM planned_attendees_revision WHERE id = ?", arguments: [skipped])
        }
        #expect(held == nil)
        #expect(throws: PracticeBackupError.attendeeChangesHeld) { try second.store.prepareBackupExport() }

        try await fixture.fetch([plan], on: second)
        let backup = try fixture.restoreLocal(from: second.store)
        #expect(try backup.reviewPlannedAttendees(for: target).removedRecurring == [plan])
        #expect(try backup.reviewPlannedAttendees(for: target).recurringDropIns.isEmpty)
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: backup)
        let next = UUID()
        try recovered.second.store.savePlannedAttendees([], removedRecurring: [],
            review: recovered.second.store.reviewPlannedAttendees(for: target), id: next)
        let further = try await recovered.upload(recovered.second)
        let restoration = try PracticePlannedAttendeeSync.Revision.decode(#require(further.first))
        #expect(further.map(\.operation.id) == [next] && restoration.parents == [skipped] && restoration.removedRecurring.isEmpty)
        try await recovered.fetch([next], on: recovered.first)
        let final = try recovered.first.store.reviewPlannedAttendees(for: target)
        #expect(final.recurringDropIns.map(\.id) == [plan] && final.recurringDropIns.first?.usesOwnSessions == true)
        try await recovered.checkCaughtUp()
    }

    private func makeSeries(_ fixture: DevelopmentProfileCloudFixture) async throws -> StandingSlot {
        let time = try AppointmentTime(civilDate: "2026-12-07", minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot = try fixture.first.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let roots = try await fixture.upload(fixture.first)
        try await fixture.fetch(roots.map(\.operation.id), on: fixture.second)
        return slot
    }

    private func publishPlan(in fixture: DevelopmentProfileCloudFixture, slot: StandingSlot, person: DropInPerson,
                             ending: ScheduledDropIn.Ending, own: Bool = false) async throws -> UUID {
        let id = UUID()
        let draft = try fixture.first.store.previewScheduledDropIn(slotID: slot.id, person: person, startDate: slot.firstTime.civilDate,
                                                                  ending: ending, id: id, usesOwnSessions: own)
        try fixture.first.store.saveScheduledDropIn(draft)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [id])
        try await fixture.fetch([id], on: fixture.second)
        return id
    }

    private func edit(_ id: UUID, on peer: DevelopmentProfileCloudFixture.Peer, slot: StandingSlot, from date: String,
                      ending: ScheduledDropIn.Ending, id revision: UUID, own: Bool? = nil) throws {
        let prior = try current(id, in: peer.store, slot: slot)
        let draft = try peer.store.previewScheduledDropInEdit(prior, from: date, ending: ending, id: revision, usesOwnSessions: own)
        try peer.store.saveScheduledDropIn(draft)
    }

    private func current(_ id: UUID, in store: PracticeStore, slot: StandingSlot) throws -> ScheduledDropInPlan {
        try #require(try store.scheduledDropInPlans(for: slot.id).first { $0.id == id })
    }

    private func command(_ receipt: PracticeSyncStoredOperation) throws -> PracticeRecurringAttendeeChanges.Change {
        try PracticeRecurringAttendeeChanges.Change.decode(receipt, kind: .revision, zone: .gmt)
    }

    private static func date(_ civilDate: String) throws -> Date {
        try AppointmentTime(civilDate: civilDate, minuteOfDay: 540, zone: .gmt, duration: 60).start
    }
}
