import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
@Suite struct DevelopmentLedgerSyncTests {
    @Test func groupPurchaseAttendanceClearAndVoidResumeAcrossRestore() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let author = fixture.first
        let receiver = fixture.second
        let members: [UUID] = [fixture.clientID, fixture.recipientID]
        let group = try author.store.createClientGroup(memberIDs: members, defaults: .init(duration: 60, name: "Example pair"))
        let groupWrite = try await fixture.upload(author)
        #expect(groupWrite.map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: receiver)

        let package = GroupPackage(duration: 60, people: 2)
        let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: fixture.clientID)
        let quote = try #require(try author.store.packagePurchaseOffer(for: account)
            .quote(package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
        let purchaseID = UUID()
        #expect(try author.store.recordPackagePurchase(quote, for: account, id: purchaseID) == .recorded)
        let pendingPurchase = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 4)
        #expect(try pendingLedgerIDs(pendingPurchase) == [purchaseID])
        let purchaseRecords = try await fixture.upload(author)
        #expect(purchaseRecords.map(\.operation.id) == [purchaseID])
        #expect(purchaseRecords.map(\.operation.recordType) == [PracticeLedgerSyncWire.ordinaryRecordType])
        let purchase = try #require(purchaseRecords.first)
        #expect(try PracticeLedgerSyncWire.decode(purchase).entry.fact == .groupPurchase(quote))
        try await fixture.fetch([purchaseID, purchaseID], on: receiver)

        let visit = try receiver.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time(540))
        let booking = try await fixture.upload(receiver)
        #expect(booking.count == 1)
        let bookingReceipt = try #require(booking.first)
        #expect(try PracticeBookingSyncWire.booking(bookingReceipt).appointmentID == visit.id)
        let session = try receiver.store.groupAttendanceSession(for: visit)
        let preview = try receiver.store.previewGroupAttendance(Set(members), in: session)
        #expect(preview.operation.decision?.purchaseID == purchaseID)
        let attendanceID = UUID()
        _ = try receiver.store.saveGroupAttendance(preview, in: session, id: attendanceID)
        let attendance = try await fixture.upload(receiver)
        #expect(attendance.map(\.operation.id) == [attendanceID])
        #expect(attendance.map(\.operation.recordType) == [PracticeLedgerSyncWire.ordinaryRecordType])
        try await fixture.fetch([attendanceID, bookingReceipt.operation.id], on: author)
        for peer in [author, receiver] {
            let settled = try peer.store.groupAttendanceReviews()[visit.id]
            #expect(settled?.headIDs == [attendanceID])
            #expect(settled?.needsReview == false)
            #expect(settled?.decision == preview.operation.decision)
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances[package] == 1)
            #expect(try pendingLedgerIDs(peer.store).isEmpty)
        }

        let restored = try await fixture.restore(from: author.store, expectedRemainingSessions: 3)
        let clearSession = try restored.first.store.groupAttendanceSession(for: visit)
        let cleared = try restored.first.store.previewGroupAttendance(nil, in: clearSession)
        let clearID = UUID()
        _ = try restored.first.store.saveGroupAttendance(cleared, in: clearSession, id: clearID)
        let clear = try await restored.upload(restored.first)
        #expect(clear.map(\.operation.id) == [clearID])
        try await restored.fetch([clearID], on: restored.second)
        let active = try restored.second.store.packagePurchaseVersion(id: purchaseID)
        let voidID = UUID()
        let removed = try restored.second.store.revisePackagePurchase(id: purchaseID, to: nil, ifCurrent: active, operationID: voidID)
        let void = try await restored.upload(restored.second)
        #expect(void.map(\.operation.id) == [voidID])
        try await restored.fetch([voidID], on: restored.first)
        for peer in [restored.first, restored.second] {
            let reviewed = try peer.store.groupAttendanceReviews()[visit.id]
            #expect(reviewed?.headIDs == [clearID])
            #expect(reviewed?.decision == nil)
            #expect(try peer.store.packagePurchaseVersion(id: purchaseID) == removed)
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances[package, default: 0] == 0)
            #expect(try pendingLedgerIDs(peer.store).isEmpty)
        }
        try await restored.checkCaughtUp()
    }

    @Test func assigningGroupCreditWaitsForFundingAndSupportsDisbandAfterRestore() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let first = fixture.first
        let second = fixture.second
        let group = try first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                     defaults: .init(duration: 60, name: "Example pair"))
        #expect(try await fixture.upload(first).map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: second)
        let package = GroupPackage(duration: 60, people: 2)
        let account = PackagePurchaseAccount.group(group.id)
        let quote = try #require(try first.store.packagePurchaseOffer(for: account).quote(package, sessions: 2, date: "2026-12-01"))
        let purchaseID = UUID()
        #expect(try first.store.recordPackagePurchase(quote, for: account, id: purchaseID) == .recorded)
        #expect(try await fixture.upload(first).map(\.operation.id) == [purchaseID])
        #expect(try first.store.previewGroupDisband(groupID: group.id).unassigned == [package: 2])

        let transferID = UUID()
        try first.store.movePackageCredit(from: account, to: fixture.recipientID, package: package, sessions: 2,
                                         expectedBalance: 2, id: transferID)
        let pending = try await fixture.pending(first)
        let receipt = try #require(pending.first)
        #expect(pending.map(\.operation.id) == [transferID])
        guard case .packageCreditMove(let moved) = try PracticeLedgerSyncWire.decode(receipt).entry.fact else {
            Issue.record("Expected an assignment of group credit")
            return
        }
        #expect(moved.sourceGroupID == group.id && moved.recipientID == fixture.recipientID)
        #expect(moved.allocations == [purchaseID: 2])
        let local = try fixture.restoreLocal(from: first.store, expectedRemainingSessions: 4)
        #expect(try pendingLedgerIDs(local) == [transferID])
        #expect(try local.soloPackages(clientID: fixture.recipientID).balances[package] == 2)

        #expect(try await fixture.upload(first) == pending)
        try await fixture.fetch([transferID], on: second)
        #expect(try second.store.ledgerHistory().allSatisfy { $0.id != transferID })
        try await fixture.fetch([purchaseID], on: second)
        for peer in [first, second] {
            #expect(try peer.store.previewGroupDisband(groupID: group.id).unassigned.isEmpty)
            #expect(try peer.store.soloPackages(clientID: fixture.recipientID).balances[package] == 2)
            #expect(try pendingLedgerIDs(peer.store).isEmpty)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: second.store, expectedRemainingSessions: 4)
        let preview = try restored.first.store.previewGroupDisband(groupID: group.id)
        let disband = UUID()
        try restored.first.store.disbandGroup(preview, id: disband)
        #expect(try await restored.upload(restored.first).map(\.operation.id) == [disband])
        try await restored.fetch([disband], on: restored.second)
        #expect(try restored.second.store.clientGroups().isEmpty)
        #expect(try restored.second.store.disbandedClientGroups().map(\.id) == [group.id])
        #expect(try restored.second.store.soloPackages(clientID: fixture.recipientID).balances[package] == 2)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func buyAndApplyWaitsForItsOtherEnvelope(applicationFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true, maximumPeople: 3)
        let author = fixture.first
        let receiver = fixture.second
        let memberIDs = [fixture.clientID, fixture.recipientID]
        let dropInID = try #require(fixture.thirdClientID)
        let group = try author.store.createClientGroup(memberIDs: memberIDs, defaults: .init(duration: 60, name: "Example pair"))
        #expect(try await fixture.upload(author).map(\.operation.id) == [group.revisionID])
        try await fixture.fetch([group.revisionID], on: receiver)
        let visit = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time(540))
        let booked = try await fixture.upload(author)
        #expect(booked.count == 1)
        try await fixture.fetch(booked.map(\.operation.id), on: receiver)
        let initialSession = try author.store.groupAttendanceSession(for: visit)
        let preview = try author.store.previewGroupAttendance(Set(memberIDs).union([dropInID]), in: initialSession)
        let initialAttendanceID = UUID()
        _ = try author.store.saveGroupAttendance(preview, in: initialSession, id: initialAttendanceID)
        #expect(try await fixture.upload(author).map(\.operation.id) == [initialAttendanceID])
        try await fixture.fetch([initialAttendanceID], on: receiver)

        let lines = try author.store.reviewVisitPayment(for: visit)
        let review = try #require(lines.first(where: \.isHost)?.dropInPayment)
        let quote = try #require(review.offer.quote(review.required, sessions: 2, date: "2026-12-03", planID: review.pricingPlanID))
        let applicationID = UUID()
        try author.store.saveDropInPayment(.purchase(quote), from: review, id: applicationID)
        let submitted = try await fixture.pending(author)
        #expect(submitted.count == 2)
        let purchase = try #require(submitted.first { $0.operation.id != applicationID })
        let applied = try #require(submitted.first { $0.operation.id == applicationID })
        let purchaseEntry = try PracticeLedgerSyncWire.decode(purchase).entry
        let purchaseID = purchaseEntry.id
        let attendanceEntry = try PracticeLedgerSyncWire.decode(applied).entry
        #expect(purchaseEntry.fact == .groupPurchase(quote))
        #expect(purchaseEntry.paymentApplicationID == applicationID)
        #expect(purchaseEntry.matchesPaymentApplication(attendanceEntry))
        let local = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 3)
        #expect(try pendingLedgerIDs(local) == [purchaseID, applicationID])
        #expect(try local.groupAttendanceReviews()[visit.id]?.decision?.purchaseID == purchaseID)

        #expect(try await fixture.upload(author) == submitted)
        let first = applicationFirst ? applicationID : purchaseID
        let last = applicationFirst ? purchaseID : applicationID
        try await fixture.fetch([first, first], on: receiver)
        #expect(try receiver.store.ledgerHistory().allSatisfy { $0.id != purchaseID && $0.id != applicationID })
        #expect(try receiver.store.groupAttendanceReviews()[visit.id]?.headIDs == [initialAttendanceID])
        try await fixture.fetch([last], on: receiver)
        for peer in [author, receiver] {
            let state = try peer.store.groupAttendanceReviews()[visit.id]
            #expect(state?.headIDs == [applicationID] && state?.needsReview == false)
            #expect(state?.decision?.purchaseID == purchaseID)
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances[review.required] == 1)
            #expect(try pendingLedgerIDs(peer.store).isEmpty)
            try fixture.checkRetained(submitted, on: peer)
        }

        let restored = try await fixture.restore(from: receiver.store, expectedRemainingSessions: 3)
        #expect(try restored.second.store.groupAttendanceReviews()[visit.id]?.decision?.purchaseID == purchaseID)
        let session = try restored.first.store.groupAttendanceSession(for: visit)
        let cleared = try restored.first.store.previewGroupAttendance(nil, in: session)
        let clearID = UUID()
        _ = try restored.first.store.saveGroupAttendance(cleared, in: session, id: clearID)
        #expect(try await restored.upload(restored.first).map(\.operation.id) == [clearID])
        try await restored.fetch([clearID], on: restored.second)
        #expect(try restored.second.store.groupAttendanceReviews()[visit.id]?.headIDs == [clearID])
        #expect(try restored.second.store.soloPackages(clientID: fixture.clientID).balances[review.required] == 2)
        try await restored.checkCaughtUp()
    }

    @Test func independentBillingEditsAndAnExplicitClearExchangeAndRestore() async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first
        let second = fixture.second
        let practice = PracticeBilling(visitRate: 6_000, guest: .init(price: 1_200, usage: .quarter),
                                       allowsLateCancellationCharge: true, allowsNoShowCharge: true)
        let client = ClientBilling(visitRate: 7_000, guest: .init(price: 2_000, usage: .half))
        let guest = VisitGuest(attending: true, terms: .init(price: 2_500, usage: .one))
        let visit = try first.store.book(clientID: fixture.clientID, at: time(540))
        try first.store.setPracticeBilling(practice)
        try first.store.setVisitGuest(guest, appointmentID: visit.id)
        try second.store.setClientBilling(client, clientID: fixture.clientID)
        let initial = try await fixture.upload(first)
        #expect(initial.count == 2)
        let booking = try #require(initial.first { $0.operation.recordType == PracticeBookingSyncWire.recordType })
        let practiceRevision = try #require(initial.first { $0.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType })
        let guestRevisions = try await fixture.upload(first)
        #expect(guestRevisions.count == 1)
        let guestRevision = try #require(guestRevisions.first)
        let clientRevisions = try await fixture.upload(second)
        #expect(clientRevisions.count == 1)
        let clientRevision = try #require(clientRevisions.first)
        guard case .billing(let storedPractice) = try PracticeLedgerSyncWire.decode(practiceRevision).entry.fact,
              case .billing(let storedClient) = try PracticeLedgerSyncWire.decode(clientRevision).entry.fact,
              case .billing(let storedGuest) = try PracticeLedgerSyncWire.decode(guestRevision).entry.fact else {
            Issue.record("Expected three billing revisions")
            return
        }
        #expect(storedPractice.change == .practice(practice))
        #expect(storedClient.change == .client(client))
        #expect(storedGuest.change == .visit(appointmentID: visit.id, guest))
        try await fixture.fetch([guestRevision.operation.id], on: second)
        try await fixture.fetch([clientRevision.operation.id], on: first)
        try await fixture.fetch([practiceRevision.operation.id, booking.operation.id], on: second)
        for peer in [first, second] {
            #expect(try peer.store.practiceBilling() == practice)
            #expect(try peer.store.clientBilling(clientID: fixture.clientID) == client)
            #expect(try peer.store.visitGuest(appointmentID: visit.id) == guest)
            #expect(try pendingLedgerIDs(peer.store).isEmpty)
        }

        let restored = try await fixture.restore(from: second.store)
        let cleared = VisitGuest(attending: false)
        try restored.first.store.setVisitGuest(cleared, appointmentID: visit.id)
        let expected = try await restored.pending(restored.first)
        #expect(expected.count == 1)
        let pending = try restored.restoreLocal(from: restored.first.store)
        #expect(try pending.visitGuest(appointmentID: visit.id) == cleared)
        #expect(try pendingLedgerIDs(pending) == Set(expected.map(\.operation.id)))
        #expect(try await restored.upload(restored.first) == expected)
        try await restored.fetch(expected.map(\.operation.id), on: restored.second)
        #expect(try restored.second.store.visitGuest(appointmentID: visit.id) == cleared)
        #expect(try restored.second.store.practiceBilling() == practice)
        #expect(try restored.second.store.clientBilling(clientID: fixture.clientID) == client)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanResolveARefundConflictKeepingTheOtherPeersAmount(fromSecond: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let first = fixture.first
        let second = fixture.second
        let purchaseID = try first.store.recordPurchase(.init(date: "2026-12-01", sessions: 3, amount: 15_000),
                                                        clientID: fixture.clientID)
        #expect(try await fixture.upload(first).map(\.operation.id) == [purchaseID])
        try await fixture.fetch([purchaseID], on: second)
        let left = try first.store.refundPurchase(purchaseID, on: "2026-12-02", sessions: 2, amount: 9_000)
        let right = try second.store.refundPurchase(purchaseID, on: "2026-12-02", sessions: 2, amount: 10_000)
        #expect(try await fixture.upload(first).map(\.operation.id) == [left])
        #expect(try await fixture.upload(second).map(\.operation.id) == [right])
        try await fixture.fetch([left], on: second)
        try await fixture.fetch([right], on: first)
        let expected = try first.store.reviewRefundConflict(purchaseID: purchaseID)
        #expect(expected.needsResolution)
        #expect(expected.headIDs == [left, right])
        #expect(Set(expected.choices.map(\.refund.amount)) == [9_000, 10_000])
        #expect(try second.store.reviewRefundConflict(purchaseID: purchaseID) == expected)

        let pendingPractice = try await fixture.restore(from: first.store, expectedRemainingSessions: 5)
        #expect(try pendingPractice.second.store.reviewRefundConflict(purchaseID: purchaseID) == expected)
        let author = fromSecond ? second : first
        let receiver = fromSecond ? first : second
        let chosen = fromSecond ? left : right
        try author.store.resolveRefunds(expected, keeping: [chosen])
        let pending = try await fixture.pending(author)
        let operation = try #require(pending.first)
        guard case .resolveRefunds(let choice) = try PracticeLedgerSyncWire.decode(operation).entry.fact else {
            Issue.record("Expected a refund choice")
            return
        }
        #expect(pending.count == 1)
        #expect(choice.predecessors == [left, right])
        #expect(choice.keeping == [chosen])
        let localRestore = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: 3)
        #expect(try pendingLedgerIDs(localRestore) == [operation.operation.id])
        #expect(try await fixture.upload(author) == pending)
        try await fixture.fetch([operation.operation.id, operation.operation.id], on: receiver)
        for peer in [author, receiver] {
            let refunds = try peer.store.refundState(purchaseID: purchaseID)
            #expect(!refunds.needsResolution && !refunds.hasPendingOperations)
            #expect(Set(refunds.applied.keys) == [chosen])
            #expect(refunds.amount == (fromSecond ? 9_000 : 10_000))
            #expect(try peer.store.sessionBalance(for: fixture.clientID).remainingQuarterUnits == 4)
            #expect(try pendingLedgerIDs(peer.store).isEmpty)
        }
        let restored = try await fixture.restore(from: receiver.store, expectedRemainingSessions: 3)
        let later = try restored.edit(restored.first) { $0.email = DevelopmentProfileCloudFixture.independentEmail }
        #expect(try await restored.upload(restored.first).map(\.operation.id) == [later])
        try await restored.fetch([later], on: restored.second)
        #expect(try restored.second.store.clientProfile(id: fixture.clientID).details.email == DevelopmentProfileCloudFixture.independentEmail)
        #expect(try restored.second.store.refundState(purchaseID: purchaseID) == receiver.store.refundState(purchaseID: purchaseID))
        try await fixture.checkCaughtUp()
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func currentReceiptsPreserveAllFieldsAndAcceptAMoneyOnlyRefundAfterRestore(noteFromSecond: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let noteAuthor = noteFromSecond ? fixture.second : fixture.first
        let plainAuthor = noteFromSecond ? fixture.first : fixture.second
        let client = fixture.recipientID
        let withNote = SessionPurchase(date: "2026-12-01", sessions: 3, amount: 14_400,
                                       listedRate: 5_000, note: "Terms confirmed before payment.")
        let withoutNote = SessionPurchase(date: "2026-12-02", sessions: 2, amount: 9_700, listedRate: nil, note: nil)
        let noteID = UUID(), plainID = UUID()
        let receipts = [(noteAuthor, noteID, withNote), (plainAuthor, plainID, withoutNote)]
        for (author, id, request) in receipts {
            #expect(try author.store.recordPurchase(request, clientID: client, id: id) == id)
            #expect(try author.store.recordPurchase(request, clientID: client, id: id) == id)
            let queued = try await fixture.pending(author)
            #expect(queued.map(\.operation.id) == [id])
            let envelope = try #require(queued.first)
            let entry = try PracticeLedgerSyncWire.decode(envelope).entry
            #expect(envelope.operation.recordType == PracticeLedgerSyncWire.recordType)
            #expect(entry.clientID == client && entry.fact == .purchase(request) && entry.paymentApplicationID == nil)
            let local = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: Decimal(2 + request.sessions))
            #expect(try pendingLedgerIDs(local) == [id])
            #expect(try local.ledgerHistory(for: client) == [entry])
            #expect(try local.dailyValue(on: request.date).paymentsCollected == request.amount)
            #expect(try await fixture.upload(author, acknowledge: false) == queued)
        }
        try await fixture.fetch([noteID, noteID], on: plainAuthor)
        try await fixture.fetch([plainID, plainID], on: noteAuthor)
        #expect(try await fixture.upload(noteAuthor).map(\.operation.id) == [noteID])
        #expect(try await fixture.upload(plainAuthor).map(\.operation.id) == [plainID])
        for peer in [noteAuthor, plainAuthor] {
            try checkReceipt(withNote, id: noteID, on: peer.store, client: client)
            try checkReceipt(withoutNote, id: plainID, on: peer.store, client: client)
            #expect(try peer.store.sessionBalance(for: client).remainingQuarterUnits == 20)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: plainAuthor.store, expectedRemainingSessions: 7)
        let editor = restored.second
        try checkReceipt(withNote, id: noteID, on: editor.store, client: client)
        try checkReceipt(withoutNote, id: plainID, on: editor.store, client: client)
        let refundAmount = 1_500
        let preview = try editor.store.previewRefund(purchaseID: noteID, on: withNote.date, sessions: 0, amount: refundAmount)
        #expect(preview.returnedAmount == refundAmount && preview.remainingQuarterUnits == 20)
        let refund = try editor.store.refundPurchase(noteID, on: withNote.date, sessions: 0, amount: refundAmount)
        let pending = try await restored.pending(editor)
        let adjustment = try #require(pending.first)
        #expect(pending.map(\.operation.id) == [refund])
        #expect(try PracticeLedgerSyncWire.decode(adjustment).entry.fact ==
                .refund(.init(purchaseID: noteID, date: withNote.date, sessions: 0, amount: refundAmount)))
        let pendingRestore = try restored.restoreLocal(from: editor.store, expectedRemainingSessions: 7)
        #expect(try pendingLedgerIDs(pendingRestore) == [refund])
        #expect(try pendingRestore.dailyValue(on: withNote.date).paymentsCollected == withNote.amount - refundAmount)
        #expect(try await restored.upload(editor) == pending)
        try await restored.fetch([refund, refund], on: restored.first)
        for peer in [restored.first, restored.second] {
            try checkReceipt(withNote, id: noteID, on: peer.store, client: client)
            try checkReceipt(withoutNote, id: plainID, on: peer.store, client: client)
            #expect(try peer.store.sessionBalance(for: client).remainingQuarterUnits == 20)
            let applied = try peer.store.refundState(purchaseID: noteID)
            #expect(Set(applied.applied.keys) == [refund] && applied.sessions == 0 && applied.amount == refundAmount)
            #expect(try peer.store.refundState(purchaseID: plainID).applied.isEmpty)
            #expect(try peer.store.dailyValue(on: withNote.date).paymentsCollected == withNote.amount - refundAmount)
            #expect(try peer.store.dailyValue(on: withoutNote.date).paymentsCollected == withoutNote.amount)
        }
        try await restored.checkCaughtUp()
    }

    private func checkReceipt(_ purchase: SessionPurchase, id: UUID, on store: PracticeStore, client: UUID) throws {
        let history = try store.ledgerHistory(for: client).filter { $0.id == id }
        #expect(history.count == 1 && history.first?.fact == .purchase(purchase))
        let rows = try store.sessionLog(for: client).filter { $0.id == .transaction(id) }
        #expect(rows.count == 1 && rows.first?.activity == .purchase(purchase) && rows.first?.date == purchase.date)
    }

    private func pendingLedgerIDs(_ store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in
            try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox UNION SELECT op_id FROM practice_sync_ledger_outbox"))
        }
    }

    private func time(_ minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
    }
}
