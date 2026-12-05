import Foundation
import GRDB
import Testing
import SlotItDomain
@testable import SlotItStore
import SlotItSync

@Suite
@MainActor
struct DevelopmentMultipleGroupCreditAssignmentSyncTests {
    @Test(arguments: [true, false])
    func eitherPeerSettlesTheLastRemainderWithoutReopeningThePaidSelection(firstChooses: Bool) async throws {
        let scenario = try await Scenario()
        let fixture = scenario.fixture
        let first = fixture.first, second = fixture.second
        let paidClient = try #require(fixture.thirdClientID)
        try await fixture.fetch([scenario.b], on: first)
        try await fixture.fetch([scenario.a, scenario.c], on: second)
        let review = try checkOpen(scenario, on: first.store)
        #expect(try second.store.groupCreditAssignmentConflicts() == [review])
        let baseID = UUID()
        let base = try first.store.resolveGroupCreditAssignments(review, keeping: [scenario.b], id: baseID)
        let baseEnvelope = try #require(try await fixture.upload(first).only)
        try await fixture.fetch([baseID], on: second)
        for device in [first, second] { try checkSettled(scenario, keeping: [scenario.b], on: device.store) }

        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let appointment = try second.store.book(clientID: paidClient, at: time)
        let booking = try #require(try await fixture.upload(second).only)
        try await fixture.fetch([booking.operation.id], on: first)
        let attendance = AttendanceInput(.attended, actual: time)
        let preview = try #require(second.store.previewAttendance(attendance, appointmentID: appointment.id).proposed)
        #expect(preview.packagePayment == .prepaid(scenario.b))
        let paymentID = UUID()
        try second.store.recordAttendance(attendance, appointmentID: appointment.id, expectedBookingHeads: [booking.operation.id],
                                         expectedDecision: preview, id: paymentID)
        let payment = try #require(try await fixture.upload(second).only)
        try await fixture.fetch([paymentID], on: first)

        let left = UUID(), right = UUID()
        let source = PackagePurchaseAccount.group(scenario.group)
        try first.store.movePackageCredit(from: source, to: fixture.clientID, package: scenario.package,
            sessions: 1, expectedBalance: 1, id: left)
        try second.store.movePackageCredit(from: source, to: fixture.recipientID, package: scenario.package,
            sessions: 1, expectedBalance: 1, id: right)
        let allIDs = scenario.ids.union([left, right])
        #expect(try snapshot(first.store).credits.applied.intersection(allIDs) == [scenario.b, left])
        #expect(try snapshot(second.store).credits.applied.intersection(allIDs) == [scenario.b, right])
        let leftEnvelope = try #require(try await fixture.upload(first).only)
        let rightEnvelope = try #require(try await fixture.upload(second).only)
        let newReceipts = [leftEnvelope, rightEnvelope]
        #expect(newReceipts.map(\.operation.id) == [left, right])
        let entries = try newReceipts.map { try PracticeLedgerSyncWire.decode($0).entry }
        for (entry, recipient) in zip(entries, [fixture.clientID, fixture.recipientID]) {
            guard case .packageCreditMove(let move) = entry.fact else { throw AttendanceError.invalidEntry }
            #expect(move.recipientID == recipient && move.sourceGroupID == scenario.group)
            #expect(move.allocations == [scenario.purchase: 1] && move.assignmentDecisions == [scenario.purchase: [baseID]])
        }

        let chooser = firstChooses ? first : second
        let peer = firstChooses ? second : first
        let keeping = firstChooses ? right : left
        try await fixture.fetch([keeping], on: chooser)
        let current = try #require(chooser.store.groupCreditAssignmentConflicts().only)
        #expect(current.availableSessions == 1 && current.decisionIDs.isEmpty && current.remainderBaseIDs == [baseID])
        #expect(!current.allowsMultipleAssignments && current.useIDs.isEmpty)
        #expect(Set(current.options.map(\.id)) == [left, right])
        #expect(current.options.allSatisfy { $0.canKeep })
        #expect(try snapshot(chooser.store).credits.applied.intersection(allIDs) == [scenario.b])
        let open = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 3)
        #expect(try open.groupCreditAssignmentConflicts() == [current])

