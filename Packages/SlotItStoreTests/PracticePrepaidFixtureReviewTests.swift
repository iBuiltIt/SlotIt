#if DEBUG
import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticePrepaidFixtureReviewTests {
    @Test(arguments: [false, true])
    func directWorkspaceSupportsBothChoicesAndRejectsAStaleReview(keepsFirst: Bool) throws {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try PracticePrepaidReviewVerification.storeURL(for: id, in: root)
        let account = PracticePrepaidReviewVerification.account(for: id, scenario: .direct)
        let store = try PracticePrepaidReviewVerification.open(at: url, workspaceID: id, scenario: .direct, now: Self.clock)
        let binding = try #require(try store.syncInitializationStore.initializationState(for: account).acceptedBinding)
        let bookings = try store.bookingStates().sorted { $0.time?.start ?? .distantFuture < $1.time?.start ?? .distantFuture }
        #expect(bookings.count == 2 && Set(bookings.map(\.clientID)).count == 1)
        let first = try #require(bookings.first)
        let second = try #require(bookings.last)
        let review = try #require(try PracticePrepaidReviewVerification.review(for: first.id,
            expectedBookingHeads: first.headIDs, workspaceID: id, scenario: .direct, binding: binding, in: store))
        #expect(try PracticePrepaidReviewVerification.review(for: second.id, expectedBookingHeads: second.headIDs,
            workspaceID: id, scenario: .direct, binding: binding, in: store) == review)
        let current = try PracticePrepaidReviewVerification.open(at: url, workspaceID: id, scenario: .direct, now: Self.clock)
        let winner = keepsFirst ? first : second
        let loser = keepsFirst ? second : first
        let attempt = UUID()
        try PracticePrepaidReviewVerification.save(review, keeping: winner.id, id: attempt, workspaceID: id,
                                                   scenario: .direct, in: current)
        #expect(try PracticePrepaidReviewVerification.review(for: first.id, expectedBookingHeads: first.headIDs,
            workspaceID: id, scenario: .direct, binding: binding, in: store) == nil)
        #expect(throws: AttendanceError.outcomeChanged) {
            try PracticePrepaidReviewVerification.save(review, keeping: loser.id, id: UUID(), workspaceID: id,
                                                       scenario: .direct, in: store)
        }
        try PracticePrepaidReviewVerification.save(review, keeping: winner.id, id: attempt, workspaceID: id,
                                                   scenario: .direct, in: store)
        let savedWinner = try store.attendanceReview(appointmentID: winner.id)
        let savedLoser = try store.attendanceReview(appointmentID: loser.id)
        #expect(savedWinner.decision?.kind == .attended && savedWinner.decision?.packagePayment?.purchaseID != nil)
        #expect(savedLoser.decision?.kind == .attended && savedLoser.decision?.packagePayment == .needsPayment)
        #expect(try store.soloPackageBalances()[first.clientID]?[GroupPackage(duration: 60, people: 1)] == 0)
        let released = try #require(try store.appointments().first { $0.id == loser.id })
        let line = try #require(try store.reviewVisitPayment(for: released).first)
        #expect(line.status == .needsPayment && line.paymentOnHold && !line.canRecordPurchase)
        let offer = try store.packagePurchaseOffer(for: line.account)
        let quote = try #require(offer.quote(line.required, sessions: 1, date: released.time.civilDate))
        let before = try store.ledgerHistory()
        #expect(throws: VisitDropInPaymentError.reviewChanged) {
            try store.recordPackagePurchase(quote, for: line.account, forVisit: line)
        }
        #expect(try store.ledgerHistory() == before)
        #expect(try store.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
                                                       includesSoloAttendanceChoices: true).isEmpty)
        #expect(throws: PracticeSyncError.wrongAccount) {
            try PracticePrepaidReviewVerification.open(at: url, workspaceID: id, now: Self.clock)
        }
        // A separately recorded purchase stays available without offering a blocked application.
        try store.recordPackagePurchase(quote, for: line.account)
        let updated = try #require(try store.reviewVisitPayment(for: released).first)
        #expect(updated.paymentOnHold && updated.settlement == nil && !updated.canRecordPurchase)
        #expect(try store.soloPackageBalances()[first.clientID]?[line.required] == 1)
    }

    @Test func standardWorkspaceStillOffersTheExistingTransferReview() throws {
        let id = UUID()
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let url = try PracticePrepaidReviewVerification.storeURL(for: id, in: root)
        let store = try PracticePrepaidReviewVerification.open(at: url, workspaceID: id, now: Self.clock)
        let account = PracticePrepaidReviewVerification.account(for: id)
        let binding = try #require(try store.syncInitializationStore.initializationState(for: account).acceptedBinding)
        let visit = try #require(try store.bookingStates().first)
        let displayed = try #require(try PracticePrepaidReviewVerification.review(for: visit.id,
            expectedBookingHeads: visit.headIDs, workspaceID: id, scenario: .transfer, binding: binding, in: store))
        #expect(Set(displayed.claims.map(\.clientID)).count == 2)
        try PracticePrepaidReviewVerification.save(displayed, keeping: visit.id, id: UUID(), workspaceID: id,
                                                   scenario: .transfer, in: store)
        #expect(try store.attendanceReview(appointmentID: visit.id).decision?.packagePayment?.purchaseID != nil)
    }

    static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }
}
#endif
