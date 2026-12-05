import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite
@MainActor
struct DevelopmentLateMixedGroupAssignmentSyncTests {
    typealias Scenario = DevelopmentMixedGroupAssignmentConcurrencyTests.Scenario
    typealias Visit = DevelopmentMixedGroupAssignmentConcurrencyTests.Visit

    enum VisitPosition: Sendable {
        case earlierTransfer, laterTransfer, direct
    }

    struct PaymentChoice: Sendable {
        let keepsTransferAssignment: Bool
        let unrelatedVisit: VisitPosition
        let assignedVisitForDirectChoice: VisitPosition?

        init(_ keepsTransferAssignment: Bool, _ unrelatedVisit: VisitPosition, _ assignedVisitForDirectChoice: VisitPosition? = nil) {
            self.keepsTransferAssignment = keepsTransferAssignment
            self.unrelatedVisit = unrelatedVisit
            self.assignedVisitForDirectChoice = assignedVisitForDirectChoice
        }

        static let cases: [Self] = [
            .init(false, .direct),
            .init(false, .earlierTransfer),
            .init(false, .laterTransfer),
            .init(true, .direct, .earlierTransfer),
            .init(true, .direct, .laterTransfer),
            .init(true, .earlierTransfer),
            .init(true, .laterTransfer),
        ]
    }

