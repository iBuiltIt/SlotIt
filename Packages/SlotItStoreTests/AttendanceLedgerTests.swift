import Foundation
import GRDB
import SlotItDomain
import SlotItStore
import Testing

@Test func sessionPricingPreservesBlankAndZeroPricesAndUsesConsecutiveDiscountBands() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    #expect(try store.sessionPricing().settings == SessionPricing())

    let regular = SessionPricing.Plan(name: "Regular", prices: [
        .init(duration: 60, people: 1, cents: 7_500),
        .init(duration: 60, people: 2, cents: 0),
        .init(duration: 90, people: 4, cents: 18_500),
    ])
    let discounts: [SessionPricing.DiscountBand] = [
        .init(maximumSessions: 9, basisPoints: 0),
        .init(maximumSessions: 19, basisPoints: 1_000),
        .init(maximumSessions: 29, basisPoints: 1_200),
        .init(maximumSessions: nil, basisPoints: 1_500),
    ]
    let pricing = SessionPricing(durations: [60, 90], maximumPeople: 4, plans: [regular], discounts: discounts)
    let id = try store.saveSessionPricing(pricing, expectedRevisionID: nil)
    let reopened = try practice.open().sessionPricing()
    #expect(reopened.settings == pricing)
    #expect(reopened.revisionID == id)
    let plan = try #require(reopened.settings.plans.first)
    #expect(plan.price(duration: 60, people: 1) == 7_500)
    #expect(plan.price(duration: 60, people: 2) == 0)
    #expect(plan.price(duration: 90, people: 2) == nil)
    #expect(plan.price(duration: 90, people: 4) == 18_500)
    let quantities = [0, 9, 10, 19, 20, 29, 30, 1_000]
    #expect(quantities.map(reopened.settings.discountBasisPoints) == [0, 0, 1_000, 1_000, 1_200, 1_200, 1_500, 1_500])

    let overlapping = SessionPricing(discounts: [discounts[0], .init(maximumSessions: 9, basisPoints: 1_000), discounts[3]])
    #expect(throws: SessionPricingError.invalidDiscountBands) {
        try store.saveSessionPricing(overlapping, expectedRevisionID: id)
    }
    #expect(try practice.ledgerCounts() == [1, 1])
}

@Test func sessionPricingLimitsNewEditsButCanReplayAndUndoLargerHistoricalGroups() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 101, cents: 12000)])
    let old = SessionPricing(durations: [60], maximumPeople: 101, plans: [plan], defaultPlanID: plan.id)
    #expect(throws: SessionPricingError.invalidCapacity) {
        try store.saveSessionPricing(old, expectedRevisionID: nil)
    }
    #expect(try practice.ledgerCounts() == [0, 0])
    let revision = LedgerEntry(clientID: nil, recordedAt: .now, fact: .billing(.init(change: .sessionPricing(old))))
    try store.replayLedgerEntries([revision])
    #expect(try practice.open().sessionPricing().settings == old)
    let reduced = SessionPricing(durations: [60], maximumPeople: 100,
                                 plans: [.init(id: plan.id, name: plan.name)], defaultPlanID: plan.id)
    let edit = try store.editSessionPricing(reduced, expectedRevisionID: revision.id)
    #expect(try practice.open().sessionPricing().settings == reduced)
    _ = try store.restoreSessionPricing(edit.before, ifCurrent: edit.after, originalEdit: edit)
    #expect(try practice.open().sessionPricing().settings == old)
}

@Test func sessionPricingAndOutboxSaveTogetherAndAStaleEditorCannotOverwrite() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let peer = try practice.open()
    let initial = try store.sessionPricing()
    let pricing = SessionPricing(durations: [60], maximumPeople: 4)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_pricing_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.saveSessionPricing(pricing, expectedRevisionID: initial.revisionID)
    }
    #expect(try practice.ledgerCounts() == [0, 0])
    #expect(try peer.sessionPricing().settings == initial.settings)

    try db.write { try $0.execute(sql: "DROP TRIGGER fail_pricing_outbox") }
    let saved = try store.saveSessionPricing(pricing, expectedRevisionID: initial.revisionID)
    #expect(try store.saveSessionPricing(pricing, expectedRevisionID: initial.revisionID) == saved)
    #expect(throws: SessionPricingError.settingsChanged) {
        try peer.saveSessionPricing(SessionPricing(durations: [90]), expectedRevisionID: initial.revisionID)
    }
    #expect(try peer.sessionPricing().settings == pricing)
    #expect(try practice.ledgerCounts() == [1, 1])

    let replica = LedgerPractice()
    let receiving = try replica.open()
    try receiving.replayLedgerEntries(store.ledgerHistory())
    #expect(try receiving.sessionPricing().settings == pricing)
    #expect(try replica.ledgerCounts() == [1, 0])
}

@Test func calendarDeletionChecksBookingAndAttendanceAndCommitsWithOutbox() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let peer = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    let scheduled = try #require(try store.bookingStates().first)
    try peer.confirm(appointmentID: visit.id)
    let reason = "Removed from calendar"
    #expect(throws: BookingError.appointmentChanged) {
        try store.cancelUnrecordedBooking(visit, expectedRevisionIDs: scheduled.headIDs, reason: reason)
    }
    let confirmed = try #require(try store.bookingStates().first)
    let revisions = confirmed.headIDs.union(confirmed.confirmationIDs)
    try peer.recordAttendance(AttendanceInput(.attended), appointmentID: visit.id)
    #expect(throws: BookingError.visitHasRecordedOutcome) {
        try store.cancelUnrecordedBooking(visit, expectedRevisionIDs: revisions, reason: reason)
    }
    #expect(try store.appointments() == [visit])
    #expect(try store.sessionBalance(for: client.id).usedQuarterUnits == 4)

    let review = try store.attendanceReview(appointmentID: visit.id)
    try store.correctAttendance(appointmentID: visit.id, expectedHeads: review.headIDs,
                                replacement: nil, note: "Cleared attendance")
    let ledger = try store.ledgerHistory()
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_delete_outbox BEFORE INSERT ON appointment_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.cancelUnrecordedBooking(visit, expectedRevisionIDs: revisions, reason: reason)
    }
    #expect(try practice.open().appointments() == [visit])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_delete_outbox") }
    try store.cancelUnrecordedBooking(visit, expectedRevisionIDs: revisions, reason: reason)
    #expect(throws: BookingError.appointmentChanged) {
        try store.cancelUnrecordedBooking(visit, expectedRevisionIDs: revisions, reason: reason)
    }
    let reopened = try practice.open()
    #expect(try reopened.appointments().isEmpty)
    #expect(try reopened.bookingHistory(appointmentID: visit.id).filter { $0.kind == .cancel }.count == 1)
    #expect(try reopened.ledgerHistory() == ledger)
    #expect(try reopened.sessionBalance(for: client.id).usedQuarterUnits == 0)
    #expect(try reopened.book(clientID: client.id, at: visit.time).id != visit.id)
}

@Test func clientBalancesReflectPurchasesAttendanceAndCorrectionsAfterReopening() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let other = try store.addClient(name: "Robin Example")
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    let empty = SessionBalance(purchased: 0, refunded: 0, usedQuarterUnits: 0)
    #expect(try store.sessionBalances() == [client.id: empty, other.id: empty])

    let purchase = SessionPurchase(date: practice.date, sessions: 10, amount: 75_050)
    let requestID = UUID()
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_ledger_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.recordPurchase(purchase, clientID: client.id, id: requestID)
    }
    #expect(try practice.ledgerCounts() == [0, 0])
    #expect(try practice.open().sessionBalances()[client.id] == empty)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_ledger_outbox") }

    try store.recordPurchase(purchase, clientID: client.id, id: requestID)
    try store.recordPurchase(purchase, clientID: client.id, id: requestID)
    #expect(try store.sessionBalances()[client.id]?.remainingQuarterUnits == 40)
    #expect(try store.ledgerHistory(for: client.id).map(\.fact) == [.purchase(purchase)])
    #expect(try practice.ledgerCounts() == [1, 1])

    try store.recordAttendance(AttendanceInput(.attended), appointmentID: visit.id)
    #expect(try store.sessionBalances()[client.id]?.remainingQuarterUnits == 36)
    let review = try store.attendanceReview(appointmentID: visit.id)
    try store.correctAttendance(appointmentID: visit.id, expectedHeads: review.headIDs,
                                replacement: AttendanceInput(.noShow), note: "Changed to No Show")
    let reopened = try practice.open()
    #expect(try reopened.sessionBalances() == [
        client.id: SessionBalance(purchased: 10, refunded: 0, usedQuarterUnits: 0), other.id: empty,
    ])
    #expect(try practice.ledgerCounts() == [3, 3])
    let refundID = try reopened.refundPurchase(requestID, on: "2026-11-26", sessions: 1, amount: 7_500)
    let log = try practice.open().sessionLog(for: client.id)
    #expect(log.map(\.id) == [.transaction(refundID), .transaction(requestID), .visit(visit.id)])
    #expect(log.map(\.date) == ["2026-11-26", practice.date, practice.date])
    let outcome = try #require(reopened.attendanceReview(appointmentID: visit.id).decision)
    #expect(log.last?.activity == .visit(outcome))
    #expect(outcome.kind == .noShow)
    #expect(try reopened.sessionLog(for: other.id).isEmpty)
}

@Test func dailyValueSeparatesDiscountedCashAndChangesOnlyWhenOutcomesAreRecorded() throws {
    let practice = LedgerPractice()
    let morning = try practice.open(on: "2026-11-25", minute: 480)
    let jamie = try morning.addClient(name: "Jamie Example")
    let robin = try morning.addClient(name: "Robin Example")
    #expect(try morning.practiceBilling() == PracticeBilling())
    try morning.setPracticeBilling(PracticeBilling(visitRate: 10_000))
    try morning.setClientBilling(ClientBilling(visitRate: 8_000), clientID: jamie.id)
    let early = try morning.book(clientID: jamie.id, at: practice.time(540))
    let late = try morning.book(clientID: robin.id, at: practice.time(660))
    let purchase = SessionPurchase(date: practice.date, sessions: 10, amount: 75_000, listedRate: 8_000)
    let purchaseID = try morning.recordPurchase(purchase, clientID: jamie.id)
    #expect(try morning.recordPurchase(purchase, clientID: jamie.id, id: purchaseID) == purchaseID)
    #expect(try morning.dailyValue(on: practice.date) ==
        DailyPracticeValue(projected: 18_000, recorded: 0, paymentsCollected: 75_000))
    #expect(try morning.eligibleForReconciliation(on: practice.date).isEmpty)
    #expect(throws: AttendanceError.appointmentNotEligible) {
        try morning.recordAttendance(AttendanceInput(.attended), appointmentID: early.id)
    }

    let store = try practice.open()
    #expect(try store.sessionBalance(for: jamie.id).remainingQuarterUnits == 40)
    #expect(Set(try store.eligibleForReconciliation(on: practice.date)) == [early.id, late.id])
    try store.recordAttendance(AttendanceInput(.noShow), appointmentID: early.id)
    #expect(try store.dailyValue(on: practice.date).estimated == 10_000)
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: late.id)
    #expect(try store.sessionBalance(for: robin.id).remainingQuarterUnits == -4)
    #expect(try store.sessionBalance(for: robin.id).warning == .depleted)
    try store.setPracticeBilling(PracticeBilling(visitRate: 12_000, allowsNoShowCharge: true))
    #expect(try practice.open().dailyValue(on: practice.date) ==
        DailyPracticeValue(projected: 0, recorded: 10_000, paymentsCollected: 75_000))
    #expect(try store.sessionBalance(for: jamie.id).usedQuarterUnits == 0)
}

@Test func directAttendanceRejectsAMovedBookingAndRecordsOnlyOneOutcome() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let booking = try store.book(clientID: client.id, at: practice.time(540))
    let input = AttendanceInput(.attended)
    let original = try #require(store.bookingStates().first)
    #expect(try store.attendanceReviews().isEmpty)

    let other = try practice.open()
    let move = try other.previewBookingMove(appointmentID: booking.id, to: practice.time(660))
    _ = try other.saveBookingMove(move)
    #expect(throws: BookingError.appointmentChanged) {
        try store.recordAttendance(input, appointmentID: booking.id, expectedBookingHeads: original.headIDs)
    }
    #expect(try practice.ledgerCounts() == [0, 0])

    let moved = try #require(store.bookingStates().first)
    try other.setVisitGuest(VisitGuest(attending: true, terms: GuestTerms(usage: .quarter)), appointmentID: booking.id)
    try store.recordAttendance(input, appointmentID: booking.id, expectedBookingHeads: moved.headIDs)
    try store.recordAttendance(input, appointmentID: booking.id, expectedBookingHeads: moved.headIDs)
    #expect(throws: AttendanceError.outcomeChanged) {
        try store.recordAttendance(AttendanceInput(.noShow), appointmentID: booking.id,
                                   expectedBookingHeads: moved.headIDs)
    }
    let reopened = try practice.open()
    #expect(try reopened.attendanceReviews()[booking.id]?.decision?.quarterUnits == 5)
    #expect(try reopened.sessionBalance(for: client.id).usedQuarterUnits == 5)
    #expect(try practice.ledgerCounts() == [2, 2])
}

@Test func attendanceSnapshotsGuestOverridesAndUsesActualDateInHistoryAndDailyValue() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    try store.setPracticeBilling(PracticeBilling(visitRate: 8_000, guest: GuestTerms(price: 2_000, usage: .quarter)))
    try store.setClientBilling(ClientBilling(visitRate: 9_000, guest: GuestTerms(usage: .half)), clientID: client.id)
    let booking = try store.book(clientID: client.id, at: practice.time(660))
    try store.setVisitGuest(VisitGuest(attending: true, terms: GuestTerms(price: 1_500)), appointmentID: booking.id)
    let next = "2026-11-26"
    let actual = try practice.time(675, on: next, duration: 75)
    let requestID = UUID()
    let input = AttendanceInput(.attended, actual: actual)
    #expect(try store.dailyValue(on: practice.date).projected == 10_500)
    try store.recordAttendance(input, appointmentID: booking.id, id: requestID)
    try store.recordAttendance(input, appointmentID: booking.id, id: requestID)
    let reopened = try practice.open()
    let history = try reopened.attendanceHistory(for: client.id, from: next, through: next)
    #expect(history.first?.scheduled == booking.time)
    #expect(history.first?.actual == actual)
    #expect(history.first?.quarterUnits == 6)
    #expect(history.first?.value == 10_500)
    #expect(try reopened.attendanceHistory(for: client.id, from: practice.date, through: practice.date).isEmpty)
    #expect(try reopened.dailyValue(on: next).recorded == 10_500)
    #expect(try reopened.dailyValue(on: practice.date).estimated == 0)
    #expect(try reopened.sessionBalance(for: client.id).remainingQuarterUnits == -6)
    let old = try reopened.attendanceReview(appointmentID: booking.id)
    let correction = try reopened.previewAttendanceCorrection(appointmentID: booking.id, expectedHeads: old.headIDs,
                                                                replacement: AttendanceInput(.noShow))
    #expect(correction.balanceChangeInQuarterUnits == 6)
    #expect(try reopened.sessionBalance(for: client.id).usedQuarterUnits == 6)
    try reopened.correctAttendance(appointmentID: booking.id, expectedHeads: old.headIDs,
                                   replacement: AttendanceInput(.noShow), note: "Corrected the attendance")
    #expect(try reopened.sessionBalance(for: client.id).usedQuarterUnits == 0)
    #expect(try reopened.dailyValue(on: next).recorded == 0)
    #expect(try reopened.ledgerHistory(for: client.id).filter {
        if case .outcome = $0.fact { return true }
        return false
    }.count == 2)
}

