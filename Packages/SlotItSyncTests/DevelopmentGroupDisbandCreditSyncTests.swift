import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupDisbandCreditSyncTests {
    @Test(arguments: [false, true], [false, true])
    func keepDisbandWaitsForTheExactAssignmentChoice(closeOnFirst: Bool, equivalentChoice: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let closer = closeOnFirst ? fixture.first : fixture.second
        let buyer = closeOnFirst ? fixture.second : fixture.first
        let group = try closer.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                       defaults: .init(duration: 60, name: "Example pair"))
        let booked = try await bookVisits(group, on: closer, sendingTo: buyer, fixture: fixture)
        let package = GroupPackage(duration: 60, people: 2)
        let account = PackagePurchaseAccount.group(group.id)
        let disbandID = UUID()
        try closer.store.disbandGroup(closer.store.previewGroupDisband(groupID: group.id), id: disbandID)
        let disband = try await fixture.upload(closer)
        #expect(disband.map(\.operation.id) == [disbandID])
        let source = try buy(package, sessions: 1, date: "2026-12-01", offer: buyer.store.packagePurchaseOffer(for: account),
                             for: account, on: buyer)
        #expect(try await fixture.upload(buyer).map(\.operation.id) == [source.id])
        try await fixture.fetch([disbandID], on: buyer)
        try await fixture.fetch([source.id], on: closer)
        let closerMove = UUID(), buyerMove = UUID()
        try closer.store.movePackageCredit(from: account, to: fixture.clientID, package: package,
                                           sessions: 1, expectedBalance: 1, id: closerMove)
        try buyer.store.movePackageCredit(from: account, to: fixture.recipientID, package: package,
                                          sessions: 1, expectedBalance: 1, id: buyerMove)
        #expect(try await fixture.upload(closer).map(\.operation.id) == [closerMove])
        #expect(try await fixture.upload(buyer).map(\.operation.id) == [buyerMove])
        try await fixture.fetch([buyerMove], on: closer)
        try await fixture.fetch([closerMove], on: buyer)

        let credit = try #require(try closer.store.groupCreditAssignmentConflicts().first)
        #expect(try buyer.store.groupCreditAssignmentConflicts() == [credit])
        #expect(credit.purchaseID == source.id && Set(credit.options.map(\.id)) == [closerMove, buyerMove])
        let open = try requireCreditReview(on: closer.store, group: group, disbandID: disbandID)
        let preview = try closer.store.previewGroupDisband(groupID: group.id)
        #expect(preview.hasDisputedAssignments && !preview.canDisband && preview.unassigned.isEmpty)
        #expect(throws: ClientGroupError.groupDisbandNeedsReview) {
            try closer.store.resolveGroupMetadata(group.id, choosing: disbandID, in: open)
        }
        #expect(try await fixture.pending(closer).isEmpty)

        let assignmentChoice = UUID()
        let exactCredit = try closer.store.resolveGroupCreditAssignment(credit, keeping: buyerMove, id: assignmentChoice)
        #expect(exactCredit.keptAssignmentID == buyerMove && exactCredit.assignmentIDs == [closerMove, buyerMove])
        let equalChoice = UUID()
        if equivalentChoice {
            let agrees = try buyer.store.resolveGroupCreditAssignment(credit, keeping: buyerMove, id: equalChoice)
            #expect(agrees == exactCredit)
            #expect(try await fixture.upload(buyer).map(\.operation.id) == [equalChoice])
        }
        let closingChoice = UUID()
        let ready = try requireCreditReview(on: closer.store, group: group, disbandID: disbandID)
        try closer.store.resolveGroupMetadata(group.id, choosing: disbandID, in: ready, id: closingChoice)
        let creditPending = try await fixture.pending(closer)
        #expect(creditPending.map(\.operation.id) == [assignmentChoice])
        let pending = try fixture.restoreLocal(from: closer.store, expectedRemainingSessions: 2)
        #expect(try pending.prepareBackupExport().summary.pending == 2)
        #expect(try pending.groupCreditAssignmentConflicts().isEmpty)
        #expect(try pending.disbandedClientGroups().map(\.id) == [group.id])
        #expect(try await fixture.upload(closer) == creditPending)
        let closePending = try await fixture.upload(closer)
        #expect(closePending.map(\.operation.id) == [closingChoice])
        let wire = try PracticeGroupSync.Revision.decode(#require(closePending.first), zone: .gmt)
        let witness = try #require(wire.metadataChoice?.disbandCredit?.credit)
        #expect(witness.assignments == [buyerMove] && witness.observedIDs == [source.id, closerMove, buyerMove, assignmentChoice])

        try await fixture.fetch([closingChoice], on: buyer)
        #expect(try buyer.store.groupCreditAssignmentConflicts() == (equivalentChoice ? [] : [credit]))
        #expect(try buyer.store.clientGroups().map(\.id) == [group.id])
        #expect(try buyer.store.bookingStates().first { $0.id == booked.future.id }?.phase == .scheduled)
        try await fixture.fetch([assignmentChoice, assignmentChoice], on: buyer)
        if equivalentChoice { try await fixture.fetch([equalChoice, equalChoice], on: closer) }
        for peer in [closer, buyer] {
            #expect(try peer.store.groupCreditAssignmentConflicts().isEmpty)
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try peer.store.disbandedClientGroups().map(\.id) == [group.id])
            #expect(try peer.store.bookingStates().first { $0.id == booked.future.id }?.phase == .cancelled)
            #expect(try peer.store.groupAttendanceReviews()[booked.paid.id]?.headIDs == [booked.debitID])
            #expect(try peer.store.soloPackages(clientID: fixture.recipientID).balances[package] == 1)
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: pending, expectedRemainingSessions: 2)
        let edit = try recovered.edit(recovered.second) { $0.phone = "555-0183" }
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [edit])
        try await recovered.fetch([edit], on: recovered.first)
        #expect(try recovered.first.store.clientProfile(id: fixture.clientID).details.phone == "555-0183")
        #expect(try recovered.first.store.disbandedClientGroups().map(\.id) == [group.id])
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func keepDisbandWaitsForTheExactConcurrentCreditAssignments(disbandFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 2)
        let closer = disbandFirst ? fixture.first : fixture.second
        let buyer = disbandFirst ? fixture.second : fixture.first
        let group = try closer.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                       defaults: .init(duration: 60, name: "Example pair"))
        let booked = try await bookVisits(group, on: closer, sendingTo: buyer, fixture: fixture)
        let observer = try await fixture.anotherPeer()
        let account = PackagePurchaseAccount.group(group.id)
        let package = GroupPackage(duration: 60, people: 2)
        let disband = UUID()
        let original = try closer.store.previewGroupDisband(groupID: group.id)
        #expect(original.unassigned.isEmpty && original.canDisband)
        try closer.store.disbandGroup(original, id: disband)
        let offer = try buyer.store.packagePurchaseOffer(for: account)
        let older = try buy(package, sessions: 1, date: "2026-12-01", offer: offer, for: account, on: buyer)
        let newer = try buy(package, sessions: 2, date: "2026-12-02", offer: offer, for: account, on: buyer)
        let closing = try await fixture.upload(closer)
        #expect(closing.map(\.operation.id) == [disband])
        let disbandRevision = try PracticeGroupSync.Revision.decode(#require(closing.first), zone: .gmt)
        let effects = try #require(disbandRevision.disband)
        #expect(disbandRevision.parents == [group.revisionID] && effects.creditAssignments.isEmpty)
        #expect(effects.credit?.sources.isEmpty == true && effects.credit?.assignments.isEmpty == true)
        let cancellation = try PracticeBookingSyncWire.booking(#require(effects.bookingReceipts.first))
        #expect(effects.bookingReceipts.count == 1 && cancellation.appointmentID == booked.future.id)
        let purchases = try await fixture.upload(buyer)
        #expect(Set(purchases.map(\.operation.id)) == [older.id, newer.id])
        for (id, quote) in [older, newer] {
            let entry = try PracticeLedgerSyncWire.decode(#require(purchases.first { $0.operation.id == id })).entry
            #expect(entry.clientID == nil && entry.fact == .groupPurchase(quote) && entry.paymentApplicationID == nil)
        }
        if disbandFirst {
            try await fixture.fetch([disband], on: observer)
            #expect(try observer.store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try observer.store.disbandedClientGroups().map(\.id) == [group.id])
            #expect(try observer.store.bookingStates().first { $0.id == booked.future.id }?.phase == .cancelled)
            try await fixture.fetch([newer.id, older.id, newer.id], on: observer)
        } else {
            try await fixture.fetch([older.id, newer.id], on: observer)
            #expect(try observer.store.clientGroups().map(\.id) == [group.id])
            #expect(try observer.store.reviewGroupMetadata(for: group.id) == nil)
            try await fixture.fetch([disband, disband], on: observer)
        }
        try await fixture.fetch([disband], on: buyer)
        try await fixture.fetch([newer.id, older.id], on: closer)
        let review = try requireCreditReview(on: observer.store, group: group, disbandID: disband)
        for peer in [closer, buyer, observer] {
            #expect(try requireCreditReview(on: peer.store, group: group, disbandID: disband) == review)
            try checkAccounting(on: peer.store, fixture: fixture, group: group, booked: booked, cancellation: cancellation,
                                closed: false, receipts: [older, newer], groupUnits: 3, ownerUnits: 0, memberUnits: 0)
            try fixture.checkRetained(closing + purchases, on: peer)
        }
        try await fixture.checkCaughtUp()

        let open = try await fixture.restore(from: observer.store, expectedRemainingSessions: 4)
        let assignFirst = disbandFirst ? open.first : open.second
        let assignLast = disbandFirst ? open.second : open.first
        let unassigned = try requireCreditReview(on: assignFirst.store, group: group, disbandID: disband)
        #expect(unassigned == review)
        #expect(throws: ClientGroupError.groupDisbandNeedsReview) {
            try assignFirst.store.resolveGroupMetadata(group.id, choosing: disband, in: unassigned)
        }
        #expect(try await open.pending(assignFirst).isEmpty)
        let firstAssignment = UUID()
        try assignFirst.store.movePackageCredit(from: account, to: fixture.recipientID, package: package,
                                               sessions: 1, expectedBalance: 3, id: firstAssignment)
        let partial = try await open.pending(assignFirst)
        try checkAssignment(partial, id: firstAssignment, group: group.id, to: fixture.recipientID, allocations: [older.id: 1])
        let partialBackup = try open.restoreLocal(from: assignFirst.store, expectedRemainingSessions: 4)
        #expect(try pendingLedgerIDs(in: partialBackup) == [firstAssignment])
        _ = try requireCreditReview(on: partialBackup, group: group, disbandID: disband)
        try checkAccounting(on: partialBackup, fixture: open, group: group, booked: booked, cancellation: cancellation,
                            closed: false, receipts: [older, newer], groupUnits: 2, ownerUnits: 0, memberUnits: 1)
        #expect(try await open.upload(assignFirst) == partial)
        try await open.fetch([firstAssignment, firstAssignment], on: assignLast)
        let partlyAssigned = try requireCreditReview(on: assignLast.store, group: group, disbandID: disband)
        #expect(throws: ClientGroupError.groupDisbandNeedsReview) {
            try assignLast.store.resolveGroupMetadata(group.id, choosing: disband, in: partlyAssigned)
        }

        let finalAssignment = UUID()
        try assignLast.store.movePackageCredit(from: account, to: fixture.clientID, package: package,
                                              sessions: 2, expectedBalance: 2, id: finalAssignment)
        let finalCredit = try await open.upload(assignLast)
        try checkAssignment(finalCredit, id: finalAssignment, group: group.id, to: fixture.clientID, allocations: [newer.id: 2])
        let ready = try requireCreditReview(on: assignLast.store, group: group, disbandID: disband)
        try checkAccounting(on: assignLast.store, fixture: open, group: group, booked: booked, cancellation: cancellation,
                            closed: false, receipts: [older, newer], groupUnits: 0, ownerUnits: 2, memberUnits: 1)

        let choiceID = UUID()
        try assignLast.store.resolveGroupMetadata(group.id, choosing: disband, in: ready, id: choiceID)
        try assignLast.store.resolveGroupMetadata(group.id, choosing: disband, in: ready, id: choiceID)
        let decision = try await open.pending(assignLast)
        #expect(decision.map(\.operation.id) == [choiceID])
        let closingChoice = try PracticeGroupSync.Revision.decode(#require(decision.first), zone: .gmt)
        let witness = try #require(closingChoice.metadataChoice?.disbandCredit?.credit)
        #expect(closingChoice.parents == ready.observedHeads && closingChoice.metadataChoice?.source == disband)
        #expect(Set(witness.sources) == [older.id, newer.id] && Set(witness.assignments) == [firstAssignment, finalAssignment])
        let pending = try open.restoreLocal(from: assignLast.store, expectedRemainingSessions: 4)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        #expect(try pending.reviewGroupMetadata(for: group.id) == nil)
        try checkAccounting(on: pending, fixture: open, group: group, booked: booked, cancellation: cancellation,
                            closed: true, receipts: [older, newer], groupUnits: 0, ownerUnits: 2, memberUnits: 1)

        #expect(try await open.upload(assignLast, acknowledge: false) == decision)
        if disbandFirst {
            try await open.fetch([choiceID, choiceID], on: assignFirst)
            _ = try requireCreditReview(on: assignFirst.store, group: group, disbandID: disband)
            try checkAccounting(on: assignFirst.store, fixture: open, group: group, booked: booked, cancellation: cancellation,
                                closed: false, receipts: [older, newer], groupUnits: 2, ownerUnits: 0, memberUnits: 1)
            try await open.fetch([finalAssignment], on: assignFirst)
        } else {
            try await open.fetch([finalAssignment], on: assignFirst)
            _ = try requireCreditReview(on: assignFirst.store, group: group, disbandID: disband)
            try await open.fetch([choiceID], on: assignFirst)
        }
        #expect(try await open.upload(assignLast) == decision)
        for peer in [assignFirst, assignLast] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
            try checkAccounting(on: peer.store, fixture: open, group: group, booked: booked, cancellation: cancellation,
                                closed: true, receipts: [older, newer], groupUnits: 0, ownerUnits: 2, memberUnits: 1)
            try open.checkRetained(partial + finalCredit + decision, on: peer)
        }
        try await open.checkCaughtUp()

        let settled = try await open.restore(from: assignFirst.store, expectedRemainingSessions: 4)
        let third = try #require(settled.thirdClientID)
        let further = UUID()
        try settled.second.store.movePackageCredit(from: .personal(fixture.clientID), to: third, package: package,
                                                   sessions: 1, expectedBalance: 2, id: further)
        let sent = try await settled.upload(settled.second)
        #expect(sent.map(\.operation.id) == [further])
        guard case .packageCreditMove(let reassigned) = try PracticeLedgerSyncWire.decode(#require(sent.first)).entry.fact else {
            throw AttendanceError.invalidEntry
        }
        #expect(reassigned.allocations == [finalAssignment: 1] && reassigned.recipientID == third)
        try await settled.fetch([further], on: settled.first)
        for peer in [settled.first, settled.second] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
            try checkAccounting(on: peer.store, fixture: settled, group: group, booked: booked, cancellation: cancellation,
                                closed: true, receipts: [older, newer], groupUnits: 0, ownerUnits: 1, memberUnits: 1)
            #expect(try peer.store.soloPackages(clientID: third).balances[package] == 1)
        }
        try await settled.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheGroupAndLeaveItsCreditUnassigned(chooseOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let closer = chooseOnFirst ? fixture.first : fixture.second
        let buyer = chooseOnFirst ? fixture.second : fixture.first
        let group = try closer.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                       defaults: .init(duration: 60, name: "Example pair"))
        let booked = try await bookVisits(group, on: closer, sendingTo: buyer, fixture: fixture)
        let closeName = try closer.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                                             defaults: .init(duration: 60, name: "Closing name"))
        let keepName = try buyer.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                                                           defaults: .init(duration: 60, name: "Continuing name"))
        #expect(try await fixture.upload(closer).map(\.operation.id) == [closeName.revisionID])
        let disband = UUID()
        try closer.store.disbandGroup(closer.store.previewGroupDisband(groupID: group.id), id: disband)
        let closing = try await fixture.upload(closer)
        #expect(closing.map(\.operation.id) == [disband])
        let disbandRecord = try PracticeGroupSync.Revision.decode(#require(closing.first), zone: .gmt)
        let cancellation = try PracticeBookingSyncWire.booking(#require(disbandRecord.disband?.bookingReceipts.first))
        let account = PackagePurchaseAccount.group(group.id)
        let package = GroupPackage(duration: 60, people: 2)
        let receipt = try buy(package, sessions: 2, date: "2026-12-01",
                              offer: buyer.store.packagePurchaseOffer(for: account), for: account, on: buyer)
        let buying = try await fixture.upload(buyer)
        #expect(Set(buying.map(\.operation.id)) == [keepName.revisionID, receipt.id])
        try await fixture.fetch([receipt.id, keepName.revisionID], on: closer)
        try await fixture.fetch([disband, closeName.revisionID], on: buyer)
        let before = try #require(try closer.store.reviewGroupMetadata(for: group.id))
        #expect(try buyer.store.reviewGroupMetadata(for: group.id) == before)
        let openName = try #require(before.fields.first { $0.field == .name })
        #expect(Set(openName.options.map(\.id)) == [closeName.revisionID, keepName.revisionID])
        let open = try await fixture.restore(from: buyer.store, expectedRemainingSessions: 3)
        let chooser = chooseOnFirst ? open.first : open.second
        let receiver = chooseOnFirst ? open.second : open.first
        let current = try #require(try chooser.store.reviewGroupMetadata(for: group.id))
        #expect(current == before)
        let creditReview = try #require(current.fields.first { $0.field == .members })
        let keeping = try #require(creditReview.options.first { $0.id != disband })
        #expect(keeping.value == .groupDisposition(members: group.members.map(\.id), ownerID: group.ownerID))
        let id = UUID()
        try chooser.store.resolveGroupMetadata(group.id, choosing: keeping.id, in: creditReview, id: id)
        let choice = try await open.pending(chooser)
        #expect(choice.map(\.operation.id) == [id])
        let operation = try PracticeGroupSync.Revision.decode(#require(choice.first), zone: .gmt)
        let credit = try #require(operation.metadataChoice?.disbandCredit?.credit)
        #expect(operation.parents == creditReview.observedHeads && operation.metadataChoice?.source == keeping.id)
        #expect(credit.sources == [receipt.id] && credit.assignments.isEmpty)
        #expect(operation.members.map(\.clientID) == group.members.map(\.id) && operation.ownerID == group.ownerID)
        let pending = try open.restoreLocal(from: chooser.store, expectedRemainingSessions: 3)
        #expect(try pending.prepareBackupExport().summary.pending == 1)
        for store in [pending, chooser.store] {
            try checkKeptGroup(on: store, groupID: group.id, expectedNameChoices: openName.options, head: id)
            try checkAccounting(on: store, fixture: open, group: group, booked: booked, cancellation: cancellation,
                                closed: false, receipts: [receipt], groupUnits: 2, ownerUnits: 0, memberUnits: 0)
        }
        #expect(try await open.upload(chooser, acknowledge: false) == choice)
        try await open.fetch([id, id], on: receiver)
        #expect(try await open.upload(chooser) == choice)
        try checkKeptGroup(on: receiver.store, groupID: group.id, expectedNameChoices: openName.options, head: id)
        try checkAccounting(on: receiver.store, fixture: open, group: group, booked: booked, cancellation: cancellation,
                            closed: false, receipts: [receipt], groupUnits: 2, ownerUnits: 0, memberUnits: 0)
        try await open.checkCaughtUp()

        let restored = try await open.restore(from: receiver.store, expectedRemainingSessions: 3)
        let assignment = UUID()
        try restored.second.store.movePackageCredit(from: account, to: fixture.recipientID, package: package,
                                                    sessions: 1, expectedBalance: 2, id: assignment)
        try checkAssignment(try await restored.upload(restored.second), id: assignment, group: group.id,
                            to: fixture.recipientID, allocations: [receipt.id: 1])
        try await restored.fetch([assignment], on: restored.first)
        for peer in [restored.first, restored.second] {
            try checkKeptGroup(on: peer.store, groupID: group.id, expectedNameChoices: openName.options, head: id)
            try checkAccounting(on: peer.store, fixture: restored, group: group, booked: booked, cancellation: cancellation,
                                closed: false, receipts: [receipt], groupUnits: 1, ownerUnits: 0, memberUnits: 1)
        }
        try await restored.checkCaughtUp()
    }

    @Test func increasingAnAssignedGroupReceiptReopensTheReviewedDisband() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let first = fixture.first, second = fixture.second
        let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                     defaults: .init(duration: 60, name: "Example pair"))
        #expect(try await fixture.upload(first).map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: second)
        let account = PackagePurchaseAccount.group(group.id)
        let package = GroupPackage(duration: 60, people: 2)
        let disband = UUID()
        try first.store.disbandGroup(first.store.previewGroupDisband(groupID: group.id), id: disband)
        let offer = try second.store.packagePurchaseOffer(for: account)
        let receipt = try buy(package, sessions: 2, date: "2026-12-02", offer: offer, for: account, on: second)
        #expect(try await fixture.upload(first).map(\.operation.id) == [disband])
        #expect(try await fixture.upload(second).map(\.operation.id) == [receipt.id])
        try await fixture.fetch([receipt.id], on: first)
        try await fixture.fetch([disband], on: second)

        let assignment = UUID()
        try first.store.movePackageCredit(from: account, to: fixture.clientID, package: package,
                                          sessions: 2, expectedBalance: 2, id: assignment)
        try checkAssignment(try await fixture.upload(first), id: assignment, group: group.id,
                            to: fixture.clientID, allocations: [receipt.id: 2])
        try await fixture.fetch([assignment], on: second)
        let firstChoice = UUID()
        let ready = try requireCreditReview(on: first.store, group: group, disbandID: disband)
        try first.store.resolveGroupMetadata(group.id, choosing: disband, in: ready, id: firstChoice)
        #expect(try await fixture.upload(first).map(\.operation.id) == [firstChoice])
        try await fixture.fetch([firstChoice], on: second)
        for peer in [first, second] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try peer.store.disbandedClientGroups().map(\.id) == [group.id])
        }

        let raised = try #require(receipt.quote.corrected(date: receipt.quote.date, package: package, sessions: 3,
            planID: receipt.quote.planID, planName: receipt.quote.planName, suggestedPrice: receipt.quote.sessionPrice,
            overrides: receipt.quote.overrides))
        let increase = UUID()
        let original = try second.store.packagePurchaseVersion(id: receipt.id)
        _ = try second.store.revisePackagePurchase(id: receipt.id, to: raised, ifCurrent: original, operationID: increase)
        let outgoing = try await fixture.pending(second)
        #expect(outgoing.map(\.operation.id) == [increase])
        #expect(try PracticeLedgerSyncWire.decode(#require(outgoing.first)).entry.fact ==
                .reviseGroupPurchase(.init(purchaseID: receipt.id, predecessors: [receipt.id], purchase: raised)))
        let pending = try fixture.restoreLocal(from: second.store, expectedRemainingSessions: 5)
        #expect(try pendingLedgerIDs(in: pending) == [increase])
        _ = try requireCreditReview(on: pending, group: group, disbandID: disband, observedHead: firstChoice)
        #expect(try pending.groupPackages(groupID: group.id).balances[package] == 1)
        #expect(try pending.soloPackages(clientID: fixture.clientID).balances[package] == 2)
        #expect(try await fixture.upload(second) == outgoing)
        try await fixture.fetch([increase, increase], on: first)
        for peer in [first, second] {
            let review = try requireCreditReview(on: peer.store, group: group, disbandID: disband, observedHead: firstChoice)
            #expect(try peer.store.groupPackages(groupID: group.id).balances[package] == 1)
            #expect(try peer.store.dailyValue(on: raised.date).paymentsCollected == raised.charge)
            #expect(throws: ClientGroupError.groupDisbandNeedsReview) {
                try peer.store.resolveGroupMetadata(group.id, choosing: disband, in: review)
            }
        }

        let extra = UUID()
        try first.store.movePackageCredit(from: account, to: fixture.recipientID, package: package,
                                          sessions: 1, expectedBalance: 1, id: extra)
        let extraCredit = try await fixture.upload(first)
        try checkAssignment(extraCredit, id: extra, group: group.id, to: fixture.recipientID, allocations: [receipt.id: 1])
        guard case .packageCreditMove(let transfer) = try PracticeLedgerSyncWire.decode(#require(extraCredit.first)).entry.fact
        else { throw AttendanceError.invalidEntry }
        #expect(transfer.purchaseRevisions == [receipt.id: [increase]])
        try await fixture.fetch([extra], on: second)
        let again = try requireCreditReview(on: second.store, group: group, disbandID: disband, observedHead: firstChoice)
        let secondChoice = UUID()
        try second.store.resolveGroupMetadata(group.id, choosing: disband, in: again, id: secondChoice)
        let sent = try await fixture.upload(second)
        #expect(sent.map(\.operation.id) == [secondChoice])
        let resolved = try PracticeGroupSync.Revision.decode(#require(sent.first), zone: .gmt)
        let evidence = try #require(resolved.metadataChoice?.disbandCredit?.credit)
        #expect(Set(evidence.sources) == [receipt.id, increase] && Set(evidence.assignments) == [assignment, extra])
        try await fixture.fetch([secondChoice], on: first)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: first.store, expectedRemainingSessions: 5)
        let priceOnly = try #require(raised.corrected(date: raised.date, package: package, sessions: raised.sessions,
            planID: raised.planID, planName: raised.planName, suggestedPrice: raised.sessionPrice,
            overrides: .init(sessionPrice: raised.sessionPrice + 100)))
        let priceID = UUID()
        let updated = try restored.second.store.packagePurchaseVersion(id: receipt.id)
        _ = try restored.second.store.revisePackagePurchase(id: receipt.id, to: priceOnly, ifCurrent: updated, operationID: priceID)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [priceID])
        try await restored.fetch([priceID], on: restored.first)
        for peer in [restored.first, restored.second] {
            #expect(try peer.store.reviewGroupMetadata(for: group.id) == nil)
            #expect(try peer.store.disbandedClientGroups().map(\.id) == [group.id])
            #expect(try peer.store.groupPackages(groupID: group.id).balances[package, default: 0] == 0)
            #expect(try peer.store.groupPurchaseHistory(groupID: group.id).map(\.id) == [receipt.id])
            #expect(try peer.store.dailyValue(on: priceOnly.date).paymentsCollected == priceOnly.charge)
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances[package] == 2)
            #expect(try peer.store.soloPackages(clientID: fixture.recipientID).balances[package] == 1)
        }
        try await restored.checkCaughtUp()
    }

    private struct Booked {
        let paid: Appointment
        let future: Appointment
        let debitID: UUID
        let attendance: GroupAttendanceOperation
    }

    private func bookVisits(_ group: ClientGroup, on author: DevelopmentProfileCloudFixture.Peer,
                            sendingTo receiver: DevelopmentProfileCloudFixture.Peer,
                            fixture: DevelopmentProfileCloudFixture) async throws -> Booked {
        let past = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let upcoming = try AppointmentTime(civilDate: "2026-12-10", minuteOfDay: 540, zone: .gmt, duration: 60)
        let paid = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: past)
        let future = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: upcoming)
        let setup = try await fixture.upload(author)
        #expect(setup.count == 3)
        try await fixture.fetch(setup.map(\.operation.id), on: receiver)
        let session = try author.store.groupAttendanceSession(for: paid)
        let attendance = try author.store.previewGroupAttendance([fixture.clientID], in: session)
        #expect(attendance.operation.decision?.purchaseID == fixture.purchaseID)
        let debit = UUID()
        _ = try author.store.saveGroupAttendance(attendance, in: session, id: debit)
        #expect(try await fixture.upload(author).map(\.operation.id) == [debit])
        try await fixture.fetch([debit], on: receiver)
        return Booked(paid: paid, future: future, debitID: debit, attendance: attendance.operation)
    }

    private func buy(_ package: GroupPackage, sessions: Int, date: String, offer: GroupPurchaseOffer,
                     for account: PackagePurchaseAccount, on peer: DevelopmentProfileCloudFixture.Peer) throws
        -> (id: UUID, quote: GroupPackagePurchase) {
        let quote = try #require(offer.quote(package, sessions: sessions, date: date))
        let id = UUID()
        #expect(try peer.store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
        return (id, quote)
    }

    private func requireCreditReview(on store: PracticeStore, group: ClientGroup, disbandID: UUID, observedHead: UUID? = nil) throws
        -> GroupMetadataReview.FieldReview {
        let review = try #require(try store.reviewGroupMetadata(for: group.id))
        let field = try #require(review.fields.first)
        #expect(review.fields.count == 1 && field.field == .members && field.observedHeads == [observedHead ?? disbandID])
        #expect(Set(field.options.map(\.id)) == [group.revisionID, disbandID])
        return field
    }

    private func checkAccounting(on store: PracticeStore, fixture: DevelopmentProfileCloudFixture, group: ClientGroup, booked: Booked,
                                 cancellation: BookingOperation, closed: Bool, receipts: [(UUID, GroupPackagePurchase)],
                                 groupUnits: Int, ownerUnits: Int, memberUnits: Int) throws {
        let package = GroupPackage(duration: 60, people: 2)
        let groupPackages = try store.groupPackages(groupID: group.id)
        #expect(groupPackages.balances[package, default: 0] == groupUnits)
        #expect(Set(groupPackages.history.map(\.id)) == Set(receipts.map { $0.0 }))
        for (id, quote) in receipts {
            #expect(groupPackages.history.first { $0.id == id }?.purchase == quote)
            #expect(try store.dailyValue(on: quote.date).paymentsCollected == quote.charge)
        }
        #expect(try store.clientGroups().map(\.id) == (closed ? [] : [group.id]))
        #expect(try store.disbandedClientGroups().map(\.id) == (closed ? [group.id] : []))
        #expect(try store.bookingStates().first { $0.id == booked.future.id }?.phase == (closed ? .cancelled : .scheduled))
        #expect(try store.bookingHistory(appointmentID: booked.future.id).contains(cancellation))
        let prior = try store.groupAttendanceReviews()[booked.paid.id]
        #expect(prior?.headIDs == [booked.debitID] && prior?.settled == booked.attendance)
        #expect(try store.soloPackages(clientID: fixture.clientID).balances[DevelopmentProfileCloudFixture.package] == 1)
        #expect(try store.soloPackages(clientID: fixture.clientID).balances[package, default: 0] == ownerUnits)
        #expect(try store.soloPackages(clientID: fixture.recipientID).balances[package, default: 0] == memberUnits)
    }

    private func checkAssignment(_ operations: [PracticeSyncStoredOperation], id: UUID, group: UUID, to recipient: UUID,
                                 allocations: [UUID: Int]) throws {
        #expect(operations.map(\.operation.id) == [id])
        let entry = try PracticeLedgerSyncWire.decode(#require(operations.first)).entry
        guard case .packageCreditMove(let move) = entry.fact else { throw AttendanceError.invalidEntry }
        #expect(entry.clientID == recipient && move.sourceGroupID == group && move.sourceID == group)
        #expect(move.recipientID == recipient && move.allocations == allocations)
        #expect(move.sessions == allocations.values.reduce(0, +))
    }

    private func checkKeptGroup(on store: PracticeStore, groupID: UUID,
                                expectedNameChoices: [GroupMetadataReview.FieldReview.Option], head: UUID) throws {
        let review = try #require(try store.reviewGroupMetadata(for: groupID))
        let name = try #require(review.fields.first)
        #expect(review.fields.count == 1 && name.field == .name)
        #expect(name.observedHeads == [head] && name.options == expectedNameChoices)
    }

    private func pendingLedgerIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }
}
