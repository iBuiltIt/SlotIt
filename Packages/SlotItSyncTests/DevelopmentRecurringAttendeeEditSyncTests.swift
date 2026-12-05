import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentRecurringAttendeeEditSyncTests {
    enum LateRecurringChange: CaseIterable {
        case thirdEdit, honorUndo, keepReviewedEdit
    }

    @Test(arguments: LateRecurringChange.allCases)
    func eitherDeviceCanKeepTheOtherRecurringLengthAndPreserveThePayer(lateChange: LateRecurringChange) async throws {
        let chooseOnSecond = lateChange != .thirdEdit
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first
        let second = fixture.second
        let date = "2026-12-07"
        let time = try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot = try first.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let standing = try await fixture.upload(first)
        try await fixture.fetch(standing.map(\.operation.id), on: second)
        let planID = UUID()
        let root = try first.store.previewScheduledDropIn(slotID: slot.id, person: .client(fixture.recipientID), startDate: date,
                                                         ending: .visits(3), id: planID)
        try first.store.saveScheduledDropIn(root)
        #expect(try await fixture.upload(first).map(\.operation.id) == [planID])
        try await fixture.fetch([planID], on: second)
        let offline = try await fixture.anotherPeer()

        let left = UUID()
        let right = UUID()
        for (peer, id, count, own) in [(first, left, 4, false), (second, right, 5, true)] {
            let plan = try current(plan: planID, series: slot.id, in: peer.store)
            let draft = try peer.store.previewScheduledDropInEdit(plan, from: date, ending: .visits(count), id: id, usesOwnSessions: own)
            try peer.store.saveScheduledDropIn(draft)
            let sent = try await fixture.upload(peer)
            #expect(sent.map(\.operation.id) == [id])
            let exact = try PracticeRecurringAttendeeChanges.Change.decode(#require(sent.first), kind: .revision, zone: .gmt)
            #expect(exact == .init(schedule: planID, previous: nil, fromDate: date, visitCount: count, ownSessions: own))
        }
        try await fixture.fetch([left], on: second)
        try await fixture.fetch([right], on: first)
        let open = try #require(first.store.recurringAttendeeEditConflicts().first)
        #expect(try first.store.recurringAttendeeEditConflicts() == [open])
        #expect(try second.store.recurringAttendeeEditConflicts() == [open])
        #expect(Set(open.alternatives.map(\.id)) == [left, right])
        #expect(open.alternatives.allSatisfy { $0.usesOwnSessions })
        for peer in [first, second] { #expect(try await fixture.pendingInventory(peer).isEmpty) }

        let chooser = chooseOnSecond ? second : first
        let receiving = chooseOnSecond ? first : second
        let keep = chooseOnSecond ? left : right
        let selectedCount = chooseOnSecond ? 4 : 5
        let restoredOpen = try await fixture.restore(from: chooser.store)
        #expect(try restoredOpen.first.store.recurringAttendeeEditConflicts() == [open])
        #expect(try restoredOpen.second.store.recurringAttendeeEditConflicts() == [open])
        let otherSelection = chooseOnSecond ? right : left
        let restoredLeft = try restoredOpen.first.store.resolveRecurringAttendeeEdit(open, choosing: keep)
        let restoredRight = try restoredOpen.second.store.resolveRecurringAttendeeEdit(open, choosing: chooseOnSecond ? otherSelection : keep)
        #expect(try await restoredOpen.upload(restoredOpen.first).map(\.operation.id) == [restoredLeft])
        #expect(try await restoredOpen.upload(restoredOpen.second).map(\.operation.id) == [restoredRight])
        try await restoredOpen.fetch([restoredLeft], on: restoredOpen.second)
        try await restoredOpen.fetch([restoredRight], on: restoredOpen.first)
        if chooseOnSecond {
            let reopened = try #require(restoredOpen.first.store.recurringAttendeeEditConflicts().first)
            #expect(try restoredOpen.second.store.recurringAttendeeEditConflicts() == [reopened])
            #expect(Set(reopened.alternatives.map(\.id)) == [restoredLeft, restoredRight])
            let settled = try restoredOpen.second.store.resolveRecurringAttendeeEdit(reopened, choosing: restoredLeft)
            #expect(try await restoredOpen.upload(restoredOpen.second).map(\.operation.id) == [settled])
            try await restoredOpen.fetch([settled], on: restoredOpen.first)
        }
        #expect(try restoredOpen.first.store.recurringAttendeeEditConflicts().isEmpty)
        #expect(try restoredOpen.second.store.recurringAttendeeEditConflicts().isEmpty)
        try await restoredOpen.checkCaughtUp()

        let choiceID = UUID()
        #expect(try chooser.store.resolveRecurringAttendeeEdit(open, choosing: keep, id: choiceID) == choiceID)
        #expect(try chooser.store.resolveRecurringAttendeeEdit(open, choosing: keep, id: choiceID) == choiceID)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        let proof = try PracticeRecurringAttendeeChanges.Change.decode(#require(pending.first), kind: .revision, zone: .gmt)
        #expect(Set([proof.previous, proof.mergedWith].compactMap { $0 }) == [left, right])
        #expect(proof.selected == keep && proof.visitCount == selectedCount && proof.ownSessions == true)
        let pendingCopy = try fixture.restoreLocal(from: chooser.store)
        #expect(try current(plan: planID, series: slot.id, in: pendingCopy).visits.count == selectedCount)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([choiceID, choiceID], on: receiving)
        for peer in [first, second] {
            #expect(try peer.store.recurringAttendeeEditConflicts().isEmpty)
            let plan = try current(plan: planID, series: slot.id, in: peer.store)
            #expect(plan.visits.count == selectedCount && plan.usesOwnSessions(on: date))
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: chooser.store)
        let settled = try current(plan: planID, series: slot.id, in: restored.first.store)
        let furtherID = UUID()
        let further = try restored.first.store.previewScheduledDropInEdit(settled, from: date, ending: .visits(2), id: furtherID)
        try restored.first.store.saveScheduledDropIn(further)
        let afterRestore = try await restored.upload(restored.first)
        #expect(afterRestore.map(\.operation.id) == [furtherID])
        let next = try PracticeRecurringAttendeeChanges.Change.decode(#require(afterRestore.first), kind: .revision, zone: .gmt)
        #expect(next.previous == choiceID)
        try await restored.fetch([furtherID], on: restored.second)
        #expect(try current(plan: planID, series: slot.id, in: restored.second.store).visits.count == 2)
        try await restored.checkCaughtUp()

        let offlineEdit: ScheduledDropInPlan?
        if chooseOnSecond {
            try await fixture.fetch([left], on: offline)
            let edited = try current(plan: planID, series: slot.id, in: offline.store)
            #expect(try offline.store.restoreScheduledDropIn(root, ifCurrent: edited) == root)
            offlineEdit = edited
        } else {
            let original = try current(plan: planID, series: slot.id, in: offline.store)
            let third = try offline.store.previewScheduledDropInEdit(original, from: date, ending: .visits(6), id: UUID())
            try offline.store.saveScheduledDropIn(third)
            offlineEdit = nil
        }
        let late = try await fixture.upload(offline)
        #expect(late.count == 1)
        for peer in [first, second] {
            try await fixture.fetch(late.map(\.operation.id), on: peer)
            try fixture.checkRetained(late, on: peer)
            #expect(try current(plan: planID, series: slot.id, in: peer.store).visits.count == selectedCount)
        }
        let held = try await fixture.restore(from: chooser.store)
        let heldBinding = held.binding
        for destination in [held.first, held.second] {
            let staged = try await destination.store.db.read { db in
                try PracticeBookingSyncEngineState.stagedReceipts(for: heldBinding, in: db)
                    .map { try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: $0).operation }
            }
            #expect(staged == late.map(\.operation))
        }
        let independent = try held.edit(held.first, updating: { $0.notes = "Independent edit while the recurring decision waits." })
        #expect(try await held.upload(held.first).map(\.operation.id) == [independent])
        try await held.fetch([independent], on: held.second)
        #expect(try held.second.store.clientProfile(id: held.clientID).revisionID == independent)
        if !chooseOnSecond {
            let third = try #require(late.first?.operation.id)
            let latest = try #require(held.first.store.recurringAttendeeEditConflicts().first)
            #expect(try held.second.store.recurringAttendeeEditConflicts() == [latest])
            #expect(Set(latest.alternatives.map(\.id)) == [choiceID, third])
            let decision = try held.second.store.resolveRecurringAttendeeEdit(latest, choosing: third)
            let submitted = try await held.upload(held.second)
            #expect(submitted.map(\.operation.id) == [decision])
            try await held.fetch([decision], on: held.first)
            for destination in [held.first, held.second] {
                let plans = try current(plan: planID, series: slot.id, in: destination.store)
                #expect(plans.visits.count == 6 && plans.usesOwnSessions(on: date))
                #expect(try destination.store.recurringAttendeeEditConflicts().isEmpty)
            }
            try await held.checkCaughtUp()

            // A device still showing its own third edit can see the unsettled
            // choice even when the prior decision arrives before its inputs.
            try await fixture.fetch([choiceID], on: offline)
            #expect(try offline.store.recurringAttendeeEditConflicts().isEmpty)
            try await fixture.fetch([right, left], on: offline)
            let offlineReview = try #require(offline.store.recurringAttendeeEditConflicts().first)
            #expect(offlineReview == latest)
            let offlineRestore = try await fixture.restore(from: offline.store)
            #expect(try offlineRestore.second.store.recurringAttendeeEditConflicts() == [offlineReview])
            let settledOffline = try offline.store.resolveRecurringAttendeeEdit(offlineReview, choosing: choiceID)
            let submittedOffline = try await fixture.upload(offline)
            #expect(submittedOffline.map(\.operation.id) == [settledOffline])
            for peer in [first, second] {
                try await fixture.fetch([settledOffline], on: peer)
                let active = try current(plan: planID, series: slot.id, in: peer.store)
                #expect(active.visits.count == 5 && active.usesOwnSessions(on: date))
                #expect(try peer.store.recurringAttendeeEditConflicts().isEmpty)
            }
            #expect(try await fixture.pendingInventory(offline).isEmpty)
            try await fixture.checkCaughtUp()
        } else {
            let undoID = try #require(late.first?.operation.id)
            let review = try #require(held.first.store.recurringAttendeeEditConflicts().first)
            #expect(try held.second.store.recurringAttendeeEditConflicts() == [review])
            #expect(Set(review.alternatives.map(\.id)) == [choiceID, undoID])
            let honor = lateChange == .honorUndo
            let deciding = honor ? held.first : held.second
            let receiving = honor ? held.second : held.first
            let choice = try deciding.store.resolveRecurringAttendeeEdit(review, choosing: honor ? undoID : choiceID)
            let rivalChoice = try receiving.store.resolveRecurringAttendeeEdit(review, choosing: choiceID)
            let expectedCount = honor ? 5 : 4
            let localCopy = try held.restoreLocal(from: deciding.store)
            let restoredPending = try current(plan: planID, series: slot.id, in: localCopy)
            #expect(restoredPending.visits.count == expectedCount && restoredPending.usesOwnSessions(on: date))
            let submitted = try await held.upload(deciding)
            #expect(submitted.map(\.operation.id) == [choice])
            let simultaneous = try await held.upload(receiving)
            #expect(simultaneous.map(\.operation.id) == [rivalChoice])
            let proof = try PracticeRecurringAttendeeChanges.Change.decode(#require(submitted.first), kind: .revision, zone: .gmt)
            #expect(proof.previous == choiceID && proof.observedUndo == undoID && proof.honorsUndo == honor)
            try await held.fetch([choice], on: receiving)
            try await held.fetch([rivalChoice], on: deciding)
            if honor {
                let reopened = try #require(receiving.store.recurringAttendeeEditConflicts().first)
                #expect(try deciding.store.recurringAttendeeEditConflicts() == [reopened])
                #expect(Set(reopened.alternatives.map(\.id)) == [choice, rivalChoice])
                let resolution = try receiving.store.resolveRecurringAttendeeEdit(reopened, choosing: choice)
                #expect(try await held.upload(receiving).map(\.operation.id) == [resolution])
                try await held.fetch([resolution], on: deciding)
            }
            let decided = try current(plan: planID, series: slot.id, in: receiving.store)
            #expect(decided.visits.count == expectedCount && decided.usesOwnSessions(on: date))
            #expect(try current(plan: planID, series: slot.id, in: deciding.store) == decided)
            #expect(try receiving.store.recurringAttendeeEditConflicts().isEmpty)
            try await held.checkCaughtUp()

            if honor, let offlineEdit {
                let originalReview = try #require(try first.store.recurringAttendeeEditConflicts().first)
                let appliedUndo = try first.store.resolveRecurringAttendeeEdit(originalReview, choosing: undoID)
                #expect(try await fixture.upload(first).map(\.operation.id) == [appliedUndo])
                try await fixture.fetch([appliedUndo], on: second)
                #expect(try offline.store.restoreScheduledDropIn(offlineEdit, ifCurrent: root) == offlineEdit)
                let redelivery = try await fixture.upload(offline)
                let redo = try #require(redelivery.first)
                #expect(redelivery.count == 1)
                let redoProof = try PracticeRecurringAttendeeChanges.Change.decode(redo, kind: .history, zone: .gmt)
                #expect(redoProof.previous == undoID && redoProof.visible == true)
                try await fixture.fetch([redo.operation.id], on: first)
                try await fixture.fetch([redo.operation.id], on: second)
                let redoReview = try #require(try second.store.recurringAttendeeEditConflicts().first)
                #expect(try first.store.recurringAttendeeEditConflicts() == [redoReview])
                #expect(Set(redoReview.alternatives.map(\.id)) == [appliedUndo, redo.operation.id])
                #expect(redoReview.alternatives.allSatisfy { $0.isRedo })
                let redoChoice = try second.store.resolveRecurringAttendeeEdit(redoReview, choosing: redo.operation.id)
                let redoCopy = try fixture.restoreLocal(from: second.store)
                let afterRedo = try current(plan: planID, series: slot.id, in: redoCopy)
                #expect(afterRedo.visits.count == 4 && afterRedo.usesOwnSessions(on: date))
                #expect(try await fixture.upload(second).map(\.operation.id) == [redoChoice])
                try await fixture.fetch([redoChoice], on: first)
                #expect(try current(plan: planID, series: slot.id, in: first.store) == afterRedo)
                try await fixture.checkCaughtUp()
            }
        }
    }

    @Test(arguments: [false, true])
    func aRecurringLengthAndPayerMergeAtTheSameCutoff(payerOnSecond: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let lengthPeer = payerOnSecond ? fixture.first : fixture.second
        let payerPeer = payerOnSecond ? fixture.second : fixture.first
        let date = "2026-12-07"
        let time = try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot = try lengthPeer.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let roots = try await fixture.upload(lengthPeer)
        try await fixture.fetch(roots.map(\.operation.id), on: payerPeer)
        let planID = UUID()
        let plan = try lengthPeer.store.previewScheduledDropIn(slotID: slot.id, person: .client(fixture.recipientID),
            startDate: date, ending: .visits(3), id: planID)
        try lengthPeer.store.saveScheduledDropIn(plan)
        #expect(try await fixture.upload(lengthPeer).map(\.operation.id) == [planID])
        try await fixture.fetch([planID], on: payerPeer)

        let lengthID = UUID()
        let payerID = UUID()
        let length = try lengthPeer.store.previewScheduledDropInEdit(plan, from: date, ending: .visits(5), id: lengthID)
        let otherPlan = try current(plan: planID, series: slot.id, in: payerPeer.store)
        let payer = try payerPeer.store.previewScheduledDropInEdit(otherPlan, from: date, ending: .visits(3), id: payerID,
                                                                  usesOwnSessions: true)
        try lengthPeer.store.saveScheduledDropIn(length)
        try payerPeer.store.saveScheduledDropIn(payer)
        let lengthBatch = try await fixture.upload(lengthPeer)
        let payerBatch = try await fixture.upload(payerPeer)
        #expect(lengthBatch.map(\.operation.id) == [lengthID])
        #expect(payerBatch.map(\.operation.id) == [payerID])
        let authoredLength = try #require(lengthBatch.first)
        let authoredPayer = try #require(payerBatch.first)
        #expect(try PracticeRecurringAttendeeChanges.Change.decode(authoredLength, kind: .revision, zone: .gmt)
            == .init(schedule: planID, previous: nil, fromDate: date, visitCount: 5, ownSessions: false))
        #expect(try PracticeRecurringAttendeeChanges.Change.decode(authoredPayer, kind: .revision, zone: .gmt)
            == .init(schedule: planID, previous: nil, fromDate: date, visitCount: 3, ownSessions: true))
        try await fixture.fetch([payerID], on: lengthPeer)
        try await fixture.fetch([lengthID], on: payerPeer)
        let merged = try current(plan: planID, series: slot.id, in: lengthPeer.store)
        #expect(try current(plan: planID, series: slot.id, in: payerPeer.store) == merged)
        #expect(merged.visits.count == 5)
        #expect(merged.visits.allSatisfy { merged.usesOwnSessions(on: $0.occurrenceDate) })
        try fixture.checkRetained([authoredLength, authoredPayer], on: lengthPeer)
        try fixture.checkRetained([authoredLength, authoredPayer], on: payerPeer)
        try await fixture.checkCaughtUp()

        let nextID = UUID()
        let next = try lengthPeer.store.previewScheduledDropInEdit(merged, from: date, ending: .visits(4), id: nextID)
        try lengthPeer.store.saveScheduledDropIn(next)
        let pending = try await fixture.pending(lengthPeer)
        #expect(pending.map(\.operation.id) == [nextID])
        let entry = try #require(pending.first)
        let nextChange = try PracticeRecurringAttendeeChanges.Change.decode(entry, kind: .revision, zone: .gmt)
        #expect(nextChange.previous != nil && nextChange.previous != lengthID && nextChange.previous != payerID)
        #expect(nextChange.visitCount == 4 && nextChange.ownSessions == true)
        let pendingCopy = try fixture.restoreLocal(from: lengthPeer.store)
        #expect(try current(plan: planID, series: slot.id, in: pendingCopy).visits.count == 4)
        #expect(try await fixture.upload(lengthPeer) == [entry])
        try await fixture.fetch([nextID], on: payerPeer)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: payerPeer.store)
        let restoredPlan = try current(plan: planID, series: slot.id, in: restored.second.store)
        let furtherID = UUID()
        let further = try restored.second.store.previewScheduledDropInEdit(restoredPlan, from: date, ending: .visits(4),
            id: furtherID, usesOwnSessions: false)
        try restored.second.store.saveScheduledDropIn(further)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [furtherID])
        try await restored.fetch([furtherID], on: restored.first)
        let settled = try current(plan: planID, series: slot.id, in: restored.first.store)
        #expect(settled.visits.count == 4)
        #expect(settled.visits.allSatisfy { !settled.usesOwnSessions(on: $0.occurrenceDate) })
        try await restored.checkCaughtUp()
    }

    enum CutoffAcknowledgement: CaseIterable {
        case together, undoFirst, stopFirst
    }

    @Test(arguments: CutoffAcknowledgement.allCases)
    func undoBeforeTheFirstStopIsSentReleasesBothExactIntents(order: CutoffAcknowledgement) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-07", minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let root = try await fixture.upload(author)
        try await fixture.fetch(root.map(\.operation.id), on: peer)
        let id = UUID()
        let draft = try author.store.previewScheduledDropIn(slotID: slot.id, person: .client(fixture.recipientID),
            startDate: time.civilDate, ending: .visits(3), id: id)
        try author.store.saveScheduledDropIn(draft)
        #expect(try await fixture.upload(author).map(\.operation.id) == [id])
        try await fixture.fetch([id], on: peer)

        let original = try current(plan: id, series: slot.id, in: author.store)
        let ended = try author.store.endScheduledDropIn(original)
        #expect(try author.store.restoreScheduledDropIn(original, ifCurrent: ended) == original)
        let pending = try await fixture.pending(author)
        #expect(pending.count == 2)
        let stop = try #require(pending.first { $0.operation.recordType == PracticeRecurringAttendeeWire.stopType })
        let undo = try #require(pending.first { $0.operation.recordType == PracticeRecurringAttendeeChanges.Kind.history.rawValue })
        let wire = try PracticeRecurringAttendeeChanges.Change.decode(undo, kind: .history, zone: .gmt)
        #expect(wire.observedStop == stop.operation.id)
        let local = try fixture.restoreLocal(from: author.store)
        #expect(try current(plan: id, series: slot.id, in: local) == original)

        #expect(try await fixture.upload(author, acknowledge: order == .together) == pending)
        if order != .together {
            let (first, second) = order == .undoFirst ? (undo, stop) : (stop, undo)
            try await author.adapter.acknowledgeOperations([first], for: fixture.binding)
            #expect(try await fixture.pending(author) == [second])
            try await author.adapter.acknowledgeOperations([second], for: fixture.binding)
        }
        try await fixture.fetch([undo.operation.id], on: peer)
        #expect(try current(plan: id, series: slot.id, in: peer.store) == original)
        try await fixture.fetch([stop.operation.id], on: peer)
        #expect(try current(plan: id, series: slot.id, in: peer.store) == original)
        try fixture.checkRetained([stop, undo], on: peer)
        try await fixture.checkCaughtUp()
    }

    @Test func equivalentSeriesEditsKeepBothAuthoredIDsAndAllowAFurtherEdit() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first
        let second = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-07", minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot = try first.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let root = try await fixture.upload(first)
        try await fixture.fetch(root.map(\.operation.id), on: second)
        let id = UUID()
        let draft = try first.store.previewScheduledDropIn(slotID: slot.id, person: .client(fixture.recipientID),
            startDate: time.civilDate, ending: .visits(3), id: id)
        try first.store.saveScheduledDropIn(draft)
        #expect(try await fixture.upload(first).map(\.operation.id) == [id])
        try await fixture.fetch([id], on: second)

        let left = UUID()
        let right = UUID()
        let from = "2026-12-14"
        for (peer, operationID) in [(first, left), (second, right)] {
            let original = try current(plan: id, series: slot.id, in: peer.store)
            let edit = try peer.store.previewScheduledDropInEdit(original, from: from, ending: .visits(4),
                                                                id: operationID, usesOwnSessions: true)
            try peer.store.saveScheduledDropIn(edit)
            #expect(try await fixture.upload(peer).map(\.operation.id) == [operationID])
        }
        try await fixture.fetch([right], on: first)
        try await fixture.fetch([left], on: second)
        for peer in [first, second] {
            let plan = try current(plan: id, series: slot.id, in: peer.store)
            #expect(plan.visits.count == 5)
            #expect(plan.usesOwnSessions(on: from))
        }
        try await fixture.checkCaughtUp()

        let newID = UUID()
        let reviewed = try current(plan: id, series: slot.id, in: first.store)
        let next = try first.store.previewScheduledDropInEdit(reviewed, from: from, ending: .visits(2), id: newID,
                                                              usesOwnSessions: false)
        try first.store.saveScheduledDropIn(next)
        let pending = try await fixture.pending(first)
        #expect(pending.map(\.operation.id) == [newID])
        let wire = try PracticeRecurringAttendeeChanges.Change.decode(#require(pending.first), kind: .revision, zone: .gmt)
        #expect(wire.previous == right)
        #expect(try await fixture.upload(first) == pending)
        try await fixture.fetch([newID], on: second)
        #expect(try current(plan: id, series: slot.id, in: second.store).visits.count == 3)
        #expect(try !current(plan: id, series: slot.id, in: second.store).usesOwnSessions(on: from))
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: second.store)
        let updated = try current(plan: id, series: slot.id, in: restored.second.store)
        let afterRestore = UUID()
        let further = try restored.second.store.previewScheduledDropInEdit(updated, from: from, ending: .visits(2),
                                                                          id: afterRestore, usesOwnSessions: true)
        try restored.second.store.saveScheduledDropIn(further)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [afterRestore])
        try await restored.fetch([afterRestore], on: restored.first)
        #expect(try current(plan: id, series: slot.id, in: restored.first.store).usesOwnSessions(on: from))
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func endingAndRestoringAnOrdinaryRecurringDropInKeepsTheExactHistory(restoreRedo: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-07", minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let root = try await fixture.upload(author)
        try await fixture.fetch(root.map(\.operation.id), on: peer)
        let planID = UUID()
        let draft = try author.store.previewScheduledDropIn(slotID: slot.id, person: .client(fixture.recipientID),
            startDate: time.civilDate, ending: .visits(3), id: planID)
        try author.store.saveScheduledDropIn(draft)
        #expect(try await fixture.upload(author).map(\.operation.id) == [planID])
        try await fixture.fetch([planID], on: peer)
        let original = try current(plan: planID, series: slot.id, in: author.store)

        let ended = try author.store.endScheduledDropIn(original)
        let stopDate = try #require(ended.schedule.stoppedBefore)
        let stop = PracticeRecurringAttendeeWire.Stop(planID: planID, effectiveDate: stopDate)
        let pendingStop = try await fixture.pending(author)
        #expect(pendingStop.map(\.operation.id) == [stop.id])
        let stopEnvelope = try #require(pendingStop.first)
        #expect(stopEnvelope.operation.recordType == PracticeRecurringAttendeeWire.stopType)
        let pendingCopy = try fixture.restoreLocal(from: author.store)
        #expect(try current(plan: planID, series: slot.id, in: pendingCopy) == ended)
        #expect(try await fixture.upload(author) == pendingStop)
        try await fixture.fetch([stop.id], on: peer)
        #expect(try current(plan: planID, series: slot.id, in: peer.store) == ended)

        let reinstated = try peer.store.restoreScheduledDropIn(original, ifCurrent: ended)
        #expect(reinstated == original)
        let undo = try await fixture.pending(peer)
        #expect(undo.count == 1)
        let undoEnvelope = try #require(undo.first)
        let undoProof = try PracticeRecurringAttendeeChanges.Change.decode(undoEnvelope, kind: .history, zone: .gmt)
        #expect(undoProof.schedule == planID)
        #expect(undoProof.subject == "stop")
        #expect(undoProof.endDate == nil)
        #expect(undoProof.previous == nil)
        if restoreRedo {
            #expect(try await fixture.upload(peer) == undo)
            try await fixture.fetch([undoEnvelope.operation.id], on: author)
            #expect(try current(plan: planID, series: slot.id, in: author.store) == original)
            #expect(try peer.store.restoreScheduledDropIn(ended, ifCurrent: reinstated) == ended)
        }
        let final = restoreRedo ? ended : original
        let pending = try await fixture.pending(peer)
        #expect(pending.count == 1)
        let envelope = try #require(pending.first)
        let proof = try PracticeRecurringAttendeeChanges.Change.decode(envelope, kind: .history, zone: .gmt)
        #expect(proof.endDate == (restoreRedo ? stopDate : nil))
        #expect(proof.previous == (restoreRedo ? undoEnvelope.operation.id : nil))
        let restoredPending = try fixture.restoreLocal(from: peer.store)
        #expect(try current(plan: planID, series: slot.id, in: restoredPending) == final)
        #expect(try await fixture.upload(peer) == pending)
        try await fixture.fetch([envelope.operation.id], on: author)
        #expect(try current(plan: planID, series: slot.id, in: author.store) == final)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: peer.store)
        #expect(try restored.second.store.restoreScheduledDropIn(restoreRedo ? original : ended, ifCurrent: final) == (restoreRedo ? original : ended))
        let further = try await restored.upload(restored.second)
        #expect(further.count == 1)
        let furtherEnvelope = try #require(further.first)
        let last = try PracticeRecurringAttendeeChanges.Change.decode(furtherEnvelope, kind: .history, zone: .gmt)
        #expect(last.previous == envelope.operation.id)
        try await restored.fetch([furtherEnvelope.operation.id], on: restored.first)
        #expect(try current(plan: planID, series: slot.id, in: restored.first.store) == (restoreRedo ? original : ended))
        try await restored.checkCaughtUp()
    }

    @Test func anOccurrenceSkipAndAnIndependentSeriesEditBothSurvive() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-07", minuteOfDay: 540, zone: .gmt, duration: 60)
        let next = try AppointmentTime(civilDate: "2026-12-14", minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let roots = try await fixture.upload(author)
        try await fixture.fetch(roots.map(\.operation.id), on: peer)
        let planID = UUID()
        let plan = try author.store.previewScheduledDropIn(slotID: slot.id, person: .client(fixture.recipientID),
            startDate: time.civilDate, ending: .visits(3), id: planID)
        try author.store.saveScheduledDropIn(plan)
        #expect(try await fixture.upload(author).map(\.operation.id) == [planID])
        try await fixture.fetch([planID], on: peer)

        let occurrence = try #require(slot.visit(on: time.start))
        let later = try #require(slot.visit(on: next.start))
        let review = try author.store.reviewPlannedAttendees(for: .proposal(occurrence))
        let skipID = UUID()
        try author.store.savePlannedAttendees([], removedRecurring: [planID], review: review, id: skipID)
        let pending = try await fixture.pending(author)
        #expect(pending.map(\.operation.id) == [skipID])
        let skip = try #require(pending.first)
        let evidence = try PracticePlannedAttendeeSync.Revision.decode(skip)
        #expect(evidence.visitID == occurrence.id)
        #expect(evidence.removedRecurring == [planID])
        let localCopy = try fixture.restoreLocal(from: author.store)
        #expect(try localCopy.plannedDropIns()[occurrence.id] == nil)

        let peerPlan = try current(plan: planID, series: slot.id, in: peer.store)
        let payerID = UUID()
        let payer = try peer.store.previewScheduledDropInEdit(peerPlan, from: time.civilDate, ending: .visits(3),
                                                              id: payerID, usesOwnSessions: true)
        try peer.store.saveScheduledDropIn(payer)
        #expect(try await fixture.upload(peer).map(\.operation.id) == [payerID])
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([payerID], on: author)
        try await fixture.fetch([skipID], on: peer)
        for destination in [author, peer] {
            #expect(try destination.store.plannedDropIns()[occurrence.id] == nil)
            #expect(try destination.store.plannedDropIns()[later.id]?.count == 1)
            #expect(try current(plan: planID, series: slot.id, in: destination.store).usesOwnSessions(on: next.civilDate))
            #expect(try destination.store.dayAttendeePlans().conflicts.isEmpty)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: author.store)
        let restoredReview = try restored.second.store.reviewPlannedAttendees(for: .proposal(occurrence))
        let restoreID = UUID()
        try restored.second.store.savePlannedAttendees([], removedRecurring: [], review: restoredReview, id: restoreID)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [restoreID])
        try await restored.fetch([restoreID], on: restored.first)
        #expect(try restored.first.store.plannedDropIns()[occurrence.id]?.count == 1)
        #expect(try current(plan: planID, series: slot.id, in: restored.first.store).usesOwnSessions(on: time.civilDate))
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func recurringPayerAndLengthEditsUndoAndRedoAcrossRestore(restoreRedo: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = fixture.first
        let peer = fixture.second
        let time = try AppointmentTime(civilDate: "2026-12-07", minuteOfDay: 540, zone: .gmt, duration: 60)
        let slot = try author.store.addStandingSlot(clientID: fixture.clientID, startingAt: time)
        let roots = try await fixture.upload(author)
        try await fixture.fetch(roots.map(\.operation.id), on: peer)

        let id = UUID()
        let plan = try author.store.previewScheduledDropIn(slotID: slot.id, person: .client(fixture.recipientID),
            startDate: time.civilDate, ending: .visits(3), id: id)
        try author.store.saveScheduledDropIn(plan)
        #expect(try await fixture.upload(author).map(\.operation.id) == [id])
        try await fixture.fetch([id], on: peer)
        let before = try current(plan: id, series: slot.id, in: author.store)
        #expect(try current(plan: id, series: slot.id, in: peer.store) == before)

        let from = "2026-12-14"
        let editID = UUID()
        let edit = try author.store.previewScheduledDropInEdit(before, from: from, ending: .visits(4), id: editID, usesOwnSessions: true)
        try author.store.saveScheduledDropIn(edit)
        let edited = try current(plan: id, series: slot.id, in: author.store)
        #expect(edited.visits.count == 5)
        #expect(!edited.usesOwnSessions(on: time.civilDate))
        #expect(edited.usesOwnSessions(on: from))
        let pendingEdit = try await fixture.pending(author)
        #expect(pendingEdit.map(\.operation.id) == [editID])
        let revision = try #require(pendingEdit.first)
        #expect(revision.operation.recordType == PracticeRecurringAttendeeChanges.Kind.revision.rawValue)
        let payload = try PracticeRecurringAttendeeChanges.Change.decode(revision, kind: .revision, zone: .gmt)
        #expect(payload.schedule == id)
        #expect(payload.fromDate == from)
        #expect(payload.visitCount == 4)
        #expect(payload.ownSessions == true)
        #expect(payload.previous == nil)
        let restoredEdit = try fixture.restoreLocal(from: author.store)
        #expect(try current(plan: id, series: slot.id, in: restoredEdit) == edited)
        #expect(try await fixture.upload(author) == pendingEdit)
        try await fixture.fetch([editID], on: peer)
        #expect(try current(plan: id, series: slot.id, in: peer.store) == edited)

        let undone = try author.store.restoreScheduledDropIn(before, ifCurrent: edited)
        #expect(undone == before)
        let pendingUndo = try await fixture.pending(author)
        #expect(pendingUndo.count == 1)
        let undo = try #require(pendingUndo.first)
        if restoreRedo {
            #expect(try await fixture.upload(author) == pendingUndo)
            try await fixture.fetch([undo.operation.id], on: peer)
            #expect(try current(plan: id, series: slot.id, in: peer.store) == before)
            #expect(try author.store.restoreScheduledDropIn(edited, ifCurrent: undone) == edited)
        }

        let history = try await fixture.pending(author)
        #expect(history.count == 1)
        let operation = try #require(history.first)
        #expect(operation.operation.recordType == PracticeRecurringAttendeeChanges.Kind.history.rawValue)
        let historyPayload = try PracticeRecurringAttendeeChanges.Change.decode(operation, kind: .history, zone: .gmt)
        #expect(historyPayload.schedule == id)
        #expect(historyPayload.subject == editID.uuidString)
        #expect(historyPayload.visible == restoreRedo)
        #expect(historyPayload.previous == (restoreRedo ? undo.operation.id : nil))
        let finalPlan = restoreRedo ? edited : before
        let restoredPending = try fixture.restoreLocal(from: author.store)
        #expect(try current(plan: id, series: slot.id, in: restoredPending) == finalPlan)
        #expect(try await fixture.upload(author) == history)
        try await fixture.fetch([operation.operation.id], on: peer)
        #expect(try current(plan: id, series: slot.id, in: peer.store) == finalPlan)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: author.store)
        let nextID = UUID()
        let next = try restored.second.store.previewScheduledDropInEdit(finalPlan, from: from, ending: .visits(2), id: nextID)
        try restored.second.store.saveScheduledDropIn(next)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [nextID])
        try await restored.fetch([nextID], on: restored.first)
        let final = try current(plan: id, series: slot.id, in: restored.first.store)
        #expect(final.visits.count == 3)
        try await restored.checkCaughtUp()
    }

    private func current(plan id: UUID, series: UUID, in store: PracticeStore) throws -> ScheduledDropInPlan {
        let plans = try store.scheduledDropInPlans(for: series)
        return try #require(plans.first { $0.id == id })
    }
}
