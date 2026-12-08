import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@MainActor
struct DevelopmentOrdinaryAttendanceEntrySyncTests {
    enum FirstOutcome: CaseIterable, Sendable {
        case noShow, noCharge, prepaid, needsPayment
    }

    @Test(arguments: FirstOutcome.allCases, [false, true])
    func firstAttendanceUsesTheOrdinaryQueue(outcome: FirstOutcome, authorFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture()
        let author = authorFirst ? fixture.first : fixture.second
        let receiver = authorFirst ? fixture.second : fixture.first
        if outcome == .noCharge {
            let id = try fixture.edit(author) { $0.noCharge = true }
            #expect(try await fixture.upload(author).map(\.operation.id) == [id])
            try await fixture.fetch([id], on: receiver)
        }
        let clientID = outcome == .needsPayment ? fixture.recipientID : fixture.clientID
        let visit = try author.store.book(clientID: clientID,
            at: .init(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 60))
        let created = try #require(try await fixture.upload(author).first)
        try await fixture.fetch([created.operation.id], on: receiver)
        let input = AttendanceInput(outcome == .noShow ? .noShow : .attended)
        let preview = try #require(try author.store.previewAttendance(input, appointmentID: visit.id).proposed)
        let payment: SoloPackagePayment? = switch outcome {
        case .prepaid: .prepaid(fixture.purchaseID)
        case .needsPayment: .needsPayment
        case .noCharge, .noShow: nil
        }
        #expect(preview.packagePayment == payment)
        if outcome == .needsPayment { #expect(preview.requiredPeople == 1 && preview.quarterUnits == 0) }
        if outcome == .noCharge { #expect(preview.noCharge == true) }
        let id = UUID()
        if authorFirst {
            #expect(try author.store.recordAttendance(input, for: visit, id: id) == preview)
            #expect(try author.store.recordAttendance(input, for: visit, id: id) == preview)
        } else {
            try author.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [created.operation.id],
                                              expectedDecision: preview, id: id)
            try author.store.recordAttendance(input, appointmentID: visit.id, expectedBookingHeads: [created.operation.id],
                                              expectedDecision: preview, id: id)
        }
        let pending = try await fixture.pending(author)
        let receipt = try #require(pending.first)
        #expect(pending.map(\.operation.id) == [id])
        #expect(receipt.operation.recordType == (payment != nil
            ? PracticeLedgerSyncWire.ordinaryRecordType : PracticeLedgerSyncWire.recordType))
        #expect(try author.store.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        #expect(try ordinaryQueue(in: author.store, binding: fixture.binding) == pending)
        let fact = LedgerEntry.Fact.outcome(.init(appointmentID: visit.id, decision: preview, predecessors: [],
                                                 observedBookingHeads: [created.operation.id]))
        #expect(try PracticeLedgerSyncWire.decode(receipt).entry.fact == fact)
        let remaining: Decimal = outcome == .prepaid ? 1 : 2
        let pendingBackup = try fixture.restoreLocal(from: author.store, expectedRemainingSessions: remaining)
        let rawPending = try await pendingBackup.db.read { try UUID.fetchAll($0, sql: "SELECT op_id FROM ledger_outbox") }
        #expect(rawPending == [id])
        #expect(try pendingBackup.ledgerHistory().first { $0.id == id }?.fact == fact)
        #expect(try await fixture.upload(author, acknowledge: false) == pending)
        try await fixture.fetch([id, id], on: receiver)
        #expect(try await fixture.upload(author) == pending)
        let recorded = try receiver.store.attendanceReview(appointmentID: visit.id)
        #expect(recorded.decision == preview && recorded.headIDs == [id])
        #expect(!recorded.hasPendingOutcome && !recorded.hasLedgerConflict)
        if outcome == .needsPayment {
            #expect(try receiver.store.soloPackages(clientID: clientID).balances[DevelopmentProfileCloudFixture.package, default: 0] == 0)
        }
        try fixture.checkRetained(pending, on: receiver)
        try await fixture.checkCaughtUp()

