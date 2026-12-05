import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentOriginalAndTransferredCreditSyncTests {
    @Test(arguments: [false, true], [false, true])
    func eitherPeerCanKeepTheOthersClaimToTheOriginalSession(keepTransferred: Bool, onward: Bool) async throws {
        let contest = try await makeContest(onward: onward)
        let fixture = contest.fixture
        let first = fixture.first, second = fixture.second
        let directClaim = contest.direct, transferredClaim = contest.transferred
        let transferID = contest.transferID

        let review = try #require(try first.store.reviewPersonalTransferConflict(for: directClaim.visitID,
            expectedBookingHeads: [directClaim.bookingID], binding: fixture.binding))
        #expect(try second.store.reviewPersonalTransferConflict(for: transferredClaim.visitID,
            expectedBookingHeads: [transferredClaim.bookingID], binding: fixture.binding) == review)
        #expect(review.review.purchaseID == fixture.purchaseID)
        #expect(Set(review.review.claims.map(\.evidence.attendanceID)) == [directClaim.id, transferredClaim.id])
        #expect(Set(review.review.claims.map(\.evidence.transferID)) == [fixture.purchaseID, transferID])
        for peer in [first, second] {
            #expect(try peer.store.attendanceReview(appointmentID: directClaim.visitID).decision?.packagePayment == .prepaid(fixture.purchaseID))
            #expect(try peer.store.attendanceReview(appointmentID: transferredClaim.visitID).hasPendingOutcome)
            try checkUnits(on: peer.store, fixture: fixture, applied: false, transferID: transferID)
        }
        let open = try await fixture.restore(from: second.store, expectedRemainingSessions: 0)
        #expect(try open.second.store.reviewPersonalTransferConflict(for: transferredClaim.visitID,
                                                                     binding: open.binding)?.review == review.review)

        let active = keepTransferred ? open : fixture
        let chooser = keepTransferred ? active.first : active.second
        let receiver = keepTransferred ? active.second : active.first
        let kept = keepTransferred ? transferredClaim : directClaim
        let released = keepTransferred ? directClaim : transferredClaim
        let latest = try #require(try chooser.store.reviewPersonalTransferConflict(for: kept.visitID, binding: active.binding))
        let choiceID = UUID()
        let choice = try chooser.store.settlePersonalTransferConflict(latest, keeping: kept.visitID, id: choiceID)
        #expect(choice.kept.attendanceID == kept.id && choice.released.attendanceID == released.id)
        let transferredPath = (keepTransferred ? choice.kept : choice.released).transferPath(from: fixture.purchaseID)
        #expect(transferredPath == contest.transferPath)
        #expect(try chooser.store.settlePersonalTransferConflict(latest, keeping: kept.visitID, id: choiceID) == choice)
        let queued = try await active.pending(chooser)
        #expect(Set(queued.map(\.operation.id)) == [choiceID, choice.releaseID])
        #expect(queued.allSatisfy { $0.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType })
        let entries = try queued.map { try PracticeLedgerSyncWire.decode($0).entry }
        #expect(entries.first { $0.id == choiceID }?.fact == .settlePersonalTransfer(choice))
        #expect(entries.first { $0.id == choice.releaseID }?.fact == .outcome(choice.releasedPayment(from: released.decision, settlementID: choiceID)))
        let pending = try active.restoreLocal(from: chooser.store, expectedRemainingSessions: 0)
        #expect(try pendingIDs(in: pending) == [choiceID, choice.releaseID])
        try checkSettlement(on: pending, fixture: active, kept: kept, released: released,
                            choice: choice, transferID: transferID, keepTransferred: keepTransferred)
        try checkTransferPath(contest.transferPath, on: pending, isKept: keepTransferred)

        #expect(try await active.upload(chooser, acknowledge: false) == queued)
        let partial = keepTransferred ? choiceID : choice.releaseID
        let last = keepTransferred ? choice.releaseID : choiceID
        try await active.fetch([partial, partial], on: receiver)
        #expect(try receiver.store.ledgerHistory().allSatisfy { $0.id != choiceID && $0.id != choice.releaseID })
        try await active.fetch([last], on: receiver)
        #expect(try await active.upload(chooser) == queued)
        for peer in [chooser, receiver] {
            try checkSettlement(on: peer.store, fixture: active, kept: kept, released: released,
                                choice: choice, transferID: transferID, keepTransferred: keepTransferred)
            try checkTransferPath(contest.transferPath, on: peer.store, isKept: keepTransferred)
            #expect(try pendingIDs(in: peer.store).isEmpty)
            try active.checkRetained(queued, on: peer)
        }
        try await active.checkCaughtUp()

        let restored = try await active.restore(from: receiver.store, expectedRemainingSessions: 0)
        let third = try #require(restored.thirdClientID)
        let account = PackagePurchaseAccount.personal(third)
        let offer = try restored.second.store.packagePurchaseOffer(for: account)
        let quote = try #require(offer.quote(DevelopmentProfileCloudFixture.package, sessions: 1, date: "2026-12-03",
                                            planID: restored.originalPlan.id))
        let further = UUID()
        #expect(try restored.second.store.recordPackagePurchase(quote, for: account, id: further) == .recorded)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [further])
        try await restored.fetch([further], on: restored.first)
        for peer in [restored.first, restored.second] {
            try checkSettlement(on: peer.store, fixture: restored, kept: kept, released: released,
                                choice: choice, transferID: transferID, keepTransferred: keepTransferred)
            try checkTransferPath(contest.transferPath, on: peer.store, isKept: keepTransferred)
            #expect(try peer.store.soloPackages(clientID: third).balances[DevelopmentProfileCloudFixture.package] == 1)
        }
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func opposingChoicesReopenAndEitherPeerCanKeepTheOtherPeersChoice(keepingDirect: Bool) async throws {
        let contest = try await makeContest()
        let fixture = contest.fixture
        let first = fixture.first, second = fixture.second
        let independent = try await recordIndependentCharge(in: fixture)
        let oldReview = try #require(try first.store.reviewPersonalTransferConflict(for: contest.direct.visitID,
                                                                                   binding: fixture.binding))
        #expect(try second.store.reviewPersonalTransferConflict(for: contest.transferred.visitID, binding: fixture.binding) == oldReview)
        let firstID = UUID(), secondID = UUID()
        let keepTransfer = try first.store.settlePersonalTransferConflict(oldReview, keeping: contest.transferred.visitID, id: firstID)
        let keepDirect = try second.store.settlePersonalTransferConflict(oldReview, keeping: contest.direct.visitID, id: secondID)
        #expect(keepTransfer.kept.attendanceID == contest.transferred.id && keepDirect.kept.attendanceID == contest.direct.id)
        let firstOperations = try await fixture.upload(first, acknowledge: false)
        let secondOperations = try await fixture.upload(second, acknowledge: false)
        try checkChoice(firstOperations, choiceID: firstID, choice: keepTransfer, released: contest.direct)
        try checkChoice(secondOperations, choiceID: secondID, choice: keepDirect, released: contest.transferred)
        try await fixture.fetch([secondID, secondID], on: first)
        try await fixture.fetch([keepTransfer.releaseID], on: second)
        #expect(try first.store.ledgerHistory().allSatisfy { $0.id != secondID && $0.id != keepDirect.releaseID })
        #expect(try second.store.ledgerHistory().allSatisfy { $0.id != firstID && $0.id != keepTransfer.releaseID })
        try await fixture.fetch([keepDirect.releaseID], on: first)
        try await fixture.fetch([firstID], on: second)
        #expect(try await fixture.upload(first) == firstOperations)
        #expect(try await fixture.upload(second) == secondOperations)
        let expectedChoiceIDs: Set<UUID> = [firstID, secondID]
        let openReview = try #require(try second.store.reviewPersonalTransferConflict(for: contest.transferred.visitID,
                                                                                      binding: fixture.binding))
        #expect(openReview.review.comparedChoiceIDs == expectedChoiceIDs && openReview.review.claims == oldReview.review.claims)
        #expect(try first.store.reviewPersonalTransferConflict(for: contest.direct.visitID, binding: fixture.binding) == openReview)
        for peer in [first, second] {
            try checkChoiceHold(on: peer.store, contest: contest)
            try checkIndependentCharge(independent, on: peer.store)
            try fixture.checkRetained(firstOperations + secondOperations, on: peer)
            #expect(throws: PersonalTransferSettlementError.reviewChanged) {
                try peer.store.settlePersonalTransferConflict(oldReview, keeping: contest.direct.visitID, id: UUID())
            }
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: second.store, expectedRemainingSessions: 1)
        let choiceHistory = try (firstOperations + secondOperations).map { try PracticeLedgerSyncWire.decode($0).entry }
        for peer in [restored.first, restored.second] {
            #expect(try peer.store.reviewPersonalTransferConflict(for: contest.direct.visitID, binding: restored.binding)?.review
                    == openReview.review)
            try checkChoiceHold(on: peer.store, contest: contest)
            try checkIndependentCharge(independent, on: peer.store)
            let history = try peer.store.ledgerHistory()
            #expect(choiceHistory.allSatisfy(history.contains))
        }
        let chooser = keepingDirect ? restored.first : restored.second
        let receiver = keepingDirect ? restored.second : restored.first
        let kept = keepingDirect ? contest.direct : contest.transferred
        let released = keepingDirect ? contest.transferred : contest.direct
        let fresh = try #require(try chooser.store.reviewPersonalTransferConflict(for: kept.visitID, binding: restored.binding))
        let id = UUID()
        let choice = try chooser.store.settlePersonalTransferConflict(fresh, keeping: kept.visitID, id: id)
        #expect(choice.predecessors == expectedChoiceIDs)
        let submitted = try await restored.pending(chooser)
        try checkChoice(submitted, choiceID: id, choice: choice, released: released)
        let pending = try restored.restoreLocal(from: chooser.store, expectedRemainingSessions: 1)
        #expect(try pendingIDs(in: pending) == [id, choice.releaseID])
        try checkSettlement(on: pending, fixture: restored, kept: kept, released: released,
                            choice: choice, transferID: contest.transferID, keepTransferred: !keepingDirect)
        try checkIndependentCharge(independent, on: pending)
        #expect(try await restored.upload(chooser) == submitted)
        try await restored.fetch([choice.releaseID, id, id], on: receiver)
        for peer in [chooser, receiver] {
            try checkSettlement(on: peer.store, fixture: restored, kept: kept, released: released,
                                choice: choice, transferID: contest.transferID, keepTransferred: !keepingDirect)
            try checkIndependentCharge(independent, on: peer.store)
            #expect(try peer.store.reviewPersonalTransferConflict(for: kept.visitID, binding: restored.binding) == nil)
            try restored.checkRetained(submitted, on: peer)
        }
        try await restored.checkCaughtUp()
    }

    private struct Contest {
        let fixture: DevelopmentProfileCloudFixture
        let direct: Claim
        let transferred: Claim
        let transferPath: [UUID]
        let transferID: UUID
    }

    private struct Claim {
        let id: UUID
        let visitID: UUID
        let bookingID: UUID
        let decision: AttendanceDecision
    }

    private func makeContest(onward: Bool = false) async throws -> Contest {
        let fixture = try await DevelopmentProfileCloudFixture(initialBalance: 1, withThirdClient: true)
        let first = fixture.first, second = fixture.second
        let original = try first.store.book(clientID: fixture.clientID, at: time(540))
        let recipient = onward ? try #require(fixture.thirdClientID) : fixture.recipientID
        let moved = try first.store.book(clientID: recipient, at: time(660))
        let bookings = try await fixture.upload(first)
        #expect(bookings.count == 2)
        try await fixture.fetch(bookings.map(\.operation.id), on: second)

        let direct = try record(original, on: first.store, fundingID: fixture.purchaseID)
        #expect(try await fixture.upload(first).map(\.operation.id) == [direct.id])
        let transferID = UUID()
        try second.store.movePackageCredit(from: .personal(fixture.clientID), to: fixture.recipientID,
            package: DevelopmentProfileCloudFixture.package, sessions: 1, expectedBalance: 1, id: transferID)
        let movedReceipt = try #require(try await fixture.upload(second).first)
        #expect(movedReceipt.operation.id == transferID)
        guard case .packageCreditMove(let transfer) = try PracticeLedgerSyncWire.decode(movedReceipt).entry.fact else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        #expect(transfer.allocations == [fixture.purchaseID: 1])
        let terminalID = onward ? UUID() : transferID
        if onward {
            try second.store.movePackageCredit(from: .personal(fixture.recipientID), to: recipient,
                package: DevelopmentProfileCloudFixture.package, sessions: 1, expectedBalance: 1, id: terminalID)
            let onwardTransfer = try #require(try await fixture.upload(second).first)
            #expect(onwardTransfer.operation.id == terminalID)
            guard case .packageCreditMove(let move) = try PracticeLedgerSyncWire.decode(onwardTransfer).entry.fact else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            #expect(move.allocations == [transferID: 1])
        }
        let path = onward ? [transferID, terminalID] : [transferID]
        let transferred = try record(moved, on: second.store, fundingID: terminalID)
        #expect(try await fixture.upload(second).map(\.operation.id) == [transferred.id])
        try await fixture.fetch([transferred.id], on: first)
        for id in path.reversed() { try await fixture.fetch([id], on: first) }
        try await fixture.fetch([direct.id], on: second)
        try await fixture.checkCaughtUp()
        return Contest(fixture: fixture, direct: direct, transferred: transferred, transferPath: path, transferID: terminalID)
    }

    private func recordIndependentCharge(in fixture: DevelopmentProfileCloudFixture) async throws -> (client: UUID, claim: Claim) {
        let third = try #require(fixture.thirdClientID)
        let account = PackagePurchaseAccount.personal(third)
        let store = fixture.first.store
        let offer = try store.packagePurchaseOffer(for: account)
        let quote = try #require(offer.quote(DevelopmentProfileCloudFixture.package, sessions: 2, date: "2026-12-01",
                                            planID: fixture.originalPlan.id))
        let receipt = UUID()
        #expect(try store.recordPackagePurchase(quote, for: account, id: receipt) == .recorded)
        let visit = try store.book(clientID: third, at: time(780))
        let setup = try await fixture.upload(fixture.first)
        #expect(setup.count == 2 && setup.contains { $0.operation.id == receipt })
        try await fixture.fetch(setup.map(\.operation.id), on: fixture.second)
        let claim = try record(visit, on: store, fundingID: receipt)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [claim.id])
        try await fixture.fetch([claim.id], on: fixture.second)
        return (third, claim)
    }

    private func checkIndependentCharge(_ independent: (client: UUID, claim: Claim), on store: PracticeStore) throws {
        let review = try store.attendanceReview(appointmentID: independent.claim.visitID)
        #expect(review.decision == independent.claim.decision && review.headIDs == [independent.claim.id])
        #expect(!review.hasLedgerConflict && !review.hasPendingOutcome)
        let charges = try store.sessionLog(for: independent.client, includingCharges: true)
            .filter { $0.id == .payment(independent.claim.visitID, isGroupPayer: false) }
        #expect(charges.count == 1)
        guard case .sessionCharge(_, _, .prepaid(let funding), needsReview: false)? = charges.first?.activity else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        #expect(funding == independent.claim.decision.packagePayment?.purchaseID)
        #expect(try store.soloPackages(clientID: independent.client).balances[DevelopmentProfileCloudFixture.package] == 1)
    }

    private func checkChoiceHold(on store: PracticeStore, contest: Contest) throws {
        try checkUnits(on: store, fixture: contest.fixture, applied: false, transferID: contest.transferID)
        #expect(try store.attendanceReview(appointmentID: contest.direct.visitID).decision == contest.direct.decision)
        #expect(try store.attendanceReview(appointmentID: contest.transferred.visitID).hasPendingOutcome)
        let charges = try [contest.fixture.clientID, contest.fixture.recipientID].flatMap { client in
            try store.sessionLog(for: client, includingCharges: true).filter {
                if case .sessionCharge(_, _, .prepaid, _) = $0.activity { return true }
                return false
            }
        }
        #expect(charges.map(\.id) == [.payment(contest.direct.visitID, isGroupPayer: false)])
    }

    private func checkChoice(_ envelopes: [PracticeSyncStoredOperation], choiceID: UUID, choice: PersonalTransferSettlement,
                             released: Claim) throws {
        #expect(Set(envelopes.map(\.operation.id)) == [choiceID, choice.releaseID])
        #expect(envelopes.allSatisfy { $0.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType })
        let entries = try envelopes.map { try PracticeLedgerSyncWire.decode($0).entry }
        #expect(entries.first { $0.id == choiceID }?.fact == .settlePersonalTransfer(choice))
        #expect(entries.first { $0.id == choice.releaseID }?.fact == .outcome(choice.releasedPayment(from: released.decision,
                                                                                                    settlementID: choiceID)))
    }

    private func time(_ minute: Int) throws -> AppointmentTime {
        try .init(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
    }

    private func record(_ visit: Appointment, on store: PracticeStore, fundingID: UUID) throws -> Claim {
        let booking = try #require(try store.bookingStates().first { $0.id == visit.id }?.headIDs.first)
        let input = AttendanceInput(.attended)
        let decision = try #require(try store.previewAttendance(input, appointmentID: visit.id).proposed)
        #expect(decision.packagePayment == .prepaid(fundingID))
        let id = UUID()
        try store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [booking],
                                    expectedDecision: decision, id: id)
        return Claim(id: id, visitID: visit.id, bookingID: booking, decision: decision)
    }

    private func checkUnits(on store: PracticeStore, fixture: DevelopmentProfileCloudFixture, applied: Bool, transferID: UUID) throws {
        let view = try store.db.read { db -> (Bool, Int) in
            let snapshot = try store.ledgerSnapshot(db)
            return (snapshot.credits.applied.contains(transferID), snapshot.credits.reserved[fixture.purchaseID, default: 0])
        }
        #expect(view.0 == applied && view.1 == (applied ? 1 : 0))
        for clientID in [fixture.clientID, fixture.recipientID] {
            #expect(try store.soloPackages(clientID: clientID).balances[DevelopmentProfileCloudFixture.package, default: 0] == 0)
        }
    }

    private func checkSettlement(on store: PracticeStore, fixture: DevelopmentProfileCloudFixture, kept: Claim,
                                 released: Claim, choice: PersonalTransferSettlement, transferID: UUID,
                                 keepTransferred: Bool) throws {
        try checkUnits(on: store, fixture: fixture, applied: keepTransferred, transferID: transferID)
        let paid = try store.attendanceReview(appointmentID: kept.visitID)
        let unpaid = try store.attendanceReview(appointmentID: released.visitID)
        #expect(paid.headIDs == [kept.id] && paid.decision == kept.decision)
        #expect(unpaid.headIDs == [choice.releaseID] && unpaid.decision?.kind == .attended && unpaid.decision?.packagePayment == .needsPayment)
        #expect(!paid.hasLedgerConflict && !paid.hasPendingOutcome && !unpaid.hasLedgerConflict && !unpaid.hasPendingOutcome)
        let clients = [fixture.clientID, fixture.recipientID] + [fixture.thirdClientID].compactMap { $0 }
        let contestVisits: Set<UUID> = [kept.visitID, released.visitID]
        let charges = try clients.flatMap { client in
            try store.sessionLog(for: client, includingCharges: true).filter { entry in
                if case .sessionCharge(_, _, .prepaid, _) = entry.activity,
                   case .payment(let visitID, _) = entry.id { return contestVisits.contains(visitID) }
                return false
            }
        }
        #expect(charges.map(\.id) == [.payment(kept.visitID, isGroupPayer: false)])
    }

    private func checkTransferPath(_ path: [UUID], on store: PracticeStore, isKept: Bool) throws {
        for id in path {
            let raw = try #require(try store.ledgerHistory().first { $0.id == id })
            guard case .packageCreditMove(let move) = raw.fact else { throw PracticeSyncImportError.unsupportedPayload }
            for clientID in [move.sourceID, move.recipientID] {
                let row = try #require(try store.sessionLog(for: clientID).first { $0.id == .transaction(id) })
                #expect(row.transferWasReleased == !isKept)
            }
        }
    }

    private func pendingIDs(in store: PracticeStore) throws -> Set<UUID> {
        try store.db.read { db in try Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")) }
    }
}
