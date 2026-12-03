import Foundation
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloRecurringAttendanceTests {
    @Test func aNewStopDisputeFencesTheBookedSoloPreviewAndSaveWithoutDebitingCredit() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        try fixture.receiveFirstStop(in: store)
        let booking = try store.bookStandingVisit(slotID: fixture.slot.id, on: Fixture.time("2026-12-03").start)
        let bookingHeads = try #require(try store.bookingStates().first { $0.id == booking.id }).headIDs
        let input = AttendanceInput(.attended)
        let earlier = try store.previewAttendance(input, appointmentID: booking.id)
        let decision = try #require(earlier.proposed)
        #expect(decision.packagePayment?.purchaseID == fixture.purchaseID)
        let ledger = try store.ledgerHistory()
        let history = try store.bookingHistory(appointmentID: booking.id)

        try fixture.receiveSecondStop(in: store)
        #expect(try store.groupAttendanceSession(for: booking).scheduledDropIns.isEmpty)
        #expect(throws: AttendanceError.attendeesNeedReview) {
            try store.previewAttendance(input, appointmentID: booking.id)
        }
        let id = UUID()
        #expect(throws: AttendanceError.attendeesNeedReview) {
            try store.recordAttendance(input, appointmentID: booking.id, expectedBookingHeads: bookingHeads,
                                       expectedDecision: decision, id: id)
        }
        #expect(try store.ledgerHistory() == ledger)
        #expect(try store.bookingHistory(appointmentID: booking.id) == history)
        #expect(try store.soloPackages(clientID: fixture.host.id).balances == [fixture.single: 1])

        _ = try store.resolveRecurringAttendeeStop(for: fixture.plan.operation.id, keeping: fixture.before.operation.id,
            expectedHeads: [fixture.before.operation.id, fixture.after.operation.id], binding: fixture.binding)
        try store.recordAttendance(input, appointmentID: booking.id, expectedBookingHeads: bookingHeads,
                                   expectedDecision: decision, id: id)
        #expect(try store.soloPackages(clientID: fixture.host.id).balances == [fixture.single: 0])
    }

    @Test(arguments: [false, true])
    func quickSoloAttendanceRollsBackAnAffectedProposalAndAllowsALaterDate(useSelectedVisit: Bool) throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        try fixture.receiveFirstStop(in: store)
        try fixture.receiveSecondStop(in: store)
        let held = try fixture.visit("2026-12-03")
        let input = AttendanceInput(.attended)
        let ledger = try store.ledgerHistory()
        if useSelectedVisit {
            #expect(throws: AttendanceError.attendeesNeedReview) {
                try store.saveStandingAttendance(input, for: held)
            }
        } else {
            #expect(throws: AttendanceError.attendeesNeedReview) {
                try store.recordStandingAttendance(input, slotID: fixture.slot.id, on: Fixture.time("2026-12-03").start)
            }
        }
        #expect(try store.bookingHistory(appointmentID: held.id).isEmpty)
        #expect(try store.pendingBookingSyncOperations(for: fixture.binding).isEmpty)
        #expect(try store.ledgerHistory() == ledger)

        let clear = try fixture.visit("2026-12-17")
        let saved = try store.saveStandingAttendance(input, for: clear)
        #expect(saved.appointment.id == clear.id)
        #expect(saved.decision.packagePayment?.purchaseID == fixture.purchaseID)
        #expect(try store.soloPackages(clientID: fixture.host.id).balances == [fixture.single: 0])
    }

    @Test(arguments: [false, true])
    func aDisputePreservesSoloRetriesAndRecordedCorrections(booked: Bool) throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        try fixture.receiveFirstStop(in: store)
        let visit = try fixture.visit("2026-12-03")
        let input = AttendanceInput(.noShow)
        let id = UUID()
        let appointment: Appointment
        let original: AttendanceDecision
        if booked {
            appointment = try store.bookStandingVisit(slotID: fixture.slot.id, on: Fixture.time("2026-12-03").start)
            original = try store.recordAttendance(input, for: appointment, id: id)
        } else {
            (appointment, original) = try store.saveStandingAttendance(input, for: visit, id: id)
        }

        try fixture.receiveSecondStop(in: store)
        let ledger = try store.ledgerHistory()
        if booked {
            #expect(try store.recordAttendance(input, for: appointment, id: id) == original)
        } else {
            #expect(try store.saveStandingAttendance(input, for: visit, id: id).decision == original)
        }
        #expect(try store.ledgerHistory() == ledger)

        let review = try store.attendanceReview(appointmentID: appointment.id)
        #expect(review.decision == original)
        let correction = AttendanceInput(.attended)
        let impact = try store.previewAttendanceCorrection(appointmentID: appointment.id, expectedHeads: review.headIDs,
                                                           replacement: correction)
        let correctionID = UUID()
        for _ in 0..<2 {
            try store.correctAttendance(appointmentID: appointment.id, expectedHeads: review.headIDs, replacement: correction,
                                        note: "Changed fake attendance", expectedImpact: impact, id: correctionID)
        }
        #expect(try store.attendanceReview(appointmentID: appointment.id).decision == impact.proposed)
        #expect(try store.ledgerHistory().count == ledger.count + 1)
        #expect(try store.soloPackages(clientID: fixture.host.id).balances == [fixture.single: 0])
    }

    @Test func soloWithGuestsStillUsesTheSameVisitFence() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        let visit = try fixture.visit("2026-12-03")
        try store.applyReceivedPracticeSyncOperations([fixture.plan, fixture.after], for: fixture.binding)
        let session = try store.groupAttendanceSession(for: visit)
        #expect(session.scheduledDropIns.map(\.id) == [fixture.plan.operation.id])
        let attendees = Set([fixture.host.id])
        let original = try store.previewGroupAttendance(attendees, guestCount: 1, in: session)
        let ledger = try store.ledgerHistory()

        try store.applyReceivedPracticeSyncOperations([fixture.before], for: fixture.binding)
        #expect(try store.groupAttendanceSession(for: visit) == session)
        #expect(throws: AttendanceError.attendeesNeedReview) {
            try store.previewGroupAttendance(attendees, guestCount: 1, in: session)
        }
        #expect(throws: AttendanceError.attendeesNeedReview) {
            try store.saveGroupAttendance(original, in: session)
        }
        #expect(try store.bookingHistory(appointmentID: visit.id).isEmpty)
        #expect(try store.ledgerHistory() == ledger)
    }

    @Test func aProfessionalCancellationStillUsesTheCancellationPath() throws {
        let fixture = try Fixture()
        let store = try fixture.peer()
        try fixture.receiveFirstStop(in: store)
        try fixture.receiveSecondStop(in: store)
        let booking = try store.bookStandingVisit(slotID: fixture.slot.id, on: Fixture.time("2026-12-03").start)
        let input = AttendanceInput(.professionalCancellation)
        let impact = try store.previewAttendance(input, appointmentID: booking.id, cancellingBooking: true)
        try store.cancelBookingRecordingOutcome(appointmentID: booking.id, reason: "Fake cancellation", outcome: input,
                                                expectedDecision: impact.proposed)
        #expect(try store.attendanceReview(appointmentID: booking.id).decision == impact.proposed)
        #expect(try store.soloPackages(clientID: fixture.host.id).balances == [fixture.single: 1])
    }

    private struct Fixture {
        let single = GroupPackage(duration: 60, people: 1)
        let purchaseID = UUID()
        let host: Client
        let slot: StandingSlot
        let binding: PracticeSyncBinding
        let baseline: PracticeSyncBaseline
        let plan: PracticeSyncStoredOperation
        let before: PracticeSyncStoredOperation
        let after: PracticeSyncStoredOperation

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            host = try seed.addClient(name: "Taylor Example")
            let pricing = SessionPricing.Plan(name: "Solo Example", prices: [.init(duration: 60, people: 1, cents: 7500)])
            try seed.saveSessionPricing(SessionPricing(durations: [60], maximumPeople: 2, plans: [pricing]), expectedRevisionID: nil)
            let time = try Self.time("2026-11-26")
            slot = try seed.addStandingSlot(clientID: host.id, startingAt: time)
            let offer = try seed.groupPurchaseOffer(for: host.id)
            let purchase = try #require(offer.quote(single, sessions: 1, date: time.civilDate))
            try seed.recordGroupPurchase(purchase, for: host.id, id: purchaseID)

            let source = try seed.captureInitialSyncSource()
            baseline = source.baseline
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "FakeSoloOwner")
            let accepted = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline))
            binding = accepted
            func entry(_ operation: PracticeSyncOperation) -> PracticeSyncStoredOperation {
                PracticeSyncStoredOperation(operation: operation, address: accepted.address(for: operation.id), isBaseline: false)
            }
            let planID = UUID()
            plan = try entry(PracticeRecurringAttendeeWire.plan(.init(seriesID: slot.seriesID, groupID: nil, soloHostID: host.id,
                clientID: nil, startDate: time.civilDate, visitCount: nil, endDate: "2027-01-07", usesOwnSessions: false))
                .operation(id: planID))
            let first = PracticeRecurringAttendeeWire.Stop(planID: planID, effectiveDate: "2026-12-01")
            let second = PracticeRecurringAttendeeWire.Stop(planID: planID, effectiveDate: "2026-12-12")
            before = try entry(PracticeRecurringAttendeeWire.stop(first).operation(id: first.id))
            after = try entry(PracticeRecurringAttendeeWire.stop(second).operation(id: second.id))
        }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_797_768_000) }

        static func time(_ date: String) throws -> AppointmentTime {
            try AppointmentTime(civilDate: date, minuteOfDay: 540, zone: .gmt, duration: 60)
        }

        func visit(_ date: String) throws -> StandingVisit {
            try #require(slot.visit(on: Self.time(date).start))
        }

        func peer() throws -> PracticeStore {
            let store = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            try store.importInitialSyncDownload(.init(binding: binding, baseline: baseline, laterOperations: []))
            return store
        }

        func receiveFirstStop(in store: PracticeStore) throws {
            try store.applyReceivedPracticeSyncOperations([plan, before], for: binding)
        }

        func receiveSecondStop(in store: PracticeStore) throws {
            try store.applyReceivedPracticeSyncOperations([after], for: binding)
        }
    }
}
