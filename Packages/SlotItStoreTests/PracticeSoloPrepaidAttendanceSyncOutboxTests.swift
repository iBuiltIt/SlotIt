import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloPrepaidAttendanceSyncOutboxTests {
    private typealias WireTests = PracticeSoloPrepaidAttendanceSyncWireTests

    @Test(arguments: [false, true]) func anExactLocalSaveAndAcknowledgementSurviveReopen(early: Bool) throws {
        let fixture = try WireTests.Fixture()
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "Paid author.sqlite")
        let author = try fixture.openPeer(at: file)
        let binding = fixture.binding
        let time = if early {
            try AppointmentTime(day: WireTests.clock(), minuteOfDay: 16 * 60 + 15, zone: .gmt, duration: 60)
        } else { try WireTests.time(540) }
        let visit = try author.book(clientID: fixture.clientID, at: time)
        let create = try #require(try author.pendingBookingSyncOperations(for: binding).first)
        let decision = try #require(try author.previewAttendance(.init(.attended), appointmentID: visit.id).proposed)
        let id = UUID()

        #expect(throws: AttendanceError.outcomeChanged) {
            try author.recordFirstSoloPrepaidAttendance(appointmentID: visit.id, expectedBookingCreateID: create.operation.id,
                                                        expectedDecision: decision, binding: binding, id: id)
        }
        #expect(try author.attendanceReview(appointmentID: visit.id).decision == nil)
        let bookingRefresh = try author.acknowledgeVerifiedPracticeSyncOperations([create, create], for: binding,
            includesSessionNotes: false, includesFirstSoloPrepaidAttendance: true)
        #expect(bookingRefresh == 1)
        let duplicateRefresh = try author.acknowledgeVerifiedPracticeSyncOperations([create], for: binding,
            includesSessionNotes: false, includesFirstSoloPrepaidAttendance: true)
        #expect(duplicateRefresh == 0)
        #expect(throws: AttendanceError.outcomeChanged) {
            try author.previewAttendance(.init(.attended), appointmentID: visit.id, soloAttendanceTrialBinding: binding)
        }
        let shown = try author.previewAttendance(.init(.attended), appointmentID: visit.id, soloAttendanceTrialBinding: binding,
                                                includesFirstSoloPrepaidAttendance: true)
        #expect(shown.proposed == decision)
        try author.recordAttendance(.init(.attended), appointmentID: visit.id, expectedBookingHeads: [create.operation.id],
            expectedDecision: shown.proposed, soloAttendanceTrialBinding: binding, includesFirstSoloPrepaidAttendance: true, id: id)
        let exact = try #require(try author.pendingFirstSoloPrepaidAttendance(for: binding).first)
        let original = try fixture.raw(id, in: author)
        #expect(exact.operation.id == id)
        #expect(try PracticeSoloPrepaidAttendanceSyncWire.decode(exact).ledger.payload == original.payload)
        #expect(try author.pendingTypedSoloAttendanceSyncOperations(for: binding).isEmpty)
        let legacyEnrollments = try author.db.read { try PracticeLedgerSyncOutbox.enrolled(for: binding, in: $0) }
        #expect(legacyEnrollments.isEmpty)
        #expect(try author.pendingPracticeSyncOperations(for: binding, includesClientProfiles: true,
                                                        includesSoloAttendanceChoices: true).isEmpty)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try author.prepareBackupExport() }

        let reopened = try PracticeStore(url: file, initialTimeZone: .gmt, now: WireTests.clock)
        #expect(try reopened.pendingFirstSoloPrepaidAttendance(for: binding) == [exact])
        #expect(try reopened.recordFirstSoloPrepaidAttendance(appointmentID: visit.id, expectedBookingCreateID: create.operation.id,
                                                              expectedDecision: decision, binding: binding, id: id) == decision)
        let alias = PracticeLedgerSyncWire.envelope(original, for: binding)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try reopened.acknowledgeFirstSoloPrepaidAttendance([exact, alias], for: binding)
        }
        #expect(try reopened.pendingFirstSoloPrepaidAttendance(for: binding) == [exact])
        try reopened.acknowledgeFirstSoloPrepaidAttendance([exact, exact], for: binding)
        try reopened.acknowledgeFirstSoloPrepaidAttendance([exact], for: binding)
        #expect(try reopened.pendingFirstSoloPrepaidAttendance(for: binding).isEmpty)
        #expect(try reopened.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)
        let exported = try reopened.prepareBackupExport()
        #expect(exported.summary.pending == 0 && exported.summary.bookings == 1)

        let peer = try fixture.openPeer()
        try peer.applyReceivedPracticeSyncOperations([create], for: binding)
        #expect(try peer.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([exact, exact], for: binding) == 1)
        #expect(try peer.attendanceReview(appointmentID: visit.id).decision == decision)
        #expect(try peer.soloPackageBalances()[fixture.clientID]?[fixture.package] == 0)
    }

    @Test func anInterruptedReceiptWriteRollsBackThePaidOutcomeAndKeepsNoChargeDelivery() throws {
        let fixture = try WireTests.Fixture()
        let author = fixture.author
        let binding = fixture.binding
        let paid = try author.book(clientID: fixture.clientID, at: WireTests.time(540))
        let noShow = try author.book(clientID: fixture.clientID, at: WireTests.time(660))
        let creates = try author.pendingBookingSyncOperations(for: binding)
        let root = try #require(creates.first { try PracticeBookingSyncWire.booking($0).appointmentID == paid.id })
        try author.acknowledgeVerifiedPracticeSyncOperations(creates, for: binding, includesSessionNotes: false)
        try author.recordAttendance(.init(.noShow), appointmentID: noShow.id, soloAttendanceTrialBinding: binding)
        let originalNoShow = try author.pendingTypedSoloAttendanceSyncOperations(for: binding)
        #expect(originalNoShow.count == 1)

        try author.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER interrupt_paid_authoring BEFORE INSERT ON \(PracticeSoloAttendanceTypedOutbox.table)
                BEGIN SELECT RAISE(ABORT, 'test interruption'); END;
                """)
        }
        let decision = try #require(try author.previewAttendance(.init(.attended), appointmentID: paid.id).proposed)
        let id = UUID()
        #expect(throws: DatabaseError.self) {
            try author.recordFirstSoloPrepaidAttendance(appointmentID: paid.id, expectedBookingCreateID: root.operation.id,
                                                        expectedDecision: decision, binding: binding, id: id)
        }
        #expect(try author.attendanceReview(appointmentID: paid.id).decision == nil)
        #expect(try author.soloPackageBalances()[fixture.clientID]?[fixture.package] == 1)
        #expect(try author.pendingFirstSoloPrepaidAttendance(for: binding).isEmpty)
        try author.db.write { try $0.execute(sql: "DROP TRIGGER interrupt_paid_authoring") }

        _ = try author.recordFirstSoloPrepaidAttendance(appointmentID: paid.id, expectedBookingCreateID: root.operation.id,
                                                         expectedDecision: decision, binding: binding, id: id)
        #expect(try author.pendingTypedSoloAttendanceSyncOperations(for: binding) == originalNoShow)
        #expect(try author.pendingFirstSoloPrepaidAttendance(for: binding).map(\.operation.id) == [id])
    }

    @Test func aReceivedRivalDoesNotPreventUploadingTheOtherOriginal() throws {
        let fixture = try WireTests.Fixture()
        let left = fixture.author
        let right = try fixture.openPeer()
        let binding = fixture.binding
        let first = try left.book(clientID: fixture.clientID, at: WireTests.time(540))
        let second = try right.book(clientID: fixture.clientID, at: WireTests.time(660))
        let firstRoot = try #require(try left.pendingBookingSyncOperations(for: binding).first)
        let secondRoot = try #require(try right.pendingBookingSyncOperations(for: binding).first)
        let bookings = [firstRoot, secondRoot]
        try left.applyReceivedPracticeSyncOperations(bookings, for: binding)
        try right.applyReceivedPracticeSyncOperations(bookings, for: binding)
        for (store, visit, create) in [(left, first, firstRoot), (right, second, secondRoot)] {
            let expected = try #require(try store.previewAttendance(.init(.attended), appointmentID: visit.id).proposed)
            _ = try store.recordFirstSoloPrepaidAttendance(appointmentID: visit.id, expectedBookingCreateID: create.operation.id,
                                                           expectedDecision: expected, binding: binding, id: UUID())
        }
        let firstReceipt = try #require(try left.pendingFirstSoloPrepaidAttendance(for: binding).first)
        let secondReceipt = try #require(try right.pendingFirstSoloPrepaidAttendance(for: binding).first)
        try right.acknowledgeFirstSoloPrepaidAttendance([secondReceipt], for: binding)

        #expect(try left.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([secondReceipt], for: binding) == 1)
        #expect(try left.reviewDirectPrepaidConflict(for: first.id, binding: binding) == nil)
        #expect(try left.pendingFirstSoloPrepaidAttendance(for: binding) == [firstReceipt])
        #expect(try right.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([firstReceipt], for: binding) == 1)
        try left.acknowledgeFirstSoloPrepaidAttendance([firstReceipt], for: binding)
        let review = try #require(try left.reviewDirectPrepaidConflict(for: first.id, binding: binding))
        #expect(try right.reviewDirectPrepaidConflict(for: second.id, binding: binding) == review)
        #expect(try left.pendingFirstSoloPrepaidAttendance(for: binding).isEmpty)
        #expect(try right.pendingFirstSoloPrepaidAttendance(for: binding).isEmpty)
    }
}