@Test func attendanceCorrectionsApplyThePreviewedChangeAndPreserveHistory() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    try store.confirm(appointmentID: visit.id)
    try store.setVisitGuest(VisitGuest(attending: true, terms: GuestTerms(usage: .quarter)), appointmentID: visit.id)
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: visit.id)

    func save(_ preview: AttendanceCorrectionPreview, id: UUID = UUID(),
              expectedImpact: AttendanceImpact? = nil) throws {
        try store.correctAttendance(appointmentID: visit.id, expectedHeads: preview.outcomeHeads,
                                    replacement: preview.replacement, note: "Corrected attendance",
                                    expectedBookingHeads: preview.bookingHeads,
                                    expectedImpact: expectedImpact ?? preview.impact, id: id)
    }

    let attended = try store.previewAttendanceCorrections(for: visit, replacements: [AttendanceInput(.noShow), nil])
    #expect(attended.map(\.impact.balanceChangeInQuarterUnits) == [5, 5])
    #expect(try practice.ledgerCounts() == [2, 2])
    let noShow = try #require(attended.first)
    #expect(throws: AttendanceError.outcomeChanged) {
        try save(noShow, expectedImpact: AttendanceImpact(previous: nil, proposed: noShow.impact.proposed))
    }

    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_ledger_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    let id = UUID()
    #expect(throws: DatabaseError.self) { try save(noShow, id: id) }
    #expect(try practice.ledgerCounts() == [2, 2])
    #expect(try practice.open().sessionBalance(for: client.id).usedQuarterUnits == 5)
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_ledger_outbox") }
    try save(noShow, id: id)
    try save(noShow, id: id)
    #expect(try store.sessionBalance(for: client.id).usedQuarterUnits == 0)
    let staleClear = try #require(attended.last)
    #expect(throws: AttendanceError.outcomeChanged) { try save(staleClear) }

    let missed = try store.previewAttendanceCorrections(for: visit, replacements: [AttendanceInput(.attended), nil])
    #expect(missed.map(\.impact.balanceChangeInQuarterUnits) == [-5, 0])
    let switchBack = try #require(missed.first)
    try save(switchBack)
    #expect(try store.sessionBalance(for: client.id).usedQuarterUnits == 5)
    let clear = try #require(store.previewAttendanceCorrections(for: visit, replacements: [nil]).first)
    try save(clear)

    let reopened = try practice.open()
    #expect(try reopened.sessionBalance(for: client.id).usedQuarterUnits == 0)
    #expect(try reopened.attendanceReview(appointmentID: visit.id).decision == nil)
    #expect(try reopened.bookingStates().first?.phase == .confirmed)
    let outcomes = try reopened.ledgerHistory(for: client.id).compactMap { entry -> OutcomeOperation? in
        if case .outcome(let operation) = entry.fact { return operation }
        return nil
    }
    #expect(outcomes.count == 4)
    #expect(outcomes.filter { $0.note == "Corrected attendance" && $0.predecessors.count == 1 }.count == 3)
    #expect(try practice.ledgerCounts() == [5, 5])
}

@Test func cancellationsAndOutcomesAreExplicitAndOutboxFailureRollsBackTogether() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let cash = SessionPurchase(date: practice.date, sessions: 2, amount: 10_000)
    try store.recordPurchase(cash, clientID: client.id)
    try store.setPracticeBilling(PracticeBilling(visitRate: 5_000, allowsLateCancellationCharge: true))
    let booking = try store.book(clientID: client.id, at: practice.time(540))
    let second = try store.book(clientID: client.id, at: practice.time(660))
    let third = try store.book(clientID: client.id, at: practice.time(780))
    let reported = try practice.time(510).start
    let charge = AttendanceInput(.lateCancellation, reportedCancellation: reported, chargeMissedVisit: true)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_ledger_outbox BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    #expect(throws: DatabaseError.self) {
        try store.cancelBookingRecordingOutcome(appointmentID: booking.id, reason: "Called before the visit", outcome: charge)
    }
    #expect(try store.bookingHistory(appointmentID: booking.id).count == 1)
    #expect(try store.attendanceReview(appointmentID: booking.id).decision == nil)
    #expect(try practice.ledgerCounts() == [2, 2])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_ledger_outbox") }
    let requestID = UUID()
    try store.cancelBookingRecordingOutcome(appointmentID: booking.id, reason: "Called before the visit", outcome: charge, id: requestID)
    try store.cancelBookingRecordingOutcome(appointmentID: booking.id, reason: "Called before the visit", outcome: charge, id: requestID)
    try store.cancel(appointmentID: second.id, reason: "Client cancelled")
    #expect(try store.attendanceReview(appointmentID: second.id).decision == nil)
    try store.recordAttendance(AttendanceInput(.onTimeCancellation), appointmentID: second.id)
    try store.cancelBookingRecordingOutcome(appointmentID: third.id, reason: "Trainer unavailable",
                                           outcome: AttendanceInput(.professionalCancellation))
    let reopened = try practice.open()
    let review = try reopened.attendanceReview(appointmentID: booking.id)
    #expect(review.decision?.reportedCancellation == reported)
    #expect(review.decision?.quarterUnits == 4)
    #expect(try reopened.sessionBalance(for: client.id).remainingQuarterUnits == 4)
    #expect(try reopened.sessionBalance(for: client.id).warning == .oneRemaining)
    #expect(try reopened.dailyValue(on: practice.date).recorded == 5_000)
    #expect(try practice.ledgerCounts() == [5, 5])
}

@Test func duplicateAttendanceAndCompetingInitialOutcomesConvergeWithoutDoubleDebits() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let one = try store.book(clientID: client.id, at: practice.time(540))
    let two = try store.book(clientID: client.id, at: practice.time(660))
    let peer = try practice.peer()
    let other = try peer.open()
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: one.id)
    try other.recordAttendance(AttendanceInput(.attended), appointmentID: one.id)
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: two.id)
    try other.recordAttendance(AttendanceInput(.noShow), appointmentID: two.id)
    let local = try store.ledgerHistory()
    let remote = try other.ledgerHistory()
    try store.replayLedgerEntries(remote + remote.reversed())
    try other.replayLedgerEntries(local.reversed())
    #expect(try store.sessionBalance(for: client.id).usedQuarterUnits == 4)
    #expect(try other.sessionBalance(for: client.id) == store.sessionBalance(for: client.id))
    let conflict = try store.attendanceReview(appointmentID: two.id)
    #expect(conflict == (try other.attendanceReview(appointmentID: two.id)))
    #expect(conflict.hasLedgerConflict)
    #expect(conflict.decision == nil)
    let choice = try #require(local.first {
        if case .outcome(let op) = $0.fact { return op.appointmentID == two.id }
        return false
    })
    #expect(throws: AttendanceError.outcomeChanged) {
        try store.resolveAttendance(appointmentID: two.id, expectedHeads: [choice.id], choosing: choice.id)
    }
    try store.resolveAttendance(appointmentID: two.id, expectedHeads: conflict.headIDs, choosing: choice.id)
    try store.resolveAttendance(appointmentID: two.id, expectedHeads: conflict.headIDs, choosing: choice.id)
    try other.replayLedgerEntries(store.ledgerHistory().reversed())
    #expect(try store.sessionBalance(for: client.id).usedQuarterUnits == 8)
    #expect(try other.attendanceReview(appointmentID: two.id) == store.attendanceReview(appointmentID: two.id))
    #expect(try peer.ledgerCounts() == [5, 2])
}

@Test func movedCancelledBookingRetainsChargeUntilConflictingCorrectionsAreSettled() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    try store.recordPurchase(SessionPurchase(date: practice.date, sessions: 10, amount: 80_000), clientID: client.id)
    try store.setPracticeBilling(PracticeBilling(visitRate: 8_000, allowsLateCancellationCharge: true))
    let booking = try store.book(clientID: client.id, at: practice.time(540))
    let peer = try practice.peer()
    let other = try peer.open()
    try store.cancelBookingRecordingOutcome(appointmentID: booking.id, reason: "Late call",
                                           outcome: AttendanceInput(.lateCancellation, chargeMissedVisit: true))
    let moved = try other.move(appointmentID: booking.id, to: practice.time(660))
    let move = try #require(try other.bookingHistory(appointmentID: booking.id).first { $0.kind == .move })
    try store.replayBookingOperations([move])
    let scheduleConflict = try #require(try store.bookingStates().first)
    #expect(try store.sessionBalance(for: client.id).remainingQuarterUnits == 36)
    try store.resolveBookingConflict(appointmentID: booking.id, expectedHeads: scheduleConflict.headIDs, choosing: move.id)
    #expect(try store.appointments() == [moved])
    let review = try store.attendanceReview(appointmentID: booking.id)
    #expect(review.hasActiveCancellation)
    #expect(try store.eligibleForReconciliation(on: practice.date).isEmpty)
    #expect(throws: AttendanceError.outcomeNeedsReview) {
        try store.recordAttendance(AttendanceInput(.attended), appointmentID: booking.id)
    }
    let second = try practice.peer()
    let third = try practice.peer()
    // One peer saw the cancellation before the move and corrected its classification.
    try other.replayBookingOperations(store.bookingHistory(appointmentID: booking.id).filter { $0.kind == .cancel })
    try other.resolveBookingConflict(appointmentID: booking.id, expectedHeads: scheduleConflict.headIDs,
                                    choosing: try #require(scheduleConflict.heads.first { $0.kind == .cancel }).id)
    try other.replayLedgerEntries(store.ledgerHistory())
    try other.correctAttendance(appointmentID: booking.id, expectedHeads: review.headIDs,
                                replacement: AttendanceInput(.onTimeCancellation), note: "Corrected the classification")
    try store.correctAttendance(appointmentID: booking.id, expectedHeads: review.headIDs, replacement: nil, note: "Visit reinstated")
    let reopenedSecond = try second.open()
    try reopenedSecond.correctAttendance(appointmentID: booking.id, expectedHeads: review.headIDs,
                                        replacement: nil, note: "Cleared old cancellation")
    let cleared = try #require(try store.ledgerHistory().first {
        if case .outcome(let operation) = $0.fact { return operation.decision == nil }
        return false
    })
    let changed = try #require(try other.ledgerHistory().first {
        if case .outcome(let operation) = $0.fact { return operation.decision?.kind == .onTimeCancellation }
        return false
    })
    try reopenedSecond.replayLedgerEntries([cleared])
    #expect(try reopenedSecond.sessionBalance(for: client.id).remainingQuarterUnits == 40)
    try store.replayLedgerEntries([changed])
    let reverse = try third.open()
    try reverse.replayLedgerEntries([changed, cleared])
    let disputed = try store.attendanceReview(appointmentID: booking.id)
    #expect(disputed == (try reverse.attendanceReview(appointmentID: booking.id)))
    #expect(disputed.hasLedgerConflict && disputed.hasActiveCancellation)
    #expect(try store.sessionBalance(for: client.id).remainingQuarterUnits == 36)
    try store.resolveAttendance(appointmentID: booking.id, expectedHeads: disputed.headIDs, choosing: cleared.id)
    #expect(try store.sessionBalance(for: client.id).remainingQuarterUnits == 40)
    #expect(try store.eligibleForReconciliation(on: practice.date) == [booking.id])
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: booking.id)
    #expect(try store.sessionBalance(for: client.id).remainingQuarterUnits == 36)
    #expect(try store.appointments() == [moved])
}

@Test func competingRefundsPreservePriorRefundAndRequireExplicitResolution() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let purchase = try store.recordPurchase(SessionPurchase(date: practice.date, sessions: 10, amount: 90_000), clientID: client.id)
    let settled = try store.refundPurchase(purchase, on: practice.date, sessions: 2, amount: 18_000)
    let preview = try store.previewRefund(purchaseID: purchase, on: practice.date, sessions: 5, amount: 45_000)
    #expect(preview == RefundImpact(remainingQuarterUnits: 12, returnedAmount: 45_000))
    #expect(try practice.ledgerCounts() == [2, 2])
    let peer = try practice.peer()
    let other = try peer.open()
    let first = try store.refundPurchase(purchase, on: practice.date, sessions: 5, amount: 45_000)
    let second = try other.refundPurchase(purchase, on: practice.date, sessions: 6, amount: 54_000)
    let local = try store.ledgerHistory()
    let remote = try other.ledgerHistory()
    try store.replayLedgerEntries(remote.reversed())
    try other.replayLedgerEntries(local.reversed())
    let conflict = try store.refundState(purchaseID: purchase)
    #expect(conflict == (try other.refundState(purchaseID: purchase)))
    #expect(conflict.needsResolution)
    #expect(Set(conflict.applied.keys) == [settled])
    #expect(try store.dailyValue(on: practice.date).paymentsCollected == 72_000)
    #expect(throws: AttendanceError.refundExceedsAvailable) {
        try store.resolveRefunds(purchaseID: purchase, expectedHeads: [first, second], keeping: [settled, first, second])
    }
    try store.resolveRefunds(purchaseID: purchase, expectedHeads: [first, second], keeping: [settled, first])
    try store.resolveRefunds(purchaseID: purchase, expectedHeads: [first, second], keeping: [settled, first])
    let history = try store.ledgerHistory()
    try other.replayLedgerEntries(history.reversed())
    #expect(try store.sessionBalance(for: client.id).remainingQuarterUnits == 12)
    #expect(try other.sessionBalance(for: client.id) == store.sessionBalance(for: client.id))
    #expect(try store.dailyValue(on: practice.date).paymentsCollected == 27_000)
    #expect(throws: AttendanceError.refundExceedsAvailable) {
        try store.refundPurchase(purchase, on: practice.date, sessions: 4, amount: 1)
    }
}

@Test func reconcileAndPastStandingAttendanceSaveAllAtOnce() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let past = try store.book(clientID: client.id, at: practice.time(540))
    let future = try store.book(clientID: client.id, at: practice.time(540, on: "2026-12-09"))
    let proposal = try store.addStandingSlot(clientID: client.id, startingAt: practice.time(720))
    let outcome = AttendanceInput(.attended)
    #expect(throws: AttendanceError.appointmentNotEligible) {
        try store.reconcileAttendance([past.id: outcome, future.id: outcome])
    }
    #expect(try practice.ledgerCounts() == [0, 0])
    try store.reconcileAttendance([past.id: outcome])
    try store.reconcileAttendance([past.id: outcome])
    try store.recordStandingAttendance(outcome, slotID: proposal.id, on: proposal.firstTime.start)
    #expect(try store.appointments().count == 3)
    #expect(try store.sessionBalance(for: client.id).remainingQuarterUnits == -8)
    #expect(try practice.ledgerCounts() == [2, 2])
}

@Test(arguments: [false, true]) func individualAttendanceUsesTheScheduledCutoffs(projected: Bool) throws {
    let practice = LedgerPractice()
    let early = try practice.open(on: practice.date, minute: 524)
    let window = try practice.open(on: practice.date, minute: 525)
    let start = try practice.open(on: practice.date, minute: 540)
    let client = try early.addClient(name: "Jamie Example")
    let time = try practice.time(540)
    let slot = projected ? try early.addStandingSlot(clientID: client.id, startingAt: time) : nil
    let booking = projected ? nil : try early.book(clientID: client.id, at: time)
    let id = try #require(booking?.id ?? slot?.visit(on: time.start, includingEnded: false)?.id)

    func record(_ kind: AttendanceKind, in store: PracticeStore) throws {
        if let slot {
            try store.recordStandingAttendance(.init(kind), slotID: slot.id, on: time.start)
        } else {
            try store.recordAttendance(.init(kind), appointmentID: id)
        }
    }

    #expect(throws: AttendanceError.appointmentNotEligible) { try record(.attended, in: early) }
    #expect(throws: AttendanceError.appointmentNotEligible) { try record(.noShow, in: window) }
    #expect(try early.appointments().count == (projected ? 0 : 1))
    #expect(try practice.ledgerCounts() == [0, 0])

    if !projected {
        #expect(try window.eligibleForReconciliation(on: practice.date).isEmpty)
        #expect(throws: AttendanceError.appointmentNotEligible) {
            try window.reconcileAttendance([id: .init(.attended)])
        }
    }
    let other = try practice.peer()
    let missed = try other.open(on: practice.date, minute: 540)
    try record(.noShow, in: missed)
    #expect(try missed.attendanceReview(appointmentID: id).decision?.kind == .noShow)
    #expect(try missed.sessionBalance(for: client.id).remainingQuarterUnits == 0)

    try record(.attended, in: window)
    try record(.attended, in: start)
    #expect(try start.attendanceReview(appointmentID: id).decision?.kind == .attended)
    #expect(try start.appointments().count == 1)
    #expect(try start.sessionBalance(for: client.id).remainingQuarterUnits == -4)
    #expect(try practice.ledgerCounts() == [1, 1])
}