        let decisionID = UUID()
        let decision = try chooser.store.resolveGroupCreditAssignment(current, keeping: keeping, id: decisionID)
        #expect(decision.remainderBaseIDs == [baseID] && decision.dependencies == [left, right, scenario.purchase, baseID])
        #expect(decision.keptAssignmentIDs == [keeping] && decision.assignmentIDs == [left, right])
        #expect(decision.releasedUses == nil && decision.mixedPayment == nil)
        let pending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 3)
        let pendingIDs = try await pending.db.read { db in try UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(pendingIDs == [decisionID])
        let decisionEnvelope = try #require(try await fixture.upload(chooser).only)
        #expect(try PracticeLedgerSyncWire.decode(decisionEnvelope).entry.fact == .resolveGroupCreditAssignment(decision))
        try await fixture.fetch([decisionID], on: peer)
        #expect(try snapshot(peer.store).byID[decisionID] == nil)
        try await fixture.fetch([firstChooses ? left : right], on: peer)

        func check(_ store: PracticeStore) throws {
            let state = try snapshot(store)
            #expect(state.credits.applied.intersection(allIDs) == [scenario.b, keeping])
            #expect(state.credits.reserved[scenario.purchase] == 2)
            #expect(state.byID[baseID]?.fact == .resolveGroupCreditAssignment(base))
            #expect(state.byID[decisionID]?.fact == .resolveGroupCreditAssignment(decision))
            #expect(state.soloPackageClaims[scenario.b] == 1)
            for entry in entries { #expect(state.byID[entry.id] == entry) }
            let paid = try store.attendanceReview(appointmentID: appointment.id)
            #expect(paid.headIDs == [paymentID] && paid.decision == preview)
            #expect(try store.groupCreditAssignmentConflicts().isEmpty)
        }
        try check(pending)
        for device in [first, second] {
            try check(device.store)
            try fixture.checkRetained(scenario.envelopes + [baseEnvelope, payment, decisionEnvelope] + newReceipts, on: device)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: peer.store, expectedRemainingSessions: 3)
        for device in [restored.first, restored.second] { try check(device.store) }
        let later = try restored.edit(restored.first) { $0.email = DevelopmentProfileCloudFixture.independentEmail }
        #expect(try await restored.upload(restored.first).map(\.operation.id) == [later])
        try await restored.fetch([later], on: restored.second)
        #expect(try restored.second.store.clientProfile(id: fixture.clientID).details.email ==
                DevelopmentProfileCloudFixture.independentEmail)
        try check(restored.second.store)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [true, false])
    func eitherPeerKeepsAValidExactPair(firstChooses: Bool) async throws {
        let scenario = try await Scenario()
        let fixture = scenario.fixture
        let chooser = firstChooses ? fixture.first : fixture.second
        let peer = firstChooses ? fixture.second : fixture.first
        if firstChooses {
            try await fixture.fetch([scenario.b], on: chooser)
            try await fixture.fetch([scenario.a], on: peer)
        } else {
            try await fixture.fetch([scenario.a, scenario.c], on: chooser)
        }
        let review = try checkOpen(scenario, on: chooser.store)
        let restoredOpen = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 4)
        #expect(try checkOpen(scenario, on: restoredOpen) == review)

        #expect(throws: AttendanceError.invalidEntry) {
            try chooser.store.resolveGroupCreditAssignments(review, keeping: [])
        }
        #expect(throws: GroupPurchaseEditError.sessionsInUse) {
            try chooser.store.resolveGroupCreditAssignments(review, keeping: scenario.ids)
        }
        #expect(throws: GroupPurchaseEditError.sessionsInUse) {
            try chooser.store.resolveGroupCreditAssignments(review, keeping: [UUID()])
        }
        let kept: Set<UUID> = firstChooses ? [scenario.b, scenario.c] : [scenario.a, scenario.b]
        let decisionID = UUID()
        let exact = try chooser.store.resolveGroupCreditAssignments(review, keeping: kept, id: decisionID)
        #expect(exact.keptAssignmentIDs == kept && exact.assignmentIDs == scenario.ids)
        #expect(exact.purchaseID == scenario.purchase && exact.groupID == scenario.group)
        #expect(exact.observedUses.isEmpty && exact.predecessors.isEmpty && exact.releasedUses == nil && exact.mixedPayment == nil)
        #expect(try chooser.store.resolveGroupCreditAssignments(review, keeping: kept, id: decisionID) == exact)
        let local = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 4)
        try checkSettled(scenario, keeping: kept, on: local)
        let pending = try await local.db.read { db in try UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(pending == [decisionID])

        let envelope = try #require(try await fixture.upload(chooser).only)
        let wire = try PracticeLedgerSyncWire.decode(envelope)
        #expect(wire.id == decisionID && wire.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        #expect(wire.entry.fact == .resolveGroupCreditAssignment(exact))
        let closeID = UUID()
        try chooser.store.disbandGroup(chooser.store.previewGroupDisband(groupID: scenario.group), id: closeID)
        let closingEnvelope = try #require(try await fixture.upload(chooser).only)
        let closing = try PracticeGroupSync.Revision.decode(closingEnvelope, zone: .gmt)
        let credit = try #require(closing.disband?.credit)
        #expect(Set(credit.assignments) == kept)
        #expect(credit.observedIDs == scenario.ids.union([scenario.purchase, decisionID]))
        try await fixture.fetch([closeID], on: peer)
        #expect(try peer.store.clientGroups().map(\.id) == [scenario.group])
        try await fixture.fetch([decisionID], on: peer)
        let peerStore = peer.store
        let beforeDependency = try snapshot(peerStore)
        #expect(beforeDependency.byID[decisionID] == nil)
        try await fixture.fetch([firstChooses ? scenario.c : scenario.b], on: peer)
        for device in [chooser, peer] {
            try checkSettled(scenario, keeping: kept, on: device.store)
            #expect(try device.store.disbandedClientGroups().map(\.id) == [scenario.group])
            try fixture.checkRetained(scenario.envelopes + [envelope, closingEnvelope], on: device)
        }
        try await fixture.checkCaughtUp()
        let recovered = try await fixture.restore(from: peer.store, expectedRemainingSessions: 4)
        for device in [recovered.first, recovered.second] {
            try checkSettled(scenario, keeping: kept, on: device.store)
            #expect(try device.store.disbandedClientGroups().map(\.id) == [scenario.group])
        }
        let later = try recovered.edit(recovered.second) { $0.email = DevelopmentProfileCloudFixture.independentEmail }
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [later])
        try await recovered.fetch([later], on: recovered.first)
        #expect(try recovered.first.store.clientProfile(id: fixture.clientID).details.email ==
                DevelopmentProfileCloudFixture.independentEmail)
        try await recovered.checkCaughtUp()
    }

    @Test func competingSetsReopenAndASelectedRemainderSurvivesStaleDelivery() async throws {
        let scenario = try await Scenario()
        let fixture = scenario.fixture
        let first = fixture.first, second = fixture.second
        let d = UUID()
        try second.store.movePackageCredit(from: .group(scenario.group), to: fixture.recipientID,
            package: scenario.package, sessions: 1, expectedBalance: 1, id: d)
        #expect(try await fixture.upload(second).map(\.operation.id) == [d])
        try await fixture.fetch([scenario.b], on: first)
        let initial = try checkOpen(scenario, on: first.store)
        let firstChoice = UUID()
        let selectedOne = try first.store.resolveGroupCreditAssignments(initial, keeping: [scenario.a], id: firstChoice)
        #expect(selectedOne.keptAssignmentIDs == [scenario.a])
        try checkSettled(scenario, keeping: [scenario.a], on: first.store)
        #expect(try await fixture.upload(first).map(\.operation.id) == [firstChoice])
        let remainder = UUID()
        try first.store.movePackageCredit(from: .group(scenario.group), to: fixture.clientID,
            package: scenario.package, sessions: 1, expectedBalance: 1, id: remainder)
        let remainderWire = try #require(try await fixture.upload(first).only)
        guard case .packageCreditMove(let move) = try PracticeLedgerSyncWire.decode(remainderWire).entry.fact else {
            Issue.record("Expected ordinary assignment")
            return
        }
        #expect(move.allocations == [scenario.purchase: 1])
        #expect(move.assignmentDecisions == [scenario.purchase: [firstChoice]])

        try await fixture.fetch([remainder], on: second)
        #expect(try snapshot(second.store).byID[remainder] == nil)
        try await fixture.fetch([scenario.c, scenario.a], on: second)
        try await fixture.fetch([firstChoice], on: second)
        try await fixture.fetch([d], on: first)
        let expanded = try #require(first.store.groupCreditAssignmentConflicts().only)
        #expect(try second.store.groupCreditAssignmentConflicts() == [expanded])
        #expect(expanded.decisionIDs == [firstChoice] && expanded.useIDs == [remainder] && expanded.availableSessions == 1)
        #expect(Set(expanded.options.map(\.id)) == scenario.ids.union([d]))
        #expect(try snapshot(first.store).credits.applied.contains(remainder))
        #expect(throws: GroupPurchaseEditError.changed) {
            try first.store.resolveGroupCreditAssignments(initial, keeping: [scenario.c])
        }
        let choiceID = UUID(), rivalID = UUID()
        let later = try second.store.resolveGroupCreditAssignments(expanded, keeping: [scenario.b], id: choiceID)
        let rival = try first.store.resolveGroupCreditAssignments(expanded, keeping: [d], id: rivalID)
        #expect(later.assignmentIDs == scenario.ids.union([d]) && later.predecessors == [firstChoice])
        #expect(later.observedUses == [remainder] && later.keptAssignmentIDs == [scenario.b])
        #expect(rival.keptAssignmentIDs == [d])
        _ = try await fixture.upload(first)
        _ = try await fixture.upload(second)
        try await fixture.fetch([choiceID], on: first)
        try await fixture.fetch([rivalID], on: second)
        let reopened = try #require(first.store.groupCreditAssignmentConflicts().only)
        #expect(try second.store.groupCreditAssignmentConflicts() == [reopened])
        #expect(reopened.decisionIDs == [choiceID, rivalID] && reopened.useIDs == [remainder])
        let finalID = UUID()
        let final = try first.store.resolveGroupCreditAssignments(reopened, keeping: [scenario.b], id: finalID)
        #expect(final.predecessors == [choiceID, rivalID] && final.keptAssignmentIDs == [scenario.b])
        #expect(try await fixture.upload(first).map(\.operation.id) == [finalID])
        try await fixture.fetch([finalID], on: second)
        for device in [first, second] {
            let state = try snapshot(device.store)
            #expect(state.credits.applied.intersection(scenario.ids.union([d, remainder])) == [scenario.b, remainder])
            #expect(state.credits.reserved[scenario.purchase] == 2)
            #expect(try device.store.groupCreditAssignmentConflicts().isEmpty)
        }
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: second.store, expectedRemainingSessions: 4)
        for device in [restored.first, restored.second] {
            let state = try snapshot(device.store)
            #expect(state.credits.applied.intersection(scenario.ids.union([d, remainder])) == [scenario.b, remainder])
            #expect(state.byID[finalID]?.fact == .resolveGroupCreditAssignment(final))
        }
        let before = try restored.second.store.packagePurchaseVersion(id: scenario.purchase)
        let purchase = try #require(before.purchase)
        let increased = try #require(purchase.corrected(date: purchase.date, package: purchase.package, sessions: 3,
            planID: purchase.planID, planName: purchase.planName, suggestedPrice: nil, overrides: .init()))
        let increaseID = UUID()
        _ = try restored.second.store.revisePackagePurchase(id: scenario.purchase, to: increased, ifCurrent: before, operationID: increaseID)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [increaseID])
        try await restored.fetch([increaseID], on: restored.first)
        for device in [restored.first, restored.second] {
            let state = try snapshot(device.store)
            #expect(state.credits.applied.intersection(scenario.ids.union([d, remainder])) == [scenario.b, remainder])
            #expect(state.credits.reserved[scenario.purchase] == 2)
            #expect(state.credits.records[scenario.purchase]?.purchase.sessions == 3)
            #expect(try device.store.groupCreditAssignmentConflicts().isEmpty)
        }
        let additional = UUID()
        try restored.first.store.movePackageCredit(from: .group(scenario.group), to: fixture.recipientID,
            package: scenario.package, sessions: 1, expectedBalance: 1, id: additional)
        let addedEnvelope = try #require(try await restored.upload(restored.first).only)
        guard case .packageCreditMove(let added) = try PracticeLedgerSyncWire.decode(addedEnvelope).entry.fact else {
            Issue.record("Expected ordinary assignment of only the added session")
            return
        }
        #expect(added.allocations == [scenario.purchase: 1])
        #expect(added.purchaseRevisions == [scenario.purchase: [increaseID]])
        #expect(added.assignmentDecisions == [scenario.purchase: [finalID]])
        try await restored.fetch([additional], on: restored.second)
        for device in [restored.first, restored.second] {
            let state = try snapshot(device.store)
            #expect(state.credits.applied.intersection(scenario.ids.union([d, remainder, additional])) ==
                [scenario.b, remainder, additional])
            #expect(state.credits.reserved[scenario.purchase] == 3)
            #expect(try device.store.groupCreditAssignmentConflicts().isEmpty)
        }
        try await restored.checkCaughtUp()
    }

    private func checkOpen(_ scenario: Scenario, on store: PracticeStore) throws -> GroupCreditAssignmentConflict {
        let review = try #require(store.groupCreditAssignmentConflicts().only)
        #expect(review.purchaseID == scenario.purchase && review.groupID == scenario.group)
        #expect(review.allowsMultipleAssignments && review.availableSessions == 2)
        #expect(Set(review.options.map(\.id)) == scenario.ids)
        for option in review.options {
            #expect(option.canKeep && option.sessions == 1 && option.visitsNeedingPayment.isEmpty)
        }
        let state = try snapshot(store)
        #expect(state.credits.applied.isDisjoint(with: scenario.ids))
        #expect(state.credits.reserved[scenario.purchase] == 2)
        return review
    }

    private func checkSettled(_ scenario: Scenario, keeping ids: Set<UUID>, on store: PracticeStore) throws {
        let state = try snapshot(store)
        #expect(state.credits.applied.intersection(scenario.ids) == ids)
        #expect(state.credits.reserved[scenario.purchase] == ids.count)
        #expect(try store.groupCreditAssignmentConflicts().isEmpty)
        for entry in scenario.entries { #expect(state.byID[entry.id] == entry) }
    }

    private func snapshot(_ store: PracticeStore) throws -> LedgerSnapshot {
        try store.db.read { try store.ledgerSnapshot($0) }
    }

    @MainActor
    private struct Scenario {
        let fixture: DevelopmentProfileCloudFixture
        let group: UUID
        let purchase = UUID()
        let package = GroupPackage(duration: 60, people: 2)
        let a = UUID(), b = UUID(), c = UUID()
        var ids: Set<UUID> { [a, b, c] }
        let envelopes: [PracticeSyncStoredOperation]
        let entries: [LedgerEntry]

        init() async throws {
            let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
            self.fixture = fixture
            let first = fixture.first, second = fixture.second
            let third = try #require(fixture.thirdClientID)
            let saved = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID, third],
                                                          defaults: .init(duration: 60))
            group = saved.id
            let account = PackagePurchaseAccount.group(group)
            let quote = try #require(first.store.packagePurchaseOffer(for: account)
                .quote(package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
            try first.store.recordPackagePurchase(quote, for: account, id: purchase)
            let setup = try await fixture.upload(first)
            #expect(Set(setup.map(\.operation.id)) == [saved.revisionID, purchase])
            try await fixture.fetch(setup.map(\.operation.id), on: second)
            try first.store.movePackageCredit(from: account, to: fixture.clientID, package: package,
                                              sessions: 1, expectedBalance: 2, id: a)
            let aEnvelope = try await fixture.upload(first)
            try first.store.movePackageCredit(from: account, to: fixture.recipientID, package: package,
                                              sessions: 1, expectedBalance: 1, id: c)
            let cEnvelope = try await fixture.upload(first)
            try second.store.movePackageCredit(from: account, to: third, package: package,
                                               sessions: 1, expectedBalance: 2, id: b)
            let bEnvelope = try await fixture.upload(second)
            #expect(aEnvelope.map(\.operation.id) == [a])
            #expect(bEnvelope.map(\.operation.id) == [b])
            #expect(cEnvelope.map(\.operation.id) == [c])
            envelopes = aEnvelope + bEnvelope + cEnvelope
            entries = try envelopes.map { try PracticeLedgerSyncWire.decode($0).entry }
            for (entry, recipient) in zip(entries, [fixture.clientID, third, fixture.recipientID]) {
                guard case .packageCreditMove(let move) = entry.fact else {
                    throw AttendanceError.invalidEntry
                }
                #expect(move.sourceGroupID == group && move.recipientID == recipient && move.package == package)
                #expect(move.allocations == [purchase: 1] && move.assignmentDecisions.isEmpty)
            }
        }
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
