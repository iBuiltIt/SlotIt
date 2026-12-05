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

    enum ReuseRoute: CaseIterable, Sendable {
        case personal, assignedTransfer, personalTransfer, twoUnitTransfer

        var selection: PaymentChoice {
            switch self {
            case .personal, .assignedTransfer: .init(true, .direct, .earlierTransfer)
            case .personalTransfer: .init(false, .earlierTransfer)
            case .twoUnitTransfer: .init(true, .earlierTransfer)
            }
        }
    }

    @Test(arguments: ReuseRoute.allCases, [true, false])
    func ordinaryClearAndReusePreserveTheSelectedPayment(route: ReuseRoute, deliverPaymentFirst: Bool) async throws {
        let open = try await prepareOpenReview()
        let scenario = open.scenario
        let selection = selectedVisits(route.selection, in: open)
        let original = route == .personal ? open.directVisit : scenario.transferVisits[0]
        let funding = route == .personal ? scenario.independentID : scenario.transfer.id
        let (settled, choiceID) = try await restoreApproved(open, selecting: selection)
        let clearID = try await clear(original, on: settled.first, in: settled)
        #expect(try settled.first.store.prepareBackupExport().summary.remainingSessions == selection.remainingSessions + 1)
        if !deliverPaymentFirst { try await settled.fetch([clearID], on: settled.second) }
        let next = try await recordReuse(clientID: original.appointment.client.id, minute: 900, funding: funding,
            on: settled.first, in: settled)
        try checkReuse(next, choiceID: choiceID, clearID: clearID)
        let pending = try settled.restoreLocal(from: settled.first.store, expectedRemainingSessions: selection.remainingSessions)
        try checkAfterReuse(open, selecting: selection, cleared: original, spending: next, funding: funding, on: pending)
        let pendingIDs = try await pending.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(pendingIDs == [next.payment.id])
        #expect(try await settled.pending(settled.first).map(\.operation.id) == [next.payment.id])
        #expect(try await settled.upload(settled.first).map(\.operation.id) == [next.payment.id])
        try await settled.fetch([next.payment.id, next.bookingID], on: settled.second)
        if deliverPaymentFirst {
            #expect(try snapshot(settled.second.store).byID[next.payment.id] == nil)
            try await settled.fetch([clearID], on: settled.second)
        }
        for peer in [settled.first, settled.second] {
            try checkAfterReuse(open, selecting: selection, cleared: original, spending: next, funding: funding, on: peer.store)
        }
        try await settled.checkCaughtUp()
        let recovered = try await settled.restore(from: settled.second.store, expectedRemainingSessions: selection.remainingSessions)
        for peer in [recovered.first, recovered.second] {
            try checkAfterReuse(open, selecting: selection, cleared: original, spending: next, funding: funding, on: peer.store)
        }
        let independent = try recovered.edit(recovered.second) { $0.email = DevelopmentProfileCloudFixture.independentEmail }
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [independent])
        try await recovered.fetch([independent], on: recovered.first)
        #expect(try recovered.first.store.clientProfile(id: recovered.clientID).details.email ==
                DevelopmentProfileCloudFixture.independentEmail)
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [ReuseRoute.personal, .assignedTransfer], [true, false])
    func eitherPeerSettlesCompetingOrdinaryReuses(route: ReuseRoute, firstChooses: Bool) async throws {
        let open = try await prepareOpenReview()
        let scenario = open.scenario
        let selection = selectedVisits(route.selection, in: open)
        let original = route == .personal ? open.directVisit : scenario.transferVisits[0]
        let funding = route == .personal ? scenario.independentID : scenario.transfer.id
        let otherFunding = route == .personal ? scenario.transfer.id : scenario.independentID
        let (settled, choiceID) = try await restoreApproved(open, selecting: selection)
        let clearID = try await clear(original, on: settled.first, in: settled)
        try await settled.fetch([clearID], on: settled.second)

        let first = try await recordReuse(clientID: original.appointment.client.id, minute: 900, funding: funding, on: settled.first, in: settled)
        let second = try await recordReuse(clientID: original.appointment.client.id, minute: 1020, funding: funding, on: settled.second, in: settled)
        for visit in [first, second] { try checkReuse(visit, choiceID: choiceID, clearID: clearID) }
        try await settled.upload(settled.first)
        try await settled.upload(settled.second)
        try await settled.fetch([second.payment.id, second.bookingID], on: settled.first)
        try await settled.fetch([first.bookingID, first.payment.id], on: settled.second)
        let openBalance = selection.remainingSessions + 1
        let restored = try await settled.restore(from: settled.first.store, expectedRemainingSessions: openBalance)
        for peer in [settled.first, settled.second, restored.first, restored.second] {
            let state = try snapshot(peer.store)
            #expect(state.groupCreditAssignmentConflicts.isEmpty)
            let review = try #require(state.groupAssignmentReuseContests.first)
            #expect(review.source.allocationID == choiceID && review.source.clearID == clearID)
            #expect(Set(review.claims.map(\.paymentID)) == [first.payment.id, second.payment.id])
            #expect(state.soloPackageClaims[funding, default: 0] == 0 && state.soloPackageClaims[otherFunding] == 1)
            #expect(state.credits.reserved[funding] == 1 && state.partialGroupAssignmentTransferSessions == [scenario.transfer.id: 1])
            #expect(state.releasedGroupAssignmentPayments == expectedReleases(open, selecting: selection))
            let cleared = try peer.store.attendanceReview(appointmentID: original.appointment.id)
            #expect(cleared.headIDs == [clearID] && cleared.decision == nil && !cleared.hasPendingOutcome)
            for visit in [first, second] {
                let held = try peer.store.attendanceReview(appointmentID: visit.appointment.id)
                #expect(held.hasPendingOutcome && held.decision == nil && state.byID[visit.payment.id] == visit.payment)
            }
        }
        try await settled.checkCaughtUp()
        try await restored.checkCaughtUp()

        let chooser = firstChooses ? restored.first : restored.second
        let observer = firstChooses ? restored.second : restored.first
        let kept = firstChooses ? second : first
        let released = firstChooses ? first : second
        let review = try #require(try chooser.store.reviewGroupAssignmentReuseConflict(for: released.appointment.id,
            expectedBookingHeads: [released.bookingID], binding: restored.binding))
        #expect(Set(review.claims.map(\.visitID)) == [kept.appointment.id, released.appointment.id])
        #expect(try observer.store.reviewGroupAssignmentReuseConflict(for: kept.appointment.id,
            expectedBookingHeads: [kept.bookingID], binding: restored.binding) == review)
        let id = UUID()
        let choice = try chooser.store.settleGroupAssignmentReuseConflict(review, keeping: kept.appointment.id, id: id)
        #expect(choice.kept.paymentID == kept.payment.id && choice.released.paymentID == released.payment.id)
        #expect(choice.source.allocationID == choiceID && choice.source.clearID == clearID && choice.source.fundingID == funding)
        let pending = try restored.restoreLocal(from: chooser.store, expectedRemainingSessions: selection.remainingSessions)
        let pendingIDs = try await pending.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(pendingIDs == [id])
        let wire = try #require(try await restored.upload(chooser).first)
        #expect(wire.operation.id == id && wire.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        #expect(try PracticeLedgerSyncWire.decode(wire).entry.fact == .settleGroupAssignmentReuse(choice))
        try await restored.fetch([id, id], on: observer)

        let converged = try await restored.restore(from: observer.store, expectedRemainingSessions: selection.remainingSessions)
        for store in [chooser.store, observer.store, pending, converged.first.store, converged.second.store] {
            let state = try snapshot(store)
            #expect(state.groupCreditAssignmentConflicts.isEmpty && state.groupAssignmentReuseContests.isEmpty)
            #expect(state.soloPackageClaims[funding] == 1 && state.soloPackageClaims[otherFunding] == 1)
            var releases = expectedReleases(open, selecting: selection)
            releases[released.payment.id] = [funding]
            #expect(state.releasedGroupAssignmentPayments == releases)
            #expect(state.byID[kept.payment.id] == kept.payment && state.byID[released.payment.id] == released.payment)
            let keptReview = try store.attendanceReview(appointmentID: kept.appointment.id)
            let dueReview = try store.attendanceReview(appointmentID: released.appointment.id)
            #expect(keptReview.decision?.packagePayment == .prepaid(funding) && !keptReview.hasPendingOutcome)
            #expect(dueReview.decision?.kind == .attended && dueReview.decision?.packagePayment == .needsPayment && !dueReview.hasPendingOutcome)
            for entry in open.rawEntries { #expect(state.byID[entry.id] == entry) }
        }
        try await restored.checkCaughtUp()
        let later = try await clear(kept, on: converged.first, in: converged)
        let next = try await recordReuse(clientID: kept.appointment.client.id, minute: 960, funding: funding,
                                          on: converged.first, in: converged)
        try checkReuse(next, choiceID: choiceID, clearID: later)
        try await converged.upload(converged.first)
        try await converged.fetch([next.payment.id, next.bookingID], on: converged.second)
        #expect(try snapshot(converged.second.store).byID[next.payment.id] == nil)
        try await converged.fetch([later], on: converged.second)
        #expect(try converged.second.store.attendanceReview(appointmentID: next.appointment.id).decision?.packagePayment == .prepaid(funding))
        #expect(try converged.second.store.attendanceReview(appointmentID: released.appointment.id).decision?.packagePayment == .needsPayment)
        try await converged.checkCaughtUp()
    }

    @Test func opposingReuseChoicesReopenOnlyTheReturnedUnit() async throws {
        let open = try await prepareOpenReview()
        let funding = open.scenario.independentID
        let selection = selectedVisits(.init(true, .direct, .earlierTransfer), in: open)
        let (fixture, originalChoice) = try await restoreApproved(open, selecting: selection)
        let late = try await fixture.anotherPeer()
        let clearID = try await clear(open.directVisit, on: fixture.first, in: fixture)
        try await fixture.fetch([clearID], on: fixture.second)
        let client = open.directVisit.appointment.client.id
        let first = try await recordReuse(clientID: client, minute: 900, funding: funding, on: fixture.first, in: fixture)
        let second = try await recordReuse(clientID: client, minute: 1020, funding: funding, on: fixture.second, in: fixture)
        try await fixture.upload(fixture.first)
        try await fixture.upload(fixture.second)
        try await fixture.fetch([second.payment.id, second.bookingID], on: fixture.first)
        try await fixture.fetch([first.bookingID, first.payment.id], on: fixture.second)
        let review = try #require(try fixture.first.store.reviewGroupAssignmentReuseConflict(for: first.appointment.id,
            binding: fixture.binding))
        let firstChoice = UUID(), secondChoice = UUID()
        _ = try fixture.first.store.settleGroupAssignmentReuseConflict(review, keeping: first.appointment.id, id: firstChoice)
        _ = try fixture.second.store.settleGroupAssignmentReuseConflict(review, keeping: second.appointment.id, id: secondChoice)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [firstChoice])
        #expect(try await fixture.upload(fixture.second).map(\.operation.id) == [secondChoice])
        try await fixture.fetch([firstChoice, secondChoice], on: late)
        #expect(try snapshot(late.store).byID[firstChoice] == nil)
        try await fixture.fetch([first.bookingID, first.payment.id, second.bookingID, second.payment.id], on: late)
        #expect(try snapshot(late.store).byID[firstChoice] == nil)
        try await fixture.fetch([clearID], on: late)
        let lateState = try snapshot(late.store)
        #expect(lateState.byID[firstChoice] != nil && lateState.byID[secondChoice] != nil)
        #expect(lateState.groupAssignmentReuseContests.first?.predecessorIDs == [firstChoice, secondChoice])
        #expect(try await fixture.pendingInventory(late).isEmpty)
        try await fixture.fetch([secondChoice], on: fixture.first)
        try await fixture.fetch([firstChoice], on: fixture.second)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: selection.remainingSessions + 1)
        let reopened = try #require(try restored.first.store.reviewGroupAssignmentReuseConflict(for: second.appointment.id,
            binding: restored.binding))
        #expect(reopened.predecessorIDs == [firstChoice, secondChoice] && reopened.source.allocationID == originalChoice)
        let before = try snapshot(restored.first.store)
        #expect(before.releasedGroupAssignmentPayments == expectedReleases(open, selecting: selection))
        #expect(before.soloPackageClaims[funding] == nil && before.credits.reserved[funding] == 1)
        let finalID = UUID()
        let final = try restored.first.store.settleGroupAssignmentReuseConflict(reopened, keeping: second.appointment.id, id: finalID)
        #expect(final.predecessors == [firstChoice, secondChoice] && final.source.clearID == clearID)
        #expect(try await restored.upload(restored.first).map(\.operation.id) == [finalID])
        try await restored.fetch([finalID], on: restored.second)
        for peer in [restored.first, restored.second] {
            let state = try snapshot(peer.store)
            #expect(state.groupAssignmentReuseContests.isEmpty && state.groupCreditAssignmentConflicts.isEmpty)
            #expect(state.soloPackageClaims[funding] == 1)
            #expect(state.releasedGroupAssignmentPayments[first.payment.id] == [funding])
            #expect(state.byID[firstChoice] != nil && state.byID[secondChoice] != nil)
            let kept = try peer.store.attendanceReview(appointmentID: second.appointment.id)
            let due = try peer.store.attendanceReview(appointmentID: first.appointment.id)
            #expect(kept.decision?.packagePayment == .prepaid(funding) && !kept.hasPendingOutcome)
            #expect(due.decision?.packagePayment == .needsPayment && !due.hasPendingOutcome)
        }
        try await restored.checkCaughtUp()
    }

    @Test func competingAllocationsHoldAReuseOfEitherOriginalChoice() async throws {
        let open = try await prepareOpenReview()
        let scenario = open.scenario
        let fixture = scenario.fixture
        let first = fixture.first, second = fixture.second
        let direct = selectedVisits(.init(true, .direct, .earlierTransfer), in: open)
        let transfer = selectedVisits(.init(true, .earlierTransfer), in: open)
        let directChoice = UUID(), transferChoice = UUID()
        _ = try save(open.review, selecting: direct, on: first.store, id: directChoice)
        _ = try save(open.review, selecting: transfer, on: second.store, id: transferChoice)
        #expect(try await fixture.upload(first).map(\.operation.id) == [directChoice])
        #expect(try await fixture.upload(second).map(\.operation.id) == [transferChoice])
        let cleared = try await clear(open.directVisit, on: first, in: fixture)
        let visit = try await recordReuse(clientID: open.directVisit.appointment.client.id, minute: 900,
                                          funding: scenario.independentID, on: first, in: fixture)
        try checkReuse(visit, choiceID: directChoice, clearID: cleared)
        #expect(try await fixture.upload(first).map(\.operation.id) == [visit.payment.id])
        try await fixture.fetch([visit.bookingID, visit.payment.id], on: second)
        #expect(try snapshot(second.store).byID[visit.payment.id] == nil)
        try await fixture.fetch([transferChoice], on: first)
        try await fixture.fetch([cleared, directChoice], on: second)
        for peer in [first, second] {
            let state = try snapshot(peer.store)
            #expect(state.groupCreditAssignmentConflicts.first?.decisionIDs == [directChoice, transferChoice])
            #expect(state.soloPackageClaims[scenario.independentID, default: 0] == 0)
            let review = try peer.store.attendanceReview(appointmentID: visit.appointment.id)
            #expect(review.hasPendingOutcome && review.decision == nil && state.byID[visit.payment.id] == visit.payment)
        }
        try await fixture.checkCaughtUp()
    }

    private func restoreApproved(_ open: OpenReview, selecting selection: Selection) async throws
        -> (DevelopmentProfileCloudFixture, UUID) {
        let fixture = open.scenario.fixture
        let choiceID = UUID()
        _ = try save(open.review, selecting: selection, on: fixture.first.store, id: choiceID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [choiceID])
        try await fixture.fetch([choiceID], on: fixture.second)
        let settled = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: selection.remainingSessions)
        return (settled, choiceID)
    }

    private func clear(_ visit: Visit, on peer: DevelopmentProfileCloudFixture.Peer,
                       in fixture: DevelopmentProfileCloudFixture) async throws -> UUID {
        let id = UUID()
        try peer.store.correctAttendance(appointmentID: visit.appointment.id, expectedHeads: [visit.payment.id],
            replacement: nil, note: "Cleared attendance", expectedBookingHeads: [visit.bookingID], id: id)
        #expect(try await fixture.upload(peer).map(\.operation.id) == [id])
        return id
    }

    private func checkReuse(_ visit: Visit, choiceID: UUID, clearID: UUID) throws {
        guard case .outcome(let paid) = visit.payment.fact else { throw AttendanceError.invalidEntry }
        #expect(paid.groupAssignmentReuse == .init(choiceID: choiceID, clearID: clearID))
    }

    private func expectedReleases(_ open: OpenReview, selecting selection: Selection) -> [UUID: Set<UUID>] {
        let scenario = open.scenario
        return Dictionary(uniqueKeysWithValues: open.visits.compactMap { visit -> (UUID, Set<UUID>)? in
            guard selection.activeFunding[visit.payment.id] == nil else { return nil }
            let funding = visit.payment.id == open.directVisit.payment.id ? scenario.independentID : scenario.transfer.id
            return (visit.payment.id, [funding])
        })
    }

    private func checkAfterReuse(_ open: OpenReview, selecting selection: Selection, cleared: Visit,
                                 spending: Visit, funding: UUID, on store: PracticeStore) throws {
        let scenario = open.scenario
        let state = try snapshot(store)
        #expect(state.groupCreditAssignmentConflicts.isEmpty)
        #expect(state.soloPackageClaims[scenario.independentID, default: 0] == (selection.directVisitKeepsPayment ? 1 : 0))
        #expect(state.soloPackageClaims[scenario.transfer.id, default: 0] == selection.transferSessions)
        #expect(state.partialGroupAssignmentTransferSessions[scenario.transfer.id] == (selection.transferSessions == 1 ? 1 : nil))
        let releases = expectedReleases(open, selecting: selection)
        #expect(state.releasedGroupAssignmentPayments == releases)
        for visit in open.visits where visit.payment.id != cleared.payment.id {
            let active = selection.activeFunding[visit.payment.id]
            let review = try store.attendanceReview(appointmentID: visit.appointment.id)
            #expect(review.decision?.packagePayment == (active.map(SoloPackagePayment.prepaid) ?? .needsPayment))
            if let originalFunding = releases[visit.payment.id]?.first {
                let history = try store.sessionLog(for: visit.appointment.client.id, includingCharges: true)
                #expect(history.filter {
                    $0.id == .releasedAssignmentCharge(visit.payment.id, fundingID: originalFunding, isGroupPayer: false)
                }.count == 1)
            }
        }
        #expect(try store.attendanceReview(appointmentID: cleared.appointment.id).decision == nil)
        #expect(try store.attendanceReview(appointmentID: spending.appointment.id).decision?.packagePayment == .prepaid(funding))
        #expect(state.byID[spending.payment.id] == spending.payment)
        for entry in open.rawEntries { #expect(state.byID[entry.id] == entry) }
    }

    private func recordReuse(clientID: UUID, minute: Int, funding: UUID, on peer: DevelopmentProfileCloudFixture.Peer,
                             in fixture: DevelopmentProfileCloudFixture) async throws -> Visit {
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
        let appointment = try peer.store.book(clientID: clientID, at: time)
        let booking = try #require(try await fixture.upload(peer).first)
        let input = AttendanceInput(.attended)
        let proposed = try #require(try peer.store.previewAttendance(input, appointmentID: appointment.id).proposed)
        #expect(proposed.packagePayment == .prepaid(funding))
        let id = UUID()
        try peer.store.recordAttendance(input, appointmentID: appointment.id, expectedBookingHeads: [booking.operation.id],
                                        expectedDecision: proposed, id: id)
        let wire = try #require(try await fixture.pending(peer).first)
        let payment = try PracticeLedgerSyncWire.decode(wire).entry
        #expect(payment.id == id)
        return .init(appointment: appointment, payment: payment, bookingID: booking.operation.id)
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