@Test func batchAttendanceAllocatesTheLastLegacyCreditLikeSequentialRecording() throws {
    let practice = LedgerPractice()
    let batch = try practice.open()
    let client = try batch.addClient(name: "Robin Example")
    let pricing = SessionPricing.Plan(name: "Standard", prices: [.init(duration: 90, people: 1, cents: 7_500)])
    try batch.saveSessionPricing(.init(durations: [90], plans: [pricing]), expectedRevisionID: nil)
    _ = try batch.recordPurchase(.init(date: practice.date, sessions: 1, amount: 7_500), clientID: client.id)
    let bookings = try [540, 720].map { try batch.book(clientID: client.id, at: practice.time($0)) }
        .sorted { $0.id.uuidString < $1.id.uuidString }
    let peer = try practice.peer()
    let sequential = try peer.open()
    let attended = AttendanceInput(.attended)
    let inputs = Dictionary(uniqueKeysWithValues: bookings.map { ($0.id, attended) })
    let before = try practice.ledgerCounts()
    let queue = try DatabaseQueue(path: practice.database.path)
    try queue.write { db in
        try db.execute(sql: """
            CREATE TRIGGER interrupt_second_charge BEFORE INSERT ON ledger_outbox
            WHEN (SELECT COUNT(*) FROM ledger_outbox) > \(before[1])
            BEGIN SELECT RAISE(ABORT, 'interrupted batch'); END
            """)
    }
    #expect(throws: DatabaseError.self) { try batch.reconcileAttendance(inputs) }
    #expect(try practice.ledgerCounts() == before)
    #expect(try batch.sessionBalance(for: client.id).remainingQuarterUnits == 4)
    try queue.write { try $0.execute(sql: "DROP TRIGGER interrupt_second_charge") }
    try batch.reconcileAttendance(inputs)
    try batch.reconcileAttendance(inputs)
    for booking in bookings { try sequential.recordAttendance(attended, appointmentID: booking.id) }
    let decisions = try bookings.map { try batch.attendanceReview(appointmentID: $0.id).decision }
    #expect(decisions == (try bookings.map { try sequential.attendanceReview(appointmentID: $0.id).decision }))
    #expect(decisions.map { $0?.packagePayment } == [nil, .needsPayment])
    #expect(try batch.sessionBalance(for: client.id).remainingQuarterUnits == 0)
    #expect(try practice.ledgerCounts() == before.map { $0 + 2 })
}

@Test func optedInNoShowChargeRequiresExplicitSelectionAndWaitsForItsPolicyOnReplay() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let booking = try store.book(clientID: client.id, at: practice.time(540))
    let peer = try practice.peer()
    let other = try peer.open()
    let charge = AttendanceInput(.noShow, chargeMissedVisit: true)
    #expect(throws: AttendanceError.invalidEntry) { try store.previewAttendance(charge, appointmentID: booking.id) }
    try store.setPracticeBilling(PracticeBilling(visitRate: 9_000, allowsNoShowCharge: true))
    let upToDate = try store.previewAttendance(charge, appointmentID: booking.id)
    #expect(upToDate.proposed?.value == 9_000)
    #expect(upToDate.balanceChangeInQuarterUnits == -4)
    try store.setClientBilling(ClientBilling(visitRate: 8_000), clientID: client.id)
    #expect(throws: AttendanceError.outcomeChanged) {
        try store.recordAttendance(charge, appointmentID: booking.id, expectedDecision: upToDate.proposed)
    }
    let refreshed = try store.previewAttendance(charge, appointmentID: booking.id)
    try store.recordAttendance(charge, appointmentID: booking.id, expectedDecision: refreshed.proposed)
    let entries = try store.ledgerHistory()
    let outcome = try #require(entries.first {
        if case .outcome = $0.fact { return true }
        return false
    })
    try other.replayLedgerEntries([outcome])
    #expect(try other.sessionBalance(for: client.id).usedQuarterUnits == 0)
    #expect(try other.attendanceReview(appointmentID: booking.id).hasPendingOutcome)
    #expect(try other.eligibleForReconciliation(on: practice.date).isEmpty)
    #expect(throws: AttendanceError.outcomeNeedsReview) {
        try other.recordAttendance(AttendanceInput(.attended), appointmentID: booking.id)
    }
    try other.replayLedgerEntries(entries.reversed())
    #expect(try other.sessionBalance(for: client.id).usedQuarterUnits == 4)
    #expect(try other.dailyValue(on: practice.date).recorded == 8_000)
}

@Test func zeroChargeCancellationStillNeedsClearingAfterReinstatement() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let booking = try store.book(clientID: client.id, at: practice.time(540))
    let outcome = AttendanceInput(.onTimeCancellation)
    let preview = try store.previewAttendance(outcome, appointmentID: booking.id, cancellingBooking: true)
    #expect(preview.balanceChangeInQuarterUnits == 0)
    try store.cancelBookingRecordingOutcome(appointmentID: booking.id, reason: "Client called", outcome: outcome,
                                           expectedDecision: preview.proposed)
    try store.reinstate(appointmentID: booking.id, at: booking.time)
    let review = try store.attendanceReview(appointmentID: booking.id)
    #expect(review.hasActiveCancellation)
    #expect(try store.eligibleForReconciliation(on: practice.date).isEmpty)
    try store.correctAttendance(appointmentID: booking.id, expectedHeads: review.headIDs,
                                replacement: nil, note: "Reinstated by request")
    #expect(try store.eligibleForReconciliation(on: practice.date) == [booking.id])
    #expect(try store.sessionBalance(for: client.id).remainingQuarterUnits == 0)
}

@Test func upgradingBookingStoreStartsWithAnEmptyLedgerAndPreservesExistingBookings() throws {
    let practice = LedgerPractice()
    let booking: Appointment
    do {
        let store = try practice.open()
        let client = try store.addClient(name: "Jamie Example")
        booking = try store.book(clientID: client.id, at: practice.time(540))
    }
    let prior = try DatabaseQueue(path: practice.database.path)
    try prior.write { db in
        try db.execute(sql: """
            DROP TABLE ledger_outbox;
            DROP TABLE ledger_op;
            DELETE FROM grdb_migrations WHERE identifier = 'attendance-and-prepaid-ledger';
            """)
    }
    let upgraded = try practice.open()
    #expect(try upgraded.appointments() == [booking])
    #expect(try upgraded.attendanceReview(appointmentID: booking.id).decision == nil)
    #expect(try upgraded.eligibleForReconciliation(on: practice.date) == [booking.id])
    #expect(try practice.ledgerCounts() == [0, 0])
    let files = try FileManager.default.contentsOfDirectory(at: practice.directory, includingPropertiesForKeys: nil)
    let backup = try #require(files.first {
        $0.lastPathComponent.contains(".before-attendance-and-prepaid-ledger.") && $0.pathExtension == "sqlite"
    })
    var configuration = Configuration()
    configuration.readonly = true
    let copied = try DatabaseQueue(path: backup.path, configuration: configuration)
    let snapshot = try copied.read { db in
        let integrity = try String.fetchOne(db, sql: "PRAGMA integrity_check")
        let outboxCount = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM appointment_outbox")
        return (integrity, outboxCount, try db.tableExists("ledger_op"))
    }
    #expect(snapshot.0 == "ok")
    #expect(snapshot.1 == 1)
    #expect(!snapshot.2)
}

@Test func packagePurchaseUndoRedoAndCorrectionPersistAndWriteTheOutboxAtomically() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let account = PackagePurchaseAccount.personal(client.id)
    let regular = SessionPricing.Plan(name: "Regular", prices: [.init(duration: 60, people: 1, cents: 10_000)])
    let extended = SessionPricing.Plan(name: "Extended", prices: [.init(duration: 90, people: 2, cents: 14_000)])
    try store.saveSessionPricing(SessionPricing(durations: [60, 90], maximumPeople: 2, plans: [regular, extended],
                                               taxBasisPoints: 500, taxIncludedInPrice: false), expectedRevisionID: nil)
    let package = GroupPackage(duration: 60, people: 1)
    let offer = try store.packagePurchaseOffer(for: account)
    let original = try #require(offer.quote(package, sessions: 2, date: practice.date,
                                           overrides: .init(discount: .percentage(basisPoints: 1_900))))
    let id = UUID()
    try store.recordPackagePurchase(original, for: account, id: id)
    let bought = try store.packagePurchaseVersion(id: id)
    #expect(try store.dailyValue(on: original.date).paymentsCollected == 17_010)

    let undoID = UUID()
    let undone = try store.revisePackagePurchase(id: id, to: nil, ifCurrent: bought, operationID: undoID)
    let reopened = try practice.open()
    #expect(try reopened.revisePackagePurchase(id: id, to: nil, ifCurrent: bought, operationID: undoID) == undone)
    #expect(try reopened.sessionLog(for: client.id).isEmpty)
    #expect(try reopened.soloPackages(clientID: client.id).balances.isEmpty)
    #expect(try reopened.dailyValue(on: original.date).paymentsCollected == 0)
    let restored = try reopened.revisePackagePurchase(id: id, to: original, ifCurrent: undone)
    #expect(try reopened.sessionLog(for: client.id).map(\.id) == [.transaction(id)])
    #expect(try reopened.soloPackages(clientID: client.id).balances == [package: 2])
    #expect(try reopened.dailyValue(on: original.date).paymentsCollected == 17_010)

    let corrected = try #require(original.corrected(date: original.date, package: package, sessions: 2, planID: regular.id,
                                                    planName: regular.name, suggestedPrice: 99_999,
                                                    overrides: .init(discount: .percentage(basisPoints: 1_000))))
    #expect(corrected.charge == 18_900)
    let db = try DatabaseQueue(path: practice.database.path)
    try db.write { try $0.execute(sql: """
        CREATE TRIGGER fail_purchase_edit BEFORE INSERT ON ledger_outbox
        BEGIN SELECT RAISE(ABORT, 'test interruption'); END
        """) }
    let editID = UUID()
    #expect(throws: DatabaseError.self) {
        try store.revisePackagePurchase(id: id, to: corrected, ifCurrent: restored, operationID: editID)
    }
    #expect(try reopened.packagePurchaseVersion(id: id) == restored)
    #expect(try practice.ledgerCounts() == [4, 4])
    try db.write { try $0.execute(sql: "DROP TRIGGER fail_purchase_edit") }
    let fixedDiscount = try store.revisePackagePurchase(id: id, to: corrected, ifCurrent: restored, operationID: editID)
    #expect(try reopened.dailyValue(on: original.date).paymentsCollected == 18_900)
    #expect(throws: GroupPurchaseEditError.changed) {
        try reopened.revisePackagePurchase(id: id, to: original, ifCurrent: restored)
    }

    let newPackage = GroupPackage(duration: 90, people: 2)
    let edited = try #require(corrected.corrected(date: "2026-11-26", package: newPackage, sessions: 3,
                                                   planID: extended.id, planName: extended.name, suggestedPrice: 14_000,
                                                   overrides: .init(sessionPrice: 13_000, discount: .amount(minorUnits: 2_000))))
    _ = try store.revisePackagePurchase(id: id, to: edited, ifCurrent: fixedDiscount)
    let finalStore = try practice.open()
    let history = try finalStore.sessionLog(for: client.id)
    #expect(history.map(\.id) == [.transaction(id)])
    #expect(history.map(\.activity) == [.packagePurchase(edited)])
    #expect(try finalStore.soloPackages(clientID: client.id).balances == [newPackage: 3])
    #expect(try finalStore.dailyValue(on: original.date).paymentsCollected == 0)
    #expect(try finalStore.dailyValue(on: edited.date).paymentsCollected == 38_850)
    #expect(try practice.ledgerCounts() == [6, 6])
}

@Test func packagePurchaseCorrectionsPreserveUsedAndTransferredSessions() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let recipient = try store.addClient(name: "Robin Example")
    let account = PackagePurchaseAccount.personal(client.id)
    let plan = SessionPricing.Plan(name: "Regular", prices: [.init(duration: 90, people: 1, cents: 10_000)])
    try store.saveSessionPricing(SessionPricing(durations: [90], plans: [plan]), expectedRevisionID: nil)
    let package = GroupPackage(duration: 90, people: 1)
    let offer = try store.packagePurchaseOffer(for: account)
    let original = try #require(offer.quote(package, sessions: 3, date: practice.date))
    let id = UUID()
    try store.recordPackagePurchase(original, for: account, id: id)
    let before = try store.packagePurchaseVersion(id: id)
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: visit.id)
    let attendance = try store.attendanceReview(appointmentID: visit.id)
    #expect(attendance.decision?.packagePayment?.purchaseID == id)
    #expect(throws: GroupPurchaseEditError.sessionsInUse) {
        try store.revisePackagePurchase(id: id, to: nil, ifCurrent: before)
    }
    try store.movePackageCredit(from: account, to: recipient.id, package: package, sessions: 1, expectedBalance: 2)

    func terms(_ count: Int, package: GroupPackage) throws -> GroupPackagePurchase {
        try #require(original.corrected(date: original.date, package: package, sessions: count,
                                        planID: plan.id, planName: plan.name, suggestedPrice: 10_000,
                                        overrides: .init(discount: .percentage(basisPoints: 1_000))))
    }
    let tooFew = try terms(1, package: package)
    let wrongLength = try terms(3, package: GroupPackage(duration: 60, people: 1))
    for rejected in [tooFew, wrongLength] {
        #expect(throws: GroupPurchaseEditError.sessionsInUse) {
            try store.revisePackagePurchase(id: id, to: rejected, ifCurrent: before)
        }
    }
    let revised = try terms(2, package: package)
    _ = try store.revisePackagePurchase(id: id, to: revised, ifCurrent: before)
    #expect(try store.attendanceReview(appointmentID: visit.id) == attendance)
    #expect(try store.soloPackages(clientID: client.id).balances[package] == 0)
    #expect(try store.soloPackages(clientID: recipient.id).balances == [package: 1])
    #expect(try store.dailyValue(on: original.date).paymentsCollected == 18_000)

    let secondID = UUID()
    try store.recordPackagePurchase(original, for: account, id: secondID)
    let secondVisit = try store.book(clientID: client.id, at: practice.time(700))
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: secondVisit.id)
    let charged = try store.attendanceReview(appointmentID: secondVisit.id)
    #expect(charged.decision?.packagePayment?.purchaseID == secondID)
    try store.correctAttendance(appointmentID: secondVisit.id, expectedHeads: charged.headIDs,
                                replacement: nil, note: "Cleared attendance")
    let cleared = try store.attendanceReview(appointmentID: secondVisit.id)
    let secondPurchase = try store.packagePurchaseVersion(id: secondID)
    _ = try store.revisePackagePurchase(id: secondID, to: nil, ifCurrent: secondPurchase)
    #expect(try store.attendanceReview(appointmentID: secondVisit.id) == cleared)
    #expect(try store.soloPackages(clientID: client.id).history.map(\.id) == [id])
}

