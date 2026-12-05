import Foundation
import GRDB
@testable import SlotItStore
import SlotItDomain
import Testing

@MainActor
struct DevelopmentSpentMultipleGroupCreditAssignmentSyncTests {
    private enum Route: CaseIterable {
        case direct, onward, groupHost
    }

    @Test(arguments: [false, true], Route.allCases)
    private func eitherPeerCanKeepTheOtherPaidAssignmentAndSetOneAside(secondChooses: Bool, route: Route) async throws {
        let setup = try await prepare(route: route)
        let fixture = setup.fixture
        let original = try verifyOpen(setup, on: fixture.first.store)
        #expect(try verifyOpen(setup, on: fixture.second.store) == original)
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 3)
        let chooser = secondChooses ? restored.second : restored.first
        let other = secondChooses ? restored.first : restored.second
        let kept: Set<UUID> = [setup.branches[0].assignmentID, setup.branches[secondChooses ? 1 : 2].assignmentID]
        let excluded = try #require(setup.branches.first { !kept.contains($0.assignmentID) })
        let before = try verifyOpen(setup, on: chooser.store)
        #expect(before == original)
        #expect(try verifyOpen(setup, on: other.store) == original)
        let decisionID = UUID()
        let choice = try chooser.store.resolveGroupCreditAssignments(before, keeping: kept, id: decisionID)
        #expect(choice.keptAssignmentIDs == kept)
        #expect(choice.assignmentIDs == Set(setup.branches.map(\.assignmentID)))
        #expect(choice.observedUses == Set(setup.branches.flatMap(\.useIDs)))
        #expect(choice.releasedUses == Set(excluded.useIDs) && choice.predecessors.isEmpty)
        #expect(try await restored.pending(chooser).map(\.operation.id) == [decisionID])
        let pendingRestore = try restored.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
        try verifySettled(setup, keeping: kept, excluding: excluded, on: pendingRestore)
        let record = try #require(try snapshot(pendingRestore).byID[decisionID])
        #expect(record.fact == .resolveGroupCreditAssignment(choice))
        let pendingIDs = try await pendingRestore.db.read { db in try UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(pendingIDs == [decisionID])
        #expect(try await restored.upload(chooser).map(\.operation.id) == [decisionID])
        try await restored.fetch([decisionID, decisionID], on: other)
        for peer in [chooser, other] { try verifySettled(setup, keeping: kept, excluding: excluded, on: peer.store) }
        try await restored.checkCaughtUp()

        let settled = try await restored.restore(from: other.store, expectedRemainingSessions: 1)
        try verifySettled(setup, keeping: kept, excluding: excluded, on: settled.first.store)
        let account = PackagePurchaseAccount.personal(excluded.visit.payer)
        let quote = try #require(settled.second.store.packagePurchaseOffer(for: account)
            .quote(setup.package, sessions: 1, date: "2026-12-03", planID: settled.originalPlan.id))
        let purchaseID = UUID()
        try settled.second.store.recordPackagePurchase(quote, for: account, id: purchaseID)
        #expect(try await settled.upload(settled.second).map(\.operation.id) == [purchaseID])
        try await settled.fetch([purchaseID], on: settled.first)
        let line = try #require(try settled.first.store.reviewVisitPayment(for: excluded.visit.appointment)
            .first { $0.account == account })
        let repaymentID = UUID()
        switch line.settlement {
        case .solo(let preview)?:
            try settled.first.store.correctAttendance(appointmentID: preview.appointmentID, expectedHeads: preview.outcomeHeads,
                replacement: preview.replacement, note: "Applied prepaid session", expectedBookingHeads: preview.bookingHeads,
                expectedImpact: preview.impact, id: repaymentID)
        case .shared(let session, let preview)?:
            _ = try settled.first.store.saveGroupAttendance(preview, in: session, id: repaymentID)
        default:
            throw AttendanceError.invalidEntry
        }
        #expect(try await settled.upload(settled.first).map(\.operation.id) == [repaymentID])
        try await settled.fetch([repaymentID], on: settled.second)
        for peer in [settled.first, settled.second] {
            let state = try snapshot(peer.store)
            #expect(state.groupCreditAssignmentConflicts.isEmpty)
            #expect(state.soloPackageClaims[purchaseID] == 1)
            #expect(state.soloPackageClaims[excluded.fundingID] == nil)
            #expect(state.releasedGroupAssignmentPayments == [excluded.visit.payment.id: [excluded.fundingID]])
            #expect(state.byID[excluded.visit.payment.id] == excluded.visit.payment)
            if excluded.visit.isGroup {
                #expect(state.groupAttendance.reviews[excluded.visit.appointment.id]?.decision?.purchaseID == purchaseID)
            } else {
                #expect(try peer.store.attendanceReview(appointmentID: excluded.visit.appointment.id).decision?.packagePayment == .prepaid(purchaseID))
            }
        }
        try await settled.checkCaughtUp()
    }

    private struct Visit {
        let appointment: Appointment
        let bookingID: UUID
        let payment: LedgerEntry
        let payer: UUID
        var isGroup: Bool {
            if case .groupAttendance = payment.fact { return true }
            return false
        }
    }

    private struct Branch {
        let assignmentID: UUID
        let onwardID: UUID?
        let visit: Visit
        var fundingID: UUID { onwardID ?? assignmentID }
        var useIDs: [UUID] { [onwardID].compactMap { $0 } + [visit.payment.id] }
        var receivedIDs: [UUID] { [assignmentID, visit.bookingID] + useIDs }
    }

    private struct Scenario {
        let fixture: DevelopmentProfileCloudFixture
        let receipt: UUID
        let package: GroupPackage
        let branches: [Branch]
        let independent: Visit
    }

    private func prepare(route: Route) async throws -> Scenario {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let first = fixture.first, second = fixture.second
        let a = fixture.recipientID, c = try #require(fixture.thirdClientID)
        let b = try first.store.addClientProfile(name: "Jordan Example").client.id
        let additionalClient = route == .direct ? nil : try first.store.addClientProfile(name: "Drew Example").client.id
        try await fixture.fetch(try await fixture.upload(first).map(\.operation.id), on: second)
        let group = try first.store.createClientGroup(memberIDs: [a, b, c], defaults: .init(duration: 60))
        let hostingGroup = if route == .groupHost, let additionalClient {
            try first.store.createClientGroup(memberIDs: [c, additionalClient], defaults: .init(duration: 60))
        } else { nil as ClientGroup? }
        let account = PackagePurchaseAccount.group(group.id)
        let package = GroupPackage(duration: 60, people: 2)
        let receipt = UUID()
        let quote = try #require(first.store.packagePurchaseOffer(for: account)
            .quote(package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
        try first.store.recordPackagePurchase(quote, for: account, id: receipt)
        try await fixture.fetch(try await fixture.upload(first).map(\.operation.id), on: second)

        let independent = try await attend(fixture.clientID, funding: fixture.purchaseID, minute: 900, on: first, in: fixture)
        try await fixture.fetch([independent.payment.id, independent.bookingID], on: second)
        var branches: [Branch] = []
        for (peer, client, balance, minute) in [(first, a, 2, 540), (first, c, 1, 660), (second, b, 2, 780)] {
            let id = UUID()
            try peer.store.movePackageCredit(from: account, to: client, package: package, sessions: 1,
                                             expectedBalance: balance, id: id)
            let wire = try #require(try await fixture.upload(peer).first)
            guard case .packageCreditMove(let move) = try PracticeLedgerSyncWire.decode(wire).entry.fact
            else { throw AttendanceError.invalidEntry }
            #expect(wire.operation.id == id && move.allocations == [receipt: 1])
            let onwardClient = route == .onward && client == c ? additionalClient : nil
            let transferID = onwardClient.map { _ in UUID() }
            if let onwardClient, let transferID {
                try peer.store.movePackageCredit(from: .personal(client), to: onwardClient, package: package, sessions: 1,
                                                expectedBalance: 1, id: transferID)
                let receipt = try #require(try await fixture.upload(peer).first)
                guard case .packageCreditMove(let transfer) = try PracticeLedgerSyncWire.decode(receipt).entry.fact
                else { throw AttendanceError.invalidEntry }
                #expect(receipt.operation.id == transferID && transfer.allocations == [id: 1])
            }
            let visit: Visit
            if client == c, let hostingGroup, let additionalClient {
                visit = try await attendGroup(hostingGroup, attendees: [c, additionalClient], host: c,
                                              funding: id, minute: minute, on: peer, in: fixture)
            } else {
                visit = try await attend(onwardClient ?? client, funding: transferID ?? id, minute: minute, on: peer, in: fixture)
            }
            branches.append(.init(assignmentID: id, onwardID: transferID, visit: visit))
        }
        let one = branches[2]
        try await fixture.fetch(Array(one.receivedIDs.reversed()), on: first)
        try await fixture.fetch(branches.prefix(2).flatMap(\.receivedIDs), on: second)
        return .init(fixture: fixture, receipt: receipt, package: package, branches: branches, independent: independent)
    }

    private func attend(_ client: UUID, funding: UUID, minute: Int, on peer: DevelopmentProfileCloudFixture.Peer,
                        in fixture: DevelopmentProfileCloudFixture) async throws -> Visit {
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
        let appointment = try peer.store.book(clientID: client, at: time)
        let booking = try #require(try await fixture.upload(peer).first?.operation.id)
        let input = AttendanceInput(.attended)
        let expected = try #require(try peer.store.previewAttendance(input, appointmentID: appointment.id).proposed)
        #expect(expected.packagePayment == .prepaid(funding))
        let id = UUID()
        try peer.store.recordAttendance(input, appointmentID: appointment.id, expectedBookingHeads: [booking], expectedDecision: expected, id: id)
        let sent = try #require(try await fixture.upload(peer).first)
        #expect(sent.operation.id == id)
        return .init(appointment: appointment, bookingID: booking, payment: try PracticeLedgerSyncWire.decode(sent).entry, payer: client)
    }

    private func attendGroup(_ group: ClientGroup, attendees: Set<UUID>, host: UUID, funding: UUID, minute: Int,
                             on peer: DevelopmentProfileCloudFixture.Peer, in fixture: DevelopmentProfileCloudFixture) async throws -> Visit {
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
        let appointment = try peer.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let booking = try #require(try await fixture.upload(peer).first?.operation.id)
        let session = try peer.store.groupAttendanceSession(for: appointment)
        let preview = try peer.store.previewGroupAttendance(attendees, in: session)
        #expect(preview.operation.decision?.purchaseID == funding && preview.operation.decision?.payerID == host)
        let id = UUID()
        _ = try peer.store.saveGroupAttendance(preview, in: session, id: id)
        let sent = try #require(try await fixture.upload(peer).first)
        #expect(sent.operation.id == id)
        return .init(appointment: appointment, bookingID: booking, payment: try PracticeLedgerSyncWire.decode(sent).entry, payer: host)
    }

    private func verifyOpen(_ setup: Scenario, on store: PracticeStore) throws -> GroupCreditAssignmentConflict {
        let state = try snapshot(store)
        #expect(state.groupCreditAssignmentConflicts.count == 1)
        let review = try #require(state.groupCreditAssignmentConflicts.first)
        #expect(review.purchaseID == setup.receipt && review.availableSessions == 2 && review.allowsMultipleAssignments)
        #expect(review.decisionIDs.isEmpty && review.useIDs == Set(setup.branches.flatMap(\.useIDs)))
        #expect(state.credits.reserved[setup.receipt] == 2 && state.releasedGroupAssignmentPayments.isEmpty)
        #expect(state.groupCreditAssignmentHeldUnits == 2)
        let receipt = try #require(state.credits.records[setup.receipt])
        #expect(state.remainingCredit(in: receipt) == 0)
        for branch in setup.branches {
            let option = try #require(review.options.first { $0.id == branch.assignmentID })
            #expect(option.canKeep && option.sessions == 1)
            #expect(option.visitsNeedingPayment.map(\.id) == [branch.visit.appointment.id])
            #expect(!state.credits.applied.contains(branch.assignmentID))
            #expect(state.soloPackageClaims[branch.fundingID] == nil)
            #expect(state.byID[branch.visit.payment.id] == branch.visit.payment)
            if !branch.visit.isGroup {
                #expect(try store.attendanceReview(appointmentID: branch.visit.appointment.id).hasPendingOutcome)
            }
        }
        try verifyIndependent(setup, on: store)
        return review
    }

    private func verifySettled(_ setup: Scenario, keeping kept: Set<UUID>, excluding excluded: Branch, on store: PracticeStore) throws {
        let state = try snapshot(store)
        #expect(state.groupCreditAssignmentConflicts.isEmpty)
        #expect(state.credits.reserved[setup.receipt] == 2)
        #expect(state.credits.applied.intersection(Set(setup.branches.map(\.assignmentID))) == kept)
        #expect(state.releasedGroupAssignmentPayments == [excluded.visit.payment.id: [excluded.fundingID]])
        for branch in setup.branches {
            let selected = kept.contains(branch.assignmentID)
            if branch.visit.isGroup {
                let outcome = try #require(state.groupAttendance.reviews[branch.visit.appointment.id])
                #expect(outcome.headIDs == [branch.visit.payment.id] && !outcome.needsReview)
                #expect(outcome.decision?.purchaseID == (selected ? branch.fundingID : nil))
                #expect(outcome.decision?.payerID == branch.visit.payer)
            } else {
                let outcome = try store.attendanceReview(appointmentID: branch.visit.appointment.id)
                #expect(outcome.headIDs == [branch.visit.payment.id] && outcome.decision?.kind == .attended && !outcome.hasPendingOutcome)
                #expect(outcome.decision?.packagePayment == (selected ? .prepaid(branch.fundingID) : .needsPayment))
            }
            #expect(state.soloPackageClaims[branch.fundingID] == (selected ? 1 : nil))
            #expect(state.byID[branch.visit.payment.id] == branch.visit.payment)
            if let onwardID = branch.onwardID {
                #expect(state.credits.applied.contains(onwardID) == selected)
                #expect(state.releasedGroupCreditAssignments.contains(onwardID) == !selected)
            }
        }
        let log = try store.sessionLog(for: excluded.visit.payer, includingCharges: true)
        let groupPayer = excluded.visit.isGroup
        #expect(log.filter { $0.id == .releasedAssignmentCharge(excluded.visit.payment.id, fundingID: excluded.fundingID, isGroupPayer: groupPayer) }.count == 1)
        #expect(log.filter { $0.id == .payment(excluded.visit.appointment.id, isGroupPayer: groupPayer) }.count == 1)
        try verifyIndependent(setup, on: store)
    }

    private func verifyIndependent(_ setup: Scenario, on store: PracticeStore) throws {
        let pay = try store.attendanceReview(appointmentID: setup.independent.appointment.id)
        #expect(pay.headIDs == [setup.independent.payment.id] && pay.decision?.packagePayment == .prepaid(setup.fixture.purchaseID))
        #expect(try snapshot(store).byID[setup.independent.payment.id] == setup.independent.payment)
    }

    private func snapshot(_ store: PracticeStore) throws -> LedgerSnapshot {
        try store.db.read { try store.ledgerSnapshot($0) }
    }
}
