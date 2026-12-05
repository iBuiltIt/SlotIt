import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentSharedSpentGroupCreditAssignmentSyncTests {
    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherAssignmentWithASelfPayingDropIn(keepGroupVisitPaid: Bool) async throws {
        try await compare(usesHostCredit: false, keepGroupVisitPaid: keepGroupVisitPaid)
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherAssignmentWithAGroupHostDebit(keepGroupVisitPaid: Bool) async throws {
        try await compare(usesHostCredit: true, keepGroupVisitPaid: keepGroupVisitPaid)
    }

    private func compare(usesHostCredit: Bool, keepGroupVisitPaid: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 2)
        let groupRecipient = fixture.recipientID
        let soloClient = try #require(fixture.thirdClientID)
        let host = usesHostCredit ? groupRecipient : fixture.clientID
        let dropIn = usesHostCredit ? fixture.clientID : groupRecipient
        let profile = try fixture.first.store.addClientProfile(name: "Jordan Example")
        let regular = profile.client.id
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [profile.revisionID])
        try await fixture.fetch([profile.revisionID], on: fixture.second)
        let source = try fixture.first.store.createClientGroup(memberIDs: [groupRecipient, soloClient],
            defaults: .init(duration: 60, name: "Example funding group"))
        let hosting = try fixture.first.store.createClientGroup(memberIDs: [host, regular],
            defaults: .init(duration: 60, name: "Example hosts"))
        let assignedPackage = GroupPackage(duration: 60, people: 2)
        let sourceReceipt = UUID(), regularReceipt = UUID()
        let sourceAccount = PackagePurchaseAccount.group(source.id)
        for (account, receipt, package) in [(sourceAccount, sourceReceipt, assignedPackage),
                                          (.personal(regular), regularReceipt, DevelopmentProfileCloudFixture.package)] {
            let offer = try fixture.first.store.packagePurchaseOffer(for: account)
            let quote = try #require(offer.quote(package, sessions: 1, date: "2026-12-01"))
            #expect(try fixture.first.store.recordPackagePurchase(quote, for: account, id: receipt) == .recorded)
        }
        let setup = try await fixture.upload(fixture.first)
        #expect(Set(setup.map(\.operation.id)) == [sourceReceipt, regularReceipt, source.revisionID, hosting.revisionID])
        try await fixture.fetch(Array(setup.map(\.operation.id).reversed()), on: fixture.second)
        let groupAssignment = try #require(UUID(uuidString: "FFFFFFFF-FFFF-FFFF-FFFF-FFFFFFFFFFFF"))
        let soloAssignment = try #require(UUID(uuidString: "00000000-0000-0000-0000-000000000011"))
        for (peer, client, id) in [(fixture.first, groupRecipient, groupAssignment), (fixture.second, soloClient, soloAssignment)] {
            try peer.store.movePackageCredit(from: sourceAccount, to: client, package: assignedPackage, sessions: 1, expectedBalance: 1, id: id)
            let sent = try await fixture.upload(peer)
            #expect(sent.map(\.operation.id) == [id])
            let envelope = try #require(sent.first)
            guard case .packageCreditMove(let move) = try entry(envelope).fact else { throw AttendanceError.invalidEntry }
            #expect(move.allocations == [sourceReceipt: 1])
        }
        let groupTime = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let groupVisit = try fixture.first.store.book(groupID: hosting.id, expectedRevisionID: hosting.revisionID, at: groupTime)
        let groupBooking = try #require(try await fixture.upload(fixture.first).first)
        let groupSession = try fixture.first.store.groupAttendanceSession(for: groupVisit)
        let group = try fixture.first.store.previewGroupAttendance([host, regular, dropIn], additionalOwnSessions: [dropIn],
                                                                    selfChargingMembers: [regular], in: groupSession)
        let paidGroup = try #require(group.operation.decision)
        let paidHostReceipt = usesHostCredit ? groupAssignment : fixture.purchaseID
        let paidDropInReceipt = usesHostCredit ? fixture.purchaseID : groupAssignment
        #expect(paidGroup.purchaseID == paidHostReceipt && paidGroup.payerID == host)
        #expect(paidGroup.attendeePayments == [regular: .prepaid(regularReceipt), dropIn: .prepaid(paidDropInReceipt)])
        let groupPayment = UUID()
        _ = try fixture.first.store.saveGroupAttendance(group, in: groupSession, id: groupPayment)
        let groupFact = try entry(try #require(try await fixture.upload(fixture.first).first))
        #expect(groupFact.id == groupPayment && groupFact.fact == .groupAttendance(group.operation))

        let soloTime = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 660, zone: .gmt, duration: 60)
        let soloVisit = try fixture.second.store.book(clientID: soloClient, at: soloTime)
        let soloBooking = try #require(try await fixture.upload(fixture.second).first)
        let input = AttendanceInput(.attended)
        let paidSolo = try #require(try fixture.second.store.previewAttendance(input, appointmentID: soloVisit.id).proposed)
        #expect(paidSolo.packagePayment == .prepaid(soloAssignment))
        let soloPayment = UUID()
        try fixture.second.store.recordAttendance(input, appointmentID: soloVisit.id, expectedBookingHeads: [soloBooking.operation.id],
                                                   expectedDecision: paidSolo, id: soloPayment)
        let soloFact = try entry(try #require(try await fixture.upload(fixture.second).first))
        #expect(soloFact.id == soloPayment)

        try await fixture.fetch([soloPayment, soloBooking.operation.id, soloAssignment], on: fixture.first)
        try await fixture.fetch([groupAssignment, groupBooking.operation.id, groupPayment], on: fixture.second)
        let review = try #require(try fixture.first.store.groupCreditAssignmentConflicts().first)
        #expect(try fixture.second.store.groupCreditAssignmentConflicts() == [review])
        #expect(review.useIDs == [soloPayment, groupPayment] && review.options.allSatisfy { $0.canKeep })
        let groupOption = try #require(review.options.first { $0.id == groupAssignment })
        let soloOption = try #require(review.options.first { $0.id == soloAssignment })
        #expect(groupOption.visitsNeedingPayment.map(\.id) == [soloVisit.id])
        #expect(soloOption.visitsNeedingPayment.map(\.id) == [groupVisit.id])
        #expect(soloOption.visitsNeedingPayment.map(\.clientID) == [groupRecipient])
        for peer in [fixture.first, fixture.second] {
            let holding = try #require(try peer.store.groupAttendanceReviews()[groupVisit.id])
            #expect(holding.headIDs == [groupPayment] && holding.hasPendingOperations)
            #expect(holding.decision?.attendeePayments[dropIn] == (usesHostCredit ? .prepaid(paidDropInReceipt) : .needsPayment))
            #expect(holding.decision?.purchaseID == (usesHostCredit ? nil : paidHostReceipt))
            #expect(holding.decision?.attendeePayments[regular] == .prepaid(regularReceipt))
            let history = try peer.store.ledgerHistory()
            #expect(history.contains(groupFact) && history.contains(soloFact))
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: fixture.second.store, expectedRemainingSessions: 1)
        let chooser = keepGroupVisitPaid ? restored.second : restored.first
        let other = keepGroupVisitPaid ? restored.first : restored.second
        let kept = keepGroupVisitPaid ? groupAssignment : soloAssignment
        let released = keepGroupVisitPaid ? soloAssignment : groupAssignment
        let releasedPayment = keepGroupVisitPaid ? soloPayment : groupPayment
        let releaseGroupHost = usesHostCredit && !keepGroupVisitPaid
        let restoredReview = try #require(try chooser.store.groupCreditAssignmentConflicts().first)
        #expect(restoredReview == review)
        let choiceID = UUID()
        let decision = try chooser.store.resolveGroupCreditAssignment(restoredReview, keeping: kept, id: choiceID)
        #expect(decision.releasedUses == [releasedPayment] && decision.observedUses == [groupPayment, soloPayment])
        let pending = try await restored.pending(chooser)
        #expect(pending.map(\.operation.id) == [choiceID])
        #expect(try entry(try #require(pending.first)).fact == .resolveGroupCreditAssignment(decision))
        let restoredPending = try restored.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
        let pendingIDs = try await restoredPending.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(pendingIDs == [choiceID])
        #expect(try await restored.upload(chooser) == pending)
        try await restored.fetch([choiceID, choiceID], on: other)
        for store in [chooser.store, other.store, restoredPending] {
            let group = try #require(try store.groupAttendanceReviews()[groupVisit.id])
            #expect(group.headIDs == [groupPayment] && !group.needsReview)
            #expect(group.decision?.attendeeIDs == paidGroup.attendeeIDs)
            #expect(group.decision?.purchaseID == (releaseGroupHost ? nil : paidHostReceipt))
            #expect(group.decision?.payerID == host && group.decision?.attendeePayments[regular] == .prepaid(regularReceipt))
            #expect(group.decision?.attendeePayments[dropIn] ==
                (usesHostCredit || keepGroupVisitPaid ? .prepaid(paidDropInReceipt) : .needsPayment))
            let solo = try store.attendanceReview(appointmentID: soloVisit.id)
            #expect(solo.headIDs == [soloPayment] && solo.decision?.kind == .attended && !solo.hasPendingOutcome)
            #expect(solo.decision?.packagePayment == (keepGroupVisitPaid ? .needsPayment : .prepaid(soloAssignment)))
            let history = try store.ledgerHistory()
            #expect(history.contains(groupFact) && history.contains(soloFact))
            let client = keepGroupVisitPaid ? soloClient : groupRecipient
            let rows = try store.sessionLog(for: client, includingCharges: true)
            #expect(rows.filter { $0.id == .releasedAssignmentCharge(releasedPayment, fundingID: released, isGroupPayer: releaseGroupHost) }.count == 1)
            let due = try #require(rows.first { $0.id == .payment(keepGroupVisitPaid ? soloVisit.id : groupVisit.id, isGroupPayer: releaseGroupHost) })
            guard case .sessionCharge(_, _, .needsPayment, needsReview: false) = due.activity else { throw AttendanceError.invalidEntry }
        }
        try await restored.checkCaughtUp()

        let settled = try await restored.restore(from: other.store, expectedRemainingSessions: 1)
        let payingClient = keepGroupVisitPaid ? soloClient : groupRecipient
        let account = PackagePurchaseAccount.personal(payingClient)
        let offerAfter = try settled.second.store.packagePurchaseOffer(for: account)
        let quote = try #require(offerAfter.quote(DevelopmentProfileCloudFixture.package, sessions: 1, date: "2026-12-03"))
        let laterReceipt = UUID()
        #expect(try settled.second.store.recordPackagePurchase(quote, for: account, id: laterReceipt) == .recorded)
        #expect(try await settled.upload(settled.second).map(\.operation.id) == [laterReceipt])
        try await settled.fetch([laterReceipt], on: settled.first)
        let paymentVisit = keepGroupVisitPaid ? soloVisit : groupVisit
        let line = try #require(try settled.first.store.reviewVisitPayment(for: paymentVisit).first { $0.account == account })
        #expect(line.status == .needsPayment)
        let later = UUID()
        switch line.settlement {
        case .solo(let preview)?:
            try settled.first.store.correctAttendance(appointmentID: preview.appointmentID, expectedHeads: preview.outcomeHeads,
                replacement: preview.replacement, note: "Applied prepaid session", expectedBookingHeads: preview.bookingHeads,
                expectedImpact: preview.impact, id: later)
        case .shared(let session, let preview)?:
            _ = try settled.first.store.saveGroupAttendance(preview, in: session, id: later)
        default:
            throw AttendanceError.invalidEntry
        }
        #expect(try await settled.upload(settled.first).map(\.operation.id) == [later])
        try await settled.fetch([later], on: settled.second)
        let finalGroup = try #require(try settled.second.store.groupAttendanceReviews()[groupVisit.id]?.decision)
        #expect(finalGroup.purchaseID == (releaseGroupHost ? laterReceipt : paidHostReceipt))
        #expect(finalGroup.attendeePayments[regular] == .prepaid(regularReceipt))
        #expect(finalGroup.attendeePayments[dropIn] == .prepaid(usesHostCredit || keepGroupVisitPaid ? paidDropInReceipt : laterReceipt))
        let finalSolo = try settled.second.store.attendanceReview(appointmentID: soloVisit.id)
        #expect(finalSolo.decision?.packagePayment == .prepaid(keepGroupVisitPaid ? laterReceipt : soloAssignment))
        let finalRows = try settled.second.store.sessionLog(for: payingClient, includingCharges: true)
        #expect(finalRows.filter { $0.id == .releasedAssignmentCharge(releasedPayment, fundingID: released, isGroupPayer: releaseGroupHost) }.count == 1)
        let finalLedger = try settled.second.store.ledgerHistory()
        #expect(finalLedger.contains(groupFact) && finalLedger.contains(soloFact))
        try await settled.checkCaughtUp()
    }

    private func entry(_ envelope: PracticeSyncStoredOperation) throws -> LedgerEntry {
        #expect(envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        return try PracticeLedgerSyncWire.decode(envelope).entry
    }
}