@Test func packagePurchaseUndoAndConcurrentTransferKeepTheTransferAndSurfaceThePurchase() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let recipient = try store.addClient(name: "Robin Example")
    let account = PackagePurchaseAccount.personal(client.id)
    let plan = SessionPricing.Plan(name: "Regular", prices: [.init(duration: 90, people: 1, cents: 10_000)])
    try store.saveSessionPricing(SessionPricing(durations: [90], plans: [plan]), expectedRevisionID: nil)
    let package = GroupPackage(duration: 90, people: 1)
    let original = try #require(try store.packagePurchaseOffer(for: account).quote(package, sessions: 2, date: practice.date))
    let id = UUID()
    try store.recordPackagePurchase(original, for: account, id: id)
    let transferPractice = try practice.peer()
    let transferPeer = try transferPractice.open()
    let before = try store.packagePurchaseVersion(id: id)
    let undoID = UUID()
    _ = try store.revisePackagePurchase(id: id, to: nil, ifCurrent: before, operationID: undoID)
    let moveID = UUID()
    try transferPeer.movePackageCredit(from: account, to: recipient.id, package: package, sessions: 1,
                                       expectedBalance: 2, id: moveID)
    let undo = try #require(try store.ledgerHistory().first { $0.id == undoID })
    let move = try #require(try transferPeer.ledgerHistory().first { $0.id == moveID })
    try store.replayLedgerEntries([move, move])
    try transferPeer.replayLedgerEntries([undo])
    let review = try store.packagePurchaseVersion(id: id)
    #expect(review.needsReview && review.purchase == original)
    #expect(try transferPeer.packagePurchaseVersion(id: id) == review)
    for replica in [store, transferPeer] {
        #expect(try replica.soloPackages(clientID: client.id).balances == [package: 1])
        #expect(try replica.soloPackages(clientID: recipient.id).balances == [package: 1])
        #expect(try replica.sessionLog(for: client.id).contains { $0.activity == .packagePurchaseNeedsReview(original) })
    }
    let resolved = try store.revisePackagePurchase(id: id, to: original, ifCurrent: review)
    #expect(!resolved.needsReview)
    try transferPeer.replayLedgerEntries(store.ledgerHistory().reversed())
    #expect(try transferPeer.packagePurchaseVersion(id: id) == resolved)
}

@Test func sessionsTransferredAfterAPurchaseCorrectionReplayBeforeTheirNewTerms() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let recipient = try store.addClient(name: "Robin Example")
    let account = PackagePurchaseAccount.personal(client.id)
    let shorter = GroupPackage(duration: 60, people: 1)
    let longer = GroupPackage(duration: 90, people: 1)
    let plan = SessionPricing.Plan(name: "Regular", prices: [
        .init(duration: 60, people: 1, cents: 10_000), .init(duration: 90, people: 1, cents: 13_000),
    ])
    try store.saveSessionPricing(SessionPricing(durations: [60, 90], plans: [plan]), expectedRevisionID: nil)
    let original = try #require(try store.packagePurchaseOffer(for: account).quote(shorter, sessions: 2, date: practice.date))
    let id = UUID()
    try store.recordPackagePurchase(original, for: account, id: id)
    let anotherPractice = try practice.peer()
    let other = try anotherPractice.open()
    let version = try store.packagePurchaseVersion(id: id)
    let corrected = try #require(original.corrected(date: original.date, package: longer, sessions: 4, planID: plan.id,
                                                    planName: plan.name, suggestedPrice: 13_000, overrides: .init()))
    let revisionID = UUID()
    let fixed = try store.revisePackagePurchase(id: id, to: corrected, ifCurrent: version, operationID: revisionID)
    let moveID = UUID()
    try store.movePackageCredit(from: account, to: recipient.id, package: longer, sessions: 3,
                                 expectedBalance: 4, id: moveID)
    let ledger = try store.ledgerHistory()
    let move = try #require(ledger.first { $0.id == moveID })
    try other.replayLedgerEntries([move])
    #expect(try other.soloPackages(clientID: recipient.id).balances.isEmpty)
    try other.replayLedgerEntries(ledger.filter { $0.id == revisionID })
    #expect(try other.packagePurchaseVersion(id: id) == fixed)
    #expect(try other.soloPackages(clientID: client.id).balances == [longer: 1])
    #expect(try other.soloPackages(clientID: recipient.id).balances == [longer: 3])
}

@Test func anUnrecordedGroupVisitSavesItsRoster() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let plan = SessionPricing.Plan(name: "Regular", prices: [.init(duration: 90, people: 2, cents: 10_000)])
    try store.saveSessionPricing(SessionPricing(durations: [90], maximumPeople: 2, plans: [plan]), expectedRevisionID: nil)
    let jack = try store.addClient(name: "Jack Example")
    let karen = try store.addClient(name: "Karen Example")
    let group = try store.createClientGroup(memberIDs: [jack.id, karen.id],
                                            defaults: GroupDefaults(planID: plan.id, duration: 90))
    let visit = try store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: try practice.time(540))
    #expect(try store.groupAttendanceReviews()[visit.id]?.decision == nil)

    try store.saveAttendanceRoster(.record([jack.id, karen.id], guests: 0), in: store.attendanceRosterSession(for: visit))
    #expect(try store.groupAttendanceReviews()[visit.id]?.decision?.attendeeIDs == [jack.id, karen.id])
}

@Test func savedSoloAttendanceCanBeReplacedAndCleared() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let stefan = try store.addClient(name: "Stefan Example")
    let jack = try store.addClient(name: "Jack Example")
    let visit = try store.book(clientID: stefan.id, at: try practice.time(540))
    try store.recordAttendance(AttendanceInput(.attended), appointmentID: visit.id)
    #expect(try store.sessionBalance(for: stefan.id).usedQuarterUnits == 4)

    try store.saveAttendanceRoster(.record([jack.id], guests: 0), in: store.attendanceRosterSession(for: visit))
    let review = try #require(try store.groupAttendanceReviews()[visit.id])
    #expect(review.decision?.attendeeIDs == [jack.id])
    #expect(review.decision?.needsPayment == true)
    #expect(try store.attendanceReview(appointmentID: visit.id).decision == nil)
    let replaced = try store.sessionBalance(for: stefan.id).usedQuarterUnits
    #expect(replaced == 0)

    try store.saveAttendanceRoster(.clear, in: store.attendanceRosterSession(for: visit))
    #expect(try store.groupAttendanceReviews()[visit.id]?.decision == nil)
    #expect(try store.sessionBalance(for: stefan.id).usedQuarterUnits == 0)
}

final class LedgerPractice {
    let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let date = "2026-11-25"
    var database: URL { directory.appending(path: "Practice.sqlite") }

    deinit { try? FileManager.default.removeItem(at: directory) }

    func time(_ minute: Int, on date: String? = nil, duration: Int = 90) throws -> AppointmentTime {
        try AppointmentTime(civilDate: date ?? self.date, minuteOfDay: minute, zone: .gmt, duration: duration)
    }

    func open(on date: String = "2026-12-03", minute: Int = 600) throws -> PracticeStore {
        let now = try time(minute, on: date).start
        return try PracticeStore(url: database, initialTimeZone: .gmt, now: { now })
    }

    func ledgerCounts() throws -> [Int] {
        let db = try DatabaseQueue(path: database.path)
        return try db.read { db in
            try [
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ledger_op") ?? 0,
                Int.fetchOne(db, sql: "SELECT COUNT(*) FROM ledger_outbox") ?? 0
            ]
        }
    }

    func peer() throws -> LedgerPractice {
        let peer = LedgerPractice()
        try FileManager.default.createDirectory(at: peer.directory, withIntermediateDirectories: true)
        let source = try DatabaseQueue(path: database.path)
        let target = try DatabaseQueue(path: peer.database.path)
        try source.backup(to: target)
        return peer
    }
}

private struct SoloReceiptFixture {
    let practice = LedgerPractice()
    let store: PracticeStore
    let booking: Appointment
    let receiptID = UUID()
    let receipt: GroupPackagePurchase
    let pair = GroupPackage(duration: 60, people: 2)
    let single = GroupPackage(duration: 60, people: 1)
    let plan = SessionPricing.Plan(name: "Example", prices: [
        .init(duration: 60, people: 1, cents: 8_000), .init(duration: 60, people: 2, cents: 10_000)
    ])

    init() throws {
        store = try practice.open()
        try store.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 2, plans: [plan]), expectedRevisionID: nil)
        let client = try store.addClient(name: "Avery Example")
        booking = try store.book(clientID: client.id, at: practice.time(540, duration: 60))
        let offer = try store.packagePurchaseOffer(for: .personal(client.id))
        let quote = offer.quote(pair, sessions: 2, date: practice.date)
        receipt = try #require(quote)
    }

    func buy() throws {
        _ = try store.recordPackagePurchase(receipt, for: .personal(booking.client.id), id: receiptID)
    }

    func correction(_ package: GroupPackage) throws -> GroupPackagePurchase {
        try #require(receipt.corrected(date: receipt.date, package: package, sessions: 2,
                                       planID: plan.id, planName: plan.name, suggestedPrice: 10_000,
                                       overrides: .init(sessionPrice: 9_000)))
    }
}

@Test func aFailedVisitApplicationRetriesOnlyTheChargeAndKeepsOneReceipt() throws {
    let f = try SoloReceiptFixture()
    try f.store.recordAttendance(.init(.attended), appointmentID: f.booking.id)
    let due = try #require(f.store.reviewVisitPayment(for: f.booking).first)
    let db = try DatabaseQueue(path: f.practice.database.path)
    func interrupt() throws {
        try db.write { db in
            try db.execute(sql: """
                CREATE TRIGGER interrupt_visit BEFORE INSERT ON ledger_outbox
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
                """)
        }
    }
    func resume() throws {
        try db.write { try $0.execute(sql: "DROP TRIGGER interrupt_visit") }
    }
    func buy() throws {
        _ = try f.store.recordPackagePurchase(f.receipt, for: due.account, id: f.receiptID, forVisit: due)
    }
    let before = try f.practice.ledgerCounts()
    try interrupt()
    #expect(throws: DatabaseError.self) { try buy() }
    #expect(try f.practice.ledgerCounts() == before)
    try resume()
    try buy()
    let purchased = try f.practice.ledgerCounts()
    let line = try #require(f.store.reviewVisitPayment(for: f.booking).first)
    #expect(!line.canRecordPurchase && line.available == f.pair)
    guard case .solo(let preview) = line.settlement else {
        Issue.record("Expected to be able to apply the purchased session")
        return
    }
    let application = UUID()
    func apply() throws {
        try f.store.correctAttendance(appointmentID: f.booking.id, expectedHeads: preview.outcomeHeads,
            replacement: preview.replacement, note: "Applied prepaid session", expectedBookingHeads: preview.bookingHeads,
            expectedImpact: preview.impact, id: application)
    }
    try interrupt()
    #expect(throws: DatabaseError.self) { try apply() }
    #expect(try f.practice.ledgerCounts() == purchased)
    try resume()
    try buy()
    let reopened = try f.practice.open()
    let unpaid = try #require(reopened.reviewVisitPayment(for: f.booking).first)
    #expect(unpaid.status == .needsPayment && unpaid.available == f.pair && !unpaid.canRecordPurchase)
    #expect(throws: VisitDropInPaymentError.reviewChanged) {
        try reopened.recordPackagePurchase(f.receipt, for: due.account, forVisit: due)
    }
    try apply()
    try apply()
    #expect(try f.practice.ledgerCounts() == before.map { $0 + 2 })
    #expect(try reopened.reviewVisitPayment(for: f.booking).first?.status == .covered)
    #expect(try reopened.soloPackages(clientID: f.booking.client.id).balances == [f.pair: 1])
}

@Test func anOpenPurchaseDoesNotFollowAnAttendanceRewriteWithTheSameTerms() throws {
    let f = try SoloReceiptFixture()
    try f.store.recordAttendance(.init(.attended), appointmentID: f.booking.id)
    let due = try #require(f.store.reviewVisitPayment(for: f.booking).first)
    let other = try f.practice.open()
    let review = try other.attendanceReview(appointmentID: f.booking.id)
    try other.correctAttendance(appointmentID: f.booking.id, expectedHeads: review.headIDs,
                                replacement: nil, note: "Clear attendance")
    try other.recordAttendance(.init(.attended), appointmentID: f.booking.id)
    let current = try #require(other.reviewVisitPayment(for: f.booking).first)
    #expect(current.canRecordPurchase && !current.matchesReview(due))
    let before = try f.practice.ledgerCounts()
    #expect(throws: VisitDropInPaymentError.reviewChanged) {
        try f.store.recordPackagePurchase(f.receipt, for: due.account, forVisit: due)
    }
    #expect(try f.practice.ledgerCounts() == before)
}

@Test(arguments: [true, false], [true, false])
func soloReceiptCorrectionsKeepTheHeadcountRecordedAtAttendance(guest: Bool, boughtBeforeVisit: Bool) throws {
    let f = try SoloReceiptFixture()
    let client = f.booking.client.id
    try f.store.setVisitGuest(.init(attending: guest), appointmentID: f.booking.id)
    if boughtBeforeVisit { try f.buy() }
    try f.store.recordAttendance(.init(.attended), appointmentID: f.booking.id)
    let recorded = try f.store.attendanceReview(appointmentID: f.booking.id)
    #expect(recorded.decision?.requiredPeople == (guest ? 2 : 1))
    try f.store.setVisitGuest(.init(attending: !guest), appointmentID: f.booking.id)
    if !boughtBeforeVisit {
        #expect(recorded.decision?.packagePayment == .needsPayment)
        try f.buy()
        let payment = try #require(f.store.reviewVisitPayment(for: f.booking).first)
        guard case .solo(let apply) = payment.settlement else {
            Issue.record("Expected the two-person receipt to cover the saved attendance.")
            return
        }
        try f.store.correctAttendance(appointmentID: f.booking.id, expectedHeads: apply.outcomeHeads,
                                      replacement: apply.replacement, note: "Apply prepaid session", expectedImpact: apply.impact)
    }
    let before = try f.store.packagePurchaseVersion(id: f.receiptID)
    let attendance = try f.store.attendanceReview(appointmentID: f.booking.id)
    let counts = try f.practice.ledgerCounts()
    #expect(attendance.decision?.requiredPeople == (guest ? 2 : 1))
    #expect(attendance.decision?.packagePayment == .prepaid(f.receiptID))
    if guest {
        #expect(throws: GroupPurchaseEditError.sessionsInUse) {
            try f.store.revisePackagePurchase(id: f.receiptID, to: f.correction(f.single), ifCurrent: before)
        }
        #expect(try f.practice.ledgerCounts() == counts)
        #expect(try f.store.packagePurchaseVersion(id: f.receiptID) == before)
        #expect(try f.store.soloPackages(clientID: client).balances == [f.pair: 1])
        #expect(try f.store.attendanceReview(appointmentID: f.booking.id) == attendance)
    }
    let allowed = guest ? f.pair : f.single
    let revised = try f.correction(allowed)
    _ = try f.store.revisePackagePurchase(id: f.receiptID, to: revised, ifCurrent: before)
    let reopened = try f.practice.open()
    let covered = try #require(reopened.reviewVisitPayment(for: f.booking).first)
    #expect(covered.required == allowed && covered.used == allowed && covered.status == .covered)
    #expect(try reopened.attendanceReview(appointmentID: f.booking.id) == attendance)
    #expect(try reopened.packagePurchaseVersion(id: f.receiptID).purchase == revised)
    #expect(try reopened.dailyValue(on: revised.date).paymentsCollected == revised.charge)
    #expect(try reopened.soloPackages(clientID: client).balances == [allowed: 1])
    #expect(try f.practice.ledgerCounts() == counts.map { $0 + 1 })
}

