import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentSpentGroupCreditAssignmentSyncTests {
    enum Route: CaseIterable, Sendable {
        case directAttendance, onwardAttendance, onwardOnly

        var movesOnward: Bool { self != .directAttendance }
        var hasVisit: Bool { self != .onwardOnly }
        var balance: Decimal { hasVisit ? 2 : 3 }
    }

    @Test(arguments: Route.allCases, [false, true])
    func eitherPeerCanKeepTheOtherSpentOrOnwardAssignment(route: Route, firstChooses: Bool) async throws {
        let scenario = try await setUp(route)
        let fixture = scenario.fixture
        let firstReview = try comparison(scenario, store: fixture.first.store)
        #expect(try fixture.second.store.groupCreditAssignmentConflicts() == [firstReview])
        for peer in [fixture.first, fixture.second] {
            try verifyOriginalFacts(scenario, store: peer.store)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: route.balance)
        let chooser = firstChooses ? restored.first : restored.second
        let other = firstChooses ? restored.second : restored.first
        let kept = firstChooses ? scenario.second : scenario.first
        let released = firstChooses ? scenario.first : scenario.second
        let review = try comparison(scenario, store: chooser.store)
        #expect(review == firstReview)
        let settlement = try await saveChoice(review, keeping: kept, settingAside: released, on: chooser, in: restored)
        let local = try restored.restoreLocal(from: chooser.store, expectedRemainingSessions: route.balance)
        try verifyClosed(scenario, on: local, kept: kept, released: released)
        #expect(try await ownPending(local) == [settlement.operation.id])
        #expect(try await restored.upload(chooser, acknowledge: false) == [settlement])
        try await restored.fetch([settlement.operation.id, settlement.operation.id], on: other)
        #expect(try await restored.upload(chooser) == [settlement])
        for peer in [chooser, other] {
            try verifyClosed(scenario, on: peer.store, kept: kept, released: released)
            try restored.checkRetained([settlement], on: peer)
        }
        try await restored.checkCaughtUp()

        let settled = try await restored.restore(from: other.store, expectedRemainingSessions: route.balance)
        let nextID = UUID()
        let client = released.visit?.appointment.client.id ?? released.recipient
        try settled.second.store.movePackageCredit(from: .group(scenario.groupID), to: client,
            package: DevelopmentProfileCloudFixture.package, sessions: 1, expectedBalance: 1, id: nextID)
        let next = try await settled.upload(settled.second)
        #expect(next.map(\.operation.id) == [nextID])
        guard case .packageCreditMove(let moved) = try fact(next.first) else { throw AttendanceError.invalidEntry }
        #expect(moved.allocations == [scenario.independentReceipt.id: 1])
        try await settled.fetch([nextID], on: settled.first)
        if let visit = released.visit {
            let line = try #require(try settled.first.store.reviewVisitPayment(for: visit.appointment).first)
            #expect(line.status == .needsPayment)
            guard case .solo(let preview)? = line.settlement else { throw AttendanceError.invalidEntry }
            let repayment = UUID()
            try settled.first.store.correctAttendance(appointmentID: preview.appointmentID, expectedHeads: preview.outcomeHeads,
                replacement: preview.replacement, note: "Applied prepaid session", expectedBookingHeads: preview.bookingHeads,
                expectedImpact: preview.impact, id: repayment)
            let sent = try await settled.upload(settled.first)
            #expect(sent.map(\.operation.id) == [repayment])
            try await settled.fetch([repayment], on: settled.second)
            for peer in [settled.first, settled.second] {
                let paid = try peer.store.attendanceReview(appointmentID: visit.appointment.id)
                #expect(paid.headIDs == [repayment] && paid.decision?.kind == .attended)
                #expect(paid.decision?.packagePayment == .prepaid(nextID))
                try checkReleaseAudit(peer.store, visit: visit, funding: released.fundingID)
                try verifyOriginalFacts(scenario, store: peer.store)
                #expect(try peer.store.groupCreditAssignmentConflicts().isEmpty)
            }
        }
        try await settled.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func opposingVotesReopenTheSameSpentAssignmentAndCanBeKeptAgain(firstChooses: Bool) async throws {
        let scenario = try await setUp(.directAttendance)
        let fixture = scenario.fixture
        let review = try comparison(scenario, store: fixture.first.store)
        let first = try await saveChoice(review, keeping: scenario.second, settingAside: scenario.first, on: fixture.first, in: fixture)
        let second = try await saveChoice(review, keeping: scenario.first, settingAside: scenario.second, on: fixture.second, in: fixture)
        #expect(try await fixture.upload(fixture.first) == [first])
        #expect(try await fixture.upload(fixture.second) == [second])
        try await fixture.fetch([second.operation.id], on: fixture.first)
        try await fixture.fetch([first.operation.id], on: fixture.second)
        let reopened = try comparison(scenario, store: fixture.first.store)
        #expect(reopened.decisionIDs == [first.operation.id, second.operation.id])
        #expect(reopened.options == review.options && reopened.useIDs == review.useIDs)
        #expect(try fixture.second.store.groupCreditAssignmentConflicts() == [reopened])
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: Route.directAttendance.balance)
        let chooser = firstChooses ? restored.first : restored.second
        let other = firstChooses ? restored.second : restored.first
        let kept = firstChooses ? scenario.first : scenario.second
        let released = firstChooses ? scenario.second : scenario.first
        let resolution = try await saveChoice(reopened, keeping: kept, settingAside: released, on: chooser, in: restored)
        let pending = try restored.restoreLocal(from: chooser.store, expectedRemainingSessions: Route.directAttendance.balance)
        try verifyClosed(scenario, on: pending, kept: kept, released: released)
        #expect(try await restored.upload(chooser) == [resolution])
        try await restored.fetch([resolution.operation.id], on: other)
        for peer in [chooser, other] { try verifyClosed(scenario, on: peer.store, kept: kept, released: released) }
        try await restored.checkCaughtUp()
    }

    @Test func anOnwardMoveWithIndependentFundingCannotBeSetAside() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 2)
        let owner = fixture.recipientID
        let rival = try #require(fixture.thirdClientID)
        let group = try fixture.first.store.createClientGroup(memberIDs: [owner, rival], defaults: .init(duration: 60, name: "Example pair"))
        let groupAccount = PackagePurchaseAccount.group(group.id)
        let personal = PackagePurchaseAccount.personal(owner)
        let package = GroupPackage(duration: 60, people: 2)
        let rootID = UUID(), personalID = UUID()
        for (account, id) in [(groupAccount, rootID), (personal, personalID)] {
            let offer = try fixture.first.store.packagePurchaseOffer(for: account)
            let quote = try #require(offer.quote(package, sessions: 1, date: "2026-12-01"))
            #expect(try fixture.first.store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
        }
        let setup = try await fixture.upload(fixture.first)
        #expect(Set(setup.map(\.operation.id)) == [group.revisionID, rootID, personalID])
        try await fixture.fetch(setup.map(\.operation.id), on: fixture.second)
        let assignment = UUID(), competitor = UUID(), onward = UUID()
        try fixture.first.store.movePackageCredit(from: groupAccount, to: owner, package: package, sessions: 1,
                                                  expectedBalance: 1, id: assignment)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [assignment])
        try fixture.first.store.movePackageCredit(from: personal, to: fixture.clientID, package: package,
                                                  sessions: 2, expectedBalance: 2, id: onward)
        let moved = try await fixture.upload(fixture.first)
        #expect(moved.map(\.operation.id) == [onward])
        let originalMove = try ledgerEntry(onward, in: moved)
        guard case .packageCreditMove(let move) = originalMove.fact else { throw AttendanceError.invalidEntry }
        #expect(move.allocations == [assignment: 1, personalID: 1])
        try fixture.second.store.movePackageCredit(from: groupAccount, to: rival, package: package, sessions: 1,
                                                   expectedBalance: 1, id: competitor)
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [competitor])
        try await fixture.fetch([competitor], on: fixture.first)
        try await fixture.fetch([onward, assignment], on: fixture.second)
        let held = try #require(try fixture.first.store.groupCreditAssignmentConflicts().first)
        #expect(try fixture.second.store.groupCreditAssignmentConflicts() == [held])
        #expect(held.useIDs == [onward] && held.options.filter { $0.canKeep }.map(\.id) == [assignment])
        #expect(throws: GroupPurchaseEditError.sessionsInUse) {
            try fixture.first.store.resolveGroupCreditAssignment(held, keeping: competitor)
        }
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 4)
        #expect(try restored.second.store.groupCreditAssignmentConflicts() == [held])
        let id = UUID()
        let chosen = try restored.second.store.resolveGroupCreditAssignment(held, keeping: assignment, id: id)
        #expect(chosen.observedUses == [onward] && chosen.releasedUses == nil)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [id])
        try await restored.fetch([id], on: restored.first)
        for peer in [restored.first, restored.second] {
            #expect(try peer.store.ledgerHistory().contains(originalMove))
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances[package] == 2)
            #expect(try peer.store.groupCreditAssignmentConflicts().isEmpty)
        }
        try await restored.checkCaughtUp()
    }

    private struct Visit {
        let appointment: Appointment
        let operationID: UUID
        let outcome: OutcomeOperation
        let envelope: PracticeSyncStoredOperation
        let booking: PracticeSyncStoredOperation

        var decision: AttendanceDecision? { outcome.decision }
    }

    private struct Branch {
        let recipient: UUID
        let assignment: PracticeSyncStoredOperation
        let onward: PracticeSyncStoredOperation?
        let visit: Visit?

        var assignmentID: UUID { assignment.operation.id }
        var fundingID: UUID { onward?.operation.id ?? assignmentID }
        var uses: Set<UUID> { Set([onward?.operation.id, visit?.operationID].compactMap { $0 }) }
        var envelopes: [PracticeSyncStoredOperation] { [assignment, onward, visit?.booking, visit?.envelope].compactMap { $0 } }
    }

    private struct Scenario {
        let fixture: DevelopmentProfileCloudFixture
        let groupID: UUID
        let groupReceipt: LedgerEntry
        let independentReceipt: LedgerEntry
        let independentVisit: Visit
        let first: Branch
        let second: Branch
    }

    private func setUp(_ route: Route) async throws -> Scenario {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 2)
        let firstRecipient = fixture.recipientID
        let secondRecipient = try #require(fixture.thirdClientID)
        let group = try fixture.first.store.createClientGroup(memberIDs: [firstRecipient, secondRecipient],
            defaults: .init(duration: 60, name: "Example pair"))
        let account = PackagePurchaseAccount.group(group.id)
        let package = GroupPackage(duration: 60, people: 2)
        let groupReceiptID = UUID(), independentReceiptID = UUID()
        let offer = try fixture.first.store.packagePurchaseOffer(for: account)
        for (receipt, shape) in [(groupReceiptID, package), (independentReceiptID, DevelopmentProfileCloudFixture.package)] {
            let quote = try #require(offer.quote(shape, sessions: 1, date: "2026-12-01"))
            #expect(try fixture.first.store.recordPackagePurchase(quote, for: account, id: receipt) == .recorded)
        }
        let setup = try await fixture.upload(fixture.first)
        #expect(Set(setup.map(\.operation.id)) == [group.revisionID, groupReceiptID, independentReceiptID])
        let groupReceipt = try ledgerEntry(groupReceiptID, in: setup)
        let independentReceipt = try ledgerEntry(independentReceiptID, in: setup)
        try await fixture.fetch(Array(setup.map(\.operation.id).reversed()), on: fixture.second)
        let independentVisit = try await attend(client: fixture.clientID, funding: fixture.purchaseID, minute: 780, on: fixture.first, in: fixture)
        try await fixture.fetch([independentVisit.operationID, independentVisit.booking.operation.id], on: fixture.second)

        let first = try await authorBranch(route, recipient: firstRecipient, onwardRecipient: secondRecipient, minute: 540,
            account: account, purchaseID: groupReceiptID, package: package, on: fixture.first, in: fixture)
        let second = try await authorBranch(route, recipient: secondRecipient, onwardRecipient: firstRecipient, minute: 660,
            account: account, purchaseID: groupReceiptID, package: package, on: fixture.second, in: fixture)
        try await fixture.fetch(Array(second.envelopes.map(\.operation.id).reversed()), on: fixture.first)
        try await fixture.fetch(first.envelopes.map(\.operation.id), on: fixture.second)
        return Scenario(fixture: fixture, groupID: group.id, groupReceipt: groupReceipt, independentReceipt: independentReceipt,
                        independentVisit: independentVisit, first: first, second: second)
    }

    private func authorBranch(_ route: Route, recipient: UUID, onwardRecipient: UUID, minute: Int,
                              account: PackagePurchaseAccount, purchaseID: UUID, package: GroupPackage,
                              on peer: DevelopmentProfileCloudFixture.Peer, in fixture: DevelopmentProfileCloudFixture) async throws -> Branch {
        let assignmentID = UUID()
        try peer.store.movePackageCredit(from: account, to: recipient, package: package, sessions: 1, expectedBalance: 1, id: assignmentID)
        let assigned = try await fixture.upload(peer)
        #expect(assigned.map(\.operation.id) == [assignmentID])
        let assignment = try #require(assigned.first)
        guard case .packageCreditMove(let move) = try fact(assignment) else { throw AttendanceError.invalidEntry }
        #expect(move.allocations == [purchaseID: 1])
        var onward: PracticeSyncStoredOperation?
        if route.movesOnward {
            let onwardID = UUID()
            try peer.store.movePackageCredit(from: .personal(recipient), to: onwardRecipient, package: package, sessions: 1,
                                             expectedBalance: 1, id: onwardID)
            let moved = try await fixture.upload(peer)
            #expect(moved.map(\.operation.id) == [onwardID])
            onward = try #require(moved.first)
            guard case .packageCreditMove(let move) = try fact(onward) else { throw AttendanceError.invalidEntry }
            #expect(move.allocations == [assignmentID: 1])
        }
        let visit = if route.hasVisit {
            Optional(try await attend(client: route.movesOnward ? onwardRecipient : recipient, funding: onward?.operation.id ?? assignmentID,
                                      minute: minute, on: peer, in: fixture))
        } else { nil as Visit? }
        return Branch(recipient: recipient, assignment: assignment, onward: onward, visit: visit)
    }

    private func attend(client: UUID, funding: UUID, minute: Int, on peer: DevelopmentProfileCloudFixture.Peer,
                        in fixture: DevelopmentProfileCloudFixture) async throws -> Visit {
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
        let appointment = try peer.store.book(clientID: client, at: time)
        let booking = try #require(try await fixture.upload(peer).first)
        let actual = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: minute + 5, zone: .gmt, duration: 55)
        let input = AttendanceInput(.attended, actual: actual)
        let expected = try #require(try peer.store.previewAttendance(input, appointmentID: appointment.id).proposed)
        #expect(expected.packagePayment == .prepaid(funding))
        let operationID = UUID()
        try peer.store.recordAttendance(input, appointmentID: appointment.id, expectedBookingHeads: [booking.operation.id],
                                        expectedDecision: expected, id: operationID)
        let sent = try await fixture.upload(peer)
        #expect(sent.map(\.operation.id) == [operationID])
        let envelope = try #require(sent.first)
        guard case .outcome(let recorded) = try fact(envelope) else { throw AttendanceError.invalidEntry }
        #expect(recorded.decision == expected)
        return Visit(appointment: appointment, operationID: operationID, outcome: recorded, envelope: envelope, booking: booking)
    }

    private func comparison(_ scenario: Scenario, store: PracticeStore) throws -> GroupCreditAssignmentConflict {
        let conflicts = try store.groupCreditAssignmentConflicts()
        #expect(conflicts.count == 1)
        let review = try #require(conflicts.first)
        #expect(review.purchaseID == scenario.groupReceipt.id && review.useIDs == scenario.first.uses.union(scenario.second.uses))
        for (kept, losing) in [(scenario.first, scenario.second), (scenario.second, scenario.first)] {
            let option = try #require(review.options.first { $0.id == kept.assignmentID })
            #expect(option.canKeep && option.releasedTransferCount == (losing.onward == nil ? 0 : 1))
            #expect(option.releasedUses == losing.uses)
            if let visit = losing.visit {
                let affected = try #require(option.visitsNeedingPayment.first)
                #expect(option.visitsNeedingPayment.count == 1 && affected.id == visit.appointment.id)
                #expect(affected.clientID == visit.appointment.client.id && affected.scheduled == visit.appointment.time)
                #expect(affected.actual == visit.decision?.actual)
            } else {
                #expect(option.visitsNeedingPayment.isEmpty)
            }
        }
        return review
    }

    private func saveChoice(_ review: GroupCreditAssignmentConflict, keeping kept: Branch, settingAside released: Branch,
                            on peer: DevelopmentProfileCloudFixture.Peer, in fixture: DevelopmentProfileCloudFixture) async throws
        -> PracticeSyncStoredOperation {
        let id = UUID()
        let saved = try peer.store.resolveGroupCreditAssignment(review, keeping: kept.assignmentID, id: id)
        #expect(try peer.store.resolveGroupCreditAssignment(review, keeping: kept.assignmentID, id: id) == saved)
        #expect(saved.releasedUses == released.uses && saved.observedUses == kept.uses.union(released.uses))
        #expect(saved.predecessors == review.decisionIDs)
        let pending = try await fixture.pending(peer)
        #expect(pending.map(\.operation.id) == [id])
        let envelope = try #require(pending.first)
        #expect(try fact(envelope) == .resolveGroupCreditAssignment(saved))
        return envelope
    }

    private func verifyClosed(_ scenario: Scenario, on store: PracticeStore, kept: Branch, released: Branch) throws {
        #expect(try store.groupCreditAssignmentConflicts().isEmpty)
        let credit = try store.db.read { db in try store.ledgerSnapshot(db) }
        #expect(credit.credits.applied.contains(kept.assignmentID) && !credit.credits.applied.contains(released.assignmentID))
        #expect(credit.releasedGroupCreditAssignments.contains(released.assignmentID))
        if let onward = kept.onward?.operation.id { #expect(credit.credits.applied.contains(onward)) }
        if let onward = released.onward?.operation.id {
            #expect(!credit.credits.applied.contains(onward) && credit.releasedGroupCreditAssignments.contains(onward))
        }
        if let visit = kept.visit {
            let paid = try store.attendanceReview(appointmentID: visit.appointment.id)
            #expect(paid.headIDs == [visit.operationID] && paid.decision == visit.decision && !paid.hasPendingOutcome)
            try checkCharge(store, visit: visit.appointment, payment: .prepaid(kept.fundingID))
        }
        if let visit = released.visit {
            let unpaid = try store.attendanceReview(appointmentID: visit.appointment.id)
            let projected = try #require(GroupCreditAssignmentDecision.paymentDueOutcome(try ledgerEntry(visit.operationID, in: [visit.envelope])))
            guard case .outcome(let expected) = projected.fact else { throw AttendanceError.invalidEntry }
            #expect(unpaid.headIDs == [visit.operationID] && unpaid.decision == expected.decision && !unpaid.hasPendingOutcome)
            #expect(credit.releasedGroupAssignmentPayments[visit.operationID] == [released.fundingID])
            try checkCharge(store, visit: visit.appointment, payment: .needsPayment)
            try checkReleaseAudit(store, visit: visit, funding: released.fundingID)
        }
        try verifyOriginalFacts(scenario, store: store)
    }

    private func verifyOriginalFacts(_ scenario: Scenario, store: PracticeStore) throws {
        let history = try store.ledgerHistory()
        #expect(history.contains(scenario.groupReceipt) && history.contains(scenario.independentReceipt))
        for branch in [scenario.first, scenario.second] {
            let expected = try [branch.assignment, branch.onward, branch.visit?.envelope].compactMap { envelope in
                try envelope.map { try PracticeLedgerSyncWire.decode($0).entry }
            }
            #expect(expected.allSatisfy(history.contains))
        }
        let independent = try store.attendanceReview(appointmentID: scenario.independentVisit.appointment.id)
        #expect(independent.headIDs == [scenario.independentVisit.operationID] && independent.decision == scenario.independentVisit.decision)
        #expect(try store.dailyValue(on: "2026-12-01").paymentsCollected == 13_000)
    }

    private func checkCharge(_ store: PracticeStore, visit: Appointment, payment: GroupAttendeePayment) throws {
        let rows = try store.sessionLog(for: visit.client.id, includingCharges: true).filter { $0.id == .payment(visit.id, isGroupPayer: false) }
        #expect(rows.count == 1)
        guard case .sessionCharge(_, _, let recorded, needsReview: false)? = rows.first?.activity else { throw AttendanceError.invalidEntry }
        #expect(recorded == payment)
    }

    private func checkReleaseAudit(_ store: PracticeStore, visit: Visit, funding: UUID) throws {
        let rows = try store.sessionLog(for: visit.appointment.client.id, includingCharges: true)
        let audit = rows.filter { $0.id == .releasedAssignmentCharge(visit.operationID, fundingID: funding, isGroupPayer: false) }
        #expect(audit.count == 1)
        guard case .releasedAssignmentCharge(_, let package, fundingID: let released)? = audit.first?.activity else {
            throw AttendanceError.invalidEntry
        }
        #expect(released == funding && package == .init(duration: 60, people: 2))
    }

    private func ownPending(_ store: PracticeStore) async throws -> Set<UUID> {
        try await store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }

    private func ledgerEntry(_ id: UUID, in operations: [PracticeSyncStoredOperation]) throws -> LedgerEntry {
        let envelope = try #require(operations.first { $0.operation.id == id })
        #expect(envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        return try PracticeLedgerSyncWire.decode(envelope).entry
    }

    private func fact(_ operation: PracticeSyncStoredOperation?) throws -> LedgerEntry.Fact {
        let envelope = try #require(operation)
        return try ledgerEntry(envelope.operation.id, in: [envelope]).fact
    }
}
