import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticePersonalTransferSettlementTests {
    @Test func eitherBookedVisitLocatesTheSameReviewWhenOnlyOneChargeProjects() throws {
        let fixture = try Fixture()
        let exact = try fixture.store.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID)
        let paid = try fixture.store.attendanceReview(appointmentID: fixture.first.id)
        let suspended = try fixture.store.attendanceReview(appointmentID: fixture.second.id)
        #expect(paid.decision?.packagePayment?.purchaseID != nil)
        #expect(suspended.decision == nil && suspended.hasPendingOutcome)
        let history = try fixture.store.ledgerHistory()
        let intents = try fixture.store.previewPendingLedgerSyncOperations(for: fixture.binding)
        for appointment in [fixture.first, fixture.second] {
            #expect(try fixture.store.reviewPersonalTransferConflict(for: appointment.id) == exact)
            #expect(try fixture.peer.reviewPersonalTransferConflict(for: appointment.id) == exact)
        }
        #expect(try fixture.store.reviewPersonalTransferConflict(for: UUID()) == nil)
        #expect(try fixture.store.ledgerHistory() == history)
        #expect(try fixture.store.previewPendingLedgerSyncOperations(for: fixture.binding) == intents)
    }

    @Test func bookedLookupRejectsStaleHeadsAndVanishesAfterSettlement() throws {
        let fixture = try Fixture()
        let visitID = fixture.second.id
        let initial = try #require(try fixture.store.reviewPersonalTransferConflict(for: visitID))
        let selected = try #require(initial.claims.first { $0.evidence.visitID == visitID })
        let oldHeads = selected.evidence.bookingHeads
        #expect(try fixture.store.reviewPersonalTransferConflict(for: visitID, expectedBookingHeads: oldHeads) == initial)
        try fixture.store.setBookingConfirmation(true, for: fixture.second)
        #expect(try fixture.store.reviewPersonalTransferConflict(for: visitID, expectedBookingHeads: oldHeads) == nil)
        let refreshed = try #require(try fixture.store.reviewPersonalTransferConflict(for: visitID))
        #expect(refreshed != initial)
        _ = try fixture.store.settlePersonalTransferConflict(refreshed, keeping: visitID)
        #expect(try fixture.store.reviewPersonalTransferConflict(for: fixture.first.id) == nil)
        #expect(try fixture.store.reviewPersonalTransferConflict(for: fixture.second.id) == nil)
    }

    @Test func ordinaryPrepaymentAndARestoreHoldExposeNoSharedCreditReview() throws {
        let fixture = try Fixture()
        let receipt = try fixture.quote(for: fixture.other.id, in: fixture.store)
        try fixture.store.recordPackagePurchase(receipt, for: .personal(fixture.other.id))
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let ordinary = try fixture.store.book(clientID: fixture.other.id, at: time)
        let payment = try fixture.store.recordAttendance(.init(.attended), for: ordinary)
        #expect(payment.packagePayment?.purchaseID != nil)
        #expect(try fixture.store.reviewPersonalTransferConflict(for: ordinary.id) == nil)

        #expect(try fixture.store.reviewPersonalTransferConflict(for: fixture.first.id) != nil)
        let binding = fixture.binding
        let target = PracticeSyncGeneration(number: 2, zone: .init(ownerName: binding.account.userRecordName),
                                            baseline: try PracticeSyncBaseline(operations: []))
        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: target, prior: binding.generation)
        let head = PracticeSyncHead(account: binding.account, practiceID: binding.practiceID,
                                    phase: .staging(attempt), highestAllocatedGeneration: 2)
        let change = PracticeSyncHeadRevision(head: head, changeTag: UUID().uuidString)
        #expect(try fixture.store.observeBookingSyncHead(change, for: binding, verifiedAccount: binding.account) == .restoring)
        #expect(try fixture.store.reviewPersonalTransferConflict(for: fixture.first.id) == nil)
        #expect(try fixture.store.reviewPersonalTransferConflict(for: fixture.second.id) == nil)
    }

    @Test(arguments: [true, false])
    func eitherVisitCanKeepTheSessionAndTheOtherReopensPaymentReview(keepingFirst: Bool) throws {
        let fixture = try Fixture()
        let review = try fixture.store.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID)
        #expect(try fixture.peer.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID) == review)
        let paid = keepingFirst ? fixture.first : fixture.second
        let unpaid = keepingFirst ? fixture.second : fixture.first
        let id = UUID()
        let settled = try fixture.store.settlePersonalTransferConflict(review, keeping: paid.id, id: id)
        try fixture.check(settled, paid: paid, unpaid: unpaid, in: fixture.store)
        #expect(try fixture.store.settlePersonalTransferConflict(review, keeping: paid.id, id: id) == settled)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.store.settlePersonalTransferConflict(review, keeping: unpaid.id, id: id)
        }
        #expect(throws: PersonalTransferSettlementError.reviewChanged) {
            try fixture.store.settlePersonalTransferConflict(review, keeping: unpaid.id)
        }
        let raw = try fixture.store.previewPendingLedgerSyncOperations(for: fixture.binding)
        let visible = try fixture.store.pendingLedgerSyncOperations(for: fixture.binding)
        #expect(Set(raw.map(\.operation.id)).isSuperset(of: [id, settled.releaseID]))
        #expect(Set(visible.map(\.operation.id)).isDisjoint(with: [id, settled.releaseID]))
        #expect(try fixture.store.ledgerHistory().filter { [id, settled.releaseID].contains($0.id) }.count == 2)
    }

    @Test func existingPaymentReviewCanApplyAnIndependentPurchaseAfterRelease() throws {
        let fixture = try Fixture()
        let review = try fixture.store.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID)
        let settled = try fixture.store.settlePersonalTransferConflict(review, keeping: fixture.second.id)
        let added = UUID()
        let quote = try fixture.quote(for: fixture.first.client.id, in: fixture.store)
        try fixture.store.recordPackagePurchase(quote, for: .personal(fixture.first.client.id), id: added)
        let line = try #require(try fixture.store.reviewVisitPayment(for: fixture.first).first)
        guard case .solo(let payment)? = line.settlement else {
            Issue.record("Expected the existing solo payment action")
            return
        }
        try fixture.store.correctAttendance(appointmentID: payment.appointmentID, expectedHeads: payment.outcomeHeads,
            replacement: payment.replacement, note: "Applied prepaid session", expectedBookingHeads: payment.bookingHeads,
            expectedImpact: payment.impact)
        #expect(try fixture.store.attendanceReview(appointmentID: fixture.first.id).decision?.packagePayment == .prepaid(added))
        #expect(try fixture.store.attendanceReview(appointmentID: fixture.second.id).decision?.packagePayment == .prepaid(settled.kept.transferID))
        let applied = try fixture.store.db.read { try fixture.store.ledgerSnapshot($0).credits.applied }
        #expect(applied == [settled.kept.transferID])
    }

    @Test func ordinaryReplayRetainsTheExactPairWithoutApplyingEitherHalf() throws {
        let fixture = try Fixture()
        let review = try fixture.store.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID)
        let id = UUID()
        let settled = try fixture.store.settlePersonalTransferConflict(review, keeping: fixture.second.id, id: id)
        let pending = try fixture.store.previewPendingLedgerSyncOperations(for: fixture.binding)
        let choice = try #require(pending.first { $0.operation.id == id })
        let release = try #require(pending.first { $0.operation.id == settled.releaseID })
        let prior = try fixture.peer.ledgerHistory()
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([release], for: fixture.binding)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([choice, release, choice], for: fixture.binding)
        #expect(try fixture.peer.ledgerHistory() == prior)
        #expect(try fixture.peer.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID) == review)
        for entry in [choice, release] {
            #expect(try fixture.peer.db.read { try PracticeBookingSync.variants(for: entry.operation.id, in: $0) } == [entry])
        }
    }

    @Test func aBookingChangeRefusesTheOldReview() throws {
        let fixture = try Fixture()
        let review = try fixture.store.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID)
        try fixture.store.setBookingConfirmation(true, for: fixture.second)
        let history = try fixture.store.ledgerHistory()
        let refreshed = try fixture.store.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID)
        #expect(refreshed != review)
        #expect(throws: PersonalTransferSettlementError.reviewChanged) {
            try fixture.store.settlePersonalTransferConflict(review, keeping: fixture.first.id)
        }
        #expect(try fixture.store.ledgerHistory() == history)
        let settled = try fixture.store.settlePersonalTransferConflict(refreshed, keeping: fixture.first.id)
        try fixture.check(settled, paid: fixture.first, unpaid: fixture.second, in: fixture.store)
    }

    @Test func interruptionWhileAppendingTheReleaseRollsBackBothRowsAndIntents() throws {
        let fixture = try Fixture()
        let review = try fixture.store.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID)
        let history = try fixture.store.ledgerHistory()
        let pending = try fixture.store.previewPendingLedgerSyncOperations(for: fixture.binding)
        let id = UUID()
        try fixture.store.db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_release BEFORE INSERT ON ledger_outbox
                WHEN json_extract(CAST((SELECT payload FROM ledger_op WHERE id = NEW.op_id) AS TEXT),
                                  '$.fact.outcome._0.personalTransferSettlementID') IS NOT NULL
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END
                """)
        }
        #expect(throws: DatabaseError.self) {
            try fixture.store.settlePersonalTransferConflict(review, keeping: fixture.second.id, id: id)
        }
        #expect(try fixture.store.ledgerHistory() == history)
        #expect(try fixture.store.previewPendingLedgerSyncOperations(for: fixture.binding) == pending)
        #expect(try fixture.store.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID) == review)
        try fixture.store.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_release") }
        let settled = try fixture.store.settlePersonalTransferConflict(review, keeping: fixture.second.id, id: id)
        try fixture.check(settled, paid: fixture.second, unpaid: fixture.first, in: fixture.store)
    }

    @Test(arguments: [true, false])
    func thirdOrOnwardTransfersKeepTheConflictOutsideTheClosedScope(onward: Bool) throws {
        let fixture = try Fixture()
        let review = try fixture.store.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID)
        let first = try #require(review.claims.first { $0.evidence.visitID == fixture.first.id })
        let source = onward ? fixture.first.client : fixture.sender
        let funding = onward ? first.evidence.transferID : fixture.purchaseID
        let move = PackageCreditMove(sourceID: source.id, sourceGroupID: nil, recipientID: fixture.other.id,
            date: "2026-12-02", package: fixture.package, allocations: [funding: 1], sourceName: source.name, recipientName: fixture.other.name)
        try fixture.store.replayLedgerEntries([.init(clientID: fixture.other.id, recordedAt: Fixture.now(), fact: .packageCreditMove(move))])
        #expect(throws: PersonalTransferSettlementError.unsupportedConflict) {
            try fixture.store.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID)
        }
        #expect(try fixture.store.reviewPersonalTransferConflict(for: fixture.first.id) == nil)
        #expect(try fixture.store.reviewPersonalTransferConflict(for: fixture.second.id) == nil)
        #expect(throws: PersonalTransferSettlementError.reviewChanged) {
            try fixture.store.settlePersonalTransferConflict(review, keeping: fixture.first.id)
        }
    }

    @Test func portableAndVerifiedBaselineRecoveryKeepBothAttendanceRecordsAndTheChoice() throws {
        let fixture = try Fixture()
        let review = try fixture.store.reviewPersonalTransferConflict(purchaseID: fixture.purchaseID)
        let settled = try fixture.store.settlePersonalTransferConflict(review, keeping: fixture.second.id)
        let backup = fixture.directory.appending(path: "Settlement.json")
        _ = try fixture.store.exportBackup(to: backup)
        let portable = try PracticeStore(inMemoryWith: .gmt, now: Fixture.now)
        try portable.restoreBackup(portable.previewRestore(from: backup))
        try fixture.check(settled, paid: fixture.second, unpaid: fixture.first, in: portable)

        let capture = try fixture.store.captureInitialSyncSource()
        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.now)
        let generation = Fixture.binding(for: capture, number: 2)
        try restored.importInitialSyncDownload(.init(binding: generation, baseline: capture.baseline, laterOperations: []))
        try fixture.check(settled, paid: fixture.second, unpaid: fixture.first, in: restored)
        #expect(try restored.ledgerHistory() == fixture.store.ledgerHistory())

        let broken = try PracticeSyncBaseline(operations: capture.baseline.operations.filter { $0.id != settled.releaseID })
        let unpaired = PracticeSyncSource(practiceID: capture.practiceID, baseline: broken)
        let blank = try PracticeStore(inMemoryWith: .gmt, now: Fixture.now)
        #expect(throws: (any Error).self) {
            try blank.importInitialSyncDownload(.init(binding: Fixture.binding(for: unpaired, number: 2), baseline: broken, laterOperations: []))
        }
        #expect(try blank.ledgerHistory().isEmpty)
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let package = GroupPackage(duration: 60, people: 1)
        let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 1, cents: 8_800)])
        let store: PracticeStore
        let peer: PracticeStore
        let sender: Client
        let other: Client
        let first: Appointment
        let second: Appointment
        let purchaseID = UUID()
        let binding: PracticeSyncBinding
        let originalDecisions: [UUID: AttendanceDecision]

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.now)
            sender = try seed.addClient(name: "Taylor Example")
            other = try seed.addClient(name: "Avery Example")
            let firstClient = try seed.addClient(name: "Morgan Example")
            let secondClient = try seed.addClient(name: "Robin Example")
            try seed.saveSessionPricing(.init(durations: [60], plans: [plan]), expectedRevisionID: nil)
            let offer = try seed.packagePurchaseOffer(for: .personal(sender.id))
            let receipt = try #require(offer.quote(package, sessions: 1, date: "2026-11-25", planID: plan.id))
            try seed.recordPackagePurchase(receipt, for: .personal(sender.id), id: purchaseID)
            let capture = try seed.captureInitialSyncSource()
            binding = Self.binding(for: capture, number: 1)
            store = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: Self.now)
            peer = try PracticeStore(inMemoryWith: .gmt, now: { Self.now().addingTimeInterval(3_600) })
            for copy in [store, peer] {
                try copy.importInitialSyncDownload(.init(binding: binding, baseline: capture.baseline, laterOperations: []))
            }
            try store.movePackageCredit(from: .personal(sender.id), to: firstClient.id, package: package, sessions: 1, expectedBalance: 1)
            try peer.movePackageCredit(from: .personal(sender.id), to: secondClient.id, package: package, sessions: 1, expectedBalance: 1)
            let firstTime = try AppointmentTime(civilDate: "2026-11-30", minuteOfDay: 540, zone: .gmt, duration: 60)
            let secondTime = try AppointmentTime(civilDate: "2026-12-01", minuteOfDay: 540, zone: .gmt, duration: 60)
            first = try store.book(clientID: firstClient.id, at: firstTime)
            second = try peer.book(clientID: secondClient.id, at: secondTime)
            let actual = try AppointmentTime(civilDate: "2026-12-01", minuteOfDay: 555, zone: .gmt, duration: 50)
            let firstDecision = try store.recordAttendance(.init(.attended), for: first)
            let secondDecision = try peer.recordAttendance(.init(.attended, actual: actual), for: second)
            originalDecisions = [first.id: firstDecision, second.id: secondDecision]

            let firstBookings = try store.db.read { try BookingRecords.operations(in: $0) }
            let secondBookings = try peer.db.read { try BookingRecords.operations(in: $0) }
            let firstLedger = try store.ledgerHistory()
            let secondLedger = try peer.ledgerHistory()
            try store.replayBookingOperations(secondBookings)
            try peer.replayBookingOperations(firstBookings)
            try store.replayLedgerEntries(secondLedger)
            try peer.replayLedgerEntries(firstLedger)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func now() -> Date { Date(timeIntervalSince1970: 1_796_300_000) }

        static func binding(for source: PracticeSyncSource, number: Int) -> PracticeSyncBinding {
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "FakeTransferOwner")
            return .init(account: account, practiceID: source.practiceID,
                generation: .init(number: number, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
        }

        func quote(for clientID: UUID, in store: PracticeStore) throws -> GroupPackagePurchase {
            let offer = try store.packagePurchaseOffer(for: .personal(clientID))
            return try #require(offer.quote(package, sessions: 1, date: "2026-12-02", planID: plan.id))
        }

        func check(_ settlement: PersonalTransferSettlement, paid: Appointment, unpaid: Appointment, in store: PracticeStore) throws {
            let retained = try store.attendanceReview(appointmentID: paid.id)
            let released = try store.attendanceReview(appointmentID: unpaid.id)
            let original = try #require(originalDecisions[unpaid.id])
            #expect(retained.decision == originalDecisions[paid.id])
            #expect(retained.decision?.packagePayment == .prepaid(settlement.kept.transferID))
            #expect(released.decision?.kind == .attended && released.decision?.packagePayment == .needsPayment)
            #expect(released.decision?.quarterUnits == 0 && released.headIDs == [settlement.releaseID])
            #expect(released.decision?.actual == original.actual && released.decision?.scheduled == original.scheduled)
            #expect(released.decision?.regularValue == original.regularValue && released.decision?.guestValue == original.guestValue)
            #expect(!retained.hasLedgerConflict && !released.hasLedgerConflict)
            #expect(try store.reviewVisitPayment(for: unpaid).first?.status == .needsPayment)
            #expect(try store.reviewVisitPayment(for: paid).first?.status == .covered)
            let credits = try store.db.read { try store.ledgerSnapshot($0).credits }
            #expect(credits.applied == [settlement.kept.transferID] && credits.reserved[purchaseID] == 1)
            for clientID in [sender.id, paid.client.id, unpaid.client.id] {
                #expect(try store.soloPackages(clientID: clientID).balances.values.reduce(0, +) == 0)
            }
        }
    }
}
