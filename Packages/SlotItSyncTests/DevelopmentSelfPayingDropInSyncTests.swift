import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentSelfPayingDropInSyncTests {
    @Test(arguments: [false, true])
    func recordPurchaseThenApplyKeepsTheHostDebit(applicationFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 2)
        let author = applicationFirst ? fixture.second : fixture.first
        let receiver = applicationFirst ? fixture.first : fixture.second
        let dropIn = try #require(fixture.thirdClientID)
        let package = DevelopmentProfileCloudFixture.package
        let members = [fixture.clientID, fixture.recipientID]
        let group = try author.store.createClientGroup(memberIDs: members, defaults: .init(duration: 60, name: "Example pair"))
        #expect(try await fixture.upload(author).map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: receiver)

        let groupPackage = GroupPackage(duration: 60, people: 2)
        let groupAccount = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: fixture.clientID)
        let groupQuote = try #require(try author.store.packagePurchaseOffer(for: groupAccount)
            .quote(groupPackage, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
        let groupReceipt = UUID()
        #expect(try author.store.recordPackagePurchase(groupQuote, for: groupAccount, id: groupReceipt) == .recorded)
        #expect(try await fixture.upload(author).map(\.operation.id) == [groupReceipt])
        try await fixture.fetch([groupReceipt], on: receiver)
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let booked = try await fixture.upload(author)
        #expect(booked.count == 1)
        try await fixture.fetch(booked.map(\.operation.id), on: receiver)
        let session = try author.store.groupAttendanceSession(for: visit)
        let attendance = Set(members).union([dropIn])
        let initial = try author.store.previewGroupAttendance(attendance, additionalOwnSessions: [dropIn], in: session)
        let attendanceID = UUID()
        let prior = try #require(initial.operation.decision)
        #expect(prior.purchaseID == groupReceipt && prior.payerID == fixture.clientID)
        #expect(prior.attendeePayments == [dropIn: .needsPayment])
        _ = try author.store.saveGroupAttendance(initial, in: session, id: attendanceID)
        #expect(try await fixture.upload(author).map(\.operation.id) == [attendanceID])
        try await fixture.fetch([attendanceID], on: receiver)
        let unpaid = try personalLine(for: visit, on: author.store)
        #expect(unpaid.account == .personal(dropIn) && unpaid.status == .needsPayment && unpaid.required == package)
        #expect(unpaid.settlement == nil && unpaid.dropInPayment == nil && !unpaid.requiresPayer)

        let offer = try author.store.packagePurchaseOffer(for: unpaid.account)
        let quote = try #require(offer.quote(unpaid.required, sessions: 2, date: "2026-12-03",
            planID: fixture.originalPlan.id, overrides: .init(sessionPrice: 5_500, discount: .amount(minorUnits: 500))))
        let dropInReceipt = UUID()
        #expect(try author.store.recordPackagePurchase(quote, for: unpaid.account, id: dropInReceipt) == .recorded)
        let purchasePending = try await fixture.pending(author)
        #expect(purchasePending.map(\.operation.id) == [dropInReceipt])
        let receipt = try #require(purchasePending.first)
        let receiptEntry = try PracticeLedgerSyncWire.decode(receipt).entry
        #expect(receipt.operation.recordType == PracticeLedgerSyncWire.personalPurchaseRecordType)
        #expect(receiptEntry.fact == .groupPurchase(quote))
        #expect(receiptEntry.clientID == dropIn && receiptEntry.paymentApplicationID == nil)
        let purchaseRestored = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 5)
        #expect(try pendingIDs(in: purchaseRestored) == [dropInReceipt])
        #expect(try purchaseRestored.groupAttendanceReviews()[visit.id]?.decision == prior)
        #expect(try purchaseRestored.soloPackages(clientID: dropIn).balances[package] == 2)

        let available = try personalLine(for: visit, on: author.store)
        #expect(available.account == unpaid.account && available.status == .needsPayment && available.available == package)
        guard case .shared(let paymentSession, let application)? = available.settlement else { throw AttendanceError.invalidEntry }
        let paid = GroupAttendanceDecision(attendeeIDs: attendance, purchaseID: groupReceipt,
            attendeePayments: [dropIn: .prepaid(dropInReceipt)], payerID: fixture.clientID)
        #expect(application.operation.predecessors == [attendanceID])
        #expect(application.operation.bookingHeads == session.bookingHeads && application.operation.decision == paid)
        let applicationID = UUID()
        _ = try author.store.saveGroupAttendance(application, in: paymentSession, id: applicationID)
        _ = try author.store.saveGroupAttendance(application, in: paymentSession, id: applicationID)
        let pending = try await fixture.pending(author)
        #expect(Set(pending.map(\.operation.id)) == [dropInReceipt, applicationID])
        let payment = try #require(pending.first { $0.operation.id == applicationID })
        #expect(payment.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        #expect(try PracticeLedgerSyncWire.decode(payment).entry.fact == .groupAttendance(application.operation))
        let applicationRestored = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 4)
        #expect(try pendingIDs(in: applicationRestored) == [dropInReceipt, applicationID])
        try checkPaid(on: applicationRestored, visit: visit, heads: [applicationID], decision: paid,
                      host: fixture.clientID, guest: dropIn, groupReceipt: groupReceipt, dropInReceipt: dropInReceipt)

        #expect(try await fixture.upload(author, acknowledge: false) == pending)
        let first = applicationFirst ? applicationID : dropInReceipt
        let last = applicationFirst ? dropInReceipt : applicationID
        try await fixture.fetch([first, first], on: receiver)
        #expect(try receiver.store.groupAttendanceReviews()[visit.id]?.headIDs == [attendanceID])
        #expect(try receiver.store.groupAttendanceReviews()[visit.id]?.decision == prior)
        #expect(try receiver.store.ledgerHistory().allSatisfy { $0.id != applicationID })
        let staged = try personalLine(for: visit, on: receiver.store)
        #expect(staged.status == .needsPayment)
        #expect(staged.available == (applicationFirst ? nil : package))
        try await fixture.fetch([last], on: receiver)
        #expect(try await fixture.upload(author) == pending)
        for peer in [author, receiver] {
            try checkPaid(on: peer.store, visit: visit, heads: [applicationID], decision: paid,
                          host: fixture.clientID, guest: dropIn, groupReceipt: groupReceipt, dropInReceipt: dropInReceipt)
            try fixture.checkRetained(pending, on: peer)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: receiver.store, expectedRemainingSessions: 4)
        for peer in [restored.first, restored.second] {
            try checkPaid(on: peer.store, visit: visit, heads: [applicationID], decision: paid,
                          host: fixture.clientID, guest: dropIn, groupReceipt: groupReceipt, dropInReceipt: dropInReceipt)
        }
        let nextSession = try restored.second.store.groupAttendanceSession(for: visit)
        let further = try restored.second.store.previewGroupAttendance([fixture.clientID, dropIn], guestCount: 1, in: nextSession)
        let corrected = GroupAttendanceDecision(attendeeIDs: [fixture.clientID, dropIn], purchaseID: groupReceipt,
            guestCount: 1, attendeePayments: [dropIn: .prepaid(dropInReceipt)], payerID: fixture.clientID)
        #expect(further.operation.predecessors == [applicationID] && further.operation.decision == corrected)
        let furtherID = UUID()
        _ = try restored.second.store.saveGroupAttendance(further, in: nextSession, id: furtherID)
        let wire = try await restored.upload(restored.second)
        #expect(wire.map(\.operation.id) == [furtherID])
        #expect(try wire.first.map { try PracticeLedgerSyncWire.decode($0).entry.fact } == .groupAttendance(further.operation))
        try await restored.fetch([furtherID], on: restored.first)
        for peer in [restored.first, restored.second] {
            try checkPaid(on: peer.store, visit: visit, heads: [furtherID], decision: corrected,
                          host: fixture.clientID, guest: dropIn, groupReceipt: groupReceipt, dropInReceipt: dropInReceipt)
        }
        try await restored.checkCaughtUp()
    }

    private func personalLine(for visit: Appointment, on store: PracticeStore) throws -> VisitPaymentLine {
        let lines = try store.reviewVisitPayment(for: visit)
        return try #require(lines.first { !$0.isHost })
    }

    private func checkPaid(on store: PracticeStore, visit: Appointment, heads: Set<UUID>, decision: GroupAttendanceDecision,
                           host: UUID, guest: UUID, groupReceipt: UUID, dropInReceipt: UUID) throws {
        let attendance = try #require(try store.groupAttendanceReviews()[visit.id])
        #expect(attendance.headIDs == heads && attendance.decision == decision && !attendance.needsReview)
        #expect(try personalLine(for: visit, on: store).status == .covered)
        #expect(try store.soloPackages(clientID: host).balances[GroupPackage(duration: 60, people: 2)] == 1)
        #expect(try store.soloPackages(clientID: guest).balances[DevelopmentProfileCloudFixture.package] == 1)
        for (clientID, isHost, receiptID) in [(host, true, groupReceipt), (guest, false, dropInReceipt)] {
            let charges = try store.sessionLog(for: clientID, includingCharges: true)
                .filter { $0.id == .payment(visit.id, isGroupPayer: isHost) }
            #expect(charges.count == 1)
            guard case .sessionCharge(_, _, .prepaid(let charged), needsReview: false)? = charges.first?.activity
            else { throw AttendanceError.invalidEntry }
            #expect(charged == receiptID)
        }
        let purchases = try store.ledgerHistory().filter { entry in
            if case .groupPurchase = entry.fact { return entry.clientID == guest }
            return false
        }
        #expect(purchases.map(\.id) == [dropInReceipt])
    }

    private func pendingIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }
}
