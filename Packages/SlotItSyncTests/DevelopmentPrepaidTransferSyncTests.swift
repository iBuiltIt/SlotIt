import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
@Suite struct DevelopmentPrepaidTransferSyncTests {
    private enum PackageShape: CaseIterable, Sendable {
        case shortSolo, longPair

        var package: GroupPackage {
            switch self {
            case .shortSolo: .init(duration: 30, people: 1)
            case .longPair: .init(duration: 90, people: 2)
            }
        }
    }

    @Test(arguments: PackageShape.allCases, [false, true])
    private func transferKeepsPackageDurationAndHeadcountWhenAnotherPeerSpendsIt(shape: PackageShape, fromFirst: Bool) async throws {
        let package = shape.package
        let fixture = try await DevelopmentProfileCloudFixture(maximumPeople: package.people)
        let origin = fromFirst ? fixture.first : fixture.second
        let spender = fromFirst ? fixture.second : fixture.first
        let current = try origin.store.sessionPricing()
        let plan = SessionPricing.Plan(id: fixture.originalPlan.id, name: fixture.originalPlan.name,
            prices: fixture.originalPlan.prices + [.init(duration: package.duration, people: package.people, cents: 7_000)])
        _ = try origin.store.editSessionPricing(.init(durations: [60, package.duration].sorted(),
            maximumPeople: package.people, plans: [plan]), expectedRevisionID: current.revisionID)
        let pricing = try await fixture.upload(origin)
        try await fixture.fetch(pricing.map(\.operation.id), on: spender)

        let account = PackagePurchaseAccount.personal(fixture.clientID)
        let quote = try #require(try origin.store.packagePurchaseOffer(for: account)
            .quote(package, sessions: 3, date: "2026-12-01", planID: plan.id))
        let purchaseID = UUID(), transferID = UUID()
        #expect(try origin.store.recordPackagePurchase(quote, for: account, id: purchaseID) == .recorded)
        #expect(try await fixture.upload(origin).map(\.operation.id) == [purchaseID])
        try origin.store.movePackageCredit(from: account, to: fixture.recipientID, package: package,
            sessions: 2, expectedBalance: 3, id: transferID)
        let pending = try await fixture.pending(origin)
        let transfer = try #require(pending.only)
        let exact = try exactEntry(transfer, id: transferID, store: origin.store, binding: fixture.binding)
        guard case .packageCreditMove(let movement) = exact.fact else {
            Issue.record("Expected the transferred package")
            return
        }
        #expect(movement.package == package && movement.allocations == [purchaseID: 2])
        let restoredPending = try fixture.restoreLocal(from: origin.store, expectedRemainingSessions: 5)
        #expect(try restoredPending.ledgerHistory().filter { $0.id == transferID } == [exact])
        #expect(try ledgerQueues(in: restoredPending).business == [transferID])
        #expect(try await fixture.upload(origin) == pending)
        try await fixture.fetch([transferID], on: spender)
        #expect(try spender.store.soloPackages(clientID: fixture.recipientID).balances[package] == nil)
        try await fixture.fetch([purchaseID], on: spender)
        #expect(try spender.store.soloPackages(clientID: fixture.recipientID).balances[package] == 2)

        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: package.duration)
        let visit = try spender.store.book(clientID: fixture.recipientID, at: time)
        let bookingOperations = try await fixture.upload(spender)
        let booking = try PracticeBookingSyncWire.booking(#require(bookingOperations.only))
        try await fixture.fetch([booking.id], on: origin)
        if package.people == 2 {
            try spender.store.setVisitGuest(.init(attending: true), appointmentID: visit.id)
            let guest = try await fixture.upload(spender)
            #expect(guest.count == 1)
            try await fixture.fetch(guest.map(\.operation.id), on: origin)
        }
        let input = AttendanceInput(.attended)
        let decision = try #require(try spender.store.previewAttendance(input, appointmentID: visit.id).proposed)
        #expect(decision.packagePayment == .prepaid(transferID) && decision.requiredPeople == package.people)
        let debitID = UUID()
        try spender.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [booking.id],
                                           expectedDecision: decision, id: debitID)
        let debit = try #require(try await fixture.pending(spender).only)
        let paid = try exactEntry(debit, id: debitID, store: spender.store, binding: fixture.binding)
        let spendingCopy = try fixture.restoreLocal(from: spender.store, expectedRemainingSessions: 4)
        #expect(try spendingCopy.ledgerHistory().filter { $0.id == debitID } == [paid])
        #expect(try await fixture.upload(spender) == [debit])
        try await fixture.fetch([debitID], on: origin)
        for peer in [origin, spender] {
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances == [DevelopmentProfileCloudFixture.package: 2, package: 1])
            #expect(try peer.store.soloPackages(clientID: fixture.recipientID).balances == [package: 1])
            #expect(try peer.store.ledgerHistory().filter { $0.id == debitID } == [paid])
        }
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: spendingCopy, expectedRemainingSessions: 4)
        let text = "Fake follow-up after spending the transferred package"
        try recovered.second.store.saveSessionNote(text, for: visit.id, expectedRevisionID: nil)
        let saved = try await recovered.upload(recovered.second)
        #expect(saved.count == 1)
        try await recovered.fetch(saved.map(\.operation.id), on: recovered.first)
        #expect(try recovered.first.store.calendarSessionNotes(for: [visit], proposals: []).current[visit.id]?.text == text)
        #expect(try recovered.first.store.soloPackages(clientID: fixture.recipientID).balances == [package: 1])
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true], [PracticeSyncAccount.Environment.development, .production])
    func transferSpendRestoreAndSyncAnotherEdit(transferFromSecond: Bool, environment: PracticeSyncAccount.Environment) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(environment: environment)
        let origin = transferFromSecond ? fixture.second : fixture.first
        let spender = transferFromSecond ? fixture.first : fixture.second
        let package = DevelopmentProfileCloudFixture.package
        let transferID = UUID()
        try origin.store.movePackageCredit(from: .personal(fixture.clientID), to: fixture.recipientID,
                                          package: package, sessions: 1, expectedBalance: 2, id: transferID)
        let transfer = try #require(try await fixture.pending(origin).only)
        let savedTransfer = try exactEntry(transfer, id: transferID, store: origin.store, binding: fixture.binding)
        guard case .packageCreditMove(let move) = savedTransfer.fact else {
            Issue.record("Expected a package-credit transfer")
            return
        }
        #expect(move.sourceID == fixture.clientID)
        #expect(move.recipientID == fixture.recipientID)
        #expect(move.package == package)
        #expect(move.allocations == [fixture.purchaseID: 1])
        #expect(try ledgerQueues(in: origin.store) == .init(business: [transferID], envelopes: [transferID]))

        let restoredPendingTransfer = try fixture.restoreLocal(from: origin.store)
        #expect(try restoredPendingTransfer.ledgerHistory().filter { $0.id == transferID } == [savedTransfer])
        #expect(try ledgerQueues(in: restoredPendingTransfer).business == [transferID])
        try checkBalances(restoredPendingTransfer, fixture: fixture, source: 1, recipient: 1)

        #expect(try await fixture.upload(origin, acknowledge: false) == [transfer])
        try await fixture.fetch([transferID, transferID], on: spender)
        #expect(try await fixture.pending(origin) == [transfer])
        #expect(try await fixture.upload(origin) == [transfer])
        try checkBalances(spender.store, fixture: fixture, source: 1, recipient: 1)

        let visit = try spender.store.book(clientID: fixture.recipientID,
            at: .init(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: package.duration))
        let booked = try #require(try await fixture.upload(spender).only)
        let booking = try PracticeBookingSyncWire.booking(booked)
        #expect(booking.appointmentID == visit.id)
        #expect(booking.clientID == fixture.recipientID)
        let debitID = UUID()
        let input = AttendanceInput(.attended)
        let connectedAttendance = transferFromSecond ? nil : fixture.binding
        let preview = try spender.store.previewAttendance(input, appointmentID: visit.id,
            soloAttendanceTrialBinding: connectedAttendance, includesFirstSoloPrepaidAttendance: connectedAttendance != nil)
        let decision = try #require(preview.proposed)
        #expect(decision.packagePayment == .prepaid(transferID))
        try spender.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [booking.id],
            expectedDecision: decision, soloAttendanceTrialBinding: connectedAttendance,
            includesFirstSoloPrepaidAttendance: connectedAttendance != nil, id: debitID)
        let debit = try #require(try await fixture.pending(spender).only)
        let savedDebit = try exactEntry(debit, id: debitID, store: spender.store, binding: fixture.binding)
        guard case .outcome(let outcome) = savedDebit.fact else {
            Issue.record("Expected a solo attendance debit")
            return
        }
        #expect(outcome.appointmentID == visit.id)
        #expect(outcome.observedBookingHeads == [booking.id])
        #expect(outcome.decision == decision)
        #expect(try ledgerQueues(in: spender.store) == .init(business: [debitID], envelopes: [debitID]))

        let restoredPendingDebit = try fixture.restoreLocal(from: spender.store, expectedRemainingSessions: 1)
        try checkSpent(restoredPendingDebit, fixture: fixture, transfer: savedTransfer, debit: savedDebit, visitID: visit.id)
        #expect(try ledgerQueues(in: restoredPendingDebit).business == [debitID])

        #expect(try await fixture.upload(spender) == [debit])
        try await fixture.fetch([debitID], on: origin)
        #expect(try origin.store.ledgerHistory().allSatisfy { $0.id != debitID })
        try await fixture.fetch([booking.id, debitID], on: origin)
        try await fixture.checkCaughtUp()
        for peer in [origin, spender] {
            try checkSpent(peer.store, fixture: fixture, transfer: savedTransfer, debit: savedDebit, visitID: visit.id)
            try fixture.checkRetained([transfer, debit], on: peer)
            #expect(try ledgerQueues(in: peer.store) == .init(business: [], envelopes: []))
        }

        let restored = try await fixture.restore(from: origin.store, expectedRemainingSessions: 1)
        try checkSpent(restored.first.store, fixture: restored, transfer: savedTransfer, debit: savedDebit, visitID: visit.id)
        try checkSpent(restored.second.store, fixture: restored, transfer: savedTransfer, debit: savedDebit, visitID: visit.id)
        let laterID = UUID()
        try restored.first.store.movePackageCredit(from: .personal(restored.clientID), to: restored.recipientID,
            package: package, sessions: 1, expectedBalance: 1, id: laterID)
        let later = try #require(try await restored.upload(restored.first).only)
        _ = try exactEntry(later, id: laterID, store: restored.first.store, binding: restored.binding)
        try await restored.fetch([laterID, laterID], on: restored.second)
        try await restored.checkCaughtUp()
        for peer in [restored.first, restored.second] {
            try checkBalances(peer.store, fixture: restored, source: 0, recipient: 1)
            try checkSingleDebit(peer.store, recipientID: restored.recipientID, transferID: transferID, visitID: visit.id)
            #expect(try ledgerQueues(in: peer.store) == .init(business: [], envelopes: []))
        }
    }

    @Test func aTransferCanCombineReceiptsAndFundAnOnwardTransfer() async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true)
        let third = try #require(fixture.thirdClientID)
        let package = DevelopmentProfileCloudFixture.package
        let account = PackagePurchaseAccount.personal(fixture.clientID)
        let purchase = try #require(try fixture.first.store.packagePurchaseOffer(for: account)
            .quote(package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
        let newerID = UUID()
        #expect(try fixture.first.store.recordPackagePurchase(purchase, for: account, id: newerID) == .recorded)
        #expect(try await fixture.upload(fixture.first).map(\.operation.id) == [newerID])

        let transferID = UUID()
        try fixture.first.store.movePackageCredit(from: account, to: fixture.recipientID, package: package,
                                                 sessions: 3, expectedBalance: 4, id: transferID)
        let transfer = try #require(try await fixture.upload(fixture.first).only)
        guard case .packageCreditMove(let movement) = try PracticeLedgerSyncWire.decode(transfer).entry.fact else {
            Issue.record("Expected a multi-receipt transfer")
            return
        }
        #expect(movement.allocations == [fixture.purchaseID: 2, newerID: 1])
        try await fixture.fetch([transferID], on: fixture.second)
        try checkBalances(fixture.second.store, fixture: fixture, source: 2, recipient: 0)
        try await fixture.fetch([newerID], on: fixture.second)
        try checkBalances(fixture.second.store, fixture: fixture, source: 1, recipient: 3)

        let onwardID = UUID()
        try fixture.second.store.movePackageCredit(from: .personal(fixture.recipientID), to: third, package: package,
                                                  sessions: 1, expectedBalance: 3, id: onwardID)
        let pending = try fixture.restoreLocal(from: fixture.second.store, expectedRemainingSessions: 4)
        #expect(try ledgerQueues(in: pending).business == [onwardID])
        try checkBalances(pending, fixture: fixture, source: 1, recipient: 2)
        #expect(try pending.soloPackages(clientID: third).balances[package] == 1)

        let onward = try #require(try await fixture.upload(fixture.second).only)
        guard case .packageCreditMove(let forwarded) = try PracticeLedgerSyncWire.decode(onward).entry.fact else {
            Issue.record("Expected an onward transfer")
            return
        }
        #expect(forwarded.allocations == [transferID: 1])
        try await fixture.fetch([onwardID], on: fixture.first)
        for peer in [fixture.first, fixture.second] {
            try checkBalances(peer.store, fixture: fixture, source: 1, recipient: 2)
            #expect(try peer.store.soloPackages(clientID: third).balances[package] == 1)
            try fixture.checkRetained([transfer, onward], on: peer)
            #expect(try ledgerQueues(in: peer.store) == .init(business: [], envelopes: []))
        }
        try await fixture.checkCaughtUp()
        let restored = try await fixture.restore(from: fixture.first.store, expectedRemainingSessions: 4)
        let edit = try restored.edit(restored.second) { $0.email = DevelopmentProfileCloudFixture.independentEmail }
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [edit])
        try await restored.fetch([edit], on: restored.first)
        #expect(try restored.first.store.clientProfile(id: fixture.clientID).details.email == DevelopmentProfileCloudFixture.independentEmail)
        try checkBalances(restored.first.store, fixture: restored, source: 1, recipient: 2)
        #expect(try restored.first.store.soloPackages(clientID: third).balances[package] == 1)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func eitherPeerCanKeepTheOtherPeersLastSessionClaim(resolveOnSecond: Bool) async throws {
        let contest = try await makeLastSessionContest()
        let fixture = contest.fixture
        let resolver = resolveOnSecond ? fixture.second : fixture.first
        let receiver = resolveOnSecond ? fixture.first : fixture.second
        let winner = resolveOnSecond ? contest.first : contest.second
        let loser = resolveOnSecond ? contest.second : contest.first
        let choice = try #require(try resolver.store.reviewPersonalTransferConflict(for: loser.visitID, binding: fixture.binding))
        #expect(choice.review.comparedChoiceIDs.isEmpty)
        #expect(Set(choice.review.claims.map(\.evidence.attendanceID)) == [contest.first.debitID, contest.second.debitID])
        #expect(try receiver.store.reviewPersonalTransferConflict(for: winner.visitID, binding: fixture.binding) == choice)

        let restoredContest = try await fixture.restore(from: resolver.store, expectedRemainingSessions: 0)
        #expect(try restoredContest.second.store.reviewPersonalTransferConflict(for: winner.visitID, binding: restoredContest.binding)?.review == choice.review)

        let choiceID = UUID()
        let settled = try resolver.store.settlePersonalTransferConflict(choice, keeping: winner.visitID, id: choiceID)
        #expect(settled.kept.attendanceID == winner.debitID)
        #expect(settled.released.attendanceID == loser.debitID)
        let queued = try await fixture.pending(resolver)
        #expect(Set(queued.map(\.operation.id)) == [choiceID, settled.releaseID])
        #expect(try ledgerQueues(in: resolver.store) == .init(business: [choiceID, settled.releaseID], envelopes: [choiceID, settled.releaseID]))
        let pending = try fixture.restoreLocal(from: resolver.store, expectedRemainingSessions: 0)
        try checkResolution(pending, fixture: fixture, winner: winner, loser: loser, choiceID: choiceID, settlement: settled)
        #expect(try ledgerQueues(in: pending).business == [choiceID, settled.releaseID])
        #expect(try await fixture.upload(resolver) == queued)

        // The audit cannot project until the companion debit release is present.
        try await fixture.fetch([choiceID, choiceID], on: receiver)
        #expect(try receiver.store.ledgerHistory().allSatisfy { $0.id != choiceID })
        try await fixture.fetch([settled.releaseID], on: receiver)
        try await fixture.checkCaughtUp()
        for peer in [resolver, receiver] {
            try checkResolution(peer.store, fixture: fixture, winner: winner, loser: loser, choiceID: choiceID, settlement: settled)
            try fixture.checkRetained(queued, on: peer)
            #expect(try ledgerQueues(in: peer.store) == .init(business: [], envelopes: []))
            #expect(try peer.store.reviewPersonalTransferConflict(for: winner.visitID, binding: fixture.binding) == nil)
        }
        let restored = try await fixture.restore(from: receiver.store, expectedRemainingSessions: 0)
        try checkResolution(restored.second.store, fixture: restored, winner: winner, loser: loser, choiceID: choiceID, settlement: settled)
        let later = try restored.edit(restored.second) { $0.email = DevelopmentProfileCloudFixture.independentEmail }
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [later])
        try await restored.fetch([later], on: restored.first)
        #expect(try restored.first.store.clientProfile(id: restored.clientID).details.email == DevelopmentProfileCloudFixture.independentEmail)
        try checkResolution(restored.first.store, fixture: restored, winner: winner, loser: loser, choiceID: choiceID, settlement: settled)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func concurrentCreditChoicesEitherAgreeOrRequireAnotherChoice(agree: Bool) async throws {
        let contest = try await makeLastSessionContest()
        let fixture = contest.fixture
        let left = try #require(try fixture.first.store.reviewPersonalTransferConflict(for: contest.first.visitID, binding: fixture.binding))
        let right = try #require(try fixture.second.store.reviewPersonalTransferConflict(for: contest.second.visitID, binding: fixture.binding))
        let firstID = UUID()
        let secondID = UUID()
        let first = try fixture.first.store.settlePersonalTransferConflict(left, keeping: contest.first.visitID, id: firstID)
        let second = try fixture.second.store.settlePersonalTransferConflict(right,
            keeping: agree ? contest.first.visitID : contest.second.visitID, id: secondID)
        try await fixture.upload(fixture.first)
        try await fixture.upload(fixture.second)
        try await fixture.fetch([second.releaseID, secondID], on: fixture.first)
        try await fixture.fetch([firstID, first.releaseID], on: fixture.second)

        if agree {
            for peer in [fixture.first, fixture.second] {
                #expect(try peer.store.reviewPersonalTransferConflict(for: contest.first.visitID, binding: fixture.binding) == nil)
                try checkResolution(peer.store, fixture: fixture, winner: contest.first, loser: contest.second,
                                    choiceID: firstID, settlement: first)
            }
        } else {
            let current = try #require(try fixture.second.store.reviewPersonalTransferConflict(for: contest.first.visitID, binding: fixture.binding))
            #expect(current.review.comparedChoiceIDs == [firstID, secondID])
            #expect(try fixture.first.store.reviewPersonalTransferConflict(for: contest.second.visitID, binding: fixture.binding) == current)
            #expect(throws: PersonalTransferSettlementError.reviewChanged) {
                try fixture.second.store.settlePersonalTransferConflict(right, keeping: contest.first.visitID, id: UUID())
            }
            let finalID = UUID()
            let final = try fixture.second.store.settlePersonalTransferConflict(current, keeping: contest.first.visitID, id: finalID)
            #expect(final.predecessors == [firstID, secondID])
            try await fixture.upload(fixture.second)
            try await fixture.fetch([finalID, final.releaseID, finalID], on: fixture.first)
            for peer in [fixture.first, fixture.second] {
                try checkResolution(peer.store, fixture: fixture, winner: contest.first, loser: contest.second,
                                    choiceID: finalID, settlement: final)
                #expect(try peer.store.reviewPersonalTransferConflict(for: contest.first.visitID, binding: fixture.binding) == nil)
            }
        }
        try await fixture.checkCaughtUp()
        for peer in [fixture.first, fixture.second] {
            #expect(try ledgerQueues(in: peer.store) == .init(business: [], envelopes: []))
        }
    }

    @Test(arguments: [false, true])
    func resolvingScheduleAndPrepaidInEitherOrderPreservesTheOtherDisputes(paymentFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(initialBalance: 1, withThirdClient: true)
        let third = try #require(fixture.thirdClientID)
        let left = fixture.first, right = fixture.second
        let original = try left.store.book(clientID: fixture.recipientID, at: compoundTime(540))
        let other = try left.store.book(clientID: third, at: compoundTime(720))
        let creation = try await fixture.upload(left)
        #expect(creation.count == 2)
        try await fixture.fetch(creation.map(\.operation.id), on: right)
        let leftTime = try compoundTime(555), rightTime = try compoundTime(585)
        let moved = try left.store.move(appointmentID: original.id, to: leftTime)
        _ = try right.store.move(appointmentID: original.id, to: rightTime)
        let leftEdit = try #require(try await fixture.upload(left).only)
        let rightEdit = try #require(try await fixture.upload(right).only)
        #expect(try PracticeBookingSyncWire.booking(leftEdit).kind == .move)
        #expect(try PracticeBookingSyncWire.booking(rightEdit).kind == .move)
        let leftClaim = try await spendLastTransfer(on: moved, peer: left, fixture: fixture)
        let rightClaim = try await spendLastTransfer(on: other, peer: right, fixture: fixture)
        try await fixture.fetch([rightClaim.debitID, rightEdit.operation.id, rightClaim.transferID], on: left)
        try await fixture.fetch([leftClaim.transferID, leftClaim.debitID, leftEdit.operation.id], on: right)

        let phoneA = try fixture.edit(left) { $0.phone = "604-555-0104" }
        let phoneB = try fixture.edit(right) { $0.phone = "604-555-0105" }
        _ = try await fixture.upload(left)
        _ = try await fixture.upload(right)
        try await fixture.fetch([phoneB], on: left)
        try await fixture.fetch([phoneA], on: right)
        let expectedPhoneReviews = try left.store.clientProfileFieldReviews(for: fixture.clientID)
        #expect(expectedPhoneReviews.map(\.field) == [.phone])
        let scheduleHeads: Set<UUID> = [leftEdit.operation.id, rightEdit.operation.id]
        let initialChoice = try #require(try right.store.reviewPersonalTransferConflict(for: original.id,
            expectedBookingHeads: scheduleHeads, binding: fixture.binding))
        #expect(try left.store.reviewPersonalTransferConflict(for: original.id,
            expectedBookingHeads: scheduleHeads, binding: fixture.binding) == initialChoice)
        let paidWitness = try #require(initialChoice.review.claims.first { $0.evidence.visitID == original.id }).evidence
        #expect(paidWitness.bookingHeads == [leftEdit.operation.id])
        #expect(Set(initialChoice.review.claims.map(\.evidence.attendanceID)) == [leftClaim.debitID, rightClaim.debitID])
        try checkHold(on: left.store, fixture: fixture, visitID: original.id, heads: scheduleHeads, times: [leftTime, rightTime])
        try checkHold(on: right.store, fixture: fixture, visitID: original.id, heads: scheduleHeads, times: [leftTime, rightTime])
        let restoredDisputes = try await fixture.restore(from: right.store, expectedRemainingSessions: 0)
        let restoredOpen = try #require(try restoredDisputes.second.store.reviewPersonalTransferConflict(for: original.id,
            expectedBookingHeads: scheduleHeads, binding: restoredDisputes.binding))
        #expect(restoredOpen.review == initialChoice.review)
        #expect(try restoredDisputes.second.store.clientProfileFieldReviews(for: fixture.clientID) == expectedPhoneReviews)
        try checkHold(on: restoredDisputes.second.store, fixture: restoredDisputes, visitID: original.id,
                      heads: scheduleHeads, times: [leftTime, rightTime])

        let paymentID = UUID()
        var settlement: PersonalTransferSettlement?
        if paymentFirst {
            settlement = try await saveCompoundPayment(initialChoice, keeping: original.id, id: paymentID, fixture: fixture)
            for peer in [left, right] {
                try checkHold(on: peer.store, fixture: fixture, visitID: original.id, heads: scheduleHeads, times: [leftTime, rightTime])
                #expect(try peer.store.clientProfileFieldReviews(for: fixture.clientID) == expectedPhoneReviews)
            }
        }

        let ledgerBeforeSchedule = try left.store.ledgerHistory()
        try left.store.resolveBookingConflict(appointmentID: original.id, expectedHeads: scheduleHeads,
                                             choosing: rightEdit.operation.id)
        let resolution = try #require(try await fixture.pending(left).only)
        let bookingChoice = try PracticeBookingSyncWire.booking(resolution)
        #expect(bookingChoice.kind == .resolve && bookingChoice.time == rightTime && bookingChoice.predecessors == scheduleHeads)
        let restoredSchedule = try fixture.restoreLocal(from: left.store, expectedRemainingSessions: 0)
        let recoveredBookingIDs = try await restoredSchedule.db.read { db in
            try UUID.fetchAll(db, sql: "SELECT op_id FROM appointment_outbox")
        }
        #expect(recoveredBookingIDs == [resolution.operation.id])
        #expect(try restoredSchedule.bookingStates() == left.store.bookingStates())
        #expect(try restoredSchedule.ledgerHistory() == ledgerBeforeSchedule)
        #expect(try await fixture.upload(left) == [resolution])
        try await fixture.fetch([resolution.operation.id], on: right)
        #expect(try left.store.ledgerHistory() == ledgerBeforeSchedule)
        #expect(try right.store.ledgerHistory() == ledgerBeforeSchedule)

        if !paymentFirst {
            #expect(throws: PersonalTransferSettlementError.reviewChanged) {
                try right.store.settlePersonalTransferConflict(initialChoice, keeping: original.id, id: paymentID)
            }
            let current = try #require(try right.store.reviewPersonalTransferConflict(for: original.id,
                expectedBookingHeads: [resolution.operation.id], binding: fixture.binding))
            #expect(current.review.claims.map(\.evidence) == initialChoice.review.claims.map(\.evidence))
            #expect(current.review.claims.map(\.decision) == initialChoice.review.claims.map(\.decision))
            #expect(try left.store.reviewPersonalTransferConflict(for: original.id, binding: fixture.binding) == current)
            #expect(try left.store.clientProfileFieldReviews(for: fixture.clientID) == expectedPhoneReviews)
            settlement = try await saveCompoundPayment(current, keeping: original.id, id: paymentID, fixture: fixture)
        }
        let settled = try #require(settlement)
        #expect(settled.kept == paidWitness)
        try await fixture.checkCaughtUp()
        for peer in [left, right] {
            let booking = try #require(try peer.store.bookingStates().first { $0.id == original.id })
            #expect(booking.time == rightTime && booking.heldTimes.isEmpty && booking.headIDs == [resolution.operation.id])
            #expect(try peer.store.attendanceReview(appointmentID: original.id).decision?.scheduled == leftTime)
            try checkResolution(peer.store, fixture: fixture, winner: leftClaim, loser: rightClaim, choiceID: paymentID, settlement: settled)
            #expect(try peer.store.clientProfileFieldReviews(for: fixture.clientID) == expectedPhoneReviews)
            #expect(try ledgerQueues(in: peer.store) == .init(business: [], envelopes: []))
        }
        let recovered = try await fixture.restore(from: left.store, expectedRemainingSessions: 0)
        try checkResolution(recovered.second.store, fixture: recovered, winner: leftClaim, loser: rightClaim,
                            choiceID: paymentID, settlement: settled)
        let profile = try recovered.second.store.clientProfile(id: third)
        var details = profile.details
        details.email = DevelopmentProfileCloudFixture.independentEmail
        let edit = try recovered.second.store.updateClientProfile(clientID: third, expectedRevisionID: profile.revisionID,
            name: profile.client.name, details: details).revisionID
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [edit])
        try await recovered.fetch([edit], on: recovered.first)
        #expect(try recovered.first.store.clientProfile(id: third).details.email == DevelopmentProfileCloudFixture.independentEmail)
        let reviews = try recovered.first.store.clientProfileFieldReviews(for: fixture.clientID)
        #expect(reviews.map(\.field) == [.phone])
        try await recovered.checkCaughtUp()
    }

    private func compoundTime(_ minute: Int) throws -> AppointmentTime {
        try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
    }

    private func spendLastTransfer(on visit: Appointment, peer: DevelopmentProfileCloudFixture.Peer,
                                   fixture: DevelopmentProfileCloudFixture) async throws -> Claim {
        let transfer = UUID(), debit = UUID()
        try peer.store.movePackageCredit(from: .personal(fixture.clientID), to: visit.client.id,
            package: DevelopmentProfileCloudFixture.package, sessions: 1, expectedBalance: 1, id: transfer)
        let state = try #require(try peer.store.bookingStates().first { $0.id == visit.id })
        let bookingID = try #require(state.headIDs.first)
        let attendance = AttendanceInput(.attended)
        let decision = try #require(try peer.store.previewAttendance(attendance, appointmentID: visit.id).proposed)
        #expect(decision.packagePayment == .prepaid(transfer))
        try peer.store.recordAttendance(attendance, appointmentID: visit.id, expectedBookingHeads: [bookingID],
                                        expectedDecision: decision, id: debit)
        #expect(Set(try await fixture.upload(peer).map(\.operation.id)) == [transfer, debit])
        return Claim(recipientID: visit.client.id, transferID: transfer, visitID: visit.id, bookingID: bookingID, debitID: debit)
    }

    private func saveCompoundPayment(_ review: BoundPersonalTransferConflictReview, keeping visitID: UUID,
                                     id: UUID, fixture: DevelopmentProfileCloudFixture) async throws -> PersonalTransferSettlement {
        let settlement = try fixture.second.store.settlePersonalTransferConflict(review, keeping: visitID, id: id)
        let queued = try await fixture.pending(fixture.second)
        #expect(Set(queued.map(\.operation.id)) == [id, settlement.releaseID])
        let restored = try fixture.restoreLocal(from: fixture.second.store, expectedRemainingSessions: 0)
        #expect(try ledgerQueues(in: restored).business == [id, settlement.releaseID])
        #expect(try restored.bookingStates() == fixture.second.store.bookingStates())
        #expect(try restored.ledgerHistory() == fixture.second.store.ledgerHistory())
        #expect(try await fixture.upload(fixture.second) == queued)
        try await fixture.fetch([settlement.releaseID, id], on: fixture.first)
        return settlement
    }

    private func checkHold(on store: PracticeStore, fixture: DevelopmentProfileCloudFixture, visitID: UUID, heads: Set<UUID>,
                           times: [AppointmentTime]) throws {
        let booking = try #require(try store.bookingStates().first { $0.id == visitID })
        let requester = try #require(fixture.thirdClientID)
        #expect(booking.phase == .conflict && booking.headIDs == heads &&
                booking.heldTimes.sorted { $0.start < $1.start } == times.sorted { $0.start < $1.start })
        for time in times {
            #expect(throws: ScheduleError.overlap(client: "Robin Example")) {
                try store.book(clientID: requester, at: time)
            }
        }
    }

    private struct Claim {
        let recipientID: UUID
        let transferID: UUID
        let visitID: UUID
        let bookingID: UUID
        let debitID: UUID
    }

    private struct Contest {
        let fixture: DevelopmentProfileCloudFixture
        let first: Claim
        let second: Claim
    }

    private func makeLastSessionContest() async throws -> Contest {
        let fixture = try await DevelopmentProfileCloudFixture(initialBalance: 1, withThirdClient: true)
        let third = try #require(fixture.thirdClientID)
        let left = try await claim(fixture.recipientID, on: fixture.first, at: 540, fixture: fixture)
        let right = try await claim(third, on: fixture.second, at: 660, fixture: fixture)
        try await fixture.fetch([right.debitID, right.transferID, right.bookingID], on: fixture.first)
        try await fixture.fetch([left.bookingID, left.transferID, left.debitID], on: fixture.second)
        try await fixture.checkCaughtUp()
        return Contest(fixture: fixture, first: left, second: right)
    }

    private func claim(_ recipient: UUID, on peer: DevelopmentProfileCloudFixture.Peer, at minute: Int,
                       fixture: DevelopmentProfileCloudFixture) async throws -> Claim {
        let transferID = UUID()
        let package = DevelopmentProfileCloudFixture.package
        try peer.store.movePackageCredit(from: .personal(fixture.clientID), to: recipient, package: package,
                                         sessions: 1, expectedBalance: 1, id: transferID)
        let visit = try peer.store.book(clientID: recipient,
            at: .init(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: package.duration))
        let submitted = try await fixture.upload(peer)
        let bookingReceipt = try #require(submitted.first { $0.operation.recordType == PracticeBookingSyncWire.recordType })
        let booking = try PracticeBookingSyncWire.booking(bookingReceipt)
        #expect(booking.appointmentID == visit.id)
        #expect(Set(submitted.map(\.operation.id)) == [transferID, booking.id])
        let debitID = UUID()
        let attendance = AttendanceInput(.attended)
        let decision = try #require(try peer.store.previewAttendance(attendance, appointmentID: visit.id).proposed)
        #expect(decision.packagePayment == .prepaid(transferID))
        try peer.store.recordAttendance(attendance, appointmentID: visit.id, expectedBookingHeads: [booking.id],
                                        expectedDecision: decision, id: debitID)
        #expect(try await fixture.upload(peer).map(\.operation.id) == [debitID])
        return Claim(recipientID: recipient, transferID: transferID, visitID: visit.id, bookingID: booking.id, debitID: debitID)
    }

    private func checkResolution(_ store: PracticeStore, fixture: DevelopmentProfileCloudFixture, winner: Claim,
                                 loser: Claim, choiceID: UUID, settlement: PersonalTransferSettlement) throws {
        let ledger = try store.ledgerHistory()
        #expect(ledger.contains { $0.id == choiceID && $0.fact == .settlePersonalTransfer(settlement) })
        #expect(ledger.contains { $0.id == settlement.releaseID })
        let unpaid = try store.attendanceReview(appointmentID: loser.visitID)
        #expect(unpaid.decision?.kind == .attended)
        #expect(unpaid.decision?.packagePayment == .needsPayment)
        #expect(!unpaid.hasLedgerConflict && !unpaid.hasPendingOutcome)
        let package = DevelopmentProfileCloudFixture.package
        for clientID in [fixture.clientID, winner.recipientID, loser.recipientID] {
            #expect(try store.soloPackages(clientID: clientID).balances[package, default: 0] == 0)
        }
        try checkSingleDebit(store, recipientID: winner.recipientID, transferID: winner.transferID, visitID: winner.visitID)
    }

    private func checkBalances(_ store: PracticeStore, fixture: DevelopmentProfileCloudFixture,
                               source: Int, recipient: Int) throws {
        let package = DevelopmentProfileCloudFixture.package
        #expect(try store.soloPackages(clientID: fixture.clientID).balances[package, default: 0] == source)
        #expect(try store.soloPackages(clientID: fixture.recipientID).balances[package, default: 0] == recipient)
    }

    private func checkSpent(_ store: PracticeStore, fixture: DevelopmentProfileCloudFixture,
                            transfer: LedgerEntry, debit: LedgerEntry, visitID: UUID) throws {
        try checkBalances(store, fixture: fixture, source: 1, recipient: 0)
        let history = try store.ledgerHistory()
        #expect(history.filter { $0.id == transfer.id || $0.id == debit.id }.count == 2)
        #expect(history.contains(transfer))
        #expect(history.contains(debit))
        try checkSingleDebit(store, recipientID: fixture.recipientID, transferID: transfer.id, visitID: visitID)
    }

    private func checkSingleDebit(_ store: PracticeStore, recipientID: UUID, transferID: UUID, visitID: UUID) throws {
        let review = try store.attendanceReview(appointmentID: visitID)
        #expect(review.decision?.kind == .attended)
        #expect(review.decision?.packagePayment == .prepaid(transferID))
        #expect(review.headIDs.count == 1)
        #expect(!review.hasLedgerConflict && !review.hasPendingOutcome)
        let charges = try store.sessionLog(for: recipientID, includingCharges: true)
            .filter { $0.id == .payment(visitID, isGroupPayer: false) }
        let charge = try #require(charges.only)
        guard case .sessionCharge(_, _, .prepaid(transferID), needsReview: false) = charge.activity else {
            Issue.record("Expected one settled debit of the transferred session")
            return
        }
    }

    private func exactEntry(_ receipt: PracticeSyncStoredOperation, id: UUID, store: PracticeStore,
                            binding: PracticeSyncBinding) throws -> LedgerEntry {
        #expect(receipt.address == binding.address(for: id))
        #expect(receipt.operation.id == id)
        #expect(receipt.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        #expect(!receipt.isBaseline)
        let ledger = try PracticeLedgerSyncWire.decode(receipt)
        let payload = try store.db.read { try PracticeLedgerSyncWire.stored(id, in: $0)?.payload }
        #expect(ledger.payload == payload)
        return ledger.entry
    }

    private struct LedgerQueues: Equatable {
        var business: Set<UUID>
        var envelopes: Set<UUID>
    }

    private func ledgerQueues(in store: PracticeStore) throws -> LedgerQueues {
        try store.db.read { db in
            try LedgerQueues(business: Set(UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox")),
                             envelopes: Set(UUID.fetchAll(db, sql: "SELECT op_id FROM practice_sync_ledger_outbox")))
        }
    }
}

private extension Array {
    var only: Element? { count == 1 ? first : nil }
}
