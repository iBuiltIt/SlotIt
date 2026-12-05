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

    @Test(arguments: [false, true])
    func separateHostAndDropInPaymentsMergeAcrossRestore(hostAppliesOnFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let first = fixture.first, second = fixture.second
        let host = fixture.clientID, member = fixture.recipientID, guest = try #require(fixture.thirdClientID)
        let group = try first.store.createClientGroup(memberIDs: [host, member], defaults: .init(duration: 60))
        let hostAccount = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: host)
        let smaller = GroupPackage(duration: 60, people: 2), full = GroupPackage(duration: 60, people: 3)
        let personal = DevelopmentProfileCloudFixture.package
        func buy(_ shape: GroupPackage, for account: PackagePurchaseAccount) throws -> UUID {
            let offer = try first.store.packagePurchaseOffer(for: account)
            let quote = try #require(offer.quote(shape, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
            let id = UUID()
            #expect(try first.store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
            return id
        }
        let baseReceipt = try buy(smaller, for: hostAccount)
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let setup = try await fixture.upload(first)
        let booking = try #require(setup.first { $0.operation.recordType == PracticeBookingSyncWire.groupRecordType })
        #expect(Set(setup.map(\.operation.id)) == [group.revisionID, baseReceipt, booking.operation.id])
        try await fixture.fetch(setup.map(\.operation.id), on: second)
        let initial = try first.store.groupAttendanceSession(for: visit)
        let people: Set<UUID> = [host, member, guest]
        let original = try first.store.previewGroupAttendance(people, guestCount: 1, useSmallerPackage: true,
                                                                additionalOwnSessions: [guest], in: initial)
        #expect(original.operation.decision?.purchaseID == baseReceipt && original.operation.decision?.overage == .open(coveredPeople: 2))
        #expect(original.operation.decision?.attendeePayments == [guest: .needsPayment])
        let recorded = UUID()
        _ = try first.store.saveGroupAttendance(original, in: initial, id: recorded)
        #expect(try await fixture.upload(first).map(\.operation.id) == [recorded])
        try await fixture.fetch([recorded], on: second)
        let fullReceipt = try buy(full, for: hostAccount)
        let guestReceipt = try buy(personal, for: .personal(guest))
        let credits = try await fixture.upload(first)
        #expect(Set(credits.map(\.operation.id)) == [fullReceipt, guestReceipt])
        try await fixture.fetch(credits.map(\.operation.id), on: second)

        let applyingHost = hostAppliesOnFirst ? first : second
        let applyingGuest = hostAppliesOnFirst ? second : first
        let line = try #require(try applyingHost.store.reviewVisitPayment(for: visit).first(where: \.isHost))
        guard case .overage(let groupPreview)? = line.settlement else { throw AttendanceError.invalidEntry }
        try applyingHost.store.saveGroupOverages(groupPreview)
        let groupRecords = try await fixture.pending(applyingHost)
        let groupEntry = try #require(groupRecords.first)
        guard case .groupAttendance(let groupOperation) = try PracticeLedgerSyncWire.decode(groupEntry).entry.fact else { throw AttendanceError.invalidEntry }
        #expect(groupRecords.count == 1 && groupOperation.predecessors == [recorded] && groupOperation.bookingHeads == initial.bookingHeads)
        #expect(groupOperation.overageResolution == .applyPrepaidSession && groupOperation.decision?.purchaseID == fullReceipt)
        #expect(groupOperation.decision?.attendeePayments == [guest: .needsPayment])
        let groupBackup = try fixture.restoreLocal(from: applyingHost.store, expectedRemainingSessions: 7)
        #expect(try groupBackup.prepareBackupExport().summary.pending == 1)
        #expect(try groupBackup.groupAttendanceReviews()[visit.id]?.decision == groupOperation.decision)

        let guestLine = try personalLine(for: visit, on: applyingGuest.store)
        guard case .shared(let guestSession, let guestPreview)? = guestLine.settlement else { throw AttendanceError.invalidEntry }
        #expect(guestPreview.operation.predecessors == [recorded] && guestPreview.operation.decision?.purchaseID == baseReceipt)
        #expect(guestPreview.operation.decision?.attendeePayments == [guest: .prepaid(guestReceipt)])
        let guestID = UUID()
        _ = try applyingGuest.store.saveGroupAttendance(guestPreview, in: guestSession, id: guestID)
        let guestRecords = try await fixture.pending(applyingGuest)
        #expect(guestRecords.map(\.operation.id) == [guestID])
        #expect(try guestRecords.first.map { try PracticeLedgerSyncWire.decode($0).entry.fact } == .groupAttendance(guestPreview.operation))
        let guestBackup = try fixture.restoreLocal(from: applyingGuest.store, expectedRemainingSessions: 6)
        #expect(try guestBackup.prepareBackupExport().summary.pending == 1)
        #expect(try guestBackup.groupAttendanceReviews()[visit.id]?.decision == guestPreview.operation.decision)
        #expect(try await fixture.upload(applyingHost) == groupRecords)
        #expect(try await fixture.upload(applyingGuest) == guestRecords)
        if hostAppliesOnFirst {
            try await fixture.fetch([guestID, guestID], on: applyingHost)
            try await fixture.fetch([groupEntry.operation.id], on: applyingGuest)
        } else {
            try await fixture.fetch([groupEntry.operation.id, groupEntry.operation.id], on: applyingGuest)
            try await fixture.fetch([guestID], on: applyingHost)
        }
        let heads: Set<UUID> = [groupEntry.operation.id, guestID]
        let result = GroupAttendanceDecision(attendeeIDs: people, purchaseID: fullReceipt, guestCount: 1,
            attendeePayments: [guest: .prepaid(guestReceipt)], payerID: host)
        for peer in [first, second] {
            #expect(try peer.store.groupAttendanceReviews()[visit.id]?.recordedChoices.isEmpty == true)
            try checkPaid(on: peer.store, visit: visit, heads: heads, decision: result, host: host, guest: guest,
                          groupReceipt: fullReceipt, dropInReceipt: guestReceipt, groupHeadcount: 3)
            #expect(try peer.store.soloPackages(clientID: host).balances[smaller] == 2)
            try fixture.checkRetained(credits + groupRecords + guestRecords, on: peer)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: first.store, expectedRemainingSessions: 6)
        let live = try restored.second.store.groupAttendanceSession(for: visit)
        let edit = try restored.second.store.previewGroupAttendance([host, guest], guestCount: 2, in: live)
        let edited = GroupAttendanceDecision(attendeeIDs: [host, guest], purchaseID: fullReceipt, guestCount: 2,
            attendeePayments: [guest: .prepaid(guestReceipt)], payerID: host)
        #expect(edit.operation.predecessors == heads && edit.operation.decision == edited)
        let editID = UUID()
        _ = try restored.second.store.saveGroupAttendance(edit, in: live, id: editID)
        let wire = try await restored.upload(restored.second)
        #expect(wire.map(\.operation.id) == [editID])
        #expect(try wire.first.map { try PracticeLedgerSyncWire.decode($0).entry.fact } == .groupAttendance(edit.operation))
        try await restored.fetch([editID], on: restored.first)
        try checkPaid(on: restored.first.store, visit: visit, heads: [editID], decision: edited, host: host, guest: guest,
                      groupReceipt: fullReceipt, dropInReceipt: guestReceipt, groupHeadcount: 3)
        try await restored.checkCaughtUp()
    }

    private func personalLine(for visit: Appointment, on store: PracticeStore) throws -> VisitPaymentLine {
        let lines = try store.reviewVisitPayment(for: visit)
        return try #require(lines.first { !$0.isHost })
    }

    private func checkPaid(on store: PracticeStore, visit: Appointment, heads: Set<UUID>, decision: GroupAttendanceDecision,
                           host: UUID, guest: UUID, groupReceipt: UUID, dropInReceipt: UUID, groupHeadcount: Int = 2) throws {
        let attendance = try #require(try store.groupAttendanceReviews()[visit.id])
        #expect(attendance.headIDs == heads && attendance.decision == decision && !attendance.needsReview)
        #expect(try personalLine(for: visit, on: store).status == .covered)
        #expect(try store.soloPackages(clientID: host).balances[GroupPackage(duration: 60, people: groupHeadcount)] == 1)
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