@Test(arguments: [true, false])
func replayedLegacySoloDowngradeRetainsCoverageOrRequiresReview(ambiguous: Bool) throws {
    let f = try SoloReceiptFixture()
    try f.buy()
    let id = f.booking.id
    let client = f.booking.client.id
    let attendanceTime = try f.practice.time(700).start
    let guest = LedgerEntry(clientID: client, recordedAt: try f.practice.time(520).start,
                            fact: .billing(.init(change: .visit(appointmentID: id, .init(attending: true)))))
    let changedGuest = LedgerEntry(clientID: client, recordedAt: ambiguous ? attendanceTime : try f.practice.time(800).start,
                                   fact: .billing(.init(change: .visit(appointmentID: id, .init(attending: false)),
                                                       predecessors: [guest.id])))
    // The old decision has no headcount and the guest has no separate fee or credit usage.
    let decision = AttendanceDecision(input: .init(.attended), scheduled: f.booking.time, regularValue: 0,
                                      guestValue: 0, guestUsage: .none, policyRevision: nil,
                                      packagePayment: .prepaid(f.receiptID))
    let attended = LedgerEntry(clientID: client, recordedAt: attendanceTime,
                               fact: .outcome(.init(appointmentID: id, decision: decision)))
    let bad = LedgerEntry(clientID: client, recordedAt: try f.practice.time(900).start,
                          fact: .reviseGroupPurchase(.init(purchaseID: f.receiptID, predecessors: [f.receiptID],
                                                           purchase: try f.correction(f.single))))
    let replica = try f.practice.peer()
    let entries = [guest, attended, changedGuest, bad]
    for (practice, order) in [(f.practice, entries), (replica, Array(entries.reversed()))] {
        let store = try practice.open()
        let before = try practice.ledgerCounts()
        for entry in order { try store.replayLedgerEntries([entry]) }
        try store.replayLedgerEntries(order)
        let reopened = try practice.open()
        let version = try reopened.packagePurchaseVersion(id: f.receiptID)
        #expect(version.needsReview && version.purchase == f.receipt && version.headIDs == [bad.id])
        #expect(try reopened.soloPackages(clientID: client).balances == [f.pair: 1])
        #expect(try reopened.attendanceReview(appointmentID: id).decision == decision)
        #expect(try practice.ledgerCounts() == [before[0] + entries.count, before[1]])
        if ambiguous {
            #expect(throws: AttendanceError.outcomeNeedsReview) { try reopened.reviewVisitPayment(for: f.booking) }
        } else {
            let payment = try #require(reopened.reviewVisitPayment(for: f.booking).first)
            #expect(payment.required == f.pair && payment.used == f.pair && payment.status == .covered)
        }
    }
}

@Test func mixedVersionSoloOutcomesCompareTheirHistoricalHeadcounts() throws {
    let practice = LedgerPractice()
    let time = try practice.time(540, duration: 60)
    let visitID = UUID()
    let clientID = UUID()
    let purchaseID = UUID()
    let guest = LedgerEntry(clientID: clientID, recordedAt: time.start,
                            fact: .billing(.init(change: .visit(appointmentID: visitID, .init(attending: true)))))
    func entry(people: Int?) -> LedgerEntry {
        let decision = AttendanceDecision(input: .init(.attended), scheduled: time, regularValue: 0, guestValue: 0,
                                          guestUsage: .none, policyRevision: nil, packagePayment: .prepaid(purchaseID),
                                          requiredPeople: people)
        return LedgerEntry(clientID: clientID, recordedAt: time.end,
                           fact: .outcome(.init(appointmentID: visitID, decision: decision)))
    }
    let legacy = entry(people: nil)
    let pair = entry(people: 2)
    let solo = entry(people: 1)
    let equivalent = try #require(LedgerProjection.outcomes([legacy, pair, guest])[visitID])
    #expect(!equivalent.needsResolution && equivalent.decision?.packagePayment == .prepaid(purchaseID))
    #expect(equivalent.headIDs == [legacy.id, pair.id])
    #expect(LedgerProjection.outcomes([solo, guest, legacy])[visitID]?.needsResolution == true)
}

@Test(arguments: [true, false], [true, false])
func concurrentSoloPaymentsRetainBothDecisions(paidSortsFirst: Bool, bothPaid: Bool) throws {
    let f = try SoloReceiptFixture()
    if bothPaid { try f.buy() }
    let peer = try f.practice.peer()
    let other = try peer.open()
    if !bothPaid { try f.buy() }
    let ids = [UUID(), UUID()].sorted { $0.uuidString < $1.uuidString }
    let paid = ids[paidSortsFirst ? 0 : 1]
    let sibling = ids[paidSortsFirst ? 1 : 0]
    try f.store.recordAttendance(.init(.attended), appointmentID: f.booking.id, id: paid)
    try other.recordAttendance(.init(.attended), appointmentID: f.booking.id, id: sibling)
    let client = f.booking.client.id
    #expect(try f.store.attendanceReview(appointmentID: f.booking.id).decision?.packagePayment == .prepaid(f.receiptID))
    #expect(try other.attendanceReview(appointmentID: f.booking.id).decision?.packagePayment ==
            (bothPaid ? .prepaid(f.receiptID) : .needsPayment))
    let paidHistory = try f.store.ledgerHistory()
    let otherHistory = try other.ledgerHistory()
    try f.store.replayLedgerEntries(otherHistory)
    try other.replayLedgerEntries(paidHistory.reversed())
    let review = try f.store.attendanceReview(appointmentID: f.booking.id)
    #expect(review == (try other.attendanceReview(appointmentID: f.booking.id)))
    #expect(review.headIDs == Set(ids))
    #expect(review.hasLedgerConflict == !bothPaid)
    #expect(review.decision?.packagePayment == (bothPaid ? .prepaid(f.receiptID) : nil))
    #expect(try f.store.soloPackageBalances()[client]?[f.pair] == (bothPaid ? 1 : 2))
    if !bothPaid {
        try f.store.resolveAttendance(appointmentID: f.booking.id, expectedHeads: review.headIDs, choosing: paid)
    }
    try other.replayLedgerEntries(f.store.ledgerHistory().reversed())
    #expect(try other.soloPackageBalances()[client]?[f.pair] == 1)
}

@Test func concurrentSoloWaiversAndDifferentReceiptsNeedResolution() throws {
    let visitID = UUID()
    let client = UUID()
    let scheduled = try LedgerPractice().time(540)
    func head(_ payment: SoloPackagePayment? = nil, noCharge: Bool = false) -> LedgerEntry {
        let decision = AttendanceDecision(input: .init(.attended), scheduled: scheduled, regularValue: 0,
            guestValue: 0, guestUsage: .none, policyRevision: nil, packagePayment: payment,
            requiredPeople: payment == nil ? nil : 1, noCharge: noCharge)
        return LedgerEntry(clientID: client, recordedAt: scheduled.end,
                           fact: .outcome(.init(appointmentID: visitID, decision: decision)))
    }
    for pair in [[head(), head(noCharge: true)], [head(.prepaid(UUID())), head(.prepaid(UUID()))]] {
        for order in [pair, pair.reversed()] {
            let state = try #require(LedgerProjection.outcomes(order)[visitID])
            #expect(state.needsResolution && state.decision == nil)
            #expect(state.headIDs == Set(pair.map(\.id)))
        }
    }
}

@Test func unequalSoloCorrectionBranchesKeepTheLastCommonOutcome() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    try store.recordPurchase(.init(date: practice.date, sessions: 1, amount: 8_000), clientID: client.id)
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    let initial = UUID(), charged = UUID(), missed = UUID(), cleared = UUID()
    try store.recordAttendance(.init(.noShow), appointmentID: visit.id, id: initial)
    let peer = try practice.peer()
    let other = try peer.open()
    try store.correctAttendance(appointmentID: visit.id, expectedHeads: [initial], replacement: .init(.attended),
                                note: "Recorded attendance", id: charged)
    try store.correctAttendance(appointmentID: visit.id, expectedHeads: [charged], replacement: .init(.noShow),
                                note: "Confirmed the missed visit", id: missed)
    try other.correctAttendance(appointmentID: visit.id, expectedHeads: [initial], replacement: nil,
                                note: "Clear the visit", id: cleared)
    let branch = try store.ledgerHistory()
    try store.replayLedgerEntries(other.ledgerHistory())
    try other.replayLedgerEntries(branch.reversed())
    for replica in [store, other] {
        let review = try replica.attendanceReview(appointmentID: visit.id)
        #expect(review.hasLedgerConflict && review.headIDs == [missed, cleared])
        #expect(review.decision?.kind == .noShow)
        #expect(try replica.sessionBalance(for: client.id).remainingQuarterUnits == 4)
    }
    try store.resolveAttendance(appointmentID: visit.id, expectedHeads: [missed, cleared], choosing: cleared)
    try store.recordAttendance(.init(.attended), appointmentID: visit.id)
    try other.replayLedgerEntries(store.ledgerHistory().reversed())
    for replica in [store, other] {
        #expect(try !replica.attendanceReview(appointmentID: visit.id).hasLedgerConflict)
        #expect(try replica.sessionBalance(for: client.id).remainingQuarterUnits == 0)
    }
}

@Test(arguments: [false, true]) func unequalGroupCorrectionBranchesKeepTheLastCommonRosterAndCharge(duplicateRoots: Bool) throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let first = try store.addClient(name: "Avery Example")
    let second = try store.addClient(name: "Robin Example")
    let package = GroupPackage(duration: 60, people: 2)
    let plan = SessionPricing.Plan(name: "Example", prices: [.init(duration: 60, people: 2, cents: 8_000)])
    try store.saveSessionPricing(.init(durations: [60], maximumPeople: 2, plans: [plan]), expectedRevisionID: nil)
    let group = try store.createClientGroup(memberIDs: [first.id, second.id],
                                            defaults: .init(duration: 60, name: "Example Partners"))
    let owner = try #require(group.ownerID)
    let account = PackagePurchaseAccount.personal(owner)
    let quote = try #require(store.packagePurchaseOffer(for: account).quote(package, sessions: 1, date: practice.date))
    try store.recordPackagePurchase(quote, for: account)
    let visit = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                               at: practice.time(540, duration: 60))

    func save(_ attendees: Set<UUID>?, in replica: PracticeStore, id: UUID = UUID()) throws {
        let session = try replica.groupAttendanceSession(for: visit)
        let preview = try replica.previewGroupAttendance(attendees, in: session)
        _ = try replica.saveGroupAttendance(preview, in: session, id: id)
    }
    let both: Set<UUID> = [first.id, second.id]
    if !duplicateRoots { try save([], in: store) }
    let peer = try practice.peer()
    let other = try peer.open()
    let missed = UUID(), cleared = UUID()
    try save(both, in: store)
    if duplicateRoots { try save(both, in: other) }
    try save([], in: store, id: missed)
    try save(nil, in: other, id: cleared)
    let branch = try store.ledgerHistory()
    try store.replayLedgerEntries(other.ledgerHistory())
    try other.replayLedgerEntries(branch.reversed())
    for replica in [store, other] {
        let review = try #require(replica.groupAttendanceReviews()[visit.id])
        #expect(review.hasAttendanceConflict && review.headIDs == [missed, cleared])
        #expect(review.decision?.attendeeIDs == (duplicateRoots ? both : []))
        #expect(try replica.soloPackageBalances()[owner]?[package] == (duplicateRoots ? 0 : 1))
    }
    try save(both, in: store)
    try other.replayLedgerEntries(store.ledgerHistory().reversed())
    for replica in [store, other] {
        let review = try #require(replica.groupAttendanceReviews()[visit.id])
        #expect(!review.needsReview && review.decision?.attendeeIDs == both)
        #expect(try replica.soloPackageBalances()[owner]?[package] == 0)
    }
}

@Test func independentDuplicateAttendanceRetainsItsChargeDuringCorrections() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Riley Example")
    try store.recordPurchase(.init(date: practice.date, sessions: 1, amount: 8_000), clientID: client.id)
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    let peer = try practice.peer()
    let other = try peer.open()
    let left = UUID(), right = UUID(), missed = UUID(), cleared = UUID()
    try store.recordAttendance(.init(.attended), appointmentID: visit.id, id: left)
    try other.recordAttendance(.init(.attended), appointmentID: visit.id, id: right)
    try store.correctAttendance(appointmentID: visit.id, expectedHeads: [left], replacement: .init(.noShow), note: "Missed", id: missed)
    try other.correctAttendance(appointmentID: visit.id, expectedHeads: [right], replacement: nil, note: "Clear", id: cleared)
    let branch = try store.ledgerHistory()
    try store.replayLedgerEntries(other.ledgerHistory())
    try other.replayLedgerEntries(branch.reversed())
    for replica in [store, other] {
        let review = try replica.attendanceReview(appointmentID: visit.id)
        #expect(review.hasLedgerConflict && review.headIDs == [missed, cleared])
        #expect(review.decision?.kind == .attended)
        #expect(try replica.sessionBalance(for: client.id).remainingQuarterUnits == 0)
    }
    try store.resolveAttendance(appointmentID: visit.id, expectedHeads: [missed, cleared], choosing: missed)
    try other.replayLedgerEntries(store.ledgerHistory().reversed())
    for replica in [store, other] {
        #expect(try !replica.attendanceReview(appointmentID: visit.id).hasLedgerConflict)
        #expect(try replica.sessionBalance(for: client.id).remainingQuarterUnits == 4)
    }
}

@Test func equalIntermediateAttendanceOnlySettlesWhenItsParentsAlsoMatch() throws {
    let visit = UUID(), client = UUID()
    let time = try LedgerPractice().time(540)
    func record(_ kind: AttendanceKind?, parents: Set<UUID> = [], payment: SoloPackagePayment? = nil,
                waived: Bool = false) -> LedgerEntry {
        let decision = kind.map { AttendanceDecision(input: .init($0), scheduled: time, regularValue: 8_000,
                guestValue: 0, guestUsage: .none, policyRevision: nil, packagePayment: payment, noCharge: waived) }
        return LedgerEntry(clientID: client, recordedAt: time.end, fact: .outcome(.init(appointmentID: visit, decision: decision,
                                                                                       predecessors: parents)))
    }
    let roots = [record(.noShow), record(.noShow)]
    // Both paths reach Attended. On the longer path a different decision came first.
    let detour = record(.professionalCancellation, parents: [roots[1].id])
    for sameAncestry in [false, true] {
        let a = record(.attended, parents: [roots[0].id])
        let b = record(.attended, parents: [sameAncestry ? roots[1].id : detour.id])
        let c = record(nil, parents: [a.id]), d = record(.lateCancellation, parents: [b.id])
        let history = roots + (sameAncestry ? [] : [detour]) + [a, b, c, d]
        for order in [history, history.reversed()] {
            let review = try #require(LedgerProjection.outcomes(order)[visit])
            #expect(review.needsResolution && review.headIDs == [c.id, d.id])
            #expect(review.decision?.kind == (sameAncestry ? .attended : .noShow))
        }
    }
    // One writer knows both original IDs, the other only the already corrected copy.
    let corrected = record(.attended, parents: [roots[0].id])
    let x = record(.professionalCancellation, parents: [corrected.id, roots[1].id])
    let y = record(.professionalCancellation, parents: [corrected.id])
    let e = record(.lateCancellation, parents: [x.id]), f = record(nil, parents: [y.id])
    let withDuplicateParent = roots + [corrected, x, y, e, f]
    for order in [withDuplicateParent, withDuplicateParent.reversed()] {
        let review = try #require(LedgerProjection.outcomes(order)[visit])
        #expect(review.needsResolution && review.headIDs == [e.id, f.id])
        #expect(review.decision?.kind == .professionalCancellation)
    }
    let receipt = UUID()
    for pair in [[record(.attended, payment: .prepaid(receipt)), record(.attended, payment: .prepaid(UUID()))],
                 [record(.attended), record(.attended, waived: true)]] {
        let a = record(nil, parents: [pair[0].id]), b = record(.noShow, parents: [pair[1].id])
        let review = try #require(LedgerProjection.outcomes(pair + [a, b])[visit])
        #expect(review.needsResolution && review.decision == nil && review.headIDs == [a.id, b.id])
    }
}