    @Test(arguments: [true, false], PaymentChoice.cases)
    func eitherDeviceSettlesEachExactAllocation(firstChooses: Bool, paymentChoice: PaymentChoice) async throws {
        let open = try await prepareOpenReview()
        let scenario = open.scenario
        let fixture = scenario.fixture
        let chooser = firstChooses ? fixture.first : fixture.second
        let receiver = firstChooses ? fixture.second : fixture.first
        let lateReceiver = try #require(scenario.lateReceiver)
        let selection = selectedVisits(paymentChoice, in: open)

        let openingCopy = try fixture.restoreLocal(from: receiver.store, expectedRemainingSessions: open.remainingSessions)
        try checkOpen(open, on: openingCopy)
        try expectInvalidSelections(open, selection: selection, on: chooser.store)
        #expect(try await fixture.pending(chooser).isEmpty)

        let choiceID = UUID()
        let decision = try save(open.review, selecting: selection, on: chooser.store, id: choiceID)
        try checkWitness(decision, selecting: selection, in: open)
        #expect(try save(open.review, selecting: selection, on: chooser.store, id: choiceID) == decision)
        let queued = try await fixture.pending(chooser)
        #expect(queued.map(\.operation.id) == [choiceID])
        let envelope = try #require(queued.first)
        #expect(envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        #expect(try PracticeLedgerSyncWire.decode(envelope).entry.fact == .resolveGroupCreditAssignment(decision))

        let pending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: selection.remainingSessions)
        try checkSettled(open, selecting: selection, decisionID: choiceID, exact: decision, on: pending)
        let pendingIDs = try await pending.db.read { db in try UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(pendingIDs == [choiceID])

        #expect(try await fixture.upload(chooser, acknowledge: false) == queued)
        try await fixture.fetch([choiceID], on: lateReceiver)
        #expect(try snapshot(lateReceiver.store).byID[choiceID] == nil)
        let prerequisiteIDs = [
            open.priorChoice.operation.id, open.directVisit.bookingID, scenario.transferAssignment,
            scenario.otherAssignment, scenario.transfer.id,
        ] + scenario.transferVisits.flatMap { [$0.payment.id, $0.bookingID] }
        try await fixture.fetch(prerequisiteIDs, on: lateReceiver)
        let waiting = try snapshot(lateReceiver.store)
        #expect(waiting.byID[open.priorChoice.operation.id] != nil)
        #expect(waiting.byID[open.directVisit.payment.id] == nil && waiting.byID[choiceID] == nil)
        try await fixture.fetch([open.directVisit.payment.id, choiceID], on: lateReceiver)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        #expect(try await fixture.upload(chooser) == queued)
        for peer in [chooser, receiver, lateReceiver] {
            try checkSettled(open, selecting: selection, decisionID: choiceID, exact: decision, on: peer.store)
            try fixture.checkRetained([open.priorChoice, envelope], on: peer)
            #expect(try await fixture.pendingInventory(peer).isEmpty)
        }
        let binding = fixture.binding
        let staged = try await lateReceiver.store.db.read { db in try PracticeBookingSyncEngineState.stagedReceipts(for: binding, in: db) }
        #expect(staged.isEmpty)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: receiver.store, expectedRemainingSessions: selection.remainingSessions)
        for peer in [restored.first, restored.second] {
            try checkSettled(open, selecting: selection, decisionID: choiceID, exact: decision, on: peer.store)
        }
        let later = try restored.edit(restored.second) { $0.email = DevelopmentProfileCloudFixture.independentEmail }
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [later])
        try await restored.fetch([later], on: restored.first)
        #expect(try restored.first.store.clientProfile(id: fixture.clientID).details.email ==
                DevelopmentProfileCloudFixture.independentEmail)
        try checkSettled(open, selecting: selection, decisionID: choiceID, exact: decision, on: restored.first.store)
        try await restored.checkCaughtUp()
    }

    @Test func differentUnrelatedVisitsReopenTheSameGroupChoice() async throws {
        let open = try await prepareOpenReview()
        let fixture = open.scenario.fixture
        let first = fixture.first, second = fixture.second
        let firstSelection = selectedVisits(.init(true, .earlierTransfer), in: open)
        let secondSelection = selectedVisits(.init(true, .laterTransfer), in: open)
        let firstID = UUID(), secondID = UUID()
        let firstDecision = try save(open.review, selecting: firstSelection, on: first.store, id: firstID)
        let secondDecision = try save(open.review, selecting: secondSelection, on: second.store, id: secondID)
        try checkWitness(firstDecision, selecting: firstSelection, in: open)
        try checkWitness(secondDecision, selecting: secondSelection, in: open)
        let firstReceipt = try await fixture.upload(first)
        let secondReceipt = try await fixture.upload(second)
        #expect(firstReceipt.map(\.operation.id) == [firstID] && secondReceipt.map(\.operation.id) == [secondID])
        try await fixture.fetch([secondID], on: first)
        try await fixture.fetch([firstID], on: second)

        let reopened = try #require(first.store.groupCreditAssignmentConflicts().first)
        #expect(reopened.decisionIDs == [firstID, secondID] && reopened.options == open.review.options)
        for peer in [first, second] {
            try checkOpen(open, review: reopened, on: peer.store)
            try fixture.checkRetained(firstReceipt + secondReceipt, on: peer)
        }
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: first.store, expectedRemainingSessions: open.remainingSessions)
        for peer in [restored.first, restored.second] { try checkOpen(open, review: reopened, on: peer.store) }

        let finalSelection = selectedVisits(.init(true, .direct, .laterTransfer), in: open)
        let finalID = UUID()
        let final = try save(reopened, selecting: finalSelection, on: restored.second.store, id: finalID)
        try checkWitness(final, selecting: finalSelection, in: open, predecessors: [firstID, secondID])
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [finalID])
        try await restored.fetch([finalID], on: restored.first)
        for peer in [restored.first, restored.second] {
            try checkSettled(open, selecting: finalSelection, decisionID: finalID, exact: final, on: peer.store)
            let state = try snapshot(peer.store)
            #expect(state.byID[firstID]?.fact == .resolveGroupCreditAssignment(firstDecision))
            #expect(state.byID[secondID]?.fact == .resolveGroupCreditAssignment(secondDecision))
        }
        try await restored.checkCaughtUp()
    }

    private struct OpenReview {
        let scenario: Scenario
        let directVisit: Visit
        let priorChoice: PracticeSyncStoredOperation
        let review: GroupCreditAssignmentConflict
        let rawEntries: [LedgerEntry]
        let remainingSessions: Decimal

        var visits: [Visit] { scenario.transferVisits + [directVisit] }
    }

    private struct Selection {
        let assignmentID: UUID
        let keepsTransferAssignment: Bool
        let unrelatedVisit: Visit
        let assignedVisit: Visit?
        let explicitAssignedVisit: Visit?
        let directVisitKeepsPayment: Bool
        let transferSessions: Int
        let activeFunding: [UUID: UUID]
        let remainingSessions: Decimal
    }

    private func prepareOpenReview() async throws -> OpenReview {
        let scenario = try await DevelopmentMixedGroupAssignmentConcurrencyTests().setUp(lateIndependentSpend: true)
        let fixture = scenario.fixture
        let directVisit = try #require(scenario.late)
        let earlierTransferVisit = try #require(scenario.transferVisits.first)
        let earlier = try #require(fixture.first.store.groupCreditAssignmentConflicts().first)
        let initial = try fixture.first.store.resolveGroupCreditAssignment(earlier, keeping: scenario.otherAssignment,
            keepingPaymentFor: earlierTransferVisit.appointment.id)
        #expect(initial.mixedPayment?.keptPaymentID == earlierTransferVisit.payment.id)
        #expect(try snapshot(fixture.first.store).partialGroupAssignmentTransferSessions == [scenario.transfer.id: 1])
        let priorEnvelopes = try await fixture.upload(fixture.first)
        let prior = try #require(priorEnvelopes.first)
        #expect(priorEnvelopes.map(\.operation.id) == [prior.operation.id])
        try await fixture.fetch([prior.operation.id], on: fixture.second)
        try await fixture.fetch([directVisit.payment.id, directVisit.bookingID], on: fixture.first)

        let review = try #require(fixture.first.store.groupCreditAssignmentConflicts().first)
        let before = try snapshot(fixture.first.store)
        let rawIDs = [scenario.groupReceipt, scenario.independentID, scenario.transferAssignment, scenario.otherAssignment, scenario.transfer.id]
            + (scenario.transferVisits + [directVisit]).map(\.payment.id)
        let raw = try rawIDs.map { id in try #require(before.byID[id]) }
        let originalAvailable = try fixture.first.store.prepareBackupExport().summary.remainingSessions
        let open = OpenReview(scenario: scenario, directVisit: directVisit, priorChoice: prior, review: review,
                              rawEntries: raw, remainingSessions: originalAvailable)
        for peer in [fixture.first, fixture.second] { try checkOpen(open, on: peer.store) }
        try await fixture.checkCaughtUp()
        return open
    }

    private func checkOpen(_ open: OpenReview, review reopened: GroupCreditAssignmentConflict? = nil, on store: PracticeStore) throws {
        let scenario = open.scenario
        let state = try snapshot(store)
        let review = reopened ?? open.review
        #expect(state.groupCreditAssignmentConflicts == [review])
        #expect(review.purchaseID == scenario.groupReceipt)
        if reopened == nil { #expect(review.decisionIDs == [open.priorChoice.operation.id]) }
        #expect(Set(review.options.map(\.id)) == [scenario.transferAssignment, scenario.otherAssignment])
        let candidates = Set(open.visits.map(\.appointment.id))
        let transferVisits = Set(scenario.transferVisits.map(\.appointment.id))
        for item in review.options {
            #expect(item.canKeep && item.directPaymentVisitID == open.directVisit.appointment.id)
            #expect(Set(item.mixedPaymentVisits.map(\.id)) == candidates)
            let assignedCandidates = Set(item.assignmentPaymentVisits.map(\.id))
            #expect(assignedCandidates == (item.id == scenario.transferAssignment ? transferVisits : []))
        }
        #expect(state.partialGroupAssignmentTransferSessions.isEmpty)
        #expect(!state.credits.applied.contains(scenario.transfer.id))
        for item in scenario.transferVisits {
            #expect(try store.attendanceReview(appointmentID: item.appointment.id).hasPendingOutcome)
        }
        let direct = try store.attendanceReview(appointmentID: open.directVisit.appointment.id)
        #expect(!direct.hasPendingOutcome && direct.headIDs == [open.directVisit.payment.id])
        #expect(direct.decision?.packagePayment == .prepaid(scenario.independentID))
        for original in open.rawEntries { #expect(state.byID[original.id] == original) }
        #expect(try store.prepareBackupExport().summary.remainingSessions == open.remainingSessions)
    }

    private func selectedVisits(_ choice: PaymentChoice, in open: OpenReview) -> Selection {
        let scenario = open.scenario
        let direct = open.directVisit
        func visit(at position: VisitPosition) -> Visit {
            switch position {
            case .earlierTransfer: scenario.transferVisits[0]
            case .laterTransfer: scenario.transferVisits[1]
            case .direct: direct
            }
        }
        let unrelated = visit(at: choice.unrelatedVisit)
        let explicitAssigned = choice.assignedVisitForDirectChoice.map(visit(at:))
        let assigned = choice.keepsTransferAssignment
            ? explicitAssigned ?? scenario.transferVisits.first { $0.payment.id != unrelated.payment.id }
            : nil
        let directKeepsPayment = unrelated.payment.id == direct.payment.id
        var active = [unrelated.payment.id: directKeepsPayment ? scenario.independentID : scenario.transfer.id]
        if let assigned { active[assigned.payment.id] = scenario.transfer.id }
        return .init(assignmentID: choice.keepsTransferAssignment ? scenario.transferAssignment : scenario.otherAssignment,
                     keepsTransferAssignment: choice.keepsTransferAssignment, unrelatedVisit: unrelated, assignedVisit: assigned,
                     explicitAssignedVisit: explicitAssigned, directVisitKeepsPayment: directKeepsPayment,
                     transferSessions: active.values.filter { $0 == scenario.transfer.id }.count,
                     activeFunding: active, remainingSessions: choice.keepsTransferAssignment ? 2 : 3)
    }

    private func expectInvalidSelections(_ open: OpenReview, selection: Selection, on store: PracticeStore) throws {
        let history = try store.ledgerHistory()
        #expect(throws: AttendanceError.invalidEntry) {
            try store.resolveGroupCreditAssignment(open.review, keeping: selection.assignmentID)
        }
        #expect(throws: AttendanceError.invalidEntry) {
            try store.resolveGroupCreditAssignment(open.review, keeping: selection.assignmentID, keepingPaymentFor: UUID())
        }
        let unrelated = selection.unrelatedVisit.appointment.id
        if selection.explicitAssignedVisit != nil {
            #expect(throws: AttendanceError.invalidEntry) {
                try store.resolveGroupCreditAssignment(open.review, keeping: selection.assignmentID, keepingPaymentFor: unrelated)
            }
            #expect(throws: AttendanceError.invalidEntry) {
                try store.resolveGroupCreditAssignment(open.review, keeping: selection.assignmentID, keepingPaymentFor: unrelated,
                                                       keepingAssignedPaymentFor: open.directVisit.appointment.id)
            }
        } else {
            #expect(throws: AttendanceError.invalidEntry) {
                try store.resolveGroupCreditAssignment(open.review, keeping: selection.assignmentID, keepingPaymentFor: unrelated,
                                                       keepingAssignedPaymentFor: open.scenario.transferVisits[0].appointment.id)
            }
        }
        #expect(try store.ledgerHistory() == history)
    }

    private func save(_ review: GroupCreditAssignmentConflict, selecting: Selection, on store: PracticeStore,
                      id: UUID) throws -> GroupCreditAssignmentDecision {
        try store.resolveGroupCreditAssignment(review, keeping: selecting.assignmentID,
            keepingPaymentFor: selecting.unrelatedVisit.appointment.id,
            keepingAssignedPaymentFor: selecting.explicitAssignedVisit?.appointment.id, id: id)
    }

    private func checkWitness(_ decision: GroupCreditAssignmentDecision, selecting selection: Selection, in open: OpenReview,
                              predecessors: Set<UUID>? = nil) throws {
        let scenario = open.scenario
        let witness = try #require(decision.mixedPaymentAllocation)
        let transferIDs = Set(scenario.transferVisits.map(\.payment.id))
        let paymentIDs = transferIDs.union([open.directVisit.payment.id])
        #expect(decision.purchaseID == scenario.groupReceipt && decision.keptAssignmentID == selection.assignmentID)
        #expect(decision.assignmentIDs == [scenario.transferAssignment, scenario.otherAssignment])
        #expect(decision.predecessors == (predecessors ?? [open.priorChoice.operation.id]))
        #expect(decision.observedUses == paymentIDs.union([scenario.transfer.id]))
        #expect(witness.transferID == scenario.transfer.id && witness.unrelatedFundingID == scenario.independentID)
        #expect(witness.assignedFundingID == scenario.transferAssignment && witness.directPaymentID == open.directVisit.payment.id)
        #expect(witness.transferPaymentIDs == transferIDs && witness.unrelatedPaymentID == selection.unrelatedVisit.payment.id)
        #expect(witness.assignedPaymentID == selection.assignedVisit?.payment.id)
        var releases = paymentIDs.subtracting(selection.activeFunding.keys)
        if selection.transferSessions == 0 { releases.insert(scenario.transfer.id) }
        #expect(decision.releasedUses == releases)
    }

    private func checkSettled(_ open: OpenReview, selecting selection: Selection, decisionID: UUID,
                              exact decision: GroupCreditAssignmentDecision, on store: PracticeStore) throws {
        let scenario = open.scenario
        let state = try snapshot(store)
        let transferID = scenario.transfer.id
        #expect(state.byID[decisionID]?.fact == .resolveGroupCreditAssignment(decision))
        for original in open.rawEntries { #expect(state.byID[original.id] == original) }
        #expect(state.groupCreditAssignmentConflicts.isEmpty)
        #expect(state.credits.applied.intersection([scenario.transferAssignment, scenario.otherAssignment]) == [selection.assignmentID])
        #expect(state.credits.applied.contains(transferID) == (selection.transferSessions > 0))
        #expect(state.credits.records[transferID]?.purchase.sessions == (selection.transferSessions > 0 ? selection.transferSessions : nil))
        #expect(state.partialGroupAssignmentTransferSessions[transferID] == (selection.transferSessions == 1 ? 1 : nil))
        #expect(state.credits.reserved[scenario.independentID, default: 0] == (selection.directVisitKeepsPayment ? 0 : 1))
        #expect(state.credits.reserved[scenario.transferAssignment, default: 0] == (selection.keepsTransferAssignment ? 1 : 0))
        #expect(state.soloPackageClaims[transferID, default: 0] == selection.transferSessions)
        #expect(state.soloPackageClaims[scenario.independentID, default: 0] == (selection.directVisitKeepsPayment ? 1 : 0))
        #expect(state.soloPackageClaims[scenario.transferAssignment, default: 0] == 0)
        #expect(state.soloPackageClaims[scenario.otherAssignment, default: 0] == 0)

        for item in open.visits {
            let review = try store.attendanceReview(appointmentID: item.appointment.id)
            #expect(review.headIDs == [item.payment.id] && !review.hasLedgerConflict && !review.hasPendingOutcome)
            #expect(review.decision?.kind == .attended)
            let active = selection.activeFunding[item.payment.id]
            #expect(review.decision?.packagePayment == (active.map(SoloPackagePayment.prepaid) ?? .needsPayment))
            let originalFunding = item.payment.id == open.directVisit.payment.id ? scenario.independentID : transferID
            let released = state.releasedGroupAssignmentPayments[item.payment.id, default: []]
            #expect(released == (active == nil ? [originalFunding] : []))
            let history = try store.sessionLog(for: item.appointment.client.id, includingCharges: true)
            let audit = history.filter {
                $0.id == .releasedAssignmentCharge(item.payment.id, fundingID: originalFunding, isGroupPayer: false)
            }
            #expect(audit.count == (active == nil ? 1 : 0))
        }
        let recipient = try #require(scenario.transfer.clientID)
        let history = try store.sessionLog(for: recipient, includingCharges: true)
        let transferRows = history.filter { $0.id == .transaction(transferID) }
        let transferRow = try #require(transferRows.first)
        #expect(transferRows.count == 1)
        #expect(transferRow.transferWasReleased == (selection.transferSessions == 0))
        #expect(transferRow.retainedTransferSessions == (selection.transferSessions == 1 ? 1 : nil))
        guard case .packageCreditMove(let rawMove, let applied) = transferRow.activity else { throw AttendanceError.invalidEntry }
        #expect(scenario.transfer.fact == .packageCreditMove(rawMove))
        #expect(applied == (selection.transferSessions > 0))
    }

    private func snapshot(_ store: PracticeStore) throws -> LedgerSnapshot {
        try store.db.read { try store.ledgerSnapshot($0) }
    }
}
