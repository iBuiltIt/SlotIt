import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentAttendanceCorrectionSyncTests {
    @Test(arguments: [false, true])
    func attendanceRecordedBeforeTheStartReplaysWithOneDebit(forGroup: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let time = try time(540)
        let author = try await fixture.anotherPeer(now: time.start.addingTimeInterval(-15 * 60))
        let receiver = fixture.first
        let visit: Appointment
        if forGroup {
            let group = try author.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                defaults: GroupDefaults(planID: fixture.originalPlan.id, duration: time.duration))
            let changes = try await fixture.upload(author)
            try await fixture.fetch(changes.map(\.operation.id), on: receiver)
            visit = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        } else {
            visit = try author.store.book(clientID: fixture.clientID, at: time)
        }
        let booking = try #require(try await fixture.upload(author).first)
        try await fixture.fetch([booking.operation.id], on: receiver)

        let id = UUID()
        if forGroup {
            let session = try author.store.groupAttendanceSession(for: visit)
            #expect(throws: AttendanceError.noShowBeforeStart) {
                try author.store.previewGroupAttendance([], in: session)
            }
            let preview = try author.store.previewGroupAttendance([fixture.clientID], in: session)
            #expect(preview.operation.decision?.purchaseID == fixture.purchaseID)
            _ = try author.store.saveGroupAttendance(preview, in: session, id: id)
        } else {
            let decision = try author.store.recordAttendance(.init(.attended), for: visit, id: id)
            #expect(decision.packagePayment == .prepaid(fixture.purchaseID))
        }
        let sent = try await fixture.upload(author)
        #expect(sent.map(\.operation.id) == [id])
        try await fixture.fetch([id, id], on: receiver)
        let local = try #require(try author.store.ledgerHistory().first { $0.id == id })
        #expect(local.recordedAt == time.start.addingTimeInterval(-15 * 60))
        #expect(try receiver.store.ledgerHistory().filter { $0.id == id } == [local])
        for peer in [author, receiver] {
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances == [DevelopmentProfileCloudFixture.package: 1])
        }
    }

    @Test(arguments: [false, true], [false, true])
    func correctingOrClearingReturnsTheExactSoloDebit(useTransfer: Bool, clear: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let origin = fixture.first, editor = fixture.second
        let package = DevelopmentProfileCloudFixture.package
        let clientID = useTransfer ? fixture.recipientID : fixture.clientID
        let fundingID: UUID
        if useTransfer {
            fundingID = UUID()
            try origin.store.movePackageCredit(from: .personal(fixture.clientID), to: clientID, package: package,
                                              sessions: 1, expectedBalance: 2, id: fundingID)
            #expect(try await fixture.upload(origin).map(\.operation.id) == [fundingID])
            try await fixture.fetch([fundingID], on: editor)
        } else {
            fundingID = fixture.purchaseID
        }
        let visit = try origin.store.book(clientID: clientID, at: time(540))
        let booking = try #require(try await fixture.upload(origin).first)
        let bookingID = booking.operation.id
        #expect(try PracticeBookingSyncWire.booking(booking).appointmentID == visit.id)
        try await fixture.fetch([bookingID], on: editor)
        let input = AttendanceInput(.attended)
        let payment = try #require(try origin.store.previewAttendance(input, appointmentID: visit.id).proposed)
        #expect(payment.packagePayment == .prepaid(fundingID))
        let debitID = UUID()
        try origin.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [bookingID],
                                           expectedDecision: payment, id: debitID)
        let debit = try #require(try await fixture.upload(origin).first)
        #expect(debit.operation.id == debitID)
        #expect(try outcome(debit).decision == payment)
        try await fixture.fetch([debitID], on: editor)

        // A second purchase on the same account makes returning the wrong debit observable.
        let independentID = UUID()
        let account = PackagePurchaseAccount.personal(clientID)
        let quote = try #require(try editor.store.packagePurchaseOffer(for: account)
            .quote(package, sessions: 1, date: "2026-12-03", planID: fixture.originalPlan.id))
        #expect(try editor.store.recordPackagePurchase(quote, for: account, id: independentID) == .recorded)
        #expect(try await fixture.upload(editor).map(\.operation.id) == [independentID])
        try await fixture.fetch([independentID], on: origin)
        let beforeClear = useTransfer ? 0 : 1

        let actual = try time(555)
        let actualEdit = AttendanceInput(.attended, actual: actual)
        let actualID = UUID()
        let corrected = try correct(visit, on: editor.store, replacing: debitID, with: actualEdit,
                                    note: "  Updated the visit time  ", id: actualID)
        #expect(corrected.previous?.packagePayment == .prepaid(fundingID))
        #expect(corrected.proposed?.actual == actual && corrected.proposed?.packagePayment == .prepaid(fundingID))
        #expect(corrected.balanceChangeInQuarterUnits == 0)
        let actualReceipts = try await fixture.pending(editor)
        #expect(actualReceipts.map(\.operation.id) == [actualID])
        let actualReceipt = try #require(actualReceipts.first)
        let updated = try outcome(actualReceipt)
        #expect(updated.predecessors == [debitID] && updated.observedBookingHeads == [bookingID])
        #expect(updated.decision == corrected.proposed && updated.note == "Updated the visit time")
        let restoredActual = try fixture.restoreLocal(from: editor.store, expectedRemainingSessions: 2)
        #expect(try pending(in: restoredActual) == [actualID])
        try check(restoredActual, visit: visit, headID: actualID, decision: corrected.proposed, fundingID: fundingID,
                  remaining: beforeClear, independentID: independentID, charged: true)
        #expect(try await fixture.upload(editor) == actualReceipts)
        if !clear {
            try await fixture.fetch([actualID], on: origin)
            try check(origin.store, visit: visit, headID: actualID, decision: corrected.proposed, fundingID: fundingID,
                      remaining: beforeClear, independentID: independentID, charged: true)
        }

        let releaseID = UUID()
        let replacement: AttendanceInput? = clear ? nil : .init(.noShow)
        let reversal = try correct(visit, on: editor.store, replacing: actualID, with: replacement,
                                   note: clear ? "Cleared the visit" : "Marked the missed visit", id: releaseID)
        #expect(reversal.previous == corrected.proposed)
        #expect(reversal.proposed?.kind == (clear ? nil : .noShow))
        #expect(reversal.proposed?.actual == nil && reversal.proposed?.packagePayment == nil)
        #expect(reversal.balanceChangeInQuarterUnits == 4)
        let releaseReceipts = try await fixture.pending(editor)
        #expect(releaseReceipts.map(\.operation.id) == [releaseID])
        let releaseReceipt = try #require(releaseReceipts.first)
        let released = try outcome(releaseReceipt)
        #expect(released.predecessors == [actualID] && released.decision == reversal.proposed)
        #expect(released.observedBookingHeads == (clear ? nil : [bookingID]))
        #expect(released.note == (clear ? "Cleared the visit" : "Marked the missed visit"))

        let restoredPending = try fixture.restoreLocal(from: editor.store, expectedRemainingSessions: 3)
        #expect(try pending(in: restoredPending) == [releaseID])
        try check(restoredPending, visit: visit, headID: releaseID, decision: reversal.proposed, fundingID: fundingID,
                  remaining: beforeClear + 1, independentID: independentID, charged: false)
        #expect(try await fixture.upload(editor) == releaseReceipts)
        try await fixture.fetch([releaseID, releaseID], on: origin)
        if clear {
            try check(origin.store, visit: visit, headID: debitID, decision: payment, fundingID: fundingID,
                      remaining: beforeClear, independentID: independentID, charged: true)
            try await fixture.fetch([actualID], on: origin)
        }
        for peer in [origin, editor] {
            try check(peer.store, visit: visit, headID: releaseID, decision: reversal.proposed, fundingID: fundingID,
                      remaining: beforeClear + 1, independentID: independentID, charged: false)
            try fixture.checkRetained([debit, actualReceipt, releaseReceipt], on: peer)
            #expect(try pending(in: peer.store).isEmpty)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: origin.store, expectedRemainingSessions: 3)
        try check(restored.first.store, visit: visit, headID: releaseID, decision: reversal.proposed, fundingID: fundingID,
                  remaining: beforeClear + 1, independentID: independentID, charged: false)
        try check(restored.second.store, visit: visit, headID: releaseID, decision: reversal.proposed, fundingID: fundingID,
                  remaining: beforeClear + 1, independentID: independentID, charged: false)
        let guest = VisitGuest(attending: true, terms: .init(price: 1_500, usage: .half))
        try restored.second.store.setVisitGuest(guest, appointmentID: visit.id)
        let further = try await restored.upload(restored.second)
        #expect(further.count == 1)
        try await restored.fetch(further.map(\.operation.id), on: restored.first)
        #expect(try restored.first.store.visitGuest(appointmentID: visit.id) == guest)
        try check(restored.first.store, visit: visit, headID: releaseID, decision: reversal.proposed, fundingID: fundingID,
                  remaining: beforeClear + 1, independentID: independentID, charged: false)
        try await restored.checkCaughtUp()
    }

    private func time(_ minute: Int) throws -> AppointmentTime {
        try .init(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: DevelopmentProfileCloudFixture.package.duration)
    }

    private func correct(_ visit: Appointment, on store: PracticeStore, replacing predecessor: UUID,
                         with replacement: AttendanceInput?, note: String, id: UUID) throws -> AttendanceImpact {
        let preview = try #require(try store.previewAttendanceCorrections(for: visit, replacements: [replacement]).first)
        #expect(preview.outcomeHeads == [predecessor])
        #expect(try store.previewAttendanceCorrection(appointmentID: visit.id, expectedHeads: [predecessor],
            replacement: replacement) == preview.impact)
        try store.correctAttendance(appointmentID: visit.id, expectedHeads: preview.outcomeHeads, replacement: replacement,
            note: note, expectedBookingHeads: preview.bookingHeads, expectedImpact: preview.impact, id: id)
        return preview.impact
    }

    private func outcome(_ receipt: PracticeSyncStoredOperation) throws -> OutcomeOperation {
        #expect(receipt.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        let entry = try PracticeLedgerSyncWire.decode(receipt).entry
        guard case .outcome(let operation) = entry.fact else { throw PracticeSyncImportError.unsupportedPayload }
        return operation
    }

    private func pending(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }

    private func check(_ store: PracticeStore, visit: Appointment, headID: UUID, decision: AttendanceDecision?, fundingID: UUID,
                       remaining: Int, independentID: UUID, charged: Bool) throws {
        let review = try store.attendanceReview(appointmentID: visit.id)
        #expect(review.decision == decision && review.headIDs == [headID])
        #expect(!review.hasLedgerConflict && !review.hasPendingOutcome)
        let balances = try store.db.read { db in
            let snapshot = try store.ledgerSnapshot(db)
            let purchases = snapshot.soloPurchases[visit.client.id, default: []]
            return Dictionary(uniqueKeysWithValues: purchases.map { ($0.id, snapshot.remainingSoloSessions(in: $0)) })
        }
        #expect(balances == [fundingID: remaining, independentID: 1])
        let charges = try store.sessionLog(for: visit.client.id, includingCharges: true)
            .filter { $0.id == .payment(visit.id, isGroupPayer: false) }
        if charged {
            let charge = try #require(charges.count == 1 ? charges.first : nil)
            guard case .sessionCharge(_, _, .prepaid(fundingID), needsReview: false) = charge.activity else {
                Issue.record("Expected one charge against the original funding")
                return
            }
        } else {
            #expect(charges.isEmpty)
        }
    }
}
