import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentMixedPrepaidAttendanceSyncTests {
    @Test(arguments: [false, true])
    func eitherPeerKeepsTheOthersFundingForTheSameVisit(chooseTransfer: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(initialBalance: 1)
        let directPeer = fixture.first, transferPeer = fixture.second
        let recipientID = fixture.recipientID
        let visit = try directPeer.store.book(clientID: recipientID, at: time(540))
        let independentVisit = try directPeer.store.book(clientID: recipientID, at: time(660))
        let bookings = try await fixture.upload(directPeer)
        #expect(bookings.count == 2)
        try await fixture.fetch(bookings.map(\.operation.id), on: transferPeer)
        let bookingID = try #require(try directPeer.store.bookingStates().first { $0.id == visit.id }?.headIDs.first)

        let receiptID = try buy(on: directPeer.store, for: recipientID, fixture: fixture, date: "2026-12-01")
        #expect(try await fixture.upload(directPeer).map(\.operation.id) == [receiptID])
        let transferID = UUID()
        try transferPeer.store.movePackageCredit(from: .personal(fixture.clientID), to: recipientID,
            package: DevelopmentProfileCloudFixture.package, sessions: 1, expectedBalance: 1, id: transferID)
        let sentTransfer = try #require(try await fixture.upload(transferPeer).first)
        guard case .packageCreditMove(let transfer) = try PracticeLedgerSyncWire.decode(sentTransfer).entry.fact else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        #expect(sentTransfer.operation.id == transferID && transfer.allocations == [fixture.purchaseID: 1])

        let direct = try record(visit, on: directPeer.store, expecting: receiptID)
        let moved = try record(visit, on: transferPeer.store, expecting: transferID)
        #expect(try await fixture.upload(directPeer).map(\.operation.id) == [direct.id])
        #expect(try await fixture.upload(transferPeer).map(\.operation.id) == [moved.id])
        try await fixture.fetch([moved.id], on: directPeer)
        try await fixture.fetch([direct.id], on: transferPeer)
        try await fixture.fetch([transferID], on: directPeer)
        try await fixture.fetch([receiptID], on: transferPeer)
        let contested: Set<UUID> = [direct.id, moved.id]
        for peer in [directPeer, transferPeer] {
            try checkOpen(fixture: fixture, on: peer.store, visit: visit, independentVisit: independentVisit,
                          heads: contested, direct: receiptID, transfer: transferID)
        }
        try await fixture.checkCaughtUp()

        let independentReceipt = try buy(on: transferPeer.store, for: recipientID, fixture: fixture, date: "2026-12-03")
        #expect(try await fixture.upload(transferPeer).map(\.operation.id) == [independentReceipt])
        let independent = try record(independentVisit, on: transferPeer.store, expecting: independentReceipt)
        #expect(try await fixture.upload(transferPeer).map(\.operation.id) == [independent.id])
        try await fixture.fetch([independent.id, independentReceipt], on: directPeer)
        let restoredOpen = try await fixture.restore(from: directPeer.store, expectedRemainingSessions: 0)
        let restoredReview = try restoredOpen.second.store.attendanceReview(appointmentID: visit.id)
        #expect(restoredReview.headIDs == contested && restoredReview.hasLedgerConflict && !restoredReview.hasPendingOutcome)

        let active = chooseTransfer ? restoredOpen : fixture
        let author = chooseTransfer ? active.first : active.second
        let receiver = chooseTransfer ? active.second : active.first
        let kept = chooseTransfer ? moved : direct
        let freed = chooseTransfer ? receiptID : transferID
        try author.store.resolveAttendance(appointmentID: visit.id, expectedHeads: contested, choosing: kept.id)
        try author.store.resolveAttendance(appointmentID: visit.id, expectedHeads: contested, choosing: kept.id)
        let pending = try await active.pending(author)
        #expect(pending.count == 1)
        let sent = try #require(pending.first)
        let chosenID = sent.operation.id
        #expect(sent.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        let entry = try PracticeLedgerSyncWire.decode(sent).entry
        guard case .outcome(let choice) = entry.fact else { throw PracticeSyncImportError.unsupportedPayload }
        #expect(choice.appointmentID == visit.id && choice.chosenOperationID == kept.id && choice.predecessors == contested)
        #expect(choice.decision == kept.decision && choice.observedBookingHeads == [bookingID])

        let pendingCopy = try active.restoreLocal(from: author.store, expectedRemainingSessions: 1)
        #expect(try pendingIDs(in: pendingCopy) == [chosenID])
        try checkSettled(on: pendingCopy, visit: visit, kept: kept, chosenID: chosenID, freed: freed, fixture: active)
        #expect(try await active.upload(author) == pending)
        try await active.fetch([chosenID, chosenID], on: receiver)
        for peer in [author, receiver] {
            try checkSettled(on: peer.store, visit: visit, kept: kept, chosenID: chosenID, freed: freed, fixture: active)
            let unrelated = try peer.store.attendanceReview(appointmentID: independentVisit.id)
            #expect(unrelated.headIDs == [independent.id] && unrelated.decision == independent.decision)
            #expect(try pendingIDs(in: peer.store).isEmpty)
            try active.checkRetained(pending, on: peer)
        }
        try await active.checkCaughtUp()

        let restored = try await active.restore(from: receiver.store, expectedRemainingSessions: 1)
        let further = try restored.second.store.book(clientID: recipientID, at: time(780))
        let booking = try #require(try await restored.upload(restored.second).first)
        try await restored.fetch([booking.operation.id], on: restored.first)
        let respend = try record(further, on: restored.second.store, expecting: freed)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [respend.id])
        try await restored.fetch([respend.id], on: restored.first)
        for peer in [restored.first, restored.second] {
            let original = try peer.store.attendanceReview(appointmentID: visit.id)
            let latest = try peer.store.attendanceReview(appointmentID: further.id)
            #expect(original.decision == kept.decision && original.headIDs == [chosenID])
            #expect(latest.decision == respend.decision && latest.headIDs == [respend.id])
            #expect(!original.hasLedgerConflict && !latest.hasLedgerConflict)
            #expect(try peer.store.soloPackages(clientID: recipientID).balances[DevelopmentProfileCloudFixture.package, default: 0] == 0)
        }
        try await restored.checkCaughtUp()
    }

    private struct PaidAttendance {
        let id: UUID
        let decision: AttendanceDecision
    }

    private func time(_ minute: Int) throws -> AppointmentTime {
        try .init(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
    }

    private func buy(on store: PracticeStore, for clientID: UUID, fixture: DevelopmentProfileCloudFixture,
                     date: String) throws -> UUID {
        let account = PackagePurchaseAccount.personal(clientID)
        let offer = try store.packagePurchaseOffer(for: account)
        let quote = try #require(offer.quote(DevelopmentProfileCloudFixture.package, sessions: 1, date: date,
                                            planID: fixture.originalPlan.id))
        let id = UUID()
        #expect(try store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
        return id
    }

    private func record(_ visit: Appointment, on store: PracticeStore, expecting funding: UUID) throws -> PaidAttendance {
        let input = AttendanceInput(.attended)
        let proposed = try #require(try store.previewAttendance(input, appointmentID: visit.id).proposed)
        #expect(proposed.packagePayment == .prepaid(funding))
        let id = UUID()
        try store.recordAttendance(input, appointmentID: visit.id, expectedDecision: proposed, id: id)
        return PaidAttendance(id: id, decision: proposed)
    }

    private func checkOpen(fixture: DevelopmentProfileCloudFixture, on store: PracticeStore, visit: Appointment,
                           independentVisit: Appointment, heads: Set<UUID>, direct: UUID, transfer: UUID) throws {
        let conflict = try store.attendanceReview(appointmentID: visit.id)
        #expect(conflict.headIDs == heads && conflict.hasLedgerConflict && !conflict.hasPendingOutcome)
        #expect(conflict.decision == nil)
        let payment = try store.previewAttendance(.init(.attended), appointmentID: independentVisit.id).proposed?.packagePayment
        #expect(payment == .needsPayment)
        #expect(try remaining(direct, for: fixture.recipientID, in: store) == 0)
        #expect(try remaining(transfer, for: fixture.recipientID, in: store) == 0)
        #expect(try remaining(fixture.purchaseID, for: fixture.clientID, in: store) == 0)
        let expected = try store.packagePurchaseVersion(id: direct)
        #expect(throws: GroupPurchaseEditError.sessionsInUse) {
            try store.revisePackagePurchase(id: direct, to: nil, ifCurrent: expected)
        }
    }

    private func checkSettled(on store: PracticeStore, visit: Appointment, kept: PaidAttendance, chosenID: UUID,
                              freed: UUID, fixture: DevelopmentProfileCloudFixture) throws {
        let attendance = try store.attendanceReview(appointmentID: visit.id)
        #expect(attendance.headIDs == [chosenID] && attendance.decision == kept.decision)
        #expect(!attendance.hasLedgerConflict && !attendance.hasPendingOutcome)
        let charge = try store.sessionLog(for: fixture.recipientID, includingCharges: true)
            .filter { $0.id == .payment(visit.id, isGroupPayer: false) }
        #expect(charge.count == 1)
        guard case .sessionCharge(_, _, .prepaid(let funded), needsReview: false)? = charge.first?.activity else {
            Issue.record("Expected one settled prepaid debit")
            return
        }
        #expect(funded == kept.decision.packagePayment?.purchaseID)
        #expect(try remaining(funded, for: fixture.recipientID, in: store) == 0)
        #expect(try remaining(freed, for: fixture.recipientID, in: store) == 1)
        #expect(try remaining(fixture.purchaseID, for: fixture.clientID, in: store) == 0)
    }

    private func remaining(_ id: UUID, for clientID: UUID, in store: PracticeStore) throws -> Int? {
        try store.db.read { db in
            let snapshot = try store.ledgerSnapshot(db)
            return snapshot.soloPurchases[clientID, default: []].first { $0.id == id }.map {
                snapshot.remainingSoloSessions(in: $0)
            }
        }
    }

    private func pendingIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }
}
