import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentDropInPaymentChoiceSyncTests {
    @Test(arguments: [false, true], [false, true])
    func reviewPaymentKeepsTheBaseDebitWithUpgradeOrNoCharge(hadOverage: Bool, upgrades: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let author = hadOverage ? fixture.second : fixture.first
        let receiver = hadOverage ? fixture.first : fixture.second
        let dropIn = try #require(fixture.thirdClientID)
        let members = [fixture.clientID, fixture.recipientID]
        let group = try author.store.createClientGroup(memberIDs: members, defaults: .init(duration: 60, name: "Example pair"))
        #expect(try await fixture.upload(author).map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: receiver)

        let base = GroupPackage(duration: 60, people: 2)
        let full = GroupPackage(duration: 60, people: 3)
        let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: fixture.clientID)
        let quote = try #require(try author.store.packagePurchaseOffer(for: account)
            .quote(base, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
        let purchase = UUID()
        #expect(try author.store.recordPackagePurchase(quote, for: account, id: purchase) == .recorded)
        #expect(try await fixture.upload(author).map(\.operation.id) == [purchase])
        try await fixture.fetch([purchase], on: receiver)

        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let booking = try await fixture.upload(author)
        #expect(booking.count == 1)
        try await fixture.fetch(booking.map(\.operation.id), on: receiver)
        let roster = Set(members).union([dropIn])
        let session = try author.store.groupAttendanceSession(for: visit)
        let initial = try author.store.previewGroupAttendance(roster, useSmallerPackage: hadOverage, in: session)
        #expect(initial.operation.decision?.purchaseID == (hadOverage ? purchase : nil))
        #expect(initial.operation.decision?.overage == (hadOverage ? .open(coveredPeople: 2) : nil))
        let attendance = UUID()
        _ = try author.store.saveGroupAttendance(initial, in: session, id: attendance)
        #expect(try await fixture.upload(author).map(\.operation.id) == [attendance])
        try await fixture.fetch([attendance], on: receiver)
        let lines = try author.store.reviewVisitPayment(for: visit)
        let host = try #require(lines.first { $0.isHost })
        let review = try #require(host.dropInPayment)
        let upgrade = try #require(review.upgrade)
        #expect(host.status == (hadOverage ? .overage : .needsPayment))
        #expect(review.account == .personal(fixture.clientID) && review.required == full && review.base == base)
        #expect(review.dropIns.map(\.id) == [dropIn] && review.complimentaryPlaces == 1)
        #expect(upgrade.baseRate == 8_000 && upgrade.fullRate == 11_000 && upgrade.quote.charge == 3_000)
        let choice: VisitDropInPayment.Choice = upgrades ? .upgrade : .noCharge(clients: [dropIn], guests: 0)
        let choiceID = UUID()
        try author.store.saveDropInPayment(choice, from: review, id: choiceID)
        try author.store.saveDropInPayment(choice, from: review, id: choiceID)
        let pending = try await fixture.pending(author)
        #expect(pending.map(\.operation.id) == [choiceID])
        let envelope = try #require(pending.first)
        #expect(envelope.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        let entry = try PracticeLedgerSyncWire.decode(envelope).entry
        #expect(entry.clientID == nil && entry.paymentApplicationID == nil)
        let expected = GroupAttendanceDecision(attendeeIDs: roster, purchaseID: purchase,
            attendeePayments: upgrades ? [:] : [dropIn: .noCharge], payerID: fixture.clientID,
            upgrade: upgrades ? upgrade : nil)
        let recorded = GroupAttendanceOperation(appointmentID: visit.id, roster: session.roster, scheduled: time,
            bookingHeads: session.bookingHeads, predecessors: [attendance], decision: expected,
            dropInPaymentResolution: upgrades ? .upgrade : .noCharge)
        #expect(entry.fact == .groupAttendance(recorded))

        let local = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 3)
        let pendingIDs = try await local.db.read { db in
            try UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")
        }
        #expect(pendingIDs == [choiceID])
        try checkPayment(on: local, visit: visit, head: choiceID, expected: expected, personalID: fixture.clientID,
                         base: base, full: full, upgrade: upgrade, originalChoice: choiceID)
        #expect(try await fixture.upload(author, acknowledge: false) == pending)
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        #expect(try await fixture.upload(author) == pending)
        for peer in [author, receiver] {
            try checkPayment(on: peer.store, visit: visit, head: choiceID, expected: expected, personalID: fixture.clientID,
                             base: base, full: full, upgrade: upgrade, originalChoice: choiceID)
            try fixture.checkRetained(pending, on: peer)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: receiver.store, expectedRemainingSessions: 3)
        let corrected = GroupAttendanceDecision(attendeeIDs: [fixture.clientID, dropIn], purchaseID: purchase,
            guestCount: 1, attendeePayments: expected.attendeePayments, payerID: fixture.clientID, upgrade: expected.upgrade)
        let freshSession = try restored.second.store.groupAttendanceSession(for: visit)
        let further = try restored.second.store.previewGroupAttendance(corrected.attendeeIDs, guestCount: 1, in: freshSession)
        #expect(further.operation.predecessors == [choiceID] && further.operation.decision == corrected)
        let furtherID = UUID()
        _ = try restored.second.store.saveGroupAttendance(further, in: freshSession, id: furtherID)
        let sent = try await restored.upload(restored.second)
        #expect(sent.map(\.operation.id) == [furtherID])
        #expect(try sent.first.map { try PracticeLedgerSyncWire.decode($0).entry.fact } == .groupAttendance(further.operation))
        try await restored.fetch([furtherID], on: restored.first)
        for peer in [restored.first, restored.second] {
            try checkPayment(on: peer.store, visit: visit, head: furtherID, expected: corrected, personalID: fixture.clientID,
                             base: base, full: full, upgrade: upgrade, originalChoice: choiceID)
        }
        try await restored.checkCaughtUp()
    }

    private func checkPayment(on store: PracticeStore, visit: Appointment, head: UUID, expected: GroupAttendanceDecision,
                              personalID: UUID, base: GroupPackage, full: GroupPackage, upgrade: VisitSessionUpgrade,
                              originalChoice: UUID) throws {
        let review = try #require(try store.groupAttendanceReviews()[visit.id])
        #expect(review.headIDs == [head] && review.decision == expected && !review.needsReview)
        let balances = try store.soloPackages(clientID: personalID).balances
        #expect(balances[base] == 1 && balances[full, default: 0] == 0)
        #expect(try store.dailyValue(on: upgrade.quote.date).paymentsCollected == (expected.upgrade == nil ? 0 : 3_000))
        let rows = try store.sessionLog(for: personalID, includingCharges: true)
        let debit = rows.filter { $0.id == .payment(visit.id, isGroupPayer: true) }
        #expect(debit.count == 1)
        guard case .sessionCharge(_, _, .prepaid(let receipt), needsReview: false)? = debit.first?.activity
        else { throw AttendanceError.invalidEntry }
        #expect(receipt == expected.purchaseID)
        let upgrades = rows.filter {
            if case .sessionUpgrade = $0.activity { return true }
            return false
        }
        if expected.upgrade == nil {
            #expect(upgrades.isEmpty)
        } else {
            #expect(upgrades.map(\.id) == [.transaction(originalChoice)])
            #expect(upgrades.first?.activity == .sessionUpgrade(upgrade))
        }
    }
}