@Test func concurrentRefundsAcrossReceiptsRequireAnAccountWideChoice() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Casey Example")
    let another = try store.addClient(name: "Jamie Example")
    let purchase = SessionPurchase(date: practice.date, sessions: 1, amount: 8_000)
    let firstReceipt = try store.recordPurchase(purchase, clientID: client.id)
    let secondReceipt = try store.recordPurchase(purchase, clientID: client.id)
    let otherReceipt = try store.recordPurchase(purchase, clientID: another.id)
    let earlier = try store.refundPurchase(firstReceipt, on: practice.date, sessions: 0, amount: 500)
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    try store.recordAttendance(.init(.attended), appointmentID: visit.id)
    let peer = try practice.peer()
    let other = try peer.open()
    let first = try store.refundPurchase(firstReceipt, on: practice.date, sessions: 1, amount: 7_500)
    let second = try other.refundPurchase(secondReceipt, on: practice.date, sessions: 1, amount: 8_000)
    let local = try store.ledgerHistory()
    let remote = try other.ledgerHistory()
    try store.replayLedgerEntries(remote)
    try other.replayLedgerEntries(local.reversed())
    let heads: Set<UUID> = [first, second]
    for replica in [store, other] {
        let firstState = try replica.refundState(purchaseID: firstReceipt)
        let secondState = try replica.refundState(purchaseID: secondReceipt)
        #expect(firstState.needsResolution && secondState.needsResolution)
        #expect(firstState.headIDs == heads && secondState.headIDs == heads)
        #expect(Set(firstState.applied.keys) == [earlier] && secondState.applied.isEmpty)
        #expect(try replica.sessionBalance(for: client.id).remainingQuarterUnits == 4)
        #expect(try replica.dailyValue(on: practice.date).paymentsCollected == 23_500)
    }
    #expect(throws: AttendanceError.outcomeChanged) {
        try store.resolveRefunds(purchaseID: firstReceipt, expectedHeads: [first], keeping: [earlier, first])
    }
    #expect(throws: AttendanceError.refundExceedsAvailable) {
        try store.resolveRefunds(purchaseID: firstReceipt, expectedHeads: heads, keeping: [earlier, first, second])
    }
    #expect(try store.refundState(purchaseID: firstReceipt).headIDs == heads)
    let unrelatedRefund = try store.refundPurchase(otherReceipt, on: practice.date, sessions: 1, amount: 8_000)
    let foreignParent = LedgerEntry(clientID: client.id, recordedAt: visit.time.end, fact: .refund(.init(
        purchaseID: firstReceipt, date: practice.date, sessions: 0, amount: 1, predecessors: [unrelatedRefund])))
    #expect(throws: AttendanceError.invalidEntry) { try store.replayLedgerEntries([foreignParent]) }
    try store.resolveRefunds(purchaseID: firstReceipt, expectedHeads: heads, keeping: [earlier, second])
    try store.resolveRefunds(purchaseID: firstReceipt, expectedHeads: heads, keeping: [earlier, second])
    let history = try store.ledgerHistory()
    try other.replayLedgerEntries(history.reversed())
    try other.replayLedgerEntries(history)
    for replica in [store, other] {
        #expect(try !replica.refundState(purchaseID: secondReceipt).needsResolution)
        #expect(try Set(replica.refundState(purchaseID: firstReceipt).applied.keys) == [earlier])
        #expect(try Set(replica.refundState(purchaseID: secondReceipt).applied.keys) == [second])
        #expect(try replica.sessionBalance(for: client.id).remainingQuarterUnits == 0)
        #expect(try replica.dailyValue(on: practice.date).paymentsCollected == 7_500)
        #expect(Set(try replica.ledgerHistory().map(\.id)).isSuperset(of: heads))
    }
}

@Test func validSequentialRefundsStaySettledAfterLaterAttendance() throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Casey Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 8_000)
    let first = try store.recordPurchase(receipt, clientID: client.id)
    let second = try store.recordPurchase(receipt, clientID: client.id)
    try store.refundPurchase(first, on: practice.date, sessions: 1, amount: 7_000)
    try store.refundPurchase(second, on: practice.date, sessions: 1, amount: 7_000)
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    try store.recordAttendance(.init(.attended), appointmentID: visit.id)
    // An amount-only refund can still settle despite a subsequent generic attendance debit.
    try store.refundPurchase(first, on: practice.date, sessions: 0, amount: 1_000)
    #expect(try store.sessionBalance(for: client.id) == SessionBalance(purchased: 2, refunded: 2, usedQuarterUnits: 4))
    #expect(try !store.refundState(purchaseID: second).needsResolution)
    #expect(try store.dailyValue(on: practice.date).paymentsCollected == 1_000)
}

