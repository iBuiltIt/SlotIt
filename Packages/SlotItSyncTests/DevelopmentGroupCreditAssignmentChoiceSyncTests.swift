import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupCreditAssignmentChoiceSyncTests {
    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOtherAssignmentAfterOfflineChoices(keepSame: Bool, firstResolves: Bool) async throws {
        let initial = try await setUp()
        let fixture = initial.fixture
        let (left, right) = try await competingAssignments(initial)
        try await fixture.fetch([right.operation.id], on: fixture.first)
        try await fixture.fetch([left.operation.id], on: fixture.second)
        let held = try comparison(on: fixture.first.store, in: initial, assignments: [left.operation.id, right.operation.id])
        #expect(try fixture.second.store.groupCreditAssignmentConflicts() == [held])
        #expect(held.options.allSatisfy { $0.canKeep })
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.first.store.resolveGroupCreditAssignment(held, keeping: right.operation.id, id: initial.group.revisionID)
        }
        try checkBalances(fixture.first.store, in: initial, selected: nil)
        try checkBalances(fixture.second.store, in: initial, selected: nil)
        try await fixture.checkCaughtUp()

        let opened = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: 4)
        #expect(try opened.first.store.groupCreditAssignmentConflicts() == [held])
        #expect(try opened.second.store.groupCreditAssignmentConflicts() == [held])
        let firstChosen = right.operation.id
        let secondChosen = keepSame ? right.operation.id : left.operation.id
        let first = try await decide(held, keeping: firstChosen, on: opened.first, in: opened, remaining: 4)
        let second = try await decide(held, keeping: secondChosen, on: opened.second, in: opened, remaining: 4)
        let deliveries = [(opened.first, second), (opened.second, first)]
        for (peer, receipt) in firstResolves ? deliveries : Array(deliveries.reversed()) {
            try await opened.fetch([receipt.operation.id, receipt.operation.id], on: peer)
            try opened.checkRetained([first, second], on: peer)
            try checkBalances(peer.store, in: initial, selected: keepSame ? fixture.clientID : nil)
        }
        #expect(try await opened.upload(opened.first) == [first])
        #expect(try await opened.upload(opened.second) == [second])
        try await opened.checkCaughtUp()

        let completed: DevelopmentProfileCloudFixture
        let winner: UUID
        let discarded: PracticeSyncStoredOperation
        if keepSame {
            #expect(try opened.first.store.groupCreditAssignmentConflicts().isEmpty)
            #expect(try opened.second.store.groupCreditAssignmentConflicts().isEmpty)
            winner = fixture.clientID
            discarded = left
            completed = try await opened.restore(from: opened.first.store, expectedRemainingSessions: 4)
        } else {
            let reopened = try #require(try opened.first.store.groupCreditAssignmentConflicts().first)
            #expect(try opened.second.store.groupCreditAssignmentConflicts() == [reopened])
            #expect(reopened.options == held.options)
            #expect(reopened.decisionIDs == [first.operation.id, second.operation.id])
            let restored = try await opened.restore(from: firstResolves ? opened.first.store : opened.second.store, expectedRemainingSessions: 4)
            let chooser = firstResolves ? restored.first : restored.second
            let recipient = firstResolves ? restored.second : restored.first
            #expect(try chooser.store.groupCreditAssignmentConflicts() == [reopened])
            #expect(try recipient.store.groupCreditAssignmentConflicts() == [reopened])
            let kept = firstResolves ? left : right
            winner = firstResolves ? fixture.recipientID : fixture.clientID
            discarded = firstResolves ? right : left
            let settled = try await decide(reopened, keeping: kept.operation.id, on: chooser, in: restored, remaining: 4)
            try await restored.fetch([settled.operation.id], on: recipient)
            #expect(try recipient.store.groupCreditAssignmentConflicts().isEmpty)
            #expect(try await restored.upload(chooser) == [settled])
            try await restored.checkCaughtUp()
            completed = try await restored.restore(from: recipient.store, expectedRemainingSessions: 4)
        }

        let retained = try PracticeLedgerSyncWire.decode(discarded).entry
        let rejectedRecipient = try #require(retained.clientID)
        let log = try #require(try completed.first.store.sessionLog(for: rejectedRecipient).first { $0.id == .transaction(retained.id) })
        #expect(log.transferWasReleased)
        let further = UUID()
        try completed.second.store.movePackageCredit(from: .group(initial.group.id), to: rejectedRecipient,
            package: initial.independent, sessions: 1, expectedBalance: 1, id: further)
        let next = try await completed.upload(completed.second)
        #expect(next.map(\.operation.id) == [further])
        guard case .packageCreditMove(let move) = try PracticeLedgerSyncWire.decode(#require(next.first)).entry.fact
        else { Issue.record("The independent assignment must stay available after recovery"); return }
        #expect(move.allocations == [initial.independentReceipt: 1])
        try await completed.fetch([further], on: completed.first)
        try checkBalances(completed.first.store, in: initial, selected: winner, independentRemaining: 0)
        #expect(try completed.first.store.groupCreditAssignmentConflicts().isEmpty)
        try await completed.checkCaughtUp()
    }

    @Test func aLatePaidUseReopensAnUnsafeEarlierAssignmentChoice() async throws {
        let initial = try await setUp()
        let fixture = initial.fixture
        let (used, unused) = try await competingAssignments(initial)
        let visit = try fixture.first.store.book(clientID: fixture.recipientID,
            at: .init(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60))
        let booking = try #require(try await fixture.upload(fixture.first).first)
        let input = AttendanceInput(.attended)
        let debit = try #require(try fixture.first.store.previewAttendance(input, appointmentID: visit.id).proposed)
        #expect(debit.packagePayment == .prepaid(used.operation.id))
        let debitID = UUID()
        try fixture.first.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [booking.operation.id],
                                                 expectedDecision: debit, id: debitID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [debitID])

        try await fixture.fetch([used.operation.id], on: fixture.second)
        let earlyReview = try comparison(on: fixture.second.store, in: initial, assignments: [used.operation.id, unused.operation.id])
        let unsafe = try await decide(earlyReview, keeping: unused.operation.id, on: fixture.second, in: fixture, remaining: 4)
        try await fixture.fetch([unsafe.operation.id, unused.operation.id], on: fixture.first)
        try await fixture.fetch([debitID, booking.operation.id], on: fixture.second)
        #expect(try await fixture.upload(fixture.second) == [unsafe])
        let reopened = try comparison(on: fixture.first.store, in: initial, assignments: [used.operation.id, unused.operation.id])
        #expect(try fixture.second.store.groupCreditAssignmentConflicts() == [reopened])
        #expect(reopened.decisionIDs == [unsafe.operation.id] && reopened.useIDs == [debitID])
        #expect(reopened.options.allSatisfy { $0.canKeep })
        #expect(reopened.options.first { $0.id == unused.operation.id }?.visitsNeedingPayment.map(\.id) == [visit.id])
        for peer in [fixture.first, fixture.second] {
            #expect(throws: GroupPurchaseEditError.changed) {
                try peer.store.resolveGroupCreditAssignment(earlyReview, keeping: unused.operation.id)
            }
            let paid = try peer.store.attendanceReview(appointmentID: visit.id)
            #expect(paid.decision == debit && paid.headIDs == [debitID] && !paid.hasLedgerConflict)
        }
        try await fixture.checkCaughtUp()

        let open = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: 3)
        #expect(try open.first.store.groupCreditAssignmentConflicts() == [reopened])
        let safe = try await decide(reopened, keeping: unused.operation.id, on: open.second, in: open, remaining: 4)
        try await open.fetch([safe.operation.id], on: open.first)
        #expect(try await open.upload(open.second) == [safe])
        #expect(try open.first.store.groupCreditAssignmentConflicts().isEmpty)
        let after = try open.first.store.attendanceReview(appointmentID: visit.id)
        #expect(after.decision?.kind == .attended && after.decision?.packagePayment == .needsPayment)
        #expect(after.headIDs == [debitID] && !after.hasLedgerConflict)
        let log = try open.first.store.sessionLog(for: fixture.recipientID, includingCharges: true)
        #expect(log.filter { $0.id == .payment(visit.id, isGroupPayer: false) }.count == 1)
        try await open.checkCaughtUp()

        let restored = try await open.restore(from: open.first.store, expectedRemainingSessions: 4)
        let onward = UUID()
        try restored.first.store.movePackageCredit(from: .group(initial.group.id), to: fixture.clientID,
            package: initial.independent, sessions: 1, expectedBalance: 1, id: onward)
        #expect(try await restored.upload(restored.first).map(\.operation.id) == [onward])
        try await restored.fetch([onward], on: restored.second)
        #expect(try restored.second.store.attendanceReview(appointmentID: visit.id) == after)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func choosingAWholeAssignmentLeavesOnlyItsUnassignedRemainder(firstChooses: Bool) async throws {
        let initial = try await setUp(creditSessions: 3)
        let fixture = initial.fixture
        let (left, right) = try await competingAssignments(initial, sessions: 2)
        try await fixture.fetch([right.operation.id], on: fixture.first)
        try await fixture.fetch([left.operation.id], on: fixture.second)
        let review = try comparison(on: fixture.first.store, in: initial, assignments: [left.operation.id, right.operation.id], requested: 2)
        #expect(try fixture.second.store.groupCreditAssignmentConflicts() == [review])
        try checkBalances(fixture.first.store, in: initial, selected: nil)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: 6)
        let chooser = firstChooses ? restored.first : restored.second
        let rival = firstChooses ? restored.second : restored.first
        let kept = firstChooses ? right.operation.id : left.operation.id
        let winner = firstChooses ? fixture.clientID : fixture.recipientID
        let other = firstChooses ? fixture.recipientID : fixture.clientID
        #expect(try chooser.store.groupCreditAssignmentConflicts() == [review])
        let choice = try await decide(review, keeping: kept, on: chooser, in: restored, remaining: 6)
        #expect(try chooser.store.groupPackages(groupID: initial.group.id).balances[initial.package] == 1)
        #expect(try chooser.store.soloPackages(clientID: winner).balances[initial.package] == 2)
        #expect(try chooser.store.soloPackages(clientID: other).balances[initial.package, default: 0] == 0)
        let remainder = UUID()
        try chooser.store.movePackageCredit(from: .group(initial.group.id), to: other, package: initial.package,
                                          sessions: 1, expectedBalance: 1, id: remainder)
        let sent = try await restored.upload(chooser)
        let followUp = try #require(sent.first { $0.operation.id == remainder })
        guard case .packageCreditMove(let move) = try PracticeLedgerSyncWire.decode(followUp).entry.fact
        else { throw AttendanceError.invalidEntry }
        #expect(move.allocations == [initial.receipt: 1] && move.assignmentDecisions == [initial.receipt: [choice.operation.id]])
        try await restored.fetch([remainder], on: rival)
        #expect(try rival.store.ledgerHistory().allSatisfy { $0.id != remainder })
        #expect(try rival.store.groupCreditAssignmentConflicts() == [review])
        try await restored.fetch([choice.operation.id], on: rival)
        #expect(try rival.store.groupCreditAssignmentConflicts().isEmpty)
        #expect(try rival.store.groupPackages(groupID: initial.group.id).balances[initial.package, default: 0] == 0)
        #expect(try rival.store.soloPackages(clientID: winner).balances[initial.package] == 2)
        #expect(try rival.store.soloPackages(clientID: other).balances[initial.package] == 1)
        try await restored.checkCaughtUp()
    }

    @Test func compatibleAssignmentsCanBothUseTheSameMultiUnitReceipt() async throws {
        let initial = try await setUp(creditSessions: 4)
        let fixture = initial.fixture
        let (left, right) = try await competingAssignments(initial, sessions: 2)
        try await fixture.fetch([right.operation.id], on: fixture.first)
        try await fixture.fetch([left.operation.id], on: fixture.second)
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.groupCreditAssignmentConflicts().isEmpty)
            #expect(try peer.store.groupPackages(groupID: initial.group.id).balances[initial.package, default: 0] == 0)
            for client in [fixture.clientID, fixture.recipientID] {
                #expect(try peer.store.soloPackages(clientID: client).balances[initial.package] == 2)
            }
        }
        try await fixture.checkCaughtUp()
    }

    @Test func aCompatibleRemainderSurvivesOpposingAssignmentChoices() async throws {
        let initial = try await setUp(creditSessions: 3)
        let fixture = initial.fixture
        let (left, right) = try await competingAssignments(initial, sessions: 2)
        try await fixture.fetch([right.operation.id], on: fixture.first)
        try await fixture.fetch([left.operation.id], on: fixture.second)
        let review = try comparison(on: fixture.first.store, in: initial, assignments: [left.operation.id, right.operation.id], requested: 2)
        let first = try await decide(review, keeping: right.operation.id, on: fixture.first, in: fixture, remaining: 6)
        let second = try await decide(review, keeping: left.operation.id, on: fixture.second, in: fixture, remaining: 6)
        let remainder = UUID()
        try fixture.first.store.movePackageCredit(from: .group(initial.group.id), to: fixture.recipientID, package: initial.package,
                                                sessions: 1, expectedBalance: 1, id: remainder)
        let queued = try await fixture.upload(fixture.first)
        #expect(Set(queued.map(\.operation.id)) == [first.operation.id, remainder])
        try await fixture.fetch([remainder], on: fixture.second)
        #expect(try fixture.second.store.ledgerHistory().allSatisfy { $0.id != remainder })
        try await fixture.fetch([first.operation.id], on: fixture.second)
        try await fixture.fetch([second.operation.id], on: fixture.first)
        #expect(try await fixture.upload(fixture.second) == [second])
        let reopened = try comparison(on: fixture.second.store, in: initial, assignments: [left.operation.id, right.operation.id], requested: 2)
        #expect(reopened.useIDs == [remainder])
        for peer in [fixture.first, fixture.second] {
            #expect(try peer.store.groupCreditAssignmentConflicts() == [reopened])
            #expect(reopened.options.allSatisfy { $0.canKeep })
            #expect(try peer.store.soloPackages(clientID: fixture.recipientID).balances[initial.package] == 1)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: 6)
        #expect(try restored.second.store.groupCreditAssignmentConflicts() == [reopened])
        let settled = try await decide(reopened, keeping: right.operation.id, on: restored.second, in: restored, remaining: 6)
        try await restored.fetch([settled.operation.id], on: restored.first)
        #expect(try await restored.upload(restored.second) == [settled])
        #expect(try restored.first.store.groupCreditAssignmentConflicts().isEmpty)
        #expect(try restored.first.store.soloPackages(clientID: fixture.clientID).balances[initial.package] == 2)
        #expect(try restored.first.store.soloPackages(clientID: fixture.recipientID).balances[initial.package] == 1)
        try await restored.checkCaughtUp()
    }

    private struct Setup {
        let fixture: DevelopmentProfileCloudFixture
        let group: ClientGroup
        let receipt: UUID
        let independentReceipt: UUID
        let creditSessions: Int
        let package = GroupPackage(duration: 60, people: 2)
        let independent = GroupPackage(duration: 60, people: 1)
    }

    private func setUp(creditSessions: Int = 1) async throws -> Setup {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
            defaults: .init(duration: 60, name: "Example credit group"))
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: fixture.second)
        let setup = Setup(fixture: fixture, group: group, receipt: UUID(), independentReceipt: UUID(), creditSessions: creditSessions)
        let account = PackagePurchaseAccount.group(group.id)
        let offer = try fixture.first.store.packagePurchaseOffer(for: account)
        for (id, package, sessions) in [(setup.receipt, setup.package, creditSessions), (setup.independentReceipt, setup.independent, 1)] {
            let quote = try #require(offer.quote(package, sessions: sessions, date: "2026-12-01"))
            #expect(try fixture.first.store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
        }
        #expect(Set(try await fixture.upload(fixture.first).map(\.operation.id)) == [setup.receipt, setup.independentReceipt])
        try await fixture.fetch([setup.independentReceipt, setup.receipt], on: fixture.second)
        return setup
    }

    private func competingAssignments(_ setup: Setup, sessions: Int = 1) async throws
        -> (PracticeSyncStoredOperation, PracticeSyncStoredOperation) {
        let fixture = setup.fixture
        let left = try #require(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"))
        let right = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000001"))
        let moves = [(fixture.first, left, fixture.recipientID), (fixture.second, right, fixture.clientID)]
        var receipts: [PracticeSyncStoredOperation] = []
        for (peer, id, recipient) in moves {
            try peer.store.movePackageCredit(from: .group(setup.group.id), to: recipient, package: setup.package,
                                              sessions: sessions, expectedBalance: setup.creditSessions, id: id)
            let envelopes = try await fixture.upload(peer)
            let envelope = try #require(envelopes.first)
            #expect(envelopes.map(\.operation.id) == [id])
            guard case .packageCreditMove(let move) = try PracticeLedgerSyncWire.decode(envelope).entry.fact
            else { throw AttendanceError.invalidEntry }
            #expect(move.allocations == [setup.receipt: sessions] && move.sourceGroupID == setup.group.id && move.recipientID == recipient)
            receipts.append(envelope)
        }
        return (receipts[0], receipts[1])
    }

    private func comparison(on store: PracticeStore, in setup: Setup, assignments: Set<UUID>, requested: Int = 1) throws
        -> GroupCreditAssignmentConflict {
        let conflicts = try store.groupCreditAssignmentConflicts()
        let review = try #require(conflicts.first)
        #expect(conflicts.count == 1 && review.groupID == setup.group.id && review.groupName == setup.group.roster.name)
        #expect(review.purchaseID == setup.receipt && review.purchaseDate == "2026-12-01" && review.package == setup.package)
        #expect(Set(review.options.map(\.id)) == assignments && review.options.allSatisfy { $0.sessions == requested })
        return review
    }

    private func checkBalances(_ store: PracticeStore, in setup: Setup, selected: UUID?, independentRemaining: Int = 1) throws {
        let balances = try store.groupPackages(groupID: setup.group.id).balances
        #expect(balances[setup.package, default: 0] == 0 && balances[setup.independent, default: 0] == independentRemaining)
        for client in [setup.fixture.clientID, setup.fixture.recipientID] {
            let personal = try store.soloPackages(clientID: client).balances
            #expect(personal[setup.package, default: 0] == (selected == client ? 1 : 0))
        }
    }

    private func decide(_ review: GroupCreditAssignmentConflict, keeping assignmentID: UUID,
                        on peer: DevelopmentProfileCloudFixture.Peer, in fixture: DevelopmentProfileCloudFixture,
                        remaining: Decimal) async throws -> PracticeSyncStoredOperation {
        let id = UUID()
        let choice = try peer.store.resolveGroupCreditAssignment(review, keeping: assignmentID, id: id)
        #expect(try peer.store.resolveGroupCreditAssignment(review, keeping: assignmentID, id: id) == choice)
        #expect(choice.keptAssignmentID == assignmentID && choice.predecessors == review.decisionIDs && choice.observedUses == review.useIDs)
        let pending = try await fixture.pending(peer)
        let envelope = try #require(pending.first)
        #expect(pending.map(\.operation.id) == [id] && envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        let row = try PracticeLedgerSyncWire.decode(envelope).entry
        #expect(row.clientID == nil && row.fact == .resolveGroupCreditAssignment(choice))
        let restored = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: remaining)
        let saved = try await restored.db.read { try PracticeLedgerSyncWire.stored(id, in: $0)?.payload }
        #expect(saved == Data(envelope.operation.payloadJSON.utf8))
        #expect(try await fixture.upload(peer, acknowledge: false) == pending)
        return envelope
    }
}
