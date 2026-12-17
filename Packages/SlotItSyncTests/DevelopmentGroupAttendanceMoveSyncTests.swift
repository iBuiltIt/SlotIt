import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentGroupAttendanceMoveSyncTests {
    private enum Choice: CaseIterable, Sendable {
        case keep, clear, keepAfterOpposingChoices, clearAfterOpposingChoices

        var keeping: Bool { self == .keep || self == .keepAfterOpposingChoices }
        var opposing: Bool { self == .keepAfterOpposingChoices || self == .clearAfterOpposingChoices }
    }

    @Test func priorOrDiscardedMovesCannotAuthorizeAGroupAttendanceChoice() throws {
        let client = UUID(), appointment = UUID(), paid = UUID()
        let roster = GroupRoster(id: UUID(), members: [.init(id: client, name: "Example payer"),
            .init(id: UUID(), name: "Example member")])
        func operation(_ kind: BookingOperation.Kind, at minute: Int, after parents: Set<UUID> = [],
                       keeping choice: UUID? = nil) throws -> BookingOperation {
            let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: minute, zone: .gmt, duration: 60)
            return BookingOperation(appointmentID: appointment, clientID: client, kind: kind, time: time, predecessors: parents,
                                     chosenOperationID: choice, recordedAt: time.end, group: roster)
        }
        let booked = try operation(.create, at: 540)
        let seenMove = try operation(.move, at: 600, after: [booked.id])
        let recorded = GroupAttendanceOperation(appointmentID: appointment, roster: roster, scheduled: seenMove.time,
            bookingHeads: [seenMove.id], decision: .init(attendeeIDs: Set(roster.members.map(\.id)), purchaseID: UUID(), payerID: client))
        let cancelled = try operation(.cancel, at: 600, after: [seenMove.id])
        let reinstated = try operation(.reinstate, at: 720, after: [cancelled.id])
        let unobservedMove = try operation(.move, at: 780, after: [seenMove.id])
        let linked: Set<UUID> = [reinstated.id, unobservedMove.id]
        let choseReinstatement = try operation(.resolve, at: 720, after: linked, keeping: reinstated.id)
        let choseMove = try operation(.resolve, at: 780, after: linked, keeping: unobservedMove.id)
        let operations = [booked, seenMove, cancelled, reinstated, unobservedMove, choseReinstatement, choseMove]
        let history = Dictionary(uniqueKeysWithValues: operations.map { ($0.id, $0) })
        for head in [reinstated, choseReinstatement] {
            let proof = GroupAttendanceOperation.ReviewedMove(bookingTime: head.time, bookingHeads: [head.id], attendanceSourceID: paid)
            #expect(!GroupAttendanceMoveEvidence.matches(proof, recorded: recorded, bookings: history))
        }
        let proof = GroupAttendanceOperation.ReviewedMove(bookingTime: choseMove.time, bookingHeads: [choseMove.id], attendanceSourceID: paid)
        #expect(GroupAttendanceMoveEvidence.matches(proof, recorded: recorded, bookings: history))
    }

    private enum Funding: Sendable {
        case groupOnly, groupAndSelfPayer, unpaid
    }

    private enum Overage: CaseIterable, Sendable {
        case paymentDue, upgrade, waived, complimentary, applied, boughtAndApplied
    }

    @Test(arguments: [false, true], [false, true])
    private func movingASoloVisitWithASelfPayingDropInKeepsBothRecordedPayments(keeping: Bool, moveFromFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let mover = moveFromFirst ? fixture.first : fixture.second
        let recorder = moveFromFirst ? fixture.second : fixture.first
        let dropIn = fixture.recipientID
        let package = DevelopmentProfileCloudFixture.package
        let account = PackagePurchaseAccount.personal(dropIn)
        let guestReceipt = UUID()
        let quote = try #require(try mover.store.packagePurchaseOffer(for: account).quote(package, sessions: 2, date: "2026-12-01"))
        #expect(try mover.store.recordPackagePurchase(quote, for: account, id: guestReceipt) == .recorded)
        let originalTime = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: package.duration)
        let original = try mover.store.book(clientID: fixture.clientID, at: originalTime)
        let initial = try await fixture.upload(mover)
        #expect(initial.count == 2)
        try await fixture.fetch(initial.map(\.operation.id), on: recorder)
        let movedTime = try AppointmentTime(civilDate: originalTime.civilDate, minuteOfDay: 660, zone: .gmt, duration: package.duration)
        _ = try mover.store.saveBookingMove(mover.store.previewBookingMove(appointmentID: original.id, to: movedTime))
        let movement = try await fixture.upload(mover)
        let move = try PracticeBookingSyncWire.booking(#require(movement.first))
        #expect(movement.count == 1 && move.group == nil && move.time == movedTime)

        let session = try recorder.store.groupAttendanceSession(for: original)
        let host = fixture.clientID
        let attendance = try recorder.store.previewGroupAttendance([host, dropIn], additionalOwnSessions: [dropIn], in: session)
        let paid = UUID()
        #expect(attendance.operation.soloHostID == host && attendance.operation.decision?.purchaseID == fixture.purchaseID)
        #expect(attendance.operation.decision?.attendeePayments == [dropIn: .prepaid(guestReceipt)])
        _ = try recorder.store.saveGroupAttendance(attendance, in: session, id: paid)
        let payment = try await fixture.upload(recorder)
        #expect(payment.map(\.operation.id) == [paid])
        try await fixture.fetch([move.id], on: recorder)
        try await fixture.fetch([paid], on: mover)
        let review = try #require(try mover.store.groupAttendanceMoveReview(appointmentID: original.id))
        #expect(try recorder.store.groupAttendanceMoveReview(appointmentID: original.id) == review)
        let open = try fixture.restoreLocal(from: mover.store, expectedRemainingSessions: 2)
        #expect(try open.groupAttendanceMoveReview(appointmentID: original.id) == review)
        let observer = keeping ? nil : try await fixture.anotherPeer()

        let choiceID = UUID()
        try mover.store.settleGroupAttendanceAfterMove(review, keepingAttendance: keeping, id: choiceID)
        let choice = try await fixture.pending(mover)
        #expect(choice.map(\.operation.id) == [choiceID])
        guard case .groupAttendance(let settled) = try PracticeLedgerSyncWire.decode(#require(choice.first)).entry.fact else {
            throw AttendanceError.invalidEntry
        }
        #expect(settled.soloHostID == host && settled.predecessors == [paid] && settled.reviewedMove?.bookingHeads == [move.id])
        #expect(settled.decision == (keeping ? review.recordedDecision : nil))
        let balance: Decimal = keeping ? 2 : 4
        let pending = try fixture.restoreLocal(from: mover.store, expectedRemainingSessions: balance)
        #expect(try pending.groupAttendanceReviews()[original.id]?.settled == settled)
        #expect(try await fixture.upload(mover) == choice)
        try await fixture.fetch([choiceID], on: recorder)
        for peer in [mover, recorder] {
            #expect(try peer.store.groupAttendanceMoveReview(appointmentID: original.id) == nil)
            #expect(try peer.store.groupAttendanceReviews()[original.id]?.settled == settled)
            #expect(try peer.store.soloPackages(clientID: host).balances[package] == (keeping ? 1 : 2))
            #expect(try peer.store.soloPackages(clientID: dropIn).balances[package] == (keeping ? 1 : 2))
            #expect(try peer.store.ledgerHistory().filter { $0.id == paid }.map(\.fact) == [.groupAttendance(attendance.operation)])
        }
        if let observer {
            let nextTime = try AppointmentTime(civilDate: movedTime.civilDate, minuteOfDay: 720, zone: .gmt, duration: package.duration)
            _ = try recorder.store.saveBookingMove(recorder.store.previewBookingMove(appointmentID: original.id, to: nextTime))
            let next = try await fixture.upload(recorder)
            let saved = try PracticeBookingSyncWire.booking(#require(next.first))
            #expect(next.count == 1 && saved.observedOutcomeHeads == [choiceID] && saved.observesSharedAttendanceClear)
            try await fixture.fetch([saved.id], on: observer)
            #expect(try observer.store.appointments().first?.time == movedTime)
            #expect(throws: PracticeBackupError.attendanceChangesHeld) { try observer.store.prepareBackupExport() }
            try await fixture.fetch([choiceID], on: observer)
            #expect(try observer.store.appointments().first?.time == nextTime)
            _ = try observer.store.prepareBackupExport()
            try await fixture.fetch([saved.id], on: mover)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: pending, expectedRemainingSessions: balance)
        if keeping {
            try restored.second.store.saveSessionNote("Fake note after reviewing the self-paying drop-in", for: original.id, expectedRevisionID: nil)
            let delivery = try await restored.upload(restored.second)
            #expect(delivery.count == 1)
            try await restored.fetch(delivery.map(\.operation.id), on: restored.first)
        } else {
            let laterTime = try AppointmentTime(civilDate: movedTime.civilDate, minuteOfDay: 780, zone: .gmt, duration: package.duration)
            let later = try restored.second.store.previewBookingMove(appointmentID: original.id, to: laterTime)
            _ = try restored.second.store.saveBookingMove(later)
            let delivery = try await restored.upload(restored.second)
            let saved = try PracticeBookingSyncWire.booking(#require(delivery.first))
            #expect(delivery.count == 1 && saved.observedOutcomeHeads == [choiceID] && saved.predecessors == [move.id])
            #expect(saved.observesSharedAttendanceClear)
            try await restored.fetch([saved.id], on: restored.first)
            #expect(try restored.first.store.appointments().first?.time == laterTime)
            #expect(try restored.first.store.groupAttendanceMoveReview(appointmentID: original.id) == nil)
        }
        try await restored.checkCaughtUp()
    }

    @Test(arguments: Overage.allCases, [false, true])
    private func groupMoveKeepsTheExactOverageAndItsPayment(overage: Overage, keeping: Bool) async throws {
        let (fixture, original, _, package, funding, _) = try await readyGroupVisit(maximumPeople: 3)
        let moving = keeping ? fixture.first : fixture.second
        let recording = keeping ? fixture.second : fixture.first
        let newTime = try AppointmentTime(civilDate: original.time.civilDate, minuteOfDay: 660, zone: .gmt, duration: 60)
        _ = try moving.store.saveBookingMove(moving.store.previewBookingMove(appointmentID: original.id, to: newTime))
        let moves = try await fixture.upload(moving)
        let move = try #require(moves.first)
        #expect(moves.count == 1)
        let session = try recording.store.groupAttendanceSession(for: original)
        let members = Set(session.roster.members.map(\.id))
        let preview = try recording.store.previewGroupAttendance(members, guestCount: 1, useSmallerPackage: true, in: session)
        #expect(preview.operation.decision?.purchaseID == funding && preview.operation.decision?.overage == .open(coveredPeople: 2))
        let paid = UUID()
        _ = try recording.store.saveGroupAttendance(preview, in: session, id: paid)
        #expect(try await fixture.upload(recording).map(\.operation.id) == [paid])
        let movePayment: VisitPaymentLine = try #require(try recording.store.reviewVisitPayment(for: original).first(where: \.isHost))
        let full = GroupPackage(duration: original.time.duration, people: 3)
        let sourceID: UUID
        var upgrade: VisitSessionUpgrade?
        var fullReceipt: LedgerEntry?
        var expectedFunding = funding
        var adjustmentIDs: [UUID] = []
        switch overage {
        case .paymentDue:
            sourceID = paid
        case .upgrade:
            let bill = try #require(movePayment.dropInPayment)
            upgrade = try #require(bill.upgrade)
            sourceID = UUID()
            try recording.store.saveDropInPayment(.upgrade, from: bill, id: sourceID)
        case .waived:
            let waiver = try #require(movePayment.waiver)
            try recording.store.saveGroupOverages(waiver)
            let entries = try await fixture.upload(recording)
            sourceID = try #require(entries.first).operation.id
            #expect(entries.map(\.operation.id) == [sourceID])
            adjustmentIDs = [sourceID]
        case .complimentary:
            let bill = try #require(movePayment.dropInPayment)
            sourceID = UUID()
            try recording.store.saveDropInPayment(.noCharge(clients: [], guests: 1), from: bill, id: sourceID)
        case .applied, .boughtAndApplied:
            let bill = try #require(movePayment.dropInPayment)
            let account = PackagePurchaseAccount.groupBuyer(groupID: session.roster.id, clientID: fixture.clientID)
            let offer = try overage == .applied ? recording.store.packagePurchaseOffer(for: account) : bill.offer
            let quote = try #require(offer.quote(full, sessions: 2, date: "2026-12-02", planID: bill.pricingPlanID))
            if overage == .boughtAndApplied {
                sourceID = UUID()
                try recording.store.saveDropInPayment(.purchase(quote), from: bill, id: sourceID)
                let acquired = ScheduleIdentity.version5(namespace: sourceID, name: "visit-payment-purchase")
                let entries = try await fixture.upload(recording)
                #expect(Set(entries.map(\.operation.id)) == [sourceID, acquired])
                let application = try #require(entries.first { $0.operation.id == sourceID })
                let receipt = try #require(entries.first { $0.operation.id == acquired })
                let purchase = try PracticeLedgerSyncWire.decode(receipt).entry
                #expect(purchase.matchesPaymentApplication(try PracticeLedgerSyncWire.decode(application).entry))
                fullReceipt = purchase
                adjustmentIDs = [sourceID, acquired]
            } else {
                let acquired = UUID()
                #expect(try recording.store.recordPackagePurchase(quote, for: account, id: acquired) == .recorded)
                let purchaseEntries = try await fixture.upload(recording)
                #expect(purchaseEntries.map(\.operation.id) == [acquired])
                fullReceipt = try PracticeLedgerSyncWire.decode(try #require(purchaseEntries.first)).entry
                let latest = try #require(try recording.store.reviewVisitPayment(for: original).first(where: \.isHost))
                guard case .overage(let application)? = latest.settlement else { throw AttendanceError.invalidEntry }
                try recording.store.saveGroupOverages(application)
                let applied = try await fixture.upload(recording)
                sourceID = try #require(applied.first).operation.id
                #expect(applied.map(\.operation.id) == [sourceID])
                adjustmentIDs = [sourceID, acquired]
            }
            #expect(fullReceipt?.fact == .groupPurchase(quote) && fullReceipt?.clientID == fixture.clientID)
            expectedFunding = fullReceipt?.id
        }
        if sourceID != paid, adjustmentIDs.isEmpty {
            #expect(try await fixture.upload(recording).map(\.operation.id) == [sourceID])
            adjustmentIDs = [sourceID]
        }
        try await fixture.fetch([move.operation.id], on: recording)
        try await fixture.fetch(adjustmentIDs + [paid], on: moving)
        let review = try #require(try moving.store.groupAttendanceMoveReview(appointmentID: original.id))
        #expect(try recording.store.groupAttendanceMoveReview(appointmentID: original.id) == review)
        #expect(review.recordedDecision.purchaseID == expectedFunding && review.recordedDecision.upgrade == upgrade && review.priorID == sourceID)
        #expect(review.recordedDecision.noChargeGuestCount == (overage == .complimentary ? 1 : 0))
        #expect(review.recordedDecision.overage == (overage == .waived ? .waived(coveredPeople: 2) :
            overage == .paymentDue ? .open(coveredPeople: 2) : nil))
        let purchasedSessions = fullReceipt == nil ? 0 : 2
        let open = try fixture.restoreLocal(from: moving.store, expectedRemainingSessions: Decimal(3 + purchasedSessions))
        #expect(try open.groupAttendanceMoveReview(appointmentID: original.id) == review)

        let choiceID = UUID()
        try moving.store.settleGroupAttendanceAfterMove(review, keepingAttendance: keeping, id: choiceID)
        let changes = try await fixture.pending(moving)
        let pending = try #require(changes.first)
        #expect(changes.count == 1)
        guard case .groupAttendance(let choice) = try PracticeLedgerSyncWire.decode(pending).entry.fact else {
            throw AttendanceError.invalidEntry
        }
        #expect(pending.operation.id == choiceID && choice.predecessors == [sourceID])
        #expect(choice.decision == (keeping ? review.recordedDecision : nil))
        let balance = Decimal((keeping ? 3 : 4) + purchasedSessions)
        let restoredPending = try fixture.restoreLocal(from: moving.store, expectedRemainingSessions: balance)
        #expect(try await fixture.upload(moving) == changes)
        try await fixture.fetch([choiceID, choiceID], on: recording)
        let restored = try await fixture.restore(from: restoredPending, expectedRemainingSessions: balance)
        for store in [moving.store, recording.store, restored.first.store, restored.second.store] {
            #expect(try store.groupAttendanceMoveReview(appointmentID: original.id) == nil)
            #expect(try store.groupAttendanceReviews()[original.id]?.decision == choice.decision)
            let credit = try store.soloPackages(clientID: fixture.clientID).balances
            #expect(credit[package] == (keeping && fullReceipt == nil ? 1 : 2))
            if let fullReceipt {
                #expect(credit[full] == (keeping ? 1 : 2))
                #expect(try store.ledgerHistory().filter { $0.id == fullReceipt.id } == [fullReceipt])
                guard case .groupPurchase(let quote) = fullReceipt.fact else { throw AttendanceError.invalidEntry }
                #expect(try store.dailyValue(on: quote.date).paymentsCollected == quote.charge)
            }
            if let upgrade {
                let history = try store.sessionLog(for: fixture.clientID, includingCharges: true)
                let cash = history.filter { if case .sessionUpgrade = $0.activity { true } else { false } }
                #expect(cash.map(\.id) == [.transaction(sourceID)])
                #expect(try store.dailyValue(on: upgrade.quote.date).paymentsCollected == upgrade.quote.charge)
            }
        }
        try await fixture.checkCaughtUp()
        let note = "Fake note after restoring the reviewed group payment"
        try restored.second.store.saveSessionNote(note, for: original.id, expectedRevisionID: nil)
        let edit = try await restored.upload(restored.second)
        #expect(edit.count == 1)
        try await restored.fetch(edit.map(\.operation.id), on: restored.first)
        let moved = try #require(try restored.first.store.appointments().first)
        #expect(moved.id == original.id && moved.time == newTime)
        #expect(try restored.first.store.calendarSessionNotes(for: [moved], proposals: []).current[original.id]?.text == note)
        try await restored.checkCaughtUp()
    }

    @Test(arguments: [false, true], Choice.allCases)
    private func aGroupMoveReviewsTheOriginalPayer(moveFromFirst: Bool, choice: Choice) async throws {
        try await checkGroupMoveReview(moveFromFirst: moveFromFirst, choice: choice, fundingShape: .groupOnly)
    }

    @Test(arguments: [false, true], Choice.allCases)
    private func aGroupMoveReviewsThePayerAndSelfPayingAttendee(moveFromFirst: Bool, choice: Choice) async throws {
        try await checkGroupMoveReview(moveFromFirst: moveFromFirst, choice: choice, fundingShape: .groupAndSelfPayer)
    }

    @Test(arguments: [false, true], Choice.allCases)
    private func movingToADifferentDurationKeepsTheOriginalGroupPackage(moveFromFirst: Bool, choice: Choice) async throws {
        try await checkGroupMoveReview(moveFromFirst: moveFromFirst, choice: choice, fundingShape: .groupOnly, movedDuration: 90)
    }

    @Test(arguments: [false, true], Choice.allCases)
    private func aGroupMoveReviewsUnpaidAttendance(moveFromFirst: Bool, choice: Choice) async throws {
        try await checkGroupMoveReview(moveFromFirst: moveFromFirst, choice: choice, fundingShape: .unpaid)
    }

    private func checkGroupMoveReview(moveFromFirst: Bool, choice: Choice, fundingShape: Funding,
                                      movedDuration: Int = 60) async throws {
        let (fixture, visit, booking, package, funding, personalFunding) =
            try await readyGroupVisit(withSelfPayer: fundingShape == .groupAndSelfPayer,
                                      withGroupFunding: fundingShape != .unpaid, movedDuration: movedDuration)
        let groupUnits: Decimal = funding == nil ? 0 : 1
        let spentBalance = funding == nil ? nil : 1
        let restoredBalance = funding == nil ? nil : 2
        let first = fixture.first
        let second = fixture.second
        let moving = moveFromFirst ? first : second
        let recording = moveFromFirst ? second : first
        let originalTime = visit.time
        let late = try await fixture.anotherPeer()

        let newTime = try AppointmentTime(civilDate: originalTime.civilDate, minuteOfDay: 660, zone: .gmt, duration: movedDuration)
        let move = try moving.store.previewBookingMove(appointmentID: visit.id, to: newTime)
        _ = try moving.store.saveBookingMove(move)
        let session = try recording.store.groupAttendanceSession(for: visit)
        let selfPayers = Set(fixture.thirdClientID.map { [$0] } ?? [])
        let attendance = try recording.store.previewGroupAttendance(Set(session.roster.members.map(\.id)).union(selfPayers),
                                                                    additionalOwnSessions: selfPayers, in: session)
        let paid = UUID()
        let originalDecision = try #require(attendance.operation.decision)
        #expect(originalDecision.purchaseID == funding && originalDecision.needsPayment == (funding == nil))
        if let guest = fixture.thirdClientID, let personalFunding {
            #expect(attendance.operation.decision?.attendeePayments == [guest: .prepaid(personalFunding)])
        }
        guard case .recorded = try recording.store.saveGroupAttendance(attendance, in: session, id: paid) else {
            Issue.record("Expected paid group attendance to save")
            return
        }
        let uploads = try await fixture.upload(moving)
        let outcome = try await fixture.upload(recording)
        let moved = try PracticeBookingSyncWire.booking(#require(uploads.first))
        let debit = try PracticeLedgerSyncWire.decode(#require(outcome.first)).entry
        #expect(uploads.count == 1 && moved.predecessors == [booking.id] && moved.time == newTime)
        #expect(outcome.map(\.operation.id) == [paid] && debit.fact == .groupAttendance(attendance.operation))
        try await fixture.fetch([moved.id], on: recording)
        try await fixture.fetch([paid], on: moving)
        for peer in [first, second] {
            #expect(try peer.store.appointments().first?.time == newTime)
            #expect(try peer.store.ledgerHistory().filter { $0.id == paid } == [debit])
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances[package] == spentBalance)
        }
        var review = try #require(try moving.store.groupAttendanceMoveReview(appointmentID: visit.id))
        #expect(try recording.store.groupAttendanceMoveReview(appointmentID: visit.id) == review)
        #expect(review.bookingHeads == [moved.id] && review.priorID == paid)
        #expect(review.recordedTime == originalTime && review.bookingTime == newTime && review.recordedDecision.purchaseID == funding)
        let additionalRemaining: Decimal = personalFunding == nil ? 0 : 1
        let open = try fixture.restoreLocal(from: moving.store, expectedRemainingSessions: 2 + groupUnits + additionalRemaining)
        #expect(try open.groupAttendanceMoveReview(appointmentID: visit.id) == review)

        var opposingIDs: [UUID] = []
        if choice.opposing {
            let movingID = UUID(), recordingID = UUID()
            try moving.store.settleGroupAttendanceAfterMove(review, keepingAttendance: !choice.keeping, id: movingID)
            try recording.store.settleGroupAttendanceAfterMove(review, keepingAttendance: choice.keeping, id: recordingID)
            #expect(try await fixture.upload(moving).map(\.operation.id) == [movingID])
            #expect(try await fixture.upload(recording).map(\.operation.id) == [recordingID])
            try await fixture.fetch([recordingID], on: moving)
            try await fixture.fetch([movingID], on: recording)
            opposingIDs = [movingID, recordingID]
            review = try #require(try moving.store.groupAttendanceMoveReview(appointmentID: visit.id))
            #expect(review.attendanceHeads == Set(opposingIDs) && review.priorID == paid)
            #expect(try recording.store.groupAttendanceMoveReview(appointmentID: visit.id) == review)
            #expect(try moving.store.soloPackages(clientID: fixture.clientID).balances[package] == spentBalance)
            let openAgain = try fixture.restoreLocal(from: moving.store,
                                                     expectedRemainingSessions: 2 + groupUnits + additionalRemaining)
            #expect(try openAgain.groupAttendanceMoveReview(appointmentID: visit.id) == review)
        }

        let keepingAttendance = choice.keeping
        let choiceID = UUID()
        try moving.store.settleGroupAttendanceAfterMove(review, keepingAttendance: keepingAttendance, id: choiceID)
        try moving.store.settleGroupAttendanceAfterMove(review, keepingAttendance: keepingAttendance, id: choiceID)
        let pending = try await fixture.pending(moving)
        let entry = try #require(pending.first)
        let decoded = try PracticeLedgerSyncWire.decode(entry).entry
        #expect(pending.map(\.operation.id) == [choiceID] && entry.operation.recordType == PracticeLedgerSyncWire.ordinaryRecordType)
        guard case .groupAttendance(let chosen) = decoded.fact else {
            Issue.record("Expected the exact group outcome choice")
            return
        }
        #expect(chosen.reviewedMove?.bookingHeads == [moved.id] && chosen.reviewedMove?.bookingTime == newTime &&
                chosen.reviewedMove?.attendanceSourceID == paid)
        #expect(chosen.predecessors == review.attendanceHeads && chosen.bookingHeads == [booking.id] && chosen.scheduled == originalTime)
        #expect(chosen.decision == (keepingAttendance ? attendance.operation.decision : nil))
        let remaining: Decimal = 2 + (keepingAttendance ? 1 : 2) * (groupUnits + additionalRemaining)
        let pendingCopy = try fixture.restoreLocal(from: moving.store, expectedRemainingSessions: remaining)
        #expect(try pendingCopy.ledgerHistory().filter { $0.id == choiceID } == [decoded])
        #expect(try pendingCopy.groupAttendanceMoveReview(appointmentID: visit.id) == nil)
        #expect(try await fixture.upload(moving) == pending)
        try await fixture.fetch([choiceID], on: recording)
        try await fixture.fetch([choiceID], on: late)
        #expect(try !late.store.ledgerHistory().contains { $0.id == choiceID })
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try late.store.prepareBackupExport() }
        try await fixture.fetch([paid], on: late)
        #expect(try !late.store.ledgerHistory().contains { $0.id == choiceID })
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try late.store.captureInitialSyncSource() }
        try await fixture.fetch([moved.id], on: late)
        if !opposingIDs.isEmpty {
            #expect(throws: PracticeBackupError.attendanceChangesHeld) { try late.store.prepareBackupExport() }
            try await fixture.fetch(opposingIDs.reversed(), on: late)
        }
        for peer in [moving, recording, late] {
            #expect(try peer.store.appointments().first?.time == newTime)
            #expect(try peer.store.groupAttendanceMoveReview(appointmentID: visit.id) == nil)
            #expect(try peer.store.groupAttendanceReviews()[visit.id]?.decision == chosen.decision)
            #expect(try peer.store.ledgerHistory().filter { $0.id == choiceID } == [decoded])
            #expect(try peer.store.ledgerHistory().filter { $0.id == paid } == [debit])
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances[package] ==
                    (keepingAttendance ? spentBalance : restoredBalance))
            if let guest = fixture.thirdClientID, let personalFunding {
                #expect(try peer.store.soloPackages(clientID: guest).balances[DevelopmentProfileCloudFixture.package] ==
                        (keepingAttendance ? 1 : 2))
                let charges = try peer.store.sessionLog(for: guest, includingCharges: true)
                    .filter { $0.id == .payment(visit.id, isGroupPayer: false) }
                if keepingAttendance {
                    let charge = try #require(charges.first)
                    #expect(charges.count == 1)
                    guard case .sessionCharge(_, _, .prepaid(let charged), needsReview: false) = charge.activity else {
                        Issue.record("Expected the independently funded attendee debit")
                        return
                    }
                    #expect(charged == personalFunding)
                } else {
                    #expect(charges.isEmpty)
                }
            }
        }
        try await fixture.checkCaughtUp()
        #expect(try await fixture.pendingInventory(late).isEmpty)
        _ = try late.store.prepareBackupExport()

        let recovered = try await fixture.restore(from: pendingCopy, expectedRemainingSessions: remaining)
        let later = try #require(try recovered.second.store.appointments().first)
        #expect(later.time == newTime)
        let followUp = "Fake follow-up after reviewing the moved group visit"
        try recovered.second.store.saveSessionNote(followUp, for: visit.id, expectedRevisionID: nil)
        let saved = try await recovered.upload(recovered.second)
        #expect(saved.count == 1)
        try await recovered.fetch(saved.map(\.operation.id), on: recovered.first)
        #expect(try recovered.first.store.calendarSessionNotes(for: [later], proposals: []).current[visit.id]?.text == followUp)
        #expect(try recovered.first.store.soloPackages(clientID: fixture.clientID).balances[package] ==
                (keepingAttendance ? spentBalance : restoredBalance))
        if let guest = fixture.thirdClientID {
            #expect(try recovered.first.store.soloPackages(clientID: guest).balances[DevelopmentProfileCloudFixture.package] ==
                    (keepingAttendance ? 1 : 2))
        }
        if keepingAttendance && movedDuration != originalTime.duration {
            let payment = try #require(try recovered.second.store.reviewVisitPayment(for: later).first(where: \.isHost))
            #expect(payment.used == package)
            let preserved = try recovered.second.store.groupAttendanceSession(for: later)
            let correction = try recovered.second.store.previewGroupAttendance([fixture.clientID], guestCount: 1, in: preserved)
            #expect(correction.operation.scheduled == originalTime && correction.operation.bookingHeads == [booking.id])
            #expect(correction.operation.predecessors == [choiceID] && correction.operation.decision?.purchaseID == funding)
            let editID = UUID()
            _ = try recovered.second.store.saveGroupAttendance(correction, in: preserved, id: editID)
            let local = try recovered.restoreLocal(from: recovered.second.store, expectedRemainingSessions: remaining)
            #expect(try local.groupAttendanceReviews()[visit.id]?.headIDs == [editID])
            #expect(try local.groupAttendanceMoveReview(appointmentID: visit.id) == nil)
            let changes = try await recovered.upload(recovered.second)
            #expect(changes.map(\.operation.id) == [editID])
            #expect(try PracticeLedgerSyncWire.decode(#require(changes.first)).entry.fact == .groupAttendance(correction.operation))
            try await recovered.fetch([editID], on: recovered.first)
            #expect(try recovered.first.store.groupAttendanceReviews()[visit.id]?.settled == correction.operation)
            #expect(try recovered.first.store.groupAttendanceMoveReview(appointmentID: visit.id) == nil)
            #expect(try recovered.first.store.soloPackages(clientID: fixture.clientID).balances[package] == 1)
        }
        try await recovered.checkCaughtUp()
    }

    @Test(arguments: [false, true])
    func aGroupMoveAfterClearNeedsReviewOnlyWhenItMissedTheClear(sawClear: Bool) async throws {
        let (fixture, original, _, package, funding, _) = try await readyGroupVisit()
        let moving = fixture.first
        let recording = fixture.second
        let middle = try AppointmentTime(civilDate: original.time.civilDate, minuteOfDay: 660, zone: .gmt, duration: 60)
        let finalTime = try AppointmentTime(civilDate: original.time.civilDate, minuteOfDay: 780, zone: .gmt, duration: 60)
        _ = try moving.store.saveBookingMove(moving.store.previewBookingMove(appointmentID: original.id, to: middle))
        let middleEdit = try await fixture.upload(moving)
        let middleMove = try PracticeBookingSyncWire.booking(#require(middleEdit.first))
        #expect(middleEdit.count == 1)

        let session = try recording.store.groupAttendanceSession(for: original)
        let members = Set(session.roster.members.map(\.id))
        let attendance = try recording.store.previewGroupAttendance(members, in: session)
        let paidID = UUID()
        _ = try recording.store.saveGroupAttendance(attendance, in: session, id: paidID)
        #expect(try await fixture.upload(recording).map(\.operation.id) == [paidID])
        try await fixture.fetch([middleMove.id], on: recording)
        let firstReview = try #require(try recording.store.groupAttendanceMoveReview(appointmentID: original.id))
        let clearedID = UUID()
        try recording.store.settleGroupAttendanceAfterMove(firstReview, keepingAttendance: false, id: clearedID)
        #expect(try await fixture.upload(recording).map(\.operation.id) == [clearedID])
        if sawClear {
            try await fixture.fetch([clearedID, paidID], on: moving)
        }

        _ = try moving.store.saveBookingMove(moving.store.previewBookingMove(appointmentID: original.id, to: finalTime))
        let finalEdit = try await fixture.pending(moving)
        let finalMove = try PracticeBookingSyncWire.booking(#require(finalEdit.first))
        #expect(finalEdit.count == 1 && finalMove.predecessors == [middleMove.id])
        #expect(finalMove.observedOutcomeHeads == (sawClear ? [clearedID] : nil))
        let pendingMove = try fixture.restoreLocal(from: moving.store, expectedRemainingSessions: 4)
        #expect(try pendingMove.bookingHistory(appointmentID: original.id).contains(finalMove))
        #expect(try await fixture.upload(moving) == finalEdit)
        try await fixture.fetch([finalMove.id], on: recording)
        if !sawClear { try await fixture.fetch([clearedID, paidID], on: moving) }
        let latest = try #require(try moving.store.appointments().first)
        #expect(latest.id == original.id && latest.time == finalTime)
        let outstanding = try moving.store.groupAttendanceMoveReview(appointmentID: original.id)
        #expect(try recording.store.groupAttendanceMoveReview(appointmentID: original.id) == outstanding)
        if !sawClear {
            let reopened = try #require(outstanding)
            #expect(reopened.attendanceAlreadyCleared && reopened.attendanceHeads == [clearedID])
            #expect(reopened.priorID == paidID && reopened.bookingHeads == [finalMove.id])
            #expect(throws: AttendanceError.outcomeNeedsReview) { try moving.store.groupAttendanceSession(for: latest) }
            let copy = try fixture.restoreLocal(from: moving.store, expectedRemainingSessions: 4)
            #expect(try copy.groupAttendanceMoveReview(appointmentID: original.id) == reopened)
            let reviewedID = UUID()
            try moving.store.settleGroupAttendanceAfterMove(reopened, keepingAttendance: false, id: reviewedID)
            let pending = try await fixture.pending(moving)
            let reviewed = try PracticeLedgerSyncWire.decode(#require(pending.first)).entry
            guard case .groupAttendance(let decision) = reviewed.fact else {
                Issue.record("Expected the exact choice to keep attendance cleared")
                return
            }
            #expect(pending.map(\.operation.id) == [reviewedID] && decision.predecessors == [clearedID])
            #expect(decision.reviewedMove?.bookingHeads == [finalMove.id] && decision.decision == nil)
            let copyWithChoice = try fixture.restoreLocal(from: moving.store, expectedRemainingSessions: 4)
            #expect(try copyWithChoice.ledgerHistory().contains(reviewed))
            #expect(try await fixture.upload(moving) == pending)
            try await fixture.fetch([reviewedID], on: recording)
        } else {
            #expect(outstanding == nil)
        }
        for peer in [moving, recording] {
            #expect(try peer.store.groupAttendanceMoveReview(appointmentID: original.id) == nil)
            #expect(try peer.store.soloPackages(clientID: fixture.clientID).balances[package] == 2)
        }
        try await fixture.checkCaughtUp()

        let restored = try await fixture.restore(from: recording.store, expectedRemainingSessions: 4)
        let ready = try restored.second.store.groupAttendanceSession(for: latest)
        let corrected = try restored.second.store.previewGroupAttendance(members, in: ready)
        #expect(corrected.operation.decision?.purchaseID == funding)
        let nextID = UUID()
        _ = try restored.second.store.saveGroupAttendance(corrected, in: ready, id: nextID)
        #expect(try await restored.upload(restored.second).map(\.operation.id) == [nextID])
        try await restored.fetch([nextID], on: restored.first)
        #expect(try restored.first.store.groupAttendanceReviews()[original.id]?.headIDs == [nextID])
        #expect(try restored.first.store.soloPackages(clientID: fixture.clientID).balances[package] == 1)
        try await restored.checkCaughtUp()
    }

    private func readyGroupVisit(withSelfPayer: Bool = false, withGroupFunding: Bool = true, movedDuration: Int = 60,
                                 maximumPeople: Int = 2) async throws
        -> (DevelopmentProfileCloudFixture, Appointment, BookingOperation, GroupPackage, UUID?, UUID?) {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: withSelfPayer, maximumPeople: maximumPeople)
        let first = fixture.first
        if movedDuration != 60 {
            let plan = SessionPricing.Plan(id: fixture.originalPlan.id, name: fixture.originalPlan.name,
                prices: fixture.originalPlan.prices + [.init(duration: movedDuration, people: 2, cents: 9_000)])
            let current = try first.store.sessionPricing()
            _ = try first.store.editSessionPricing(.init(durations: [60, movedDuration].sorted(), maximumPeople: maximumPeople, plans: [plan]),
                                                  expectedRevisionID: current.revisionID)
        }
        let members = [fixture.clientID, fixture.recipientID]
        let group = try first.store.createClientGroup(memberIDs: members, defaults: .init(duration: 60, name: "Example partners"))
        let groupChanges = try await fixture.upload(first)
        try await fixture.fetch(groupChanges.map(\.operation.id), on: fixture.second)
        let account = PackagePurchaseAccount.groupBuyer(groupID: group.id, clientID: fixture.clientID)
        let package = GroupPackage(duration: 60, people: 2)
        let funding: UUID?
        if withGroupFunding {
            let quote = try #require(try first.store.packagePurchaseOffer(for: account)
                .quote(package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
            let id = UUID()
            #expect(try first.store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
            funding = id
        } else {
            funding = nil
        }
        let personalFunding = try fixture.thirdClientID.map { clientID in
            let account = PackagePurchaseAccount.personal(clientID)
            let quote = try #require(try first.store.packagePurchaseOffer(for: account)
                .quote(DevelopmentProfileCloudFixture.package, sessions: 2, date: "2026-12-01", planID: fixture.originalPlan.id))
            let id = UUID()
            #expect(try first.store.recordPackagePurchase(quote, for: account, id: id) == .recorded)
            return id
        }
        let original = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60)
        let visit = try first.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: original)
        let setup = try await fixture.upload(first)
        let booking = try PracticeBookingSyncWire.booking(#require(setup.first { PracticeBookingSyncWire.recordTypes.contains($0.operation.recordType) }))
        try await fixture.fetch(setup.map(\.operation.id), on: fixture.second)
        return (fixture, visit, booking, package, funding, personalFunding)
    }
}
