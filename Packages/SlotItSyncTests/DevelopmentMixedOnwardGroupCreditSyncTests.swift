import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentMixedOnwardGroupCreditSyncTests {
    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanChooseWhichVisitRetainsAMixedOnwardPayment(chooseOnTransferSender: Bool, keepEarlier: Bool) async throws {
        let scenario = try await setUp()
        let fixture = scenario.fixture
        let chooser = chooseOnTransferSender ? fixture.first : fixture.second
        let receiver = chooseOnTransferSender ? fixture.second : fixture.first
        let kept = scenario.visits[keepEarlier ? 0 : 1]
        let released = scenario.visits[keepEarlier ? 1 : 0]
        let review = try checkOpen(scenario, in: chooser.store)
        #expect(try checkOpen(scenario, in: receiver.store) == review)
        try await fixture.checkCaughtUp()

        let open = try await fixture.restore(from: receiver.store, expectedRemainingSessions: 2)
        #expect(try checkOpen(scenario, in: open.first.store) == review)
        #expect(try checkOpen(scenario, in: open.second.store) == review)
        try await open.checkCaughtUp()

        let originalHistory = try chooser.store.ledgerHistory()
        #expect(throws: AttendanceError.invalidEntry) {
            _ = try chooser.store.resolveGroupCreditAssignment(review, keeping: scenario.keptAssignment)
        }
        #expect(throws: AttendanceError.invalidEntry) {
            _ = try chooser.store.resolveGroupCreditAssignment(review, keeping: scenario.keptAssignment, keepingPaymentFor: UUID())
        }
        #expect(throws: AttendanceError.invalidEntry) {
            _ = try chooser.store.resolveGroupCreditAssignment(review, keeping: scenario.releasedAssignment,
                                                               keepingPaymentFor: kept.appointment.id)
        }
        #expect(try chooser.store.ledgerHistory() == originalHistory)
        #expect(try await fixture.pending(chooser).isEmpty)

        let choiceID = UUID()
        let choice = try chooser.store.resolveGroupCreditAssignment(review, keeping: scenario.keptAssignment,
                                                                    keepingPaymentFor: kept.appointment.id, id: choiceID)
        #expect(try chooser.store.resolveGroupCreditAssignment(review, keeping: scenario.keptAssignment,
                                                               keepingPaymentFor: kept.appointment.id, id: choiceID) == choice)
        let witness = try #require(choice.mixedPayment)
        #expect(choice.purchaseID == scenario.groupReceipt && choice.keptAssignmentID == scenario.keptAssignment)
        #expect(choice.assignmentIDs == [scenario.keptAssignment, scenario.releasedAssignment])
        #expect(choice.observedUses == [scenario.transfer.id, kept.payment.id, released.payment.id])
        #expect(witness.transferID == scenario.transfer.id && witness.retainedFundingID == scenario.unrelatedReceipt)
        #expect(witness.releasedFundingID == scenario.releasedAssignment)
        #expect(witness.keptPaymentID == kept.payment.id && witness.releasedPaymentID == released.payment.id)
        #expect(choice.releasedUses == [released.payment.id])
        let queued = try await fixture.pending(chooser)
        #expect(queued.map(\.operation.id) == [choiceID])
        let receipt = try #require(queued.first)
        #expect(receipt.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        #expect(try PracticeLedgerSyncWire.decode(receipt).entry.fact == .resolveGroupCreditAssignment(choice))

        let pending = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 3)
        try checkSettled(scenario, kept: kept, released: released, in: pending)
        let pendingIDs = try await pending.db.read { db in try UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(pendingIDs == [choiceID])

        #expect(try await fixture.upload(chooser, acknowledge: false) == queued)
        try await fixture.fetch([choiceID], on: scenario.late)
        #expect(try scenario.late.store.ledgerHistory().allSatisfy { $0.id != choiceID })
        let delayed = chooseOnTransferSender ? kept : released
        let early = chooseOnTransferSender ? released : kept
        let reordered = [early.payment.id, kept.booking.operation.id, released.booking.operation.id,
                         scenario.transfer.id, scenario.keptAssignment, scenario.releasedAssignment]
        try await fixture.fetch(reordered, on: scenario.late)
        #expect(try scenario.late.store.ledgerHistory().allSatisfy { $0.id != choiceID })
        #expect(try scenario.late.store.attendanceReview(appointmentID: early.appointment.id).decision?.packagePayment == .prepaid(scenario.transfer.id))
        try await fixture.fetch([delayed.payment.id, choiceID], on: scenario.late)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        #expect(try await fixture.upload(chooser) == queued)
        for peer in [chooser, receiver, scenario.late] {
            try checkSettled(scenario, kept: kept, released: released, in: peer.store)
            try fixture.checkRetained(scenario.originalReceipts + queued, on: peer)
            #expect(try await fixture.pendingInventory(peer).isEmpty)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: receiver.store, expectedRemainingSessions: 3)
        try checkSettled(scenario, kept: kept, released: released, in: restored.second.store)
        let line = try #require(try restored.second.store.reviewVisitPayment(for: released.appointment).first)
        #expect(line.status == .needsPayment)
        guard case .solo(let payment)? = line.settlement else { throw AttendanceError.invalidEntry }
        #expect(payment.outcomeHeads == [released.payment.id])
        #expect(payment.impact.proposed?.packagePayment == .prepaid(scenario.keptAssignment))
        let repaymentID = UUID()
        try restored.second.store.correctAttendance(appointmentID: payment.appointmentID, expectedHeads: payment.outcomeHeads,
            replacement: payment.replacement, note: "Applied available prepaid session", expectedBookingHeads: payment.bookingHeads,
            expectedImpact: payment.impact, id: repaymentID)
        let repaid = try await restored.upload(restored.second)
        #expect(repaid.map(\.operation.id) == [repaymentID])
        guard case .outcome(let outcome) = try PracticeLedgerSyncWire.decode(#require(repaid.first)).entry.fact
        else { throw AttendanceError.invalidEntry }
        #expect(outcome.predecessors == [released.payment.id] && outcome.decision?.packagePayment == .prepaid(scenario.keptAssignment))
        try await restored.fetch([repaymentID], on: restored.first)
        for peer in [restored.first, restored.second] {
            try checkSettled(scenario, kept: kept, released: released, repaidBy: repaymentID, in: peer.store)
        }
        try await restored.checkCaughtUp()
        let paidCopy = try restored.restoreLocal(from: restored.first.store, expectedRemainingSessions: 2)
        try checkSettled(scenario, kept: kept, released: released, repaidBy: repaymentID, in: paidCopy)
    }

    private struct Visit {
        let appointment: Appointment
        let booking: PracticeSyncStoredOperation
        let payment: LedgerEntry
    }

    private struct Scenario {
        let fixture: DevelopmentProfileCloudFixture
        let late: DevelopmentProfileCloudFixture.Peer
        let groupReceipt: UUID
        let unrelatedReceipt: UUID
        let keptAssignment: UUID
        let releasedAssignment: UUID
        let transfer: LedgerEntry
        let package: GroupPackage
        let visits: [Visit]
        let originalReceipts: [PracticeSyncStoredOperation]
    }

    private func setUp() async throws -> Scenario {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 2)
        let sender = fixture.first, other = fixture.second
        let from = fixture.recipientID
        let downstream = try #require(fixture.thirdClientID)
        let group = try sender.store.createClientGroup(memberIDs: [from, downstream], defaults: .init(duration: 60))
        let groupAccount = PackagePurchaseAccount.group(group.id)
        let sourceAccount = PackagePurchaseAccount.personal(from)
        let package = GroupPackage(duration: 60, people: 2)
        let groupPurchase = UUID(), unrelatedPurchase = UUID()
        let groupQuote = try #require(sender.store.packagePurchaseOffer(for: groupAccount)
            .quote(package, sessions: 1, date: "2026-12-01", planID: fixture.originalPlan.id))
        let personalQuote = try #require(sender.store.packagePurchaseOffer(for: sourceAccount)
            .quote(package, sessions: 1, date: "2026-12-01", planID: fixture.originalPlan.id))
        _ = try sender.store.recordPackagePurchase(groupQuote, for: groupAccount, id: groupPurchase)
        _ = try sender.store.recordPackagePurchase(personalQuote, for: sourceAccount, id: unrelatedPurchase)
        let startingReceipts = try await fixture.upload(sender)
        #expect(Set(startingReceipts.map(\.operation.id)) == [group.revisionID, groupPurchase, unrelatedPurchase])
        try await fixture.fetch(startingReceipts.map(\.operation.id), on: other)
        let late = try await fixture.anotherPeer()

        let a = UUID(), b = UUID(), transferID = UUID()
        try sender.store.movePackageCredit(from: groupAccount, to: from, package: package, sessions: 1, expectedBalance: 1, id: a)
        try other.store.movePackageCredit(from: groupAccount, to: downstream, package: package, sessions: 1, expectedBalance: 1, id: b)
        let aReceipt = try await fixture.upload(sender)
        let bReceipt = try await fixture.upload(other)
        #expect(aReceipt.map(\.operation.id) == [a] && bReceipt.map(\.operation.id) == [b])
        try sender.store.movePackageCredit(from: sourceAccount, to: downstream, package: package, sessions: 2,
                                           expectedBalance: 2, id: transferID)
        let moved = try await fixture.upload(sender)
        #expect(moved.map(\.operation.id) == [transferID])
        let transfer = try PracticeLedgerSyncWire.decode(#require(moved.first)).entry
        guard case .packageCreditMove(let exact) = transfer.fact else { throw AttendanceError.invalidEntry }
        #expect(exact.allocations == [a: 1, unrelatedPurchase: 1] && exact.sessions == 2)
        #expect(exact.sourceID == from && exact.recipientID == downstream && exact.package == package)

        var visits: [Visit] = []
        var attendanceReceipts: [PracticeSyncStoredOperation] = []
        for minute in [540, 660] {
            let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
            let actual = try AppointmentTime(civilDate: time.civilDate, minuteOfDay: minute + 5, zone: .gmt, duration: 55)
            let appointment = try sender.store.book(clientID: downstream, at: time)
            let booking = try #require(try await fixture.upload(sender).first)
            let input = AttendanceInput(.attended, actual: actual)
            let payment = try #require(try sender.store.previewAttendance(input, appointmentID: appointment.id).proposed)
            #expect(payment.packagePayment == .prepaid(transferID))
            let id = UUID()
            try sender.store.recordAttendance(input, appointmentID: appointment.id, expectedBookingHeads: [booking.operation.id],
                                               expectedDecision: payment, id: id)
            let paid = try #require(try await fixture.upload(sender).first)
            #expect(paid.operation.id == id)
            attendanceReceipts.append(contentsOf: [booking, paid])
            visits.append(Visit(appointment: appointment, booking: booking, payment: try PracticeLedgerSyncWire.decode(paid).entry))
        }
        try await fixture.fetch([b], on: sender)
        try await fixture.fetch(Array((aReceipt + moved + attendanceReceipts).map(\.operation.id).reversed()), on: other)
        return Scenario(fixture: fixture, late: late, groupReceipt: groupPurchase, unrelatedReceipt: unrelatedPurchase,
                        keptAssignment: b, releasedAssignment: a, transfer: transfer, package: package, visits: visits,
                        originalReceipts: startingReceipts + aReceipt + bReceipt + moved + attendanceReceipts)
    }

    private func checkOpen(_ scenario: Scenario, in store: PracticeStore) throws -> GroupCreditAssignmentConflict {
        let reviews = try store.groupCreditAssignmentConflicts()
        let review = try #require(reviews.first)
        let mixed = try #require(review.options.first { $0.id == scenario.keptAssignment })
        let ordinary = try #require(review.options.first { $0.id == scenario.releasedAssignment })
        #expect(reviews.count == 1 && review.id == scenario.groupReceipt && mixed.canKeep && ordinary.canKeep)
        #expect(ordinary.mixedPaymentVisits.isEmpty)
        #expect(mixed.mixedPaymentVisits.map(\.id) == scenario.visits.map(\.appointment.id))
        #expect(mixed.mixedPaymentVisits.map(\.scheduled) == scenario.visits.map(\.appointment.time))
        for visit in scenario.visits {
            let saved = try store.attendanceReview(appointmentID: visit.appointment.id)
            #expect(saved.decision?.packagePayment == .prepaid(scenario.transfer.id) && saved.headIDs == [visit.payment.id])
        }
        return review
    }

    private func checkSettled(_ scenario: Scenario, kept: Visit, released: Visit, repaidBy repaymentID: UUID? = nil,
                              in store: PracticeStore) throws {
        #expect(try store.groupCreditAssignmentConflicts().isEmpty)
        let savedKept = try store.attendanceReview(appointmentID: kept.appointment.id)
        let savedReleased = try store.attendanceReview(appointmentID: released.appointment.id)
        let secondPayment: SoloPackagePayment = repaymentID == nil ? .needsPayment : .prepaid(scenario.keptAssignment)
        #expect(savedKept.decision?.kind == .attended && savedKept.decision?.packagePayment == .prepaid(scenario.transfer.id))
        #expect(savedReleased.decision?.kind == .attended && savedReleased.decision?.packagePayment == secondPayment)
        #expect(savedKept.headIDs == [kept.payment.id] && savedReleased.headIDs == [repaymentID ?? released.payment.id])
        #expect(!savedKept.hasLedgerConflict && !savedReleased.hasLedgerConflict)

        let snapshot = try store.db.read { db in try store.ledgerSnapshot(db) }
        #expect(snapshot.partialGroupAssignmentTransferSessions[scenario.transfer.id] == 1)
        #expect(snapshot.credits.records[scenario.transfer.id]?.purchase.sessions == 1)
        #expect(snapshot.credits.records[scenario.transfer.id]?.purchase.groupID == kept.appointment.client.id)
        #expect(snapshot.credits.reserved[scenario.unrelatedReceipt] == 1)
        #expect(snapshot.credits.applied.contains(scenario.transfer.id) && snapshot.credits.applied.contains(scenario.keptAssignment))
        #expect(!snapshot.credits.applied.contains(scenario.releasedAssignment))
        #expect(snapshot.soloPackageClaims[scenario.transfer.id] == 1)
        #expect(snapshot.soloPackageClaims[scenario.keptAssignment, default: 0] == (repaymentID == nil ? 0 : 1))
        #expect(snapshot.releasedGroupAssignmentPayments[released.payment.id] == [scenario.transfer.id])
        #expect(snapshot.releasedGroupAssignmentPayments[kept.payment.id] == nil)
        for original in [scenario.transfer, kept.payment, released.payment] {
            #expect(snapshot.byID[original.id] == original)
        }
        let purchases = try store.sessionLog(for: released.appointment.client.id, includingCharges: true)
        let transferRows = purchases.filter { $0.id == .transaction(scenario.transfer.id) }
        #expect(transferRows.count == 1 && transferRows.first?.retainedTransferSessions == 1)
        let audit = purchases.filter {
            $0.id == .releasedAssignmentCharge(released.payment.id, fundingID: scenario.transfer.id, isGroupPayer: false)
        }
        #expect(audit.count == 1)
        guard case .releasedAssignmentCharge(_, let package, fundingID: let funding)? = audit.first?.activity
        else { throw AttendanceError.invalidEntry }
        #expect(package == scenario.package && funding == scenario.transfer.id)
    }
}
