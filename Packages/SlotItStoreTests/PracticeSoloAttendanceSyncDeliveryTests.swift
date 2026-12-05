import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloAttendanceSyncDeliveryTests {
    @Test(arguments: [AttendanceKind.attended, .noShow])
    func firstZeroEffectOutcomeUsesTheOriginalEnvelopeAfterBookingConfirmation(kind: AttendanceKind) throws {
        let fixture = try Fixture(noCharge: kind == .attended)
        let visit = try fixture.book()
        let bookingReceipt = try #require(try fixture.source.pendingBookingSyncOperations(for: fixture.binding).first)
        let attendance = UUID()
        try fixture.source.recordAttendance(.init(kind), appointmentID: visit.id, id: attendance)
        try fixture.source.recordAttendance(.init(kind), appointmentID: visit.id, id: attendance)
        let exact = try fixture.legacyIntent(attendance)
        #expect(try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        try fixture.source.acknowledgeExactSoloAttendanceSyncOperations([exact], for: fixture.binding)
        #expect(try fixture.legacyIntent(attendance) == exact)

        try fixture.peer.applyReceivedPracticeSyncOperations([bookingReceipt], for: fixture.binding)
        try fixture.source.acknowledgeVerifiedPracticeSyncOperations([bookingReceipt], for: fixture.binding, includesSessionNotes: false)
        let reopened = try fixture.reopen()
        #expect(try reopened.pendingSoloAttendanceSyncOperations(for: fixture.binding) == [exact])
        #expect(try reopened.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)

        let before = try fixture.peer.sessionBalance(for: fixture.client.id)
        try fixture.peer.applyReceivedLegacyLedgerSyncOperations([exact, exact], for: fixture.binding)
        #expect(try fixture.peer.attendanceReview(appointmentID: visit.id).decision?.kind == kind)
        #expect(try fixture.peer.sessionBalance(for: fixture.client.id) == before)
        #expect(try fixture.peer.ledgerHistory().map(\.id) == [attendance])
        #expect(try fixture.peer.db.read { try PracticeBookingSync.variants(for: attendance, in: $0) } == [exact])

        try reopened.acknowledgeExactSoloAttendanceSyncOperations([exact, exact], for: fixture.binding)
        try reopened.acknowledgeExactSoloAttendanceSyncOperations([exact], for: fixture.binding)
        #expect(try reopened.previewPendingLedgerSyncOperations(for: fixture.binding).isEmpty)
    }

    @Test func aFirstOutcomeNeedsItsOwnBookingCreateWitness() throws {
        let fixture = try Fixture()
        let legacy = try fixture.book()
        let mismatched = try fixture.book(minute: 720)
        let witnessed = try fixture.book(minute: 840)
        try fixture.confirmBookings()
        let wrongRoot = try #require(try fixture.source.bookingHistory(appointmentID: legacy.id).first?.id)

        let legacyID = UUID()
        let mismatchedID = UUID()
        for (visit, id, observedHeads) in [(legacy, legacyID, nil), (mismatched, mismatchedID, Set([wrongRoot]))] {
            let impact = try fixture.source.previewAttendance(.init(.noShow), appointmentID: visit.id)
            let outcome = OutcomeOperation(appointmentID: visit.id, decision: impact.proposed, observedBookingHeads: observedHeads)
            let entry = LedgerEntry(id: id, clientID: fixture.client.id, recordedAt: Fixture.clock(), fact: .outcome(outcome))
            try fixture.source.db.write { try LedgerRecords.append(entry, in: $0) }
        }
        let witnessedID = UUID()
        try fixture.recordLegacyNoShow(for: witnessed, id: witnessedID)

        let pending = try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding)
        #expect(pending.map(\.operation.id) == [witnessedID])
        let unwitnessed = try [fixture.legacyIntent(legacyID), fixture.legacyIntent(mismatchedID)]
        try fixture.source.acknowledgeExactSoloAttendanceSyncOperations(unwitnessed, for: fixture.binding)
        #expect(try [fixture.legacyIntent(legacyID), fixture.legacyIntent(mismatchedID)] == unwitnessed)
    }

    @Test func alteredReceiptsAndForeignGenerationsKeepBothIntents() throws {
        let fixture = try Fixture()
        let visits = [try fixture.book(), try fixture.book(minute: 720)]
        try fixture.confirmBookings()
        for visit in visits { try fixture.recordLegacyNoShow(for: visit) }
        let entries = try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding)
        let first = try #require(entries.first)
        let last = try #require(entries.last)
        #expect(entries.count == 2)
        let changed = PracticeSyncOperation(id: last.operation.id, recordType: last.operation.recordType,
                                            payloadJSON: last.operation.payloadJSON + "\n")
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.source.acknowledgeExactSoloAttendanceSyncOperations(
                [first, .init(operation: changed, address: last.address, isBaseline: false)], for: fixture.binding)
        }
        let stale = PracticeSyncStoredOperation(operation: last.operation,
            address: fixture.nextBinding.address(for: last.operation.id), isBaseline: false)
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.source.acknowledgeExactSoloAttendanceSyncOperations([first, stale], for: fixture.binding)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.nextBinding)
        }
        #expect(try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding) == entries)
    }

    @Test func aMoveAwayAndBackStillHoldsTheOldOutcome() throws {
        let fixture = try Fixture()
        let visit = try fixture.book()
        try fixture.confirmBookings()
        try fixture.recordLegacyNoShow(for: visit)
        let outcome = try #require(try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding).first)
        _ = try fixture.peer.move(appointmentID: visit.id, to: Fixture.time(720))
        _ = try fixture.peer.move(appointmentID: visit.id, to: visit.time)
        try fixture.source.applyReceivedPracticeSyncOperations(
            fixture.peer.pendingBookingSyncOperations(for: fixture.binding), for: fixture.binding)
        #expect(try fixture.source.appointments() == [visit])
        #expect(try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        try fixture.source.acknowledgeExactSoloAttendanceSyncOperations([outcome], for: fixture.binding)
        #expect(try fixture.legacyIntent(outcome.operation.id) == outcome)
    }

    @Test func aStagedPaidRivalAndALocalCorrectionBothHoldTheOriginal() throws {
        let fixture = try Fixture(noCharge: false)
        let marked = try fixture.book()
        let corrected = try fixture.book(minute: 720)
        try fixture.confirmBookings()
        try fixture.recordLegacyNoShow(for: marked)
        try fixture.recordLegacyNoShow(for: corrected)
        let exact = try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding)
        #expect(exact.count == 2)

        _ = try fixture.peer.recordPurchase(.init(date: Fixture.date, sessions: 4, amount: 32_000), clientID: fixture.client.id)
        let rivalID = UUID()
        try fixture.peer.recordAttendance(.init(.attended), appointmentID: marked.id, id: rivalID)
        let rival = try #require(try fixture.peer.previewPendingLedgerSyncOperations(for: fixture.binding)
            .first { $0.operation.id == rivalID })
        try fixture.source.applyReceivedLegacyLedgerSyncOperations([rival], for: fixture.binding)
        #expect(try fixture.source.ledgerHistory().count == 2)
        #expect(try fixture.source.attendanceReview(appointmentID: marked.id).decision?.kind == .noShow)

        let review = try fixture.source.attendanceReview(appointmentID: corrected.id)
        try fixture.source.correctAttendance(appointmentID: corrected.id, expectedHeads: review.headIDs,
            replacement: nil, note: "Fake correction")
        #expect(try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        try fixture.source.acknowledgeExactSoloAttendanceSyncOperations(exact, for: fixture.binding)
        #expect(try fixture.source.previewPendingLedgerSyncOperations(for: fixture.binding).count == 3)
    }

    @Test func paidAndStandingOutcomesUseTheOrdinaryLedgerQueue() throws {
        let fixture = try Fixture(noCharge: false, includeStanding: true)
        let visit = try fixture.book()
        _ = try fixture.source.recordPurchase(.init(date: Fixture.date, sessions: 4, amount: 32_000), clientID: fixture.client.id)
        let paid = UUID()
        try fixture.source.recordAttendance(.init(.attended), appointmentID: visit.id, id: paid)
        let slot = try #require(try fixture.source.standingSlots().first)
        let proposal = try #require(slot.visit(on: Fixture.time(720).start))
        let standing = UUID()
        _ = try fixture.source.recordStandingAttendance(.init(.noShow), for: proposal, id: standing)
        try fixture.confirmBookings()
        let reconstructed = try [fixture.legacyIntent(paid), fixture.legacyIntent(standing)]
        #expect(try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try fixture.source.acknowledgeExactSoloAttendanceSyncOperations(reconstructed, for: fixture.binding)
        }
        let exact = try fixture.source.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true,
                                                                    includesFirstSoloPrepaidAttendance: true)
        #expect(Set(exact.map(\.operation.id)).isSuperset(of: [paid, standing]))
        try fixture.peer.applyReceivedPracticeSyncOperations(exact, for: fixture.binding, includesFirstSoloPrepaidAttendance: true)
        #expect(try fixture.peer.attendanceReview(appointmentID: visit.id).decision?.kind == .attended)
        #expect(try fixture.peer.attendanceReview(appointmentID: proposal.id).decision?.kind == .noShow)
        try fixture.source.acknowledgeVerifiedPracticeSyncOperations(exact, for: fixture.binding, includesSessionNotes: false,
                                                                    includesFirstSoloPrepaidAttendance: true)
        #expect(try fixture.source.previewPendingLedgerSyncOperations(for: fixture.binding).isEmpty)
    }

    @Test func anUnprovenBookingAndAQuarantinedOutcomeKeepTheirIntents() throws {
        let fixture = try Fixture(includeBaselineBooking: true)
        let baselineVisit = try #require(fixture.baselineVisit)
        let ordinary = try fixture.book(minute: 720)
        try fixture.confirmBookings()
        let unprovenID = UUID()
        try fixture.source.recordAttendance(.init(.attended), appointmentID: baselineVisit.id, id: unprovenID)
        try fixture.recordLegacyNoShow(for: ordinary)
        let first = try #require(try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding).first)
        #expect(first.operation.id != unprovenID)
        #expect(try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding) == [first])
        let rival = Fixture.entry(id: first.operation.id, recordType: first.operation.recordType,
            payload: first.operation.payloadJSON + "\n", binding: fixture.binding)
        try fixture.source.applyReceivedLegacyLedgerSyncOperations([rival], for: fixture.binding)
        #expect(try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        try fixture.source.acknowledgeExactSoloAttendanceSyncOperations([first, fixture.legacyIntent(unprovenID)], for: fixture.binding)
        #expect(try fixture.source.previewPendingLedgerSyncOperations(for: fixture.binding).count == 2)
    }

    @Test func replayAndRestoreFencesKeepLegacyAttendancePending() throws {
        let fixture = try Fixture()
        let visit = try fixture.book()
        try fixture.confirmBookings()
        try fixture.recordLegacyNoShow(for: visit)
        let outcome = try #require(try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding).first)
        let malformed = Fixture.entry(id: UUID(), recordType: outcome.operation.recordType, payload: "{}", binding: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedStream(outcome.operation.recordType)) {
            try fixture.source.applyReceivedPracticeSyncOperations([malformed], for: fixture.binding)
        }
        #expect(try fixture.source.pendingSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        try fixture.source.acknowledgeExactSoloAttendanceSyncOperations([outcome], for: fixture.binding)
        #expect(try fixture.legacyIntent(outcome.operation.id) == outcome)

        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: fixture.nextBinding.generation, prior: fixture.binding.generation)
        let head = PracticeSyncHead(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            phase: .staging(attempt), highestAllocatedGeneration: 2)
        #expect(try fixture.source.observeBookingSyncHead(.init(head: head, changeTag: "Fake stage"), for: fixture.binding,
                                                       verifiedAccount: fixture.binding.account) == .restoring)
        let reopened = try fixture.reopen()
        #expect(try reopened.pendingSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.acknowledgeExactSoloAttendanceSyncOperations([outcome], for: fixture.binding)
        }
    }

    private final class Fixture {
        static let date = "2026-12-03"
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let client: Client
        let baselineVisit: Appointment?
        let binding: PracticeSyncBinding
        let nextBinding: PracticeSyncBinding
        let source: PracticeStore
        let peer: PracticeStore

        init(noCharge: Bool = true, includeStanding: Bool = false, includeBaselineBooking: Bool = false) throws {
            let original = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let client = try original.addClientProfile(name: "Avery Example", details: .init(noCharge: noCharge ? true : nil)).client
            self.client = client
            if includeStanding { _ = try original.addStandingSlot(clientID: client.id, startingAt: Self.time(720)) }
            baselineVisit = includeBaselineBooking ? try original.book(clientID: client.id, at: Self.time(600)) : nil
            let seed = try original.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Test", environment: .development,
                                              userRecordName: "Fake Attendance Owner")
            let binding = PracticeSyncBinding(account: account, practiceID: seed.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: seed.baseline))
            self.binding = binding
            nextBinding = PracticeSyncBinding(account: account, practiceID: seed.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: seed.baseline))
            source = try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: Self.clock)
            peer = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            for store in [source, peer] {
                try store.importInitialSyncDownload(.init(binding: binding, baseline: seed.baseline, laterOperations: []))
            }
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_796_321_600) }

        static func time(_ minute: Int) throws -> AppointmentTime {
            try AppointmentTime(civilDate: date, minuteOfDay: minute, zone: .gmt, duration: 60)
        }

        static func entry(id: UUID, recordType: String, payload: String, binding: PracticeSyncBinding) -> PracticeSyncStoredOperation {
            .init(operation: .init(id: id, recordType: recordType, payloadJSON: payload),
                  address: binding.address(for: id), isBaseline: false)
        }

        func book(minute: Int = 600) throws -> Appointment {
            try source.book(clientID: client.id, at: Self.time(minute))
        }

        func confirmBookings() throws {
            let pending = try source.pendingBookingSyncOperations(for: binding)
            try peer.applyReceivedPracticeSyncOperations(pending, for: binding)
            try source.acknowledgeVerifiedPracticeSyncOperations(pending, for: binding, includesSessionNotes: false)
        }

        func reopen() throws -> PracticeStore {
            try PracticeStore(url: directory.appending(path: "Practice.sqlite"), initialTimeZone: .gmt, now: Self.clock)
        }

        // An entry saved by a previous build stays on its original legacy address.
        func recordLegacyNoShow(for visit: Appointment, id: UUID = UUID()) throws {
            let impact = try source.previewAttendance(.init(.noShow), appointmentID: visit.id)
            let booking = try #require(try source.bookingStates().first { $0.id == visit.id })
            let outcome = OutcomeOperation(appointmentID: visit.id, decision: impact.proposed, observedBookingHeads: booking.headIDs)
            let entry = LedgerEntry(id: id, clientID: client.id, recordedAt: Self.clock(), fact: .outcome(outcome))
            try source.db.write { try LedgerRecords.append(entry, in: $0) }
        }

        func legacyIntent(_ id: UUID) throws -> PracticeSyncStoredOperation {
            try #require(try source.previewPendingLedgerSyncOperations(for: binding).first { $0.operation.id == id })
        }
    }
}
