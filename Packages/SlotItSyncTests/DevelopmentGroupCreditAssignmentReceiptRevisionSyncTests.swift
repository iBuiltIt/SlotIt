import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupCreditAssignmentReceiptRevisionSyncTests {
    @Test(arguments: [false, true])
    func unchangedPackageTermsStillAllowChoosingEitherAssignment(firstChooses: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: 2)
        let group = try fixture.first.store.createClientGroup(memberIDs: [fixture.clientID, fixture.recipientID],
                                                              defaults: .init(duration: 60, name: "Example group"))
        let created = try await fixture.upload(fixture.first)
        try await fixture.fetch(created.map(\.operation.id), on: fixture.second)
        let account = PackagePurchaseAccount.group(group.id)
        let package = GroupPackage(duration: 60, people: 2)
        let offer = try fixture.first.store.packagePurchaseOffer(for: account)
        let root = try #require(offer.quote(package, sessions: 1, date: "2026-12-01"))
        let receiptID = UUID()
        _ = try fixture.first.store.recordPackagePurchase(root, for: account, id: receiptID)
        try await fixture.upload(fixture.first)
        try await fixture.fetch([receiptID], on: fixture.second)
        let observer = try await fixture.anotherPeer()

        let corrected = try #require(root.corrected(date: "2026-12-02", package: package, sessions: 1, planID: root.planID,
            planName: root.planName, suggestedPrice: nil, overrides: .init(sessionPrice: root.sessionPrice + 100)))
        let correctionID = UUID()
        let before = try fixture.first.store.packagePurchaseVersion(id: receiptID)
        let amended = try fixture.first.store.revisePackagePurchase(id: receiptID, to: corrected, ifCurrent: before, operationID: correctionID)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [correctionID])
        try await fixture.fetch([correctionID], on: fixture.second)

        let left = UUID(), right = UUID()
        for (peer, id, person) in [(fixture.first, left, fixture.clientID), (fixture.second, right, fixture.recipientID)] {
            try peer.store.movePackageCredit(from: account, to: person, package: package, sessions: 1, expectedBalance: 1, id: id)
            let envelopes = try await fixture.upload(peer)
            let envelope = try #require(envelopes.first)
            guard case .packageCreditMove(let move) = try PracticeLedgerSyncWire.decode(envelope).entry.fact
            else { throw AttendanceError.invalidEntry }
            #expect(move.allocations == [receiptID: 1] && move.purchaseRevisions == [receiptID: [correctionID]])
        }
        try await fixture.fetch([right, left], on: observer)
        #expect(try observer.store.ledgerHistory().allSatisfy { $0.id != left && $0.id != right })
        try await fixture.fetch([right], on: fixture.first)
        try await fixture.fetch([left], on: fixture.second)
        let review = try #require(try fixture.first.store.groupCreditAssignmentConflicts().first)
        #expect(review.purchaseDate == corrected.date && review.package == corrected.package)
        #expect(Set(review.options.map(\.id)) == [left, right])
        #expect(try fixture.second.store.groupCreditAssignmentConflicts() == [review])
        #expect(try fixture.second.store.packagePurchaseVersion(id: receiptID) == amended)
        try await fixture.checkCaughtUp()

        let chooser = firstChooses ? fixture.first : fixture.second
        let receiver = firstChooses ? fixture.second : fixture.first
        let open = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 3)
        #expect(try open.groupCreditAssignmentConflicts() == [review])
        let keep = firstChooses ? right : left
        let keepClient = firstChooses ? fixture.recipientID : fixture.clientID
        let decisionID = UUID()
        let chosen = try chooser.store.resolveGroupCreditAssignment(review, keeping: keep, id: decisionID)
        #expect(chosen.keptAssignmentID == keep && chosen.purchaseID == receiptID)
        let pending = try await fixture.pending(chooser)
        #expect(pending.map(\.operation.id) == [decisionID])
        let pendingBackup = try fixture.restoreLocal(from: chooser.store, expectedRemainingSessions: 3)
        #expect(try pendingBackup.packagePurchaseVersion(id: receiptID) == amended)
        #expect(try pendingBackup.soloPackages(clientID: keepClient).balances[package] == 1)
        #expect(try await fixture.upload(chooser) == pending)
        try await fixture.fetch([decisionID], on: observer)
        #expect(try observer.store.ledgerHistory().allSatisfy { $0.id != decisionID })
        try await fixture.fetch([correctionID], on: observer)
        #expect(try observer.store.ledgerHistory().contains { $0.id == decisionID && $0.fact == .resolveGroupCreditAssignment(chosen) })
        #expect(try observer.store.groupCreditAssignmentConflicts().isEmpty)
        #expect(try observer.store.soloPackages(clientID: keepClient).balances[package] == 1)
        try await fixture.fetch([decisionID], on: receiver)
        #expect(try receiver.store.groupCreditAssignmentConflicts().isEmpty)
        #expect(try receiver.store.soloPackages(clientID: keepClient).balances[package] == 1)
        #expect(try receiver.store.dailyValue(on: corrected.date).paymentsCollected == corrected.charge)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: receiver.store, expectedRemainingSessions: 3)
        let newer = try #require(corrected.withReceiptDate("2026-12-04"))
        let furtherID = UUID()
        let saved = try recovered.second.store.revisePackagePurchase(id: receiptID, to: newer, ifCurrent: amended, operationID: furtherID)
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [furtherID])
        try await recovered.fetch([furtherID], on: recovered.first)
        #expect(try recovered.first.store.packagePurchaseVersion(id: receiptID) == saved)
        #expect(try recovered.first.store.soloPackages(clientID: keepClient).balances[package] == 1)
        #expect(try recovered.first.store.groupCreditAssignmentConflicts().isEmpty)
        try await recovered.checkCaughtUp()
    }
}