@Test(arguments: [false, true]) func laterCreditCannotSettleConcurrentRefunds(hadSpareCredit: Bool) throws {
    let practice = LedgerPractice()
    let store = try practice.open()
    let client = try store.addClient(name: "Robin Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 8_000)
    let first = try store.recordPurchase(receipt, clientID: client.id)
    let second = try store.recordPurchase(receipt, clientID: client.id)
    if hadSpareCredit { try store.recordPurchase(receipt, clientID: client.id) }
    let booking = try store.book(clientID: client.id, at: practice.time(540))
    try store.recordAttendance(.init(.attended), appointmentID: booking.id)
    let peer = try practice.peer()
    let other = try peer.open()
    let a = try store.refundPurchase(first, on: practice.date, sessions: 1, amount: 8_000)
    let b = try other.refundPurchase(second, on: practice.date, sessions: 1, amount: 8_000)
    let branch = try store.ledgerHistory()
    try store.replayLedgerEntries(other.ledgerHistory().reversed())
    #expect(try store.refundState(purchaseID: first).needsResolution == !hadSpareCredit)
    // This replica already saw both claims. Its peer receives the extra credit first.
    let laterReceipt = try store.recordPurchase(receipt, clientID: client.id)
    let deposit = try #require(store.ledgerHistory().first { $0.id == laterReceipt })
    try other.replayLedgerEntries([deposit])
    try other.replayLedgerEntries(branch.reversed())
    for replica in [store, other] {
        let review = try replica.refundState(purchaseID: first)
        #expect(review.headIDs == [a, b] && review.needsResolution == !hadSpareCredit)
        #expect(try replica.sessionBalance(for: client.id).refunded == (hadSpareCredit ? 2 : 0))
        #expect(try replica.dailyValue(on: practice.date).paymentsCollected == (hadSpareCredit ? 16_000 : 24_000))
    }
    if !hadSpareCredit {
        // The owner can now explicitly allocate the later credit to both claims.
        try store.resolveRefunds(purchaseID: first, expectedHeads: [a, b], keeping: [a, b])
        try other.replayLedgerEntries(store.ledgerHistory().reversed())
        #expect(try !other.refundState(purchaseID: second).needsResolution)
        #expect(try other.sessionBalance(for: client.id).refunded == 2)
    }
}

@Test func legacyConcurrentRefundsCannotDrawOnUnobservedReceipts() {
    let receipts = [UUID(), UUID(), UUID()]
    let client = UUID()
    let receipt = SessionPurchase(date: "2026-11-18", sessions: 1, amount: 8_000)
    let claims = receipts.prefix(2).map { id in
        LedgerEntry(clientID: client, recordedAt: .now, fact: .refund(.init(purchaseID: id, date: receipt.date, sessions: 1, amount: 8_000)))
    }
    for count in [2, 3] {
        let purchases = Dictionary(uniqueKeysWithValues: receipts.prefix(count).map { ($0, receipt) })
        for order in [claims, claims.reversed()] {
            let conflict = LedgerProjection.accountRefunds(purchases: purchases, eligibleSessions: count - 1, entries: order)
            #expect(conflict.needsResolution && conflict.applied.isEmpty && conflict.headIDs == Set(claims.map(\.id)))
            let compatible = LedgerProjection.accountRefunds(purchases: purchases, eligibleSessions: count, entries: order)
            #expect(!compatible.needsResolution && compatible.sessions == 2)
        }
    }
}

@Test(arguments: [false, true]) func independentlyRecordedAttendanceCanDisputeConcurrentRefunds(cashAfterMerge: Bool) throws {
    let practice = LedgerPractice()
    let first = try practice.open()
    let client = try first.addClient(name: "Jordan Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 6_000)
    let a = try first.recordPurchase(receipt, clientID: client.id)
    let b = try first.recordPurchase(receipt, clientID: client.id)
    let booking = try first.book(clientID: client.id, at: practice.time(540))
    let refundPeer = try practice.peer(), attendancePeer = try practice.peer()
    let second = try refundPeer.open(), attendee = try attendancePeer.open()
    let x = try first.refundPurchase(a, on: practice.date, sessions: 1, amount: 5_500)
    let y = try second.refundPurchase(b, on: practice.date, sessions: 1, amount: 6_000)
    var heads: Set<UUID> = [x, y]
    var settled: Set<UUID> = []
    if cashAfterMerge {
        try first.replayLedgerEntries(second.ledgerHistory())
        let cash = try first.refundPurchase(a, on: practice.date, sessions: 0, amount: 500)
        heads = [cash]
        settled = [cash]
    }
    try attendee.recordAttendance(.init(.attended), appointmentID: booking.id)
    let left = try first.ledgerHistory(), right = try second.ledgerHistory(), visit = try attendee.ledgerHistory()
    try second.replayLedgerEntries(visit + left)
    try first.replayLedgerEntries(right.reversed() + visit)
    let later = try first.recordPurchase(receipt, clientID: client.id)
    try second.replayLedgerEntries(first.ledgerHistory().filter { $0.id == later })
    try attendee.replayLedgerEntries(first.ledgerHistory().reversed())
    for replica in [first, second, attendee] {
        let review = try replica.refundState(purchaseID: a)
        #expect(review.headIDs == heads && review.needsResolution && Set(review.applied.keys) == settled)
        #expect(try replica.sessionBalance(for: client.id).refunded == 0)
    }
    try first.resolveRefunds(purchaseID: a, expectedHeads: heads, keeping: settled.union([x]))
    try second.replayLedgerEntries(first.ledgerHistory())
    #expect(try !second.refundState(purchaseID: a).needsResolution)
    #expect(try second.sessionBalance(for: client.id).refunded == 1)
}

@Test func refundsAfterAChargeWasReversedUseTheCorrectedBalance() throws {
    let practice = LedgerPractice(), store = try practice.open()
    let client = try store.addClient(name: "Jamie Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 4, amount: 24_000)
    let purchase = try store.recordPurchase(receipt, clientID: client.id)
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    let charge = UUID()
    try store.recordAttendance(.init(.attended), appointmentID: visit.id, id: charge)
    try store.refundPurchase(purchase, on: practice.date, sessions: 1, amount: 6_000)
    try store.correctAttendance(appointmentID: visit.id, expectedHeads: [charge], replacement: nil, note: "Cleared")
    let peer = try practice.peer(), other = try peer.open()
    try store.refundPurchase(purchase, on: practice.date, sessions: 1, amount: 6_000)
    try other.refundPurchase(purchase, on: practice.date, sessions: 2, amount: 12_000)
    try store.replayLedgerEntries(other.ledgerHistory().reversed())
    let review = try store.refundState(purchaseID: purchase)
    #expect(!review.needsResolution && review.sessions == 4 && review.amount == 24_000)
}

@Test(arguments: [false, true]) func mergedCompatibleRefundsSurviveLaterAttendance(addCredit: Bool) throws {
    let practice = LedgerPractice(), store = try practice.open()
    let client = try store.addClient(name: "Casey Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 6_000)
    let a = try store.recordPurchase(receipt, clientID: client.id)
    let b = try store.recordPurchase(receipt, clientID: client.id)
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    let peer = try practice.peer(), other = try peer.open()
    let left = try store.refundPurchase(a, on: practice.date, sessions: 1, amount: 6_000)
    let right = try other.refundPurchase(b, on: practice.date, sessions: 1, amount: 6_000)
    try store.replayLedgerEntries(other.ledgerHistory())
    #expect(try store.sessionBalance(for: client.id).refunded == 2)
    if addCredit { try store.recordPurchase(receipt, clientID: client.id) }
    try store.recordAttendance(.init(.attended), appointmentID: visit.id)
    try other.replayLedgerEntries(store.ledgerHistory().reversed())
    for replica in [store, other] {
        let state = try replica.refundState(purchaseID: a)
        #expect(!state.needsResolution && state.headIDs == [left, right])
        #expect(try replica.sessionBalance(for: client.id) == SessionBalance(purchased: addCredit ? 3 : 2, refunded: 2, usedQuarterUnits: 4))
        #expect(try replica.dailyValue(on: practice.date).paymentsCollected == (addCredit ? 6_000 : 0))
    }
}

@Test func independentRefundKeepsItsCreditWhenOtherBranchesCompete() throws {
    let practice = LedgerPractice(), first = try practice.open()
    let client = try first.addClient(name: "Casey Example")
    let one = SessionPurchase(date: practice.date, sessions: 1, amount: 6_000)
    let morning = try first.book(clientID: client.id, at: practice.time(540))
    let afternoon = try first.book(clientID: client.id, at: practice.time(720))
    let separate = try practice.peer(), third = try separate.open()
    try first.recordPurchase(one, clientID: client.id)
    let branch = try practice.peer(), second = try branch.open()
    let a = try first.recordPurchase(one, clientID: client.id)
    let b = try second.recordPurchase(one, clientID: client.id)
    try first.recordAttendance(.init(.attended), appointmentID: morning.id)
    try second.recordAttendance(.init(.attended), appointmentID: afternoon.id)
    let x = try first.refundPurchase(a, on: practice.date, sessions: 1, amount: 6_000)
    let y = try second.refundPurchase(b, on: practice.date, sessions: 1, amount: 6_000)
    let c = try third.recordPurchase(.init(date: practice.date, sessions: 3, amount: 18_000), clientID: client.id)
    let z = try third.refundPurchase(c, on: practice.date, sessions: 1, amount: 6_000)
    let left = try first.ledgerHistory(), right = try second.ledgerHistory(), independent = try third.ledgerHistory()
    try first.replayLedgerEntries(right)
    #expect(try first.refundState(purchaseID: a).needsResolution)
    try first.replayLedgerEntries(independent)
    try second.replayLedgerEntries(independent + left)
    try third.replayLedgerEntries((right + left).reversed())
    for replica in [first, second, third] {
        let state = try replica.refundState(purchaseID: c)
        #expect(state.needsResolution && state.headIDs == [x, y, z])
        #expect(Set(state.applied.keys) == [z])
        #expect(try replica.sessionBalance(for: client.id).refunded == 1)
    }
}

@Test func aRefundWaitingForItsFundingFencesNewRefundsForThatClient() throws {
    let practice = LedgerPractice(), source = try practice.open()
    let client = try source.addClient(name: "Taylor Example")
    let another = try source.addClient(name: "Morgan Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 6_000)
    let a = try source.recordPurchase(receipt, clientID: client.id)
    let independent = try source.recordPurchase(receipt, clientID: another.id)
    let peer = try practice.peer(), receiving = try peer.open()
    let extra = try source.recordPurchase(receipt, clientID: client.id)
    let refund = try source.refundPurchase(a, on: practice.date, sessions: 1, amount: 5_500)
    let history = try source.ledgerHistory()
    let entry = try #require(history.first { $0.id == refund })
    try receiving.replayLedgerEntries([entry, entry])
    let waiting = try receiving.refundState(purchaseID: a)
    #expect(waiting.hasPendingOperations && waiting.headIDs == [refund] && waiting.applied.isEmpty)
    #expect(throws: AttendanceError.outcomeNeedsReview) {
        try receiving.previewRefund(purchaseID: a, on: practice.date, sessions: 1, amount: 6_000)
    }
    let counts = try peer.ledgerCounts()
    #expect(throws: AttendanceError.outcomeNeedsReview) {
        try receiving.refundPurchase(a, on: practice.date, sessions: 1, amount: 6_000)
    }
    // A duplicate of the pending refund is a successful retry.
    #expect(try receiving.refundPurchase(a, on: practice.date, sessions: 1, amount: 5_500, id: refund) == refund)
    #expect(try peer.ledgerCounts() == counts)
    try receiving.refundPurchase(independent, on: practice.date, sessions: 1, amount: 6_000)
    try receiving.replayLedgerEntries(history.filter { $0.id == extra })
    #expect(try receiving.refundState(purchaseID: a) == source.refundState(purchaseID: a))
    try receiving.refundPurchase(a, on: practice.date, sessions: 0, amount: 500)
    #expect(try receiving.refundState(purchaseID: a).amount == 6_000)
}

@Test(arguments: [false, true], [false, true])
func refundResolutionWaitsForTheCreditThatAuthorizedIt(reverseCharge: Bool, legacy: Bool) throws {
    let practice = LedgerPractice(), store = try practice.open()
    let client = try store.addClient(name: "Jordan Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 6_000)
    let a = try store.recordPurchase(receipt, clientID: client.id)
    let b = try store.recordPurchase(receipt, clientID: client.id)
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    let charge = UUID()
    try store.recordAttendance(.init(.attended), appointmentID: visit.id, id: charge)
    let peer = try practice.peer(), other = try peer.open()
    let x = try store.refundPurchase(a, on: practice.date, sessions: 1, amount: 6_000)
    let y = try other.refundPurchase(b, on: practice.date, sessions: 1, amount: 6_000)
    try store.replayLedgerEntries(other.ledgerHistory())
    try other.replayLedgerEntries(store.ledgerHistory())
    let funding = UUID()
    if reverseCharge {
        try store.correctAttendance(appointmentID: visit.id, expectedHeads: [charge], replacement: nil, note: "Visit cleared", id: funding)
    } else {
        try store.recordPurchase(receipt, clientID: client.id, id: funding)
    }
    try store.resolveRefunds(purchaseID: a, expectedHeads: [x, y], keeping: [x, y])
    let history = try store.ledgerHistory()
    let choice = try #require(history.first { if case .resolveRefunds = $0.fact { true } else { false } })
    let received = legacy ? LedgerEntry(id: choice.id, clientID: client.id, recordedAt: choice.recordedAt,
        fact: .resolveRefunds(.init(purchaseID: a, predecessors: [x, y], keeping: [x, y]))) : choice
    try other.replayLedgerEntries([received, received])
    let waiting = try other.refundState(purchaseID: a)
    #expect(waiting.needsResolution && waiting.headIDs == [choice.id])
    #expect(try other.sessionBalance(for: client.id).refunded == 0)
    if !legacy {
        #expect(waiting.hasPendingOperations)
        let counts = try peer.ledgerCounts()
        #expect(throws: AttendanceError.outcomeChanged) {
            try other.resolveRefunds(purchaseID: a, expectedHeads: [x, y], keeping: [x])
        }
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try other.resolveRefunds(purchaseID: a, expectedHeads: [choice.id], keeping: [x])
        }
        // Retrying the exact observed decision makes no new ledger or outbox entry.
        try other.resolveRefunds(purchaseID: a, expectedHeads: [x, y], keeping: [x, y])
        #expect(try peer.ledgerCounts() == counts)
    }
    try other.replayLedgerEntries(history.filter { $0.id == funding })
    let funded = try other.refundState(purchaseID: a)
    #expect(!funded.hasPendingOperations && !funded.needsResolution && funded.headIDs == [choice.id])
    #expect(try other.sessionBalance(for: client.id).remainingQuarterUnits == 0)
    try other.recordPurchase(receipt, clientID: client.id)
    try other.resolveRefunds(purchaseID: a, expectedHeads: [x, y], keeping: [x, y])
    let later = try other.book(clientID: client.id, at: practice.time(720))
    try other.recordAttendance(.init(.attended), appointmentID: later.id)
    let backup = peer.directory.appending(path: "Refund practice.json")
    _ = try other.exportBackup(to: backup)
    let destination = LedgerPractice(), recovered = try destination.open()
    try recovered.restoreBackup(recovered.previewRestore(from: backup))
    #expect(try recovered.ledgerHistory() == other.ledgerHistory())
    #expect(try recovered.sessionBalance(for: client.id) == other.sessionBalance(for: client.id))
    #expect(try recovered.refundState(purchaseID: a) == other.refundState(purchaseID: a))
}

@Test(arguments: [1, 32]) func manyOverlappingRefundPoolsPreserveIndependentCredit(sharedSessions: Int) throws {
    let client = UUID(), shared = UUID(), independent = UUID()
    let date = "2026-11-25"
    let receipt = SessionPurchase(date: date, sessions: 1, amount: 6_000)
    let time = try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
    let attended = AttendanceDecision(input: .init(.attended), scheduled: time, regularValue: 6_000,
                                      guestValue: 0, guestUsage: .none, policyRevision: nil)
    var purchases = [shared: SessionPurchase(date: date, sessions: sharedSessions, amount: sharedSessions * 6_000), independent: receipt]
    var entries: [LedgerEntry] = [], charges: Set<UUID> = []
    for _ in 0..<32 {
        let id = UUID(), pool: Set<UUID> = [id, shared]
        purchases[id] = receipt
        let charge = LedgerEntry(clientID: client, recordedAt: time.end, fact: .outcome(.init(appointmentID: UUID(),
            decision: attended, refundContext: .init(purchases: pool, appliedRefunds: []))))
        charges.insert(charge.id)
        entries.append(charge)
        entries.append(.init(clientID: client, recordedAt: time.end, fact: .refund(.init(purchaseID: id, date: date,
            sessions: 1, amount: 6_000, funding: .init(purchases: pool, charges: [charge.id])))))
    }
    let separate = LedgerEntry(clientID: client, recordedAt: time.end, fact: .refund(.init(purchaseID: independent, date: date,
        sessions: 1, amount: 6_000, funding: .init(purchases: [independent], charges: []))))
    entries.append(separate)
    for order in [entries, entries.reversed()] {
        let state = LedgerProjection.accountRefunds(purchases: purchases, eligibleSessions: sharedSessions + 1,
                                                   entries: order, settledChargeIDs: charges)
        #expect(state.needsResolution == (sharedSessions == 1))
        #expect(state.applied[separate.id] != nil)
        #expect(state.sessions == (sharedSessions == 1 ? 1 : 33))
    }
}

@Test(arguments: [1, 2]) func independentAttendanceUsesOnlyTheExtraCreditItsWriterSaw(visitCount: Int) throws {
    let practice = LedgerPractice(), left = try practice.open()
    let client = try left.addClient(name: "Jordan Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 6_000)
    let a = try left.recordPurchase(receipt, clientID: client.id)
    let b = try left.recordPurchase(receipt, clientID: client.id)
    let bookings = try [540, 720].map { try left.book(clientID: client.id, at: practice.time($0)) }
    let refundPeer = try practice.peer(), right = try refundPeer.open()
    let attendancePeer = try practice.peer(), visits = try attendancePeer.open()
    try left.refundPurchase(a, on: practice.date, sessions: 1, amount: 6_000)
    try right.refundPurchase(b, on: practice.date, sessions: 1, amount: 6_000)
    try visits.recordPurchase(receipt, clientID: client.id)
    for booking in bookings.prefix(visitCount) {
        try visits.recordAttendance(.init(.attended), appointmentID: booking.id)
    }
    // This receipt was unavailable for both the attendance and the refund decisions.
    try visits.recordPurchase(receipt, clientID: client.id)
    try right.replayLedgerEntries(left.ledgerHistory() + visits.ledgerHistory())
    try left.replayLedgerEntries(right.ledgerHistory().reversed())
    for store in [left, right] {
        #expect(try store.refundState(purchaseID: a).needsResolution == (visitCount == 2))
        #expect(try store.sessionBalance(for: client.id).refunded == (visitCount == 2 ? 0 : 2))
    }
}

@Test func independentRefundPreservesAnExplicitChoiceAndOppositeChoicesStillConflict() throws {
    let practice = LedgerPractice(), store = try practice.open()
    let client = try store.addClient(name: "Avery Example")
    let thirdPeer = try practice.peer(), independent = try thirdPeer.open()
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 6_000)
    let a = try store.recordPurchase(receipt, clientID: client.id)
    let b = try store.recordPurchase(receipt, clientID: client.id)
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    try store.recordAttendance(.init(.attended), appointmentID: visit.id)
    let peer = try practice.peer(), other = try peer.open()
    let x = try store.refundPurchase(a, on: practice.date, sessions: 1, amount: 6_000)
    let y = try other.refundPurchase(b, on: practice.date, sessions: 1, amount: 6_000)
    try store.replayLedgerEntries(other.ledgerHistory())
    try other.replayLedgerEntries(store.ledgerHistory())
    try store.recordPurchase(receipt, clientID: client.id)
    try store.resolveRefunds(purchaseID: a, expectedHeads: [x, y], keeping: [x, y])
    let d = try independent.recordPurchase(receipt, clientID: client.id)
    let z = try independent.refundPurchase(d, on: practice.date, sessions: 1, amount: 6_000)
    try store.replayLedgerEntries(independent.ledgerHistory())
    #expect(try !store.refundState(purchaseID: a).needsResolution)
    #expect(try store.sessionBalance(for: client.id).refunded == 3)
    try other.resolveRefunds(purchaseID: b, expectedHeads: [x, y], keeping: [y])
    try store.replayLedgerEntries(other.ledgerHistory())
    try other.replayLedgerEntries(store.ledgerHistory().reversed())
    for replica in [store, other] {
        #expect(try replica.refundState(purchaseID: a).needsResolution)
        #expect(try replica.refundState(purchaseID: a).applied.isEmpty)
        #expect(try Set(replica.refundState(purchaseID: d).applied.keys) == [z])
    }
}

@Test(arguments: [false, true]) func concurrentlySpentResolutionCreditAllowsANewOwnerChoice(withCashRefund: Bool) throws {
    let practice = LedgerPractice(), store = try practice.open()
    let client = try store.addClient(name: "Casey Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 6_000)
    let a = try store.recordPurchase(receipt, clientID: client.id)
    let b = try store.recordPurchase(receipt, clientID: client.id)
    let morning = try store.book(clientID: client.id, at: practice.time(540))
    let afternoon = try store.book(clientID: client.id, at: practice.time(720))
    try store.recordAttendance(.init(.attended), appointmentID: morning.id)
    let peer = try practice.peer(), other = try peer.open()
    let x = try store.refundPurchase(a, on: practice.date, sessions: 1, amount: 5_500)
    let y = try other.refundPurchase(b, on: practice.date, sessions: 1, amount: 6_000)
    try store.replayLedgerEntries(other.ledgerHistory())
    try store.recordPurchase(receipt, clientID: client.id)
    try other.replayLedgerEntries(store.ledgerHistory())
    try store.resolveRefunds(purchaseID: a, expectedHeads: [x, y], keeping: [x, y])
    var keep: Set<UUID> = [x]
    if withCashRefund {
        keep.insert(try store.refundPurchase(a, on: practice.date, sessions: 0, amount: 500))
    }
    try other.recordAttendance(.init(.attended), appointmentID: afternoon.id)
    try store.replayLedgerEntries(other.ledgerHistory())
    try other.replayLedgerEntries(store.ledgerHistory().reversed())
    for replica in [store, other] {
        #expect(try replica.refundState(purchaseID: a).needsResolution)
        #expect(try replica.sessionBalance(for: client.id).refunded == 0)
    }
    let disputed = try store.refundState(purchaseID: a)
    try store.resolveRefunds(purchaseID: a, expectedHeads: disputed.headIDs, keeping: keep)
    try other.replayLedgerEntries(store.ledgerHistory().reversed())
    try other.recordPurchase(receipt, clientID: client.id)
    try store.replayLedgerEntries(other.ledgerHistory())
    for replica in [store, other] {
        #expect(try !replica.refundState(purchaseID: a).needsResolution)
        #expect(try Set(replica.refundState(purchaseID: a).applied.keys) == keep)
        #expect(try replica.sessionBalance(for: client.id).refunded == 1)
    }
}

@Test(arguments: [false, true]) func duplicateVisitKeepsItsIndependentRefundClaim(independentIDFirst: Bool) throws {
    let practice = LedgerPractice(), left = try practice.open()
    let client = try left.addClient(name: "Riley Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 6_000)
    let a = try left.recordPurchase(receipt, clientID: client.id)
    let b = try left.recordPurchase(receipt, clientID: client.id)
    let visit = try left.book(clientID: client.id, at: practice.time(540))
    let refundPeer = try practice.peer(), right = try refundPeer.open()
    let attendancePeer = try practice.peer(), attendee = try attendancePeer.open()
    let x = try left.refundPurchase(a, on: practice.date, sessions: 1, amount: 6_000)
    let y = try right.refundPurchase(b, on: practice.date, sessions: 1, amount: 6_000)
    try left.replayLedgerEntries(right.ledgerHistory())
    let low = try #require(UUID(uuidString: "10000000-0000-0000-0000-000000000000"))
    let high = try #require(UUID(uuidString: "F0000000-0000-0000-0000-000000000000"))
    try left.recordAttendance(.init(.attended), appointmentID: visit.id, id: independentIDFirst ? high : low)
    try attendee.recordAttendance(.init(.attended), appointmentID: visit.id, id: independentIDFirst ? low : high)
    #expect(try left.sessionBalance(for: client.id).refunded == 2)
    let history = try left.ledgerHistory()
    try left.replayLedgerEntries(attendee.ledgerHistory())
    try attendee.replayLedgerEntries(history.reversed())
    for replica in [left, attendee] {
        let state = try replica.refundState(purchaseID: a)
        #expect(state.needsResolution && state.headIDs == [x, y] && state.applied.isEmpty)
        #expect(try replica.sessionBalance(for: client.id) == SessionBalance(purchased: 2, refunded: 0, usedQuarterUnits: 4))
    }
}

@Test(arguments: [false, true]) func correctingActualTimeCannotRefinanceAnIndependentDebit(resolveAttendance: Bool) throws {
    let practice = LedgerPractice(), left = try practice.open()
    let client = try left.addClient(name: "Riley Example")
    let receipt = SessionPurchase(date: practice.date, sessions: 1, amount: 6_000)
    let a = try left.recordPurchase(receipt, clientID: client.id)
    let b = try left.recordPurchase(receipt, clientID: client.id)
    let visit = try left.book(clientID: client.id, at: practice.time(540))
    let refundPeer = try practice.peer(), right = try refundPeer.open()
    let attendancePeer = try practice.peer(), attendee = try attendancePeer.open()
    let x = try left.refundPurchase(a, on: practice.date, sessions: 1, amount: 6_000)
    let y = try right.refundPurchase(b, on: practice.date, sessions: 1, amount: 6_000)
    let debit = UUID(), edit = UUID()
    try attendee.recordAttendance(.init(.attended), appointmentID: visit.id, id: debit)
    let editPeer = try attendancePeer.peer(), editor = try editPeer.open()
    let later = try attendee.recordPurchase(receipt, clientID: client.id)
    try attendee.correctAttendance(appointmentID: visit.id, expectedHeads: [debit],
        replacement: .init(.attended, actual: practice.time(555)), note: "Corrected the visit time", id: edit)
    if resolveAttendance {
        let otherEdit = UUID()
        try editor.correctAttendance(appointmentID: visit.id, expectedHeads: [debit], replacement: .init(.noShow),
                                     note: "Recorded a different outcome", id: otherEdit)
        try attendee.replayLedgerEntries(editor.ledgerHistory())
        try attendee.resolveAttendance(appointmentID: visit.id, expectedHeads: [edit, otherEdit], choosing: edit)
    }
    let changes = try attendee.ledgerHistory()
    let refunds = try right.ledgerHistory()
    try right.replayLedgerEntries(left.ledgerHistory() + changes.reversed())
    try left.replayLedgerEntries(refunds)
    try left.replayLedgerEntries(changes.filter { ![edit, later, debit].contains($0.id) })
    for id in [edit, later, debit] { try left.replayLedgerEntries(changes.filter { $0.id == id }) }
    for replica in [left, right] {
        let state = try replica.refundState(purchaseID: a)
        #expect(state.needsResolution && state.headIDs == [x, y] && state.applied.isEmpty)
        #expect(try replica.sessionBalance(for: client.id) == SessionBalance(purchased: 3, refunded: 0, usedQuarterUnits: 4))
    }
}

@Test func aRefundWaitsForTheAttendanceCorrectionThatReleasedItsCredit() throws {
    let practice = LedgerPractice(), store = try practice.open()
    let client = try store.addClient(name: "Riley Example")
    let receipt = try store.recordPurchase(.init(date: practice.date, sessions: 1, amount: 6_000), clientID: client.id)
    let visit = try store.book(clientID: client.id, at: practice.time(540))
    let debit = UUID(), reversal = UUID()
    try store.recordAttendance(.init(.attended), appointmentID: visit.id, id: debit)
    let peer = try practice.peer(), other = try peer.open()
    try store.correctAttendance(appointmentID: visit.id, expectedHeads: [debit], replacement: nil, note: "Visit cleared", id: reversal)
    let refund = try store.refundPurchase(receipt, on: practice.date, sessions: 1, amount: 6_000)
    let history = try store.ledgerHistory()
    try other.replayLedgerEntries(history.filter { $0.id == refund })
    #expect(try other.sessionBalance(for: client.id) == SessionBalance(purchased: 1, refunded: 0, usedQuarterUnits: 4))
    #expect(try other.dailyValue(on: practice.date).paymentsCollected == 6_000)
    try other.replayLedgerEntries(history.filter { $0.id == reversal })
    #expect(try other.refundState(purchaseID: receipt) == store.refundState(purchaseID: receipt))
    #expect(try other.sessionBalance(for: client.id) == SessionBalance(purchased: 1, refunded: 1, usedQuarterUnits: 0))
}

@Suite struct AttendanceRosterTests {
    @Test func separateDropInAndGuestUseTheReviewedCreditsForThisVisitOnly() throws {
        let f = try SoloReceiptFixture()
        let store = f.store
        try f.buy()
        let host = f.booking.client.id
        let sam = try store.addClient(name: "Sam Example").id
        let offer = try store.packagePurchaseOffer(for: .personal(sam))
        let receipt = try #require(offer.quote(f.single, sessions: 3, date: f.practice.date))
        _ = try store.recordPackagePurchase(receipt, for: .personal(sam), id: UUID())
        let plan = try store.reviewPlannedAttendees(for: .booking(f.booking))
        try store.savePlannedAttendees([], oneTimeDropIns: [
            .init(person: .client(sam), usesOwnSessions: true), .init(person: .guest)
        ], review: plan, id: UUID())
        let before = try f.practice.ledgerCounts()
        let opened = try store.attendanceRosterSession(for: f.booking)
        let split = AttendanceRosterDraft.record([host, sam], guests: 1, separate: [sam])
        let preview = try store.attendanceRosterSession(for: f.booking, reviewing: split, ifCurrent: opened)
        #expect(preview.matchingCredit[host]?.headcount == 2)
        #expect(preview.matchingCredit[host]?.quarterUnits == 8)
        #expect(preview.matchingCredit[sam]?.quarterUnits == 12)
        #expect(try f.practice.ledgerCounts() == before)
        try store.saveAttendanceRoster(split, in: preview)
        let saved = try store.attendanceRosterSession(for: f.booking)
        #expect(saved.saved == preview.proposed)
        #expect(try store.soloPackages(clientID: host).balances == [f.pair: 1])
        #expect(try store.soloPackages(clientID: sam).balances == [f.single: 2])

        let together = AttendanceRosterDraft.record([host, sam], guests: 0, separate: [])
        let change = try store.attendanceRosterSession(for: f.booking, reviewing: together, ifCurrent: saved)
        #expect(change.matchingCredit[host]?.quarterUnits == 8)
        try store.saveAttendanceRoster(together, in: change)
        let reopened = try store.attendanceRosterSession(for: f.booking)
        #expect(reopened.dropIns == opened.dropIns)
        guard case .shared(let decision) = reopened.saved else { Issue.record("Missing attendance"); return }
        #expect(decision.attendeeIDs == [host, sam])
        #expect((decision.guestCount ?? 0) == 0)
        #expect(decision.attendeePayments[sam] == nil)
        #expect(try store.soloPackages(clientID: host).balances == [f.pair: 1])
        #expect(try store.soloPackages(clientID: sam).balances == [f.single: 3])
    }

    @Test func noShowWaitsUntilStartEvenWithPlannedAttendees() throws {
        let f = try SoloReceiptFixture()
        let store = try f.practice.open(on: f.practice.date, minute: 525)
        let plan = try store.reviewPlannedAttendees(for: .booking(f.booking))
        try store.savePlannedAttendees([], oneTimeDropIns: [.init(person: .guest)], review: plan, id: UUID())
        let opened = try store.attendanceRosterSession(for: f.booking)
        let empty = AttendanceRosterDraft.record([], guests: 0)
        let before = try f.practice.ledgerCounts()
        #expect(throws: AttendanceError.noShowBeforeStart) {
            try store.attendanceRosterSession(for: f.booking, reviewing: empty, ifCurrent: opened)
        }
        #expect(throws: AttendanceError.noShowBeforeStart) { try store.saveAttendanceRoster(empty, in: opened) }
        #expect(try f.practice.ledgerCounts() == before)
        #expect(try store.attendanceRosterSession(for: f.booking).saved == .unrecorded)
        let started = try f.practice.open(on: f.practice.date, minute: 540)
        try started.saveAttendanceRoster(empty, in: opened)
        #expect(try f.practice.ledgerCounts() == before.map { $0 + 1 })
        let saved = try #require(started.groupAttendanceReviews()[f.booking.id]?.decision)
        #expect(saved.attendeeIDs.isEmpty && (saved.guestCount ?? 0) == 0)
    }

    @Test func paymentTrackingOffLeavesTheRosterFreeOfCharges() throws {
        let f = try SoloReceiptFixture()
        try f.buy()
        try f.store.setTracksPayments(false)
        let draft = AttendanceRosterDraft.record([f.booking.client.id], guests: 1, separate: [])
        let preview = try f.store.attendanceRosterSession(for: f.booking, reviewing: draft)
        #expect(preview.matchingCredit.isEmpty)
        try f.store.saveAttendanceRoster(draft, in: preview)
        #expect(try f.store.soloPackages(clientID: f.booking.client.id).balances == [f.pair: 2])
        guard case .shared(let saved) = preview.proposed else { Issue.record("Missing attendance"); return }
        #expect(saved.wasRecordedWithPaymentsOff)
    }

    @Test func plannedAbsenceAndNoChargeDropInDoNotIncreaseGroupCharge() throws {
        let f = try SoloReceiptFixture()
        let store = f.store
        let host = f.booking.client.id
        let away = try store.addClient(name: "Blair Example").id
        let free = try store.addClientProfile(name: "Robin Example", details: .init(noCharge: true)).client.id
        let group = try store.createClientGroup(memberIDs: [host, away],
            defaults: GroupDefaults(planID: f.plan.id, duration: 60))
        let visit = try store.book(groupID: group.id, expectedRevisionID: group.revisionID,
                                   at: f.practice.time(600, duration: 60))
        let plan = try store.reviewPlannedAttendees(for: .booking(visit))
        try store.savePlannedAttendees([.client(away)], oneTimeDropIns: [.init(person: .client(free))],
                                       review: plan, id: UUID())
        let draft = AttendanceRosterDraft.record([host, free], guests: 0, separate: [])
        let preview = try store.attendanceRosterSession(for: visit, reviewing: draft)
        #expect(preview.away == [.client(away)])
        #expect(preview.matchingCredit[free] == nil)
        #expect(preview.matchingCredit[host]?.headcount == 1)
        #expect(preview.matchingCredit[host]?.quarterUnits == 0)
        try store.saveAttendanceRoster(draft, in: preview)
        let result = try #require(store.groupAttendanceReviews()[visit.id]?.decision)
        #expect(result.attendeeIDs == [host, free])
        #expect(result.attendeePayments[free] == .noCharge)
        #expect(result.needsPayment)
    }

    @Test(arguments: [true, false], [true, false])
    func staleCorrectionCannotSpendOrReturnCredit(clear: Bool, receivedFromPeer: Bool) throws {
        let f = try SoloReceiptFixture()
        let store = f.store
        let visit = f.booking
        let host = visit.client.id
        let other = try store.addClient(name: "Robin Example")
        for shape in [f.single, f.pair] {
            let offer = try store.packagePurchaseOffer(for: .personal(host))
            let receipt = try #require(offer.quote(shape, sessions: 4, date: f.practice.date))
            _ = try store.recordPackagePurchase(receipt, for: .personal(host), id: UUID())
        }
        let one = AttendanceRosterDraft.record([host], guests: 0)
        let two = AttendanceRosterDraft.record([host, other.id], guests: 0)
        try store.saveAttendanceRoster(one, in: store.attendanceRosterSession(for: visit))
        let old = try store.attendanceRosterSession(for: visit)
        #expect(try store.soloPackages(clientID: host).balances == [f.single: 3, f.pair: 4])
        if receivedFromPeer {
            let oldLedgerIDs = Set(try store.ledgerHistory().map(\.id))
            let peer = try f.practice.peer()
            let writer = try peer.open()
            try writer.saveAttendanceRoster(two, in: writer.attendanceRosterSession(for: visit))
            let incoming = try writer.ledgerHistory().filter { !oldLedgerIDs.contains($0.id) }
            try store.replayLedgerEntries(incoming)
            try store.replayLedgerEntries(incoming)
        } else {
            let writer = try f.practice.open()
            try writer.saveAttendanceRoster(two, in: writer.attendanceRosterSession(for: visit))
        }

        let before = try store.ledgerHistory()
        let counts = try f.practice.ledgerCounts()
        let draft = clear ? AttendanceRosterDraft.clear : one
        #expect(throws: AttendanceError.outcomeChanged) { try store.saveAttendanceRoster(draft, in: old) }
        let review = try store.attendanceRosterSession(for: visit, reviewing: draft)
        guard case .shared(let current) = review.saved else { Issue.record("Expected shared attendance"); return }
        #expect(current.attendeeIDs == [host, other.id])
        #expect(current.purchaseID.flatMap { review.packages[$0] } == f.pair)
        if clear {
            #expect(review.proposed == .unrecorded)
        } else {
            guard case .shared(let proposed) = review.proposed else { Issue.record("Expected a solo charge"); return }
            #expect(proposed.purchaseID.flatMap { review.packages[$0] } == f.single)
        }
        #expect(try store.ledgerHistory() == before)
        #expect(try f.practice.ledgerCounts() == counts)
        #expect(try store.soloPackages(clientID: host).balances == [f.single: 4, f.pair: 3])
        try store.saveAttendanceRoster(draft, in: review)
        #expect(throws: AttendanceError.outcomeChanged) { try store.saveAttendanceRoster(draft, in: review) }
        #expect(try f.practice.ledgerCounts() == counts.map { $0 + 1 })
        #expect(try store.soloPackages(clientID: host).balances == [f.single: clear ? 4 : 3, f.pair: 4])
    }

    @Test func samePeopleWithADifferentPayerInvalidateTheComparison() throws {
        let f = try SoloReceiptFixture()
        try f.buy()
        let store = f.store
        let guest = try store.addClient(name: "Robin Example")
        let people = Set([f.booking.client.id, guest.id])
        let draft = AttendanceRosterDraft.record(people, guests: 0)
        try store.saveAttendanceRoster(draft, in: store.attendanceRosterSession(for: f.booking))
        let previous = try store.attendanceRosterSession(for: f.booking, reviewing: .clear)
        let session = try store.groupAttendanceSession(for: f.booking)
        let change = try store.previewGroupAttendance(people, selfChargingDropIns: [guest.id], in: session)
        _ = try store.saveGroupAttendance(change, in: session)
        let counts = try f.practice.ledgerCounts()
        #expect(throws: AttendanceError.outcomeChanged) { try store.saveAttendanceRoster(.clear, in: previous) }
        #expect(throws: AttendanceError.outcomeChanged) { try store.saveAttendanceRoster(draft, in: previous) }
        let review = try store.attendanceRosterSession(for: f.booking, reviewing: draft)
        guard case .shared(let proposed) = review.proposed else { Issue.record("Missing comparison"); return }
        #expect(proposed.attendeePayments[guest.id] == .needsPayment)
        #expect(try f.practice.ledgerCounts() == counts)
    }

    @Test func unrecordedVisitRemembersSoloRevisionsEvenAfterClear() throws {
        let f = try SoloReceiptFixture()
        let store = f.store
        let first = try store.attendanceRosterSession(for: f.booking)
        let draft = AttendanceRosterDraft.record([f.booking.client.id], guests: 1)
        try store.recordAttendance(.init(.attended), appointmentID: f.booking.id)
        let second = try store.attendanceRosterSession(for: f.booking)
        #expect(throws: AttendanceError.outcomeChanged) { try store.saveAttendanceRoster(draft, in: first) }
        try store.saveAttendanceRoster(.clear, in: second)
        let counts = try f.practice.ledgerCounts()
        #expect(throws: AttendanceError.outcomeChanged) { try store.saveAttendanceRoster(draft, in: first) }
        #expect(throws: AttendanceError.outcomeChanged) { try store.saveAttendanceRoster(.clear, in: second) }
        #expect(try f.practice.ledgerCounts() == counts)
    }

    @Test func interruptedSoloReplacementReturnsNoCreditUntilRetry() throws {
        let f = try SoloReceiptFixture()
        try f.buy()
        let store = f.store
        let host = f.booking.client.id
        let draft = AttendanceRosterDraft.record([host], guests: 1)
        try store.recordAttendance(.init(.attended), appointmentID: f.booking.id)
        let review = try store.attendanceRosterSession(for: f.booking, reviewing: draft)
        let before = try f.practice.ledgerCounts()
        let ledger = try store.ledgerHistory()
        let queue = try DatabaseQueue(path: f.practice.database.path)
        try queue.write { db in
            try db.execute(sql: """
                CREATE TRIGGER fail_second_write BEFORE INSERT ON ledger_outbox
                WHEN (SELECT COUNT(*) FROM ledger_outbox) > \(before[1])
                BEGIN SELECT RAISE(ABORT, 'interrupt replacement'); END
                """)
        }
        #expect(throws: DatabaseError.self) { try store.saveAttendanceRoster(draft, in: review) }
        #expect(try f.practice.ledgerCounts() == before)
        #expect(try store.ledgerHistory() == ledger)
        #expect(try store.soloPackages(clientID: host).balances == [f.pair: 1])
        try queue.write { try $0.execute(sql: "DROP TRIGGER fail_second_write") }
        try store.saveAttendanceRoster(draft, in: review)
        #expect(try store.attendanceRosterSession(for: f.booking).saved == review.proposed)
        #expect(try store.soloPackages(clientID: host).balances == [f.pair: 1])
        #expect(try f.practice.ledgerCounts() == before.map { $0 + 2 })
    }

    @Test func aDifferentChargeAfterComparisonRequiresAnotherReview() throws {
        let f = try SoloReceiptFixture()
        let draft = AttendanceRosterDraft.record([f.booking.client.id], guests: 1)
        let comparison = try f.store.attendanceRosterSession(for: f.booking, reviewing: draft)
        try f.buy()
        let counts = try f.practice.ledgerCounts()
        #expect(throws: AttendanceError.outcomeChanged) { try f.store.saveAttendanceRoster(draft, in: comparison) }
        #expect(try f.practice.ledgerCounts() == counts)
        let updated = try f.store.attendanceRosterSession(for: f.booking, reviewing: draft)
        #expect(comparison.proposed != updated.proposed)
        try f.store.saveAttendanceRoster(draft, in: updated)
        #expect(try f.store.soloPackages(clientID: f.booking.client.id).balances == [f.pair: 1])
    }

    @Test func planAndBookingRevisionsMatterButUnrelatedEditsDoNot() throws {
        let f = try SoloReceiptFixture()
        let store = f.store
        let draft = AttendanceRosterDraft.record([f.booking.client.id], guests: 0)
        let first = try store.attendanceRosterSession(for: f.booking)
        let plan = try store.reviewPlannedAttendees(for: .booking(f.booking))
        try store.savePlannedAttendees([], oneTimeDropIns: [.init(person: .guest)], review: plan, id: UUID())
        #expect(throws: AttendanceError.outcomeChanged) { try store.saveAttendanceRoster(draft, in: first) }
        let comparison = try store.attendanceRosterSession(for: f.booking, reviewing: draft)
        #expect(comparison.dropIns.count == 1)
        try store.move(appointmentID: f.booking.id, to: f.practice.time(600, duration: 60))
        try store.move(appointmentID: f.booking.id, to: f.booking.time)
        #expect(throws: AttendanceError.outcomeChanged) { try store.saveAttendanceRoster(draft, in: comparison) }
        let latest = try store.attendanceRosterSession(for: f.booking, reviewing: draft)
        _ = try store.addClient(name: "Unrelated Example")
        try store.saveAttendanceRoster(draft, in: latest)
        #expect(try store.attendanceRosterSession(for: f.booking).saved == latest.proposed)
    }
}
