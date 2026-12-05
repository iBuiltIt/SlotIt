import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentMixedGroupAssignmentConcurrencyTests {
    @Test func clearedRetainedUnitCanFundAnotherVisitWithoutReopeningReview() async throws {
        let scenario = try await setUp(lateIndependentSpend: false)
        let fixture = scenario.fixture
        let review = try comparison(in: scenario, on: fixture.first.store)
        let retained = try #require(scenario.transferVisits.first)
        let released = try #require(scenario.transferVisits.last)
        try save(review, paying: retained, in: scenario, on: fixture.first)
        let choice = try await fixture.upload(fixture.first)
        let choiceID = try #require(choice.first?.operation.id)
        try await fixture.fetch(choice.map(\.operation.id), on: fixture.second)
        let restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 3)
        let clearID = UUID()
        try restored.second.store.correctAttendance(appointmentID: retained.appointment.id, expectedHeads: [retained.payment.id],
            replacement: nil, note: "Cleared attendance", expectedBookingHeads: [retained.bookingID], id: clearID)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [clearID])
        let afterClear = try snapshot(on: restored.second.store)
        #expect(afterClear.partialGroupAssignmentTransferSessions == [scenario.transfer.id: 1])
        #expect(afterClear.groupCreditAssignmentConflicts.isEmpty)
        #expect(try restored.second.store.attendanceReview(appointmentID: retained.appointment.id).decision == nil)
        let witness = OutcomeOperation.GroupAssignmentReuse(choiceID: choiceID, clearID: clearID)
        let later = try await recordVisit(for: retained.appointment.client.id, minute: 780,
                                          funding: scenario.transfer.id, reuse: witness, on: restored.second, in: restored)
        try await restored.fetch([later.payment.id, later.bookingID], on: restored.first)
        #expect(try restored.first.store.ledgerHistory().allSatisfy { $0.id != later.payment.id })
        try await restored.fetch([clearID], on: restored.first)
        for peer in [restored.first, restored.second] {
            let afterSpend = try snapshot(on: peer.store)
            #expect(afterSpend.partialGroupAssignmentTransferSessions == [scenario.transfer.id: 1])
            #expect(afterSpend.groupCreditAssignmentConflicts.isEmpty)
            let stillDue = try peer.store.attendanceReview(appointmentID: released.appointment.id)
            #expect(stillDue.decision?.packagePayment == .needsPayment)
            let newlyPaid = try peer.store.attendanceReview(appointmentID: later.appointment.id)
            #expect(newlyPaid.decision?.packagePayment == .prepaid(scenario.transfer.id))
            #expect(try peer.store.attendanceReview(appointmentID: retained.appointment.id).decision == nil)
            #expect(afterSpend.soloPackageClaims[scenario.transfer.id] == 1)
        }
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func aSecondClearSupportsAnotherCausalReuse(deliverPaymentFirst: Bool) async throws {
        let scenario = try await setUp(lateIndependentSpend: false)
        let fixture = scenario.fixture
        let review = try comparison(in: scenario, on: fixture.first.store)
        let retained = try #require(scenario.transferVisits.first)
        let released = try #require(scenario.transferVisits.last)
        try save(review, paying: retained, in: scenario, on: fixture.first)
        let uploaded = try await fixture.upload(fixture.first)
        let choiceID = try #require(uploaded.first?.operation.id)
        try await fixture.fetch([choiceID], on: fixture.second)
        let initialClear = try await clear(retained, on: fixture.first, in: fixture)
        try await fixture.fetch([initialClear], on: fixture.second)
        let later = try await recordVisit(for: retained.appointment.client.id, minute: 780,
            funding: scenario.transfer.id, reuse: .init(choiceID: choiceID, clearID: initialClear), on: fixture.second, in: fixture)
        try await fixture.fetch([later.payment.id, later.bookingID], on: fixture.first)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 3)
        let secondClear = try await clear(later, on: restored.first, in: restored)
        if !deliverPaymentFirst { try await restored.fetch([secondClear], on: restored.second) }
        let newest = try await recordVisit(for: retained.appointment.client.id, minute: 900,
            funding: scenario.transfer.id, reuse: .init(choiceID: choiceID, clearID: secondClear), on: restored.first, in: restored)
        try await restored.fetch([newest.payment.id, newest.bookingID], on: restored.second)
        if deliverPaymentFirst {
            #expect(try restored.second.store.ledgerHistory().allSatisfy { $0.id != newest.payment.id })
            try await restored.fetch([secondClear], on: restored.second)
        }
        for peer in [restored.first, restored.second] {
            let ledger = try snapshot(on: peer.store)
            #expect(ledger.partialGroupAssignmentTransferSessions == [scenario.transfer.id: 1])
            #expect(ledger.groupCreditAssignmentConflicts.isEmpty)
            #expect(ledger.soloPackageClaims[scenario.transfer.id] == 1)
            #expect(ledger.credits.reserved[scenario.independentID] == 1)
            #expect(ledger.releasedGroupAssignmentPayments == [released.payment.id: [scenario.transfer.id]])
            #expect(try peer.store.attendanceReview(appointmentID: newest.appointment.id).decision?.packagePayment == .prepaid(scenario.transfer.id))
            #expect(try peer.store.attendanceReview(appointmentID: released.appointment.id).decision?.packagePayment == .needsPayment)
            for visit in [retained, later] {
                #expect(try peer.store.attendanceReview(appointmentID: visit.appointment.id).decision == nil)
                #expect(try peer.store.ledgerHistory().contains(visit.payment))
            }
        }
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func competingReusesOfTheSameClearedUnitDoNotBothCharge(afterPreviousReuse: Bool) async throws {
        let scenario = try await setUp(lateIndependentSpend: false)
        let fixture = scenario.fixture
        let review = try comparison(in: scenario, on: fixture.first.store)
        let retained = try #require(scenario.transferVisits.first)
        try save(review, paying: retained, in: scenario, on: fixture.first)
        let choice = try await fixture.upload(fixture.first)
        let choiceID = try #require(choice.first?.operation.id)
        try await fixture.fetch([choiceID], on: fixture.second)
        let restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 3)
        let initialClear = try await clear(retained, on: restored.first, in: restored)
        try await restored.fetch([initialClear], on: restored.second)
        let previous: Visit?
        let clearID: UUID
        if afterPreviousReuse {
            let firstReuse = try await recordVisit(for: retained.appointment.client.id, minute: 780,
                funding: scenario.transfer.id, reuse: .init(choiceID: choiceID, clearID: initialClear), on: restored.first, in: restored)
            try await restored.fetch([firstReuse.payment.id, firstReuse.bookingID], on: restored.second)
            clearID = try await clear(firstReuse, on: restored.second, in: restored)
            try await restored.fetch([clearID], on: restored.first)
            previous = firstReuse
        } else {
            clearID = initialClear
            previous = nil
        }
        let witness = OutcomeOperation.GroupAssignmentReuse(choiceID: choiceID, clearID: clearID)
        let first = try await recordVisit(for: retained.appointment.client.id, minute: 900, funding: scenario.transfer.id,
                                          reuse: witness, on: restored.first, in: restored)
        let second = try await recordVisit(for: retained.appointment.client.id, minute: 1020, funding: scenario.transfer.id,
                                           reuse: witness, on: restored.second, in: restored)
        try await restored.fetch([second.payment.id, second.bookingID], on: restored.first)
        try await restored.fetch([first.payment.id, first.bookingID], on: restored.second)
        for peer in [restored.first, restored.second] {
            let ledger = try snapshot(on: peer.store)
            #expect(ledger.groupCreditAssignmentConflicts.count == 1 && ledger.partialGroupAssignmentTransferSessions.isEmpty)
            let count = ledger.soloPackageClaims[scenario.transfer.id, default: 0]
            #expect(count <= 1)
            if let previous {
                let cleared = try peer.store.attendanceReview(appointmentID: previous.appointment.id)
                #expect(cleared.headIDs == [clearID] && cleared.decision == nil && !cleared.hasPendingOutcome)
            }
            for reapplication in [first, second] {
                let held = try peer.store.attendanceReview(appointmentID: reapplication.appointment.id)
                #expect(held.hasPendingOutcome && held.decision == nil)
                #expect(try peer.store.ledgerHistory().contains(reapplication.payment))
            }
        }
        try await restored.checkCaughtUp()
    }

    @Test func oppositeRetainedVisitsReopenTheSameMixedAssignment() async throws {
        let scenario = try await setUp(lateIndependentSpend: false)
        let fixture = scenario.fixture
        let review = try comparison(in: scenario, on: fixture.first.store)
        #expect(try fixture.second.store.groupCreditAssignmentConflicts() == [review])
        for (peer, visit) in zip([fixture.first, fixture.second], scenario.transferVisits) {
            try save(review, paying: visit, in: scenario, on: peer)
        }
        let left = try await fixture.upload(fixture.first)
        let right = try await fixture.upload(fixture.second)
        #expect(left.count == 1 && right.count == 1)
        try await fixture.fetch(right.map(\.operation.id), on: fixture.first)
        try await fixture.fetch(left.map(\.operation.id), on: fixture.second)

        let reopened = try comparison(in: scenario, on: fixture.first.store)
        #expect(reopened.decisionIDs == Set((left + right).map(\.operation.id)))
        #expect(try fixture.second.store.groupCreditAssignmentConflicts() == [reopened])
        for peer in [fixture.first, fixture.second] {
            let state = try snapshot(on: peer.store)
            #expect(state.partialGroupAssignmentTransferSessions.isEmpty && state.releasedGroupAssignmentPayments.isEmpty)
            #expect(state.credits.applied.contains(scenario.transfer.id))
            #expect(state.credits.records[scenario.transfer.id]?.purchase.sessions == 2)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 2)
        let visit = try #require(scenario.transferVisits.first)
        try save(reopened, paying: visit, in: scenario, on: restored.second)
        let choice = try await restored.upload(restored.second)
        try await restored.fetch(choice.map(\.operation.id), on: restored.first)
        for peer in [restored.first, restored.second] {
            let state = try snapshot(on: peer.store)
            #expect(state.groupCreditAssignmentConflicts.isEmpty)
            #expect(state.partialGroupAssignmentTransferSessions == [scenario.transfer.id: 1])
            #expect(state.credits.reserved[scenario.independentID] == 1)
            for item in scenario.transferVisits {
                let outcome = try peer.store.attendanceReview(appointmentID: item.appointment.id)
                #expect(outcome.headIDs == [item.payment.id] && outcome.decision?.kind == .attended)
                #expect(outcome.decision?.packagePayment == (item.appointment.id == visit.appointment.id ? .prepaid(scenario.transfer.id) : .needsPayment))
            }
        }
        try await restored.checkCaughtUp()
    }

    @Test func aLateIndependentChargeReopensAnEarlierPartialFundingChoice() async throws {
        let scenario = try await setUp(lateIndependentSpend: true)
        let fixture = scenario.fixture
        let late = try #require(scenario.late)
        let original = try comparison(in: scenario, on: fixture.first.store)
        let retained = try #require(scenario.transferVisits.first)
        try save(original, paying: retained, in: scenario, on: fixture.first)
        let partial = try snapshot(on: fixture.first.store)
        #expect(partial.partialGroupAssignmentTransferSessions == [scenario.transfer.id: 1])
        let choice = try await fixture.upload(fixture.first)
        try await fixture.fetch(choice.map(\.operation.id), on: fixture.second)
        try await fixture.fetch([late.payment.id, late.bookingID], on: fixture.first)

        let reopened = try #require(try fixture.first.store.groupCreditAssignmentConflicts().first)
        #expect(try fixture.second.store.groupCreditAssignmentConflicts() == [reopened])
        #expect(reopened.decisionIDs == Set(choice.map(\.operation.id)))
        let visits = Set((scenario.transferVisits + [late]).map(\.appointment.id))
        #expect(Set(reopened.options.map(\.id)) == [scenario.transferAssignment, scenario.otherAssignment])
        for option in reopened.options {
            #expect(option.canKeep && option.directPaymentVisitID == late.appointment.id)
            #expect(Set(option.mixedPaymentVisits.map(\.id)) == visits)
        }
        #expect(throws: GroupPurchaseEditError.changed) {
            try fixture.first.store.resolveGroupCreditAssignment(original, keeping: scenario.otherAssignment,
                                                               keepingPaymentFor: retained.appointment.id)
        }
        for peer in [fixture.first, fixture.second] {
            let state = try snapshot(on: peer.store)
            #expect(state.partialGroupAssignmentTransferSessions.isEmpty && state.releasedGroupAssignmentPayments.isEmpty)
            let independent = try peer.store.attendanceReview(appointmentID: late.appointment.id)
            #expect(independent.decision?.packagePayment == .prepaid(scenario.independentID))
            #expect(!independent.hasPendingOutcome && independent.headIDs == [late.payment.id])
            #expect(try peer.store.ledgerHistory().contains(scenario.transfer))
            #expect(try scenario.transferVisits.allSatisfy { item in try peer.store.ledgerHistory().contains(item.payment) })
        }
        try await fixture.checkCaughtUp()
    }

    struct Visit {
        let appointment: Appointment
        let payment: LedgerEntry
        let bookingID: UUID
    }

    struct Scenario {
        let fixture: DevelopmentProfileCloudFixture
        let lateReceiver: DevelopmentProfileCloudFixture.Peer?
        let groupReceipt: UUID
        let transferAssignment: UUID
        let otherAssignment: UUID
        let independentID: UUID
        let transfer: LedgerEntry
        let transferVisits: [Visit]
        let late: Visit?
    }

    func setUp(lateIndependentSpend: Bool) async throws -> Scenario {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 2)
        let sender = fixture.first, other = fixture.second
        let source = fixture.recipientID
        let recipient = try #require(fixture.thirdClientID)
        let group = try sender.store.createClientGroup(memberIDs: [source, recipient], defaults: .init(duration: 60, name: "Example pair"))
        let groupAccount = PackagePurchaseAccount.group(group.id)
        let personal = PackagePurchaseAccount.personal(source)
        let package = GroupPackage(duration: 60, people: 2)
        let root = UUID(), independent = UUID()
        for (account, id) in [(groupAccount, root), (personal, independent)] {
            let offer = try sender.store.packagePurchaseOffer(for: account)
            let quote = try #require(offer.quote(package, sessions: 1, date: "2026-12-01", planID: fixture.originalPlan.id))
            #expect(try sender.store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
        }
        let setup = try await fixture.upload(sender).map(\.operation.id)
        #expect(Set(setup) == [group.revisionID, root, independent])
        try await fixture.fetch(setup, on: other)
        let lateReceiver = lateIndependentSpend ? try await fixture.anotherPeer() : nil
        let assignment = UUID()
        let otherAssignment = try #require(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"))
        let transferID = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000002"))
        try sender.store.movePackageCredit(from: groupAccount, to: source, package: package, sessions: 1, expectedBalance: 1, id: assignment)
        #expect(try await fixture.upload(sender).map(\.operation.id) == [assignment])
        try other.store.movePackageCredit(from: groupAccount, to: recipient, package: package, sessions: 1, expectedBalance: 1, id: otherAssignment)
        #expect(try await fixture.upload(other).map(\.operation.id) == [otherAssignment])
        let late = if lateIndependentSpend {
            Optional(try await recordVisit(for: source, minute: 780, funding: independent, on: other, in: fixture))
        } else { nil as Visit? }
        try sender.store.movePackageCredit(from: personal, to: recipient, package: package, sessions: 2, expectedBalance: 2, id: transferID)
        let envelope = try #require(try await fixture.upload(sender).first)
        let transfer = try PracticeLedgerSyncWire.decode(envelope).entry
        guard case .packageCreditMove(let move) = transfer.fact else { throw AttendanceError.invalidEntry }
        #expect(move.allocations == [assignment: 1, independent: 1])
        var visits: [Visit] = []
        for minute in [540, 660] {
            visits.append(try await recordVisit(for: recipient, minute: minute, funding: transferID, on: sender, in: fixture))
        }
        try await fixture.fetch([otherAssignment], on: sender)
        try await fixture.fetch(visits.flatMap { [$0.payment.id, $0.bookingID] } + [transferID, assignment], on: other)
        return Scenario(fixture: fixture, lateReceiver: lateReceiver, groupReceipt: root, transferAssignment: assignment,
                        otherAssignment: otherAssignment, independentID: independent, transfer: transfer,
                        transferVisits: visits, late: late)
    }

    private func recordVisit(for client: UUID, minute: Int, funding: UUID, reuse: OutcomeOperation.GroupAssignmentReuse? = nil,
                             on peer: DevelopmentProfileCloudFixture.Peer,
                             in fixture: DevelopmentProfileCloudFixture) async throws -> Visit {
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
        let appointment = try peer.store.book(clientID: client, at: time)
        let booking = try #require(try await fixture.upload(peer).first)
        let input = AttendanceInput(.attended)
        let expected = try #require(try peer.store.previewAttendance(input, appointmentID: appointment.id).proposed)
        #expect(expected.packagePayment == .prepaid(funding))
        let id = UUID()
        try peer.store.recordAttendance(input, appointmentID: appointment.id, expectedBookingHeads: [booking.operation.id],
                                        expectedDecision: expected, id: id)
        if let reuse {
            let pending = try #require(try await fixture.pending(peer).first)
            let entry = try PracticeLedgerSyncWire.decode(pending).entry
            guard case .outcome(let outcome) = entry.fact else { throw AttendanceError.invalidEntry }
            #expect(entry.id == id && outcome.groupAssignmentReuse == reuse)
            let local = try fixture.restoreLocal(from: peer.store, expectedRemainingSessions: 3)
            #expect(try snapshot(on: local).partialGroupAssignmentTransferSessions == [funding: 1])
            #expect(try local.ledgerHistory().contains(entry))
        }
        let sent = try #require(try await fixture.upload(peer).first)
        #expect(sent.operation.id == id)
        return Visit(appointment: appointment, payment: try PracticeLedgerSyncWire.decode(sent).entry, bookingID: booking.operation.id)
    }

    private func clear(_ visit: Visit, on peer: DevelopmentProfileCloudFixture.Peer,
                       in fixture: DevelopmentProfileCloudFixture) async throws -> UUID {
        let id = UUID()
        try peer.store.correctAttendance(appointmentID: visit.appointment.id, expectedHeads: [visit.payment.id],
            replacement: nil, note: "Cleared attendance", expectedBookingHeads: [visit.bookingID], id: id)
        #expect(try await fixture.upload(peer).map(\.operation.id) == [id])
        return id
    }

    private func comparison(in scenario: Scenario, on store: PracticeStore) throws -> GroupCreditAssignmentConflict {
        let review = try #require(try store.groupCreditAssignmentConflicts().first)
        let option = try #require(review.options.first { $0.id == scenario.otherAssignment })
        #expect(option.canKeep)
        #expect(Set(option.mixedPaymentVisits.map(\.id)) == Set(scenario.transferVisits.map(\.appointment.id)))
        return review
    }

    private func save(_ review: GroupCreditAssignmentConflict, paying visit: Visit, in scenario: Scenario,
                      on peer: DevelopmentProfileCloudFixture.Peer) throws {
        let choice = try peer.store.resolveGroupCreditAssignment(review, keeping: scenario.otherAssignment,
                                                               keepingPaymentFor: visit.appointment.id)
        #expect(choice.mixedPayment?.transferID == scenario.transfer.id && choice.mixedPayment?.keptPaymentID == visit.payment.id)
    }

    private func snapshot(on store: PracticeStore) throws -> LedgerSnapshot {
        try store.db.read { try store.ledgerSnapshot($0) }
    }
}
