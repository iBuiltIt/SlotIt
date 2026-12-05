import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupDisbandChoiceSyncTests {
    @Test(arguments: [false, true], [false, true])
    func disbandWithNoLinkedEffectsCompetesWithTheOtherDeviceGroupEdit(transferOwner: Bool, keepDisband: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let closing = fixture.first
        let editing = fixture.second
        let group = try closing.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                       defaults: .init(duration: 60, name: "Example group"))
        let pastTime = try Self.time("2026-12-02")
        let visit = try closing.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: pastTime)
        try closing.store.setBookingConfirmation(true, for: visit)
        let setup = try await fixture.upload(closing)
        try await fixture.fetch(setup.map(\.operation.id), on: editing)
        let history = try closing.store.bookingHistory(appointmentID: visit.id)

        let disbandID = UUID()
        try closing.store.disbandGroup(closing.store.previewGroupDisband(groupID: group.id), id: disbandID)
        let edited: ClientGroup
        if transferOwner {
            edited = try editing.store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID,
                                                               to: fixture.recipientID)
        } else {
            edited = try editing.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                defaults: group.defaults, adding: [try #require(fixture.thirdClientID)])
        }
        let renamed = try editing.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: edited.revisionID,
            defaults: .init(duration: 60, name: "Preserved example name"))
        let closedBatch = try await fixture.upload(closing)
        let editedBatch = try await fixture.upload(editing)
        #expect(closedBatch.map(\.operation.id) == [disbandID])
        let closed = try PracticeGroupSync.Revision.decode(#require(closedBatch.first), zone: .gmt)
        #expect(closed.disband?.requiresNoFurtherGroupEffects == true && closed.parents == [group.revisionID])
        #expect(Set(editedBatch.map(\.operation.id)) == [edited.revisionID, renamed.revisionID])
        try await fixture.fetch([renamed.revisionID], on: closing)
        try await fixture.fetch([disbandID, disbandID], on: editing)
        try await fixture.fetch([edited.revisionID], on: closing)
        let chooser = keepDisband ? editing : closing
        let receiver = keepDisband ? closing : editing
        let review = try #require(try chooser.store.reviewGroupMetadata(for: group.id))
        let field = try #require(review.fields.first)
        #expect(review.fields.count == 1 && field.field == .members)
        #expect(field.observedHeads == [disbandID, renamed.revisionID])
        #expect(Set(field.options.map(\.id)) == [disbandID, edited.revisionID])
        #expect(field.options.first { $0.id == disbandID }?.value == .groupDisposition(members: [], ownerID: group.ownerID))
        #expect(field.options.first { $0.id == edited.revisionID }?.value ==
            .groupDisposition(members: edited.members.map(\.id), ownerID: edited.ownerID))
        for peer in [chooser, receiver] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == review)
            #expect(try peer.store.clientGroups().first?.members == group.members)
            #expect(try peer.store.clientGroups().first?.defaults.name == renamed.defaults.name)
            #expect(try peer.store.disbandedClientGroups().isEmpty)
            try checkHistory(peer.store, visit: visit, history: history, fixture: fixture)
            try fixture.checkRetained(closedBatch + editedBatch, on: peer)
            let current = try #require(try peer.store.clientGroups().first)
            #expect(throws: ClientGroupError.groupChanged) {
                try peer.store.book(groupID: group.id, expectedRevisionID: current.revisionID, at: Self.time("2026-12-10"))
            }
        }
        try await fixture.checkCaughtUp()
        let open = try fixture.restoreLocal(from: receiver.store)
        #expect(try open.reviewGroupMetadata(for: group.id) == review)

        let pick = keepDisband ? disbandID : edited.revisionID
        let choiceID = UUID()
        try chooser.store.resolveGroupMetadata(group.id, choosing: pick, in: field, id: choiceID)
        let queued = try await fixture.pending(chooser)
        let choice = try PracticeGroupSync.Revision.decode(#require(queued.first), zone: .gmt)
        #expect(queued.map(\.operation.id) == [choiceID])
        #expect(choice.parents == [disbandID, renamed.revisionID])
        #expect(choice.metadataChoice?.source == pick)
        #expect(choice.metadataChoice?.reviewed == Set([disbandID, edited.revisionID]).sorted(by: GroupMetadataHistory.less))
        #expect(choice.disband == nil && choice.defaults == renamed.defaults)
        let pending = try fixture.restoreLocal(from: chooser.store)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try pending.reviewGroupMetadata(for: group.id) == nil)
        try checkChoice(pending, group: group, edited: edited, renamed: renamed, keepDisband: keepDisband)

        #expect(try await fixture.upload(chooser) == queued)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        for peer in [chooser, receiver] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
            try checkChoice(peer.store, group: group, edited: edited, renamed: renamed, keepDisband: keepDisband)
            try checkHistory(peer.store, visit: visit, history: history, fixture: fixture)
            try fixture.checkRetained(queued, on: peer)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pending)
        try checkChoice(recovered.second.store, group: group, edited: edited, renamed: renamed, keepDisband: keepDisband)
        let laterID: UUID
        if keepDisband {
            laterID = try recovered.edit(recovered.second) { $0.notes = "Example note after the group closed" }
        } else {
            let current = try #require(try recovered.second.store.clientGroups().first)
            let next = try recovered.second.store.book(groupID: group.id, expectedRevisionID: current.revisionID, at: Self.time("2026-12-10"))
            let outgoing = try #require(try await recovered.pending(recovered.second).first)
            let nextOperation = try PracticeBookingSyncWire.booking(outgoing)
            #expect(nextOperation.appointmentID == next.id && nextOperation.group == current.roster)
            laterID = nextOperation.id
        }
        let later = try await recovered.upload(recovered.second)
        #expect(later.map(\.operation.id) == [laterID])
        try await recovered.fetch([laterID], on: recovered.first)
        try checkChoice(recovered.first.store, group: group, edited: edited, renamed: renamed, keepDisband: keepDisband)
        try await recovered.checkCaughtUp()
    }

    @Test func structuralReviewPreservesMembershipInAnotherGroup() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 2)
        let former = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                               defaults: .init(duration: 60))
        let roots = try await fixture.upload(fixture.first)
        try await fixture.fetch(roots.map(\.operation.id), on: fixture.second)
        let disbandID = UUID()
        try fixture.first.store.disbandGroup(fixture.first.store.previewGroupDisband(groupID: former.id), id: disbandID)
        let unrelatedGroup = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, try #require(fixture.thirdClientID)],
                                                                        defaults: .init(duration: 60))
        let transfer = try fixture.second.store.transferGroupOwnership(groupID: former.id, expectedRevisionID: former.revisionID,
                                                                        to: fixture.recipientID)
        let closing = try await fixture.upload(fixture.first)
        let editing = try await fixture.upload(fixture.second)
        #expect(Set(closing.map(\.operation.id)) == [disbandID, unrelatedGroup.revisionID])
        #expect(editing.map(\.operation.id) == [transfer.revisionID])
        try await fixture.fetch([transfer.revisionID], on: fixture.first)
        try await fixture.fetch([unrelatedGroup.revisionID, disbandID], on: fixture.second)

        let field = try #require(try fixture.second.store.reviewGroupMetadata(for: former.id)?.fields.first)
        for peer in [fixture.first, fixture.second] {
            #expect(Set(try peer.store.clientGroups().map(\.id)) == [former.id, unrelatedGroup.id])
            #expect(try peer.store.disbandedClientGroups().isEmpty)
            #expect(try peer.store.reviewGroupMetadata(for: former.id)?.fields == [field])
        }
        try fixture.checkRetained(editing, on: fixture.first)
        try fixture.checkRetained(closing, on: fixture.second)
        try await fixture.checkCaughtUp()
        try fixture.second.store.resolveGroupMetadata(former.id, choosing: disbandID, in: field)
        let choice = try await fixture.upload(fixture.second)
        #expect(choice.count == 1)
        try await fixture.fetch(choice.map(\.operation.id), on: fixture.first)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.clientGroups() == [unrelatedGroup])
            #expect(try peer.store.disbandedClientGroups().map(\.id) == [former.id])
            #expect(try peer.store.reviewGroupMetadata(for: former.id) == nil)
        }
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func linkedDisbandChoiceKeepsTheOriginalCutoffCancellationAndPaidHistory(keepDisband: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let disbander = fixture.first
        let transferer = fixture.second
        let group = try disbander.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                          defaults: .init(duration: 60))
        let paid = try disbander.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                           at: Self.time("2026-12-01"))
        let attendance = try disbander.store.groupAttendanceSession(for: paid)
        let payment = try disbander.store.previewGroupAttendance([fixture.clientID], in: attendance)
        let debit = UUID()
        _ = try disbander.store.saveGroupAttendance(payment, in: attendance, id: debit)
        let series = try disbander.store.bookRepeatingAppointment(groupID: group.id, expectedRevisionID: group.revisionID,
            startingAt: Self.time("2026-12-10"), recurrence: .weekly)
        try disbander.store.setBookingConfirmation(true, for: series.firstVisit)
        let roots = try await fixture.upload(disbander)
        try await fixture.fetch(roots.map(\.operation.id), on: transferer)
        let ledger = try await fixture.upload(disbander)
        try await fixture.fetch(ledger.map(\.operation.id), on: transferer)
        let visit = series.firstVisit
        let original = try #require(try disbander.store.bookingStates().first { $0.id == visit.id })
        #expect(original.phase == .confirmed)
        let disbandID = UUID()
        try disbander.store.disbandGroup(disbander.store.previewGroupDisband(groupID: group.id), id: disbandID)
        let transferred = try transferer.store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID,
                                                                      to: fixture.recipientID)
        let profileEdit = try fixture.edit(transferer) { $0.notes = "Independent note after group transfer" }
        let closing = try await fixture.upload(disbander)
        let editing = try await fixture.upload(transferer)
        let stored = try PracticeGroupSync.Revision.decode(#require(closing.first), zone: .gmt)
        let effects = try #require(stored.disband)
        #expect(closing.map(\.operation.id) == [disbandID])
        #expect(Set(editing.map(\.operation.id)) == [transferred.revisionID, profileEdit])
        let end = try #require(effects.ends.first)
        let cutoffID = end.id
        let cancel = try PracticeBookingSyncWire.booking(#require(effects.bookingReceipts.first))
        #expect(effects.ends.count == 1 && end.standingID == series.slot.id && end.effectiveDate == "2026-12-10")
        #expect(effects.bookingReceipts.count == 1 && cancel.kind == .cancel && cancel.appointmentID == visit.id)
        #expect(cancel.predecessors == original.headIDs && Set(effects.cancellations[0].confirmations) == original.confirmationIDs)
        try await fixture.fetch([transferred.revisionID, profileEdit], on: disbander)
        try await fixture.fetch([disbandID], on: transferer)

        func check(_ store: PracticeStore, closed: Bool) async throws {
            let future = try #require(try store.bookingStates().first { $0.id == visit.id })
            #expect(future.phase == (closed ? .cancelled : .confirmed))
            #expect(future.headIDs == (closed ? [cancel.id] : original.headIDs))
            #expect(try store.bookingHistory(appointmentID: visit.id).contains(cancel))
            #expect(try store.standingSlots().first { $0.id == end.standingID }?.endsBefore == (closed ? end.effectiveDate : nil))
            let exactCutoff = try await store.db.read { db in
                try String.fetchOne(db, sql: "SELECT effective_date FROM standing_slot_end WHERE id = ?", arguments: [cutoffID])
            }
            #expect(exactCutoff == end.effectiveDate)
            let saved = try store.groupAttendanceReviews()[paid.id]
            #expect(saved?.headIDs == [debit] && saved?.decision == payment.operation.decision)
            #expect(saved?.decision?.payerID == fixture.clientID && saved?.decision?.purchaseID == fixture.purchaseID)
            #expect(try store.ledgerHistory().filter { $0.id == debit }.count == 1)
            #expect(try store.soloPackages(clientID: fixture.clientID).balances[DevelopmentProfileCloudFixture.package] == 1)
            #expect(try store.clientProfile(id: fixture.clientID).details.notes == "Independent note after group transfer")
        }
        let chooser = keepDisband ? transferer : disbander
        let receiver = keepDisband ? disbander : transferer
        let review = try #require(try chooser.store.reviewGroupMetadata(for: group.id))
        let field = try #require(review.fields.first)
        #expect(field.observedHeads == [disbandID, transferred.revisionID])
        #expect(field.options.first { $0.id == disbandID }?.value ==
            .groupDisposition(members: [], ownerID: group.ownerID, cutoffs: 1, cancellations: 1))
        for peer in [chooser, receiver] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == review)
            try await check(peer.store, closed: false)
            try fixture.checkRetained(closing + editing, on: peer)
        }
        let open = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
        #expect(try open.reviewGroupMetadata(for: group.id) == review)
        try await check(open, closed: false)

        let selected = keepDisband ? disbandID : transferred.revisionID
        try chooser.store.resolveGroupMetadata(group.id, choosing: selected, in: field)
        let queued = try await fixture.pending(chooser)
        let choice = try #require(queued.first)
        let decided = try PracticeGroupSync.Revision.decode(choice, zone: .gmt)
        #expect(queued.count == 1 && decided.parents == field.observedHeads && decided.metadataChoice?.source == selected)
        let pending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        try await check(pending, closed: keepDisband)
        #expect(try await fixture.upload(chooser) == queued)
        try await fixture.fetch([choice.operation.id, choice.operation.id], on: receiver)
        for peer in [chooser, receiver] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try peer.store.clientGroups().first?.ownerID == (keepDisband ? nil : fixture.recipientID))
            try await check(peer.store, closed: keepDisband)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pending, expectedRemainingSessions: 1)
        let later = try recovered.second.store.book(clientID: fixture.clientID, at: Self.time("2026-12-11"))
        let newSave = try await recovered.upload(recovered.second)
        let laterOperation = try PracticeBookingSyncWire.booking(#require(newSave.first))
        #expect(newSave.count == 1 && laterOperation.appointmentID == later.id)
        try await recovered.fetch([laterOperation.id], on: recovered.first)
        #expect(try recovered.first.store.appointments().contains(later))
        try await check(recovered.first.store, closed: keepDisband)
        try await recovered.checkCaughtUp()
    }

    @Test func aNewerMoveRequiresReviewBeforeKeepingTheDisband() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                               defaults: .init(duration: 60))
        let oldTime = try Self.time("2026-12-10")
        let newTime = try Self.time("2026-12-11")
        let visit = try fixture.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: oldTime)
        let setup = try await fixture.upload(fixture.first)
        try await fixture.fetch(setup.map(\.operation.id), on: fixture.second)

        let disbandID = UUID()
        try fixture.first.store.disbandGroup(fixture.first.store.previewGroupDisband(groupID: group.id), id: disbandID)
        let transfer = try fixture.second.store.transferGroupOwnership(groupID: group.id, expectedRevisionID: group.revisionID,
                                                                        to: fixture.recipientID)
        let moved = try fixture.second.store.previewBookingMove(appointmentID: visit.id, to: newTime)
        _ = try fixture.second.store.saveBookingMove(moved)
        let closure = try await fixture.upload(fixture.first)
        let editorChanges = try await fixture.upload(fixture.second)
        let move = try PracticeBookingSyncWire.booking(#require(editorChanges.first {
            PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType)
        }))
        #expect(closure.map(\.operation.id) == [disbandID])
        #expect(Set(editorChanges.map(\.operation.id)) == [transfer.revisionID, move.id])
        try await fixture.fetch(editorChanges.map(\.operation.id), on: fixture.first)
        try await fixture.fetch([disbandID], on: fixture.second)
        let field = try #require(try fixture.second.store.reviewGroupMetadata(for: group.id)?.fields.first)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.appointments().first?.time == newTime)
            #expect(try peer.store.bookingStates().first?.headIDs == [move.id])
            #expect(throws: ClientGroupError.groupDisbandNeedsReview) {
                try peer.store.resolveGroupMetadata(group.id, choosing: disbandID, in: field)
            }
        }
        try await fixture.checkCaughtUp()
        try fixture.first.store.resolveGroupMetadata(group.id, choosing: transfer.revisionID, in: field)
        let choice = try await fixture.upload(fixture.first)
        #expect(choice.count == 1)
        try await fixture.fetch(choice.map(\.operation.id), on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try peer.store.appointments().first?.time == newTime)
            #expect(try peer.store.clientGroups().first?.ownerID == fixture.recipientID)
        }
        try await fixture.checkCaughtUp()
    }

    @Test func competingAllocationReopensDisbandForACoveredReceipt() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let first = fixture.first, second = fixture.second
        let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                      defaults: .init(duration: 60))
        let groupRoot = try await fixture.upload(first)
        try await fixture.fetch(groupRoot.map(\.operation.id), on: second)

        let account = PackagePurchaseAccount.group(group.id)
        let package = GroupPackage(duration: 60, people: 2)
        let receipt = UUID()
        let offer = try first.store.packagePurchaseOffer(for: account)
        let quote = try #require(offer.quote(package, sessions: 2, date: "2026-12-01"))
        _ = try first.store.recordPackagePurchase(quote, for: account, id: receipt)
        #expect(try await fixture.upload(first).map(\.operation.id) == [receipt])
        try await fixture.fetch([receipt], on: second)

        let full = try #require(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"))
        let partial = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let remaining = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        try first.store.movePackageCredit(from: account, to: fixture.clientID, package: package,
                                         sessions: 2, expectedBalance: 2, id: full)
        let original = try first.store.previewGroupDisband(groupID: group.id)
        let disband = UUID()
        try first.store.disbandGroup(original, id: disband)
        try second.store.movePackageCredit(from: account, to: fixture.recipientID, package: package,
                                          sessions: 1, expectedBalance: 2, id: partial)
        let fullBatch = try await fixture.upload(first)
        let disbandBatch = try await fixture.upload(first)
        let partialBatch = try await fixture.upload(second)
        #expect(fullBatch.map(\.operation.id) == [full] && partialBatch.map(\.operation.id) == [partial])
        #expect(disbandBatch.map(\.operation.id) == [disband])
        let disbandWire = try PracticeGroupSync.Revision.decode(#require(disbandBatch.first), zone: .gmt)
        #expect(disbandWire.disband?.credit?.observedIDs == [receipt, full])
        #expect(try first.store.disbandedClientGroups().map(\.id) == [group.id])

        try await fixture.fetch([disband, full], on: second)
        try await fixture.fetch([partial], on: first)
        let review = try #require(try second.store.reviewGroupMetadata(for: group.id)?.fields.first)
        let assignments = try #require(try second.store.groupCreditAssignmentConflicts().first)
        #expect(assignments.purchaseID == receipt && assignments.options.map(\.id) == [partial, full])
        #expect(assignments.options.map(\.sessions) == [1, 2])
        for peer in [first, second] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id)?.fields == [review])
            #expect(try peer.store.clientGroups().map(\.id) == [group.id])
            #expect(try peer.store.groupCreditAssignmentConflicts() == [assignments])
            #expect(try peer.store.groupPackages(groupID: group.id).balances[package, default: 0] == 0)
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances[package, default: 0] == 0)
            #expect(try peer.store.soloPackages(clientID: fixture.recipientID).balances[package, default: 0] == 0)
            #expect(throws: ClientGroupError.groupDisbandNeedsReview) {
                try peer.store.resolveGroupMetadata(group.id, choosing: disband, in: review)
            }
            try fixture.checkRetained(fullBatch + partialBatch + disbandBatch, on: peer)
        }

        let assignmentChoiceID = UUID()
        let assignmentChoice = try second.store.resolveGroupCreditAssignment(assignments, keeping: partial, id: assignmentChoiceID)
        let choiceOperations = try await fixture.upload(second)
        let choiceOperation = try #require(choiceOperations.first)
        #expect(choiceOperations.map(\.operation.id) == [assignmentChoiceID])
        #expect(try PracticeLedgerSyncWire.decode(choiceOperation).entry.fact == .resolveGroupCreditAssignment(assignmentChoice))
        #expect(try second.store.groupPackages(groupID: group.id).balances[package] == 1)
        try second.store.movePackageCredit(from: account, to: fixture.clientID, package: package,
                                           sessions: 1, expectedBalance: 1, id: remaining)
        let remainingOperations = try await fixture.upload(second)
        #expect(remainingOperations.map(\.operation.id) == [remaining])
        let remainingRecord = try PracticeLedgerSyncWire.decode(#require(remainingOperations.first)).entry
        guard case .packageCreditMove(let remainder) = remainingRecord.fact else { throw AttendanceError.invalidEntry }
        #expect(remainder.allocations == [receipt: 1] && remainder.assignmentDecisions == [receipt: [assignmentChoiceID]])
        try await fixture.fetch([remaining], on: first)
        #expect(try first.store.ledgerHistory().allSatisfy { $0.id != remaining })
        #expect(try first.store.groupCreditAssignmentConflicts() == [assignments])
        try await fixture.fetch([assignmentChoiceID], on: first)
        #expect(try first.store.ledgerHistory().contains(remainingRecord))
        #expect(try first.store.groupCreditAssignmentConflicts().isEmpty)
        #expect(try first.store.reviewGroupMetadata(for: group.id)?.fields == [review])
        try first.store.resolveGroupMetadata(group.id, choosing: disband, in: review)
        let choiceBatch = try await fixture.upload(first)
        let choice = try PracticeGroupSync.Revision.decode(#require(choiceBatch.first), zone: .gmt)
        let credit = try #require(choice.metadataChoice?.disbandCredit?.credit)
        #expect(credit.sources == [receipt] && Set(credit.assignments) == [partial, remaining])
        #expect(credit.observedIDs == [receipt, full, partial, remaining, assignmentChoiceID])
        try await fixture.fetch(choiceBatch.map(\.operation.id), on: second)
        let restored = try fixture.restoreLocal(from: second.store, expectedRemainingSessions: 4)
        for store in [first.store, second.store, restored] {
            #expect(try store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try store.disbandedClientGroups().map(\.id) == [group.id])
            #expect(try store.groupPackages(groupID: group.id).balances[package, default: 0] == 0)
            #expect(try store.soloPackages(clientID: fixture.clientID).balances[package] == 1)
            #expect(try store.soloPackages(clientID: fixture.recipientID).balances[package] == 1)
        }
        try await fixture.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func clearingRecordedAttendanceCanReturnCreditToAClosedGroup(sawDisband: Bool) async throws {
        let initial = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let group = try initial.first.store.createClientGroup(memberIDs: [initial.clientID, initial.recipientID],
                                                              defaults: .init(duration: 60))
        let paid = try initial.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                               at: Self.time("2026-12-02"))
        let future = try initial.first.store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                                 at: Self.time("2026-12-10"))
        let package = GroupPackage(duration: 60, people: 2)
        let account = PackagePurchaseAccount.group(group.id)
        let offer = try initial.first.store.packagePurchaseOffer(for: account)
        let purchaseID = UUID()
        let quote = try #require(offer.quote(package, sessions: 1, date: "2026-12-01"))
        _ = try initial.first.store.recordPackagePurchase(quote, for: account, id: purchaseID)

        let session = try initial.first.store.groupAttendanceSession(for: paid)
        let attendees = Set(group.members.map(\.id))
        let ordinary = try initial.first.store.previewGroupAttendance(attendees, in: session)
        #expect(ordinary.operation.decision?.payerID == initial.clientID)
        #expect(ordinary.operation.decision?.purchaseID != purchaseID)
        // This is a recorded group-funded debit from the previously supported
        // billing model. The current ordinary Clear still edits its history.
        let recorded = GroupAttendanceOperation(appointmentID: paid.id, roster: session.roster, scheduled: paid.time,
            bookingHeads: session.bookingHeads, decision: .init(attendeeIDs: attendees, purchaseID: purchaseID))
        let debit = UUID()
        try initial.first.store.replayLedgerEntries([.init(id: debit, clientID: nil, recordedAt: paid.time.end,
                                                          fact: .groupAttendance(recorded))])
        let fixture = try await initial.restore(from: initial.first.store)
        let first = fixture.first, second = fixture.second
        let disbandID = UUID()
        let wouldClose = try first.store.previewGroupDisband(groupID: group.id)
        #expect(wouldClose.unassigned.isEmpty && wouldClose.visits.map(\.id) == [future.id])
        try first.store.disbandGroup(wouldClose, id: disbandID)
        let closeBatch = try await fixture.upload(first)
        if sawDisband { try await fixture.fetch([disbandID], on: second) }
        let original = try second.store.groupAttendanceSession(for: paid)
        let neutral = try second.store.previewGroupAttendance([fixture.clientID], guestCount: 1, in: original)
        let neutralID = UUID()
        #expect(neutral.operation.decision?.purchaseID == purchaseID)
        _ = try second.store.saveGroupAttendance(neutral, in: original, id: neutralID)
        #expect(try await fixture.upload(second).map(\.operation.id) == [neutralID])
        try await fixture.fetch([neutralID], on: first)
        #expect(try first.store.reviewGroupMetadata(for: group.id) == nil)
        #expect(try first.store.disbandedClientGroups().map(\.id) == [group.id])

        let clearID = UUID()
        let updated = try second.store.groupAttendanceSession(for: paid)
        let clear = try second.store.previewGroupAttendance(nil, in: updated)
        _ = try second.store.saveGroupAttendance(clear, in: updated, id: clearID)
        #expect((try second.store.reviewGroupMetadata(for: group.id) != nil) == sawDisband)
        let clearBatch = try await fixture.upload(second)
        #expect(closeBatch.map(\.operation.id) == [disbandID] && clearBatch.map(\.operation.id) == [clearID])
        let closed = try PracticeGroupSync.Revision.decode(#require(closeBatch.first), zone: .gmt)
        let cancellation = try PracticeBookingSyncWire.booking(#require(closed.disband?.bookingReceipts.first))
        #expect(closed.disband?.credit?.observedIDs == [purchaseID])
        #expect(clear.operation.predecessors == [neutralID] && clear.operation.decision == nil)
        try await fixture.fetch([clearID, clearID], on: first)
        if !sawDisband { try await fixture.fetch([disbandID], on: second) }

        let review = try #require(try first.store.reviewGroupMetadata(for: group.id)?.fields.first)
        let open = try fixture.restoreLocal(from: second.store, expectedRemainingSessions: 3)
        for store in [first.store, second.store, open] {
            #expect(try store.reviewGroupMetadata(for: group.id)?.fields == [review])
            #expect(try store.groupPackages(groupID: group.id).balances[package] == 1)
            #expect(try store.groupAttendanceReviews()[paid.id]?.headIDs == [clearID])
            #expect(try store.bookingStates().first { $0.id == future.id }?.phase == .scheduled)
            #expect(try store.bookingHistory(appointmentID: future.id).contains(cancellation))
            #expect(try store.ledgerHistory().filter { $0.id == debit }.map(\.fact) == [.groupAttendance(recorded)])
            #expect(throws: ClientGroupError.groupDisbandNeedsReview) {
                try store.resolveGroupMetadata(group.id, choosing: disbandID, in: review)
            }
        }

        let assignment = UUID()
        try second.store.movePackageCredit(from: account, to: fixture.recipientID, package: package,
                                          sessions: 1, expectedBalance: 1, id: assignment)
        #expect(try await fixture.upload(second).map(\.operation.id) == [assignment])
        try await fixture.fetch([assignment], on: first)
        #expect(try first.store.reviewGroupMetadata(for: group.id)?.fields == [review])
        try first.store.resolveGroupMetadata(group.id, choosing: disbandID, in: review)
        let decision = try await fixture.pending(first)
        let choice = try PracticeGroupSync.Revision.decode(#require(decision.first), zone: .gmt)
        let evidence = try #require(choice.metadataChoice?.disbandCredit?.credit)
        #expect(evidence.sources == [purchaseID] && evidence.assignments == [assignment])
        #expect(evidence.observedIDs == [purchaseID, clearID, assignment])
        let pending = try fixture.restoreLocal(from: first.store, expectedRemainingSessions: 3)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try await fixture.upload(first) == decision)
        try await fixture.fetch(decision.map(\.operation.id), on: second)
        for store in [first.store, second.store, pending] {
            #expect(try store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try store.disbandedClientGroups().map(\.id) == [group.id])
            #expect(try store.bookingStates().first { $0.id == future.id }?.headIDs == [cancellation.id])
            #expect(try store.groupAttendanceReviews()[paid.id]?.headIDs == [clearID])
            #expect(try store.soloPackages(clientID: fixture.recipientID).balances[package] == 1)
        }
        try await fixture.checkCaughtUp()
    }

    private static func time(_ date: String) throws -> AppointmentTime {
        try .init(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
    }

    private func checkHistory(_ store: PracticeStore, visit: Appointment, history: [BookingOperation],
                              fixture: DevelopmentProfileCloudFixture) throws {
        #expect(try store.appointments() == [visit])
        #expect(try store.bookingStates().first?.phase == .confirmed)
        #expect(try store.bookingHistory(appointmentID: visit.id) == history)
        #expect(try store.soloPackages(clientID: fixture.clientID).balances[DevelopmentProfileCloudFixture.package] == 2)
    }

    private func checkChoice(_ store: PracticeStore, group: ClientGroup, edited: ClientGroup, renamed: ClientGroup,
                             keepDisband: Bool) throws {
        let active = try store.clientGroups()
        let past = try store.disbandedClientGroups()
        if keepDisband {
            #expect(active.isEmpty && past.count == 1)
            #expect(past.first?.members == group.members && past.first?.ownerID == group.ownerID)
            #expect(past.first?.defaults == renamed.defaults)
        } else {
            #expect(past.isEmpty && active.count == 1)
            #expect(active.first?.members == edited.members && active.first?.ownerID == edited.ownerID)
            #expect(active.first?.defaults == renamed.defaults)
        }
    }
}