        let recovered = try await fixture.restore(from: receiver.store, expectedRemainingSessions: remaining)
        let cleared = UUID()
        try recovered.second.store.correctAttendance(appointmentID: visit.id, expectedHeads: [id], replacement: nil,
            note: "Cleared the recorded attendance", expectedBookingHeads: [created.operation.id], id: cleared)
        #expect(try await recovered.upload(recovered.second).map(\.operation.id) == [cleared])
        try await recovered.fetch([cleared], on: recovered.first)
        let final = try recovered.first.store.attendanceReview(appointmentID: visit.id)
        #expect(final.decision == nil && final.headIDs == [cleared] && !final.hasPendingOutcome)
        #expect(try recovered.first.store.soloPackages(clientID: fixture.clientID).balances[DevelopmentProfileCloudFixture.package] == 2)
        try await recovered.checkCaughtUp()
    }

    private func ordinaryQueue(in store: PracticeStore, binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try store.db.read { try PracticeLedgerSyncOutbox.pendingOrdinary(for: binding, in: store, db: $0) }
    }

    @Test(arguments: [false, true])
    func paymentTrackingAndGuestAttendanceSurviveDeliveryAndRestore(settingFirst: Bool) async throws {
        let fixture = try await DevelopmentProfileCloudFixture(withThirdClient: true)
        let author = fixture.first
        let receiver = fixture.second
        try author.store.setTracksPayments(false)
        let setting = try #require(try await fixture.pending(author).first)
        let roster = [fixture.clientID, fixture.recipientID]
        let dropIn = try #require(fixture.thirdClientID)
        let group = try author.store.createClientGroup(memberIDs: roster, defaults: .init(duration: 45))
        let time = try AppointmentTime(civilDate: "2026-12-02", minuteOfDay: 540, zone: .gmt, duration: 45)
        let visit = try author.store.book(groupID: group.id, expectedRevisionID: group.revisionID, at: time)
        let session = try author.store.groupAttendanceSession(for: visit)
        let attendance = try author.store.previewGroupAttendance(Set(roster + [dropIn]), guestCount: 1, in: session)
        let attendanceID = UUID()
        _ = try author.store.saveGroupAttendance(attendance, in: session, id: attendanceID)
        let pendingCopy = try fixture.restoreLocal(from: author.store)
        #expect(try !pendingCopy.tracksPayments())
        #expect(try pendingCopy.groupAttendanceReviews()[visit.id]?.decision == attendance.operation.decision)
        let roots = try await fixture.upload(author).map(\.operation.id)
        let outcome = try await fixture.upload(author).map(\.operation.id)
        #expect(outcome == [attendanceID])
        let unordered = (roots + outcome).filter { $0 != setting.operation.id }.reversed()
        if settingFirst { try await fixture.fetch([setting.operation.id], on: receiver) }
        for id in unordered { try await fixture.fetch([id, id], on: receiver) }
        if !settingFirst { try await fixture.fetch([setting.operation.id], on: receiver) }
        #expect(try !receiver.store.tracksPayments())
        #expect(try receiver.store.groupAttendanceReviews()[visit.id]?.decision == attendance.operation.decision)
        #expect(try receiver.store.soloPackages(clientID: fixture.clientID).balances[DevelopmentProfileCloudFixture.package] == 2)
        try await fixture.checkCaughtUp()

        try receiver.store.setTracksPayments(true)
        let changed = try await fixture.upload(receiver).map(\.operation.id)
        #expect(changed.count == 1)
        try await fixture.fetch(changed, on: author)
        #expect(try author.store.tracksPayments())
        #expect(try author.store.groupAttendanceReviews()[visit.id]?.decision == attendance.operation.decision)
        try await fixture.checkCaughtUp()
    }
}
