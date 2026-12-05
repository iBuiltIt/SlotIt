import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloAttendanceTypedOutboxTests {
    @Test func exactTypedHandoffSurvivesReopenAndAcknowledgesOnlyTheSameEnvelope() throws {
        let fixture = try Fixture()
        let id = UUID()
        try fixture.author().recordAttendance(.init(.attended), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: fixture.binding, id: id)
        let phone = try fixture.author()
        let raw = try #require(try phone.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) })
        let typed = try #require(try phone.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).first)
        let decoded = try PracticeSoloAttendanceSyncWire.decode(typed)
        #expect(typed.operation.id == id && typed.address == fixture.binding.address(for: id))
        #expect(decoded.proof.bookingCreateID == fixture.booking.operation.id)
        #expect(decoded.proof.bookingCreateDigest == PracticeSoloAttendanceSyncWire.bookingCreateDigest(fixture.booking))
        #expect(decoded.ledger.payload == raw.payload)
        #expect(try phone.pendingSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        #expect(try phone.pendingPracticeSyncOperations(for: fixture.binding, includesClientProfiles: true).isEmpty)
        #expect(try phone.db.read { try PracticeBookingSync.variants(for: id, in: $0) } == [typed])
        _ = try phone.prepareBackupExport()

        let legacy = PracticeLedgerSyncWire.envelope(raw, for: fixture.binding)
        try phone.acknowledgeExactSoloAttendanceSyncOperations([legacy], for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedStream(PracticeLedgerSyncWire.recordType)) {
            try phone.acknowledgeExactTypedSoloAttendanceSyncOperations([typed, legacy], for: fixture.binding)
        }
        let variant = fixture.variant(of: typed)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try phone.acknowledgeExactTypedSoloAttendanceSyncOperations([typed, variant], for: fixture.binding)
        }
        #expect(try fixture.author().pendingTypedSoloAttendanceSyncOperations(for: fixture.binding) == [typed])

        try phone.applyReceivedUnchangedNoChargeSoloAttendanceSyncOperations([typed, typed], for: fixture.binding)
        #expect(try phone.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding) == [typed])
        #expect(try phone.db.read { try PracticeBookingSync.variants(for: id, in: $0) } == [typed])

        let before = try fixture.mac.sessionBalance(for: fixture.client.id)
        try fixture.mac.applyReceivedUnchangedNoChargeSoloAttendanceSyncOperations([typed, typed], for: fixture.binding)
        try fixture.mac.applyReceivedUnchangedNoChargeSoloAttendanceSyncOperations([typed], for: fixture.binding)
        #expect(try fixture.mac.attendanceReview(appointmentID: fixture.visit.id).decision?.noCharge == true)
        #expect(try fixture.mac.ledgerHistory().filter { $0.id == id } == [raw.entry])
        #expect(try fixture.mac.db.read { try PracticeLedgerSyncWire.stored(id, in: $0)?.payload } == raw.payload)
        #expect(try fixture.mac.sessionBalance(for: fixture.client.id) == before)
        #expect(try fixture.mac.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)

        try phone.acknowledgeExactTypedSoloAttendanceSyncOperations([typed, typed], for: fixture.binding)
        try fixture.author().acknowledgeExactTypedSoloAttendanceSyncOperations([typed], for: fixture.binding)
        #expect(throws: PracticeSyncError.operationIdentityCollision) {
            try phone.acknowledgeExactTypedSoloAttendanceSyncOperations([variant], for: fixture.binding)
        }
        #expect(try phone.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        #expect(try phone.previewPendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        #expect(try phone.db.read { try PracticeBookingSync.variants(for: id, in: $0) } == [typed])
        #expect(try phone.db.read { try PracticeLedgerSyncWire.stored(id, in: $0)?.payload } == raw.payload)
    }

    @Test func aFailedTypedEnrollmentRollsBackBothTheOutcomeAndItsRawIntent() throws {
        let fixture = try Fixture()
        let phone = try fixture.author()
        try phone.db.write {
            try $0.execute(sql: """
                CREATE TRIGGER fail_typed_outbox BEFORE INSERT ON \(PracticeSoloAttendanceTypedOutbox.table)
                BEGIN SELECT RAISE(ABORT, 'Fake interrupted enrollment'); END;
                """)
        }
        let id = UUID()
        #expect(throws: DatabaseError.self) {
            try phone.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: fixture.binding, id: id)
        }
        #expect(try phone.db.read { try PracticeLedgerSyncWire.stored(id, in: $0) } == nil)
        #expect(try phone.db.read { try PracticeBookingSync.variants(for: id, in: $0).isEmpty })
        #expect(try phone.previewPendingLedgerSyncOperations(for: fixture.binding).isEmpty)
        try phone.db.write { try $0.execute(sql: "DROP TRIGGER fail_typed_outbox") }
        try phone.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: fixture.binding, id: id)
        try phone.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: fixture.binding, id: id)
        #expect(try fixture.author().pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).map(\.operation.id) == [id])
    }

    @Test func aDifferentPayloadAtTheTypedAddressQuarantinesAndRetainsTheTypedIntent() throws {
        let fixture = try Fixture()
        let phone = try fixture.author()
        try phone.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: fixture.binding)
        let typed = try #require(try phone.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).first)
        let variant = fixture.variant(of: typed)
        try phone.applyReceivedUnchangedNoChargeSoloAttendanceSyncOperations([variant], for: fixture.binding)
        try phone.acknowledgeExactTypedSoloAttendanceSyncOperations([typed], for: fixture.binding)
        let reopened = try fixture.author()
        #expect(try reopened.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        #expect(try reopened.db.read { try PracticeBookingSync.isQuarantined(typed.operation.id, in: $0) })
        #expect(try reopened.db.read {
            let variants = try PracticeBookingSync.variants(for: typed.operation.id, in: $0)
            return variants.count == 2 && variants.contains(typed) && variants.contains(variant)
        })
        let rawPending = try reopened.previewPendingLedgerSyncOperations(for: fixture.binding)
        #expect(rawPending.map(\.operation.id) == [typed.operation.id])
    }

    @Test func movedRecipientAndForeignBindingDoNotRecordTheOutcome() throws {
        let fixture = try Fixture()
        let phone = try fixture.author()
        try phone.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: fixture.binding)
        let typed = try #require(try phone.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).first)
        let other = fixture.otherGeneration.address(for: typed.operation.id)
        let foreign = PracticeSyncStoredOperation(operation: typed.operation, address: other, isBaseline: false)
        #expect(throws: PracticeSyncError.headChanged) {
            try fixture.mac.applyReceivedUnchangedNoChargeSoloAttendanceSyncOperations([foreign], for: fixture.binding)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try phone.acknowledgeExactTypedSoloAttendanceSyncOperations([foreign], for: fixture.binding)
        }
        #expect(throws: PracticeSyncError.headChanged) {
            try phone.pendingTypedSoloAttendanceSyncOperations(for: fixture.otherGeneration)
        }
        let moved = try fixture.mac.move(appointmentID: fixture.visit.id, to: Fixture.time(720))
        try fixture.mac.applyReceivedUnchangedNoChargeSoloAttendanceSyncOperations([typed], for: fixture.binding)
        #expect(try fixture.mac.appointments() == [moved])
        #expect(try fixture.mac.attendanceReview(appointmentID: fixture.visit.id).decision == nil)
        #expect(try fixture.mac.db.read { try PracticeBookingSync.variants(for: typed.operation.id, in: $0) } == [typed])
        #expect(try phone.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding) == [typed])
    }

    @Test func replayAndRestoreFencesKeepTheTypedIntentAcrossReopen() throws {
        let fixture = try Fixture()
        let phone = try fixture.author()
        try phone.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: fixture.binding)
        let entry = try #require(try phone.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).first)
        let id = UUID()
        let blocked = PracticeSyncStoredOperation(operation: .init(id: id, recordType: entry.operation.recordType,
                                                                    payloadJSON: "{}"),
                                                  address: fixture.binding.address(for: id), isBaseline: false)
        #expect(throws: PracticeSyncImportError.unsupportedStream(entry.operation.recordType)) {
            try phone.applyReceivedPracticeSyncOperations([blocked], for: fixture.binding)
        }
        #expect(try phone.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        try phone.acknowledgeExactTypedSoloAttendanceSyncOperations([entry], for: fixture.binding)
        #expect(try phone.previewPendingLedgerSyncOperations(for: fixture.binding).map(\.operation.id) == [entry.operation.id])

        let attempt = PracticeSyncHead.Attempt(id: UUID(), target: fixture.otherGeneration.generation, prior: fixture.binding.generation)
        let head = PracticeSyncHead(account: fixture.binding.account, practiceID: fixture.binding.practiceID,
            phase: .staging(attempt), highestAllocatedGeneration: fixture.otherGeneration.generation.number)
        #expect(try phone.observeBookingSyncHead(.init(head: head, changeTag: "Fake stage"), for: fixture.binding,
                                                verifiedAccount: fixture.binding.account) == .restoring)
        let reopened = try fixture.author()
        #expect(try reopened.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        #expect(throws: PracticeSyncError.headChanged) {
            try reopened.acknowledgeExactTypedSoloAttendanceSyncOperations([entry], for: fixture.binding)
        }
        try reopened.db.read { db in
            let bytes = try #require(try Data.fetchOne(db, sql: "SELECT envelope FROM \(PracticeSoloAttendanceTypedOutbox.table) WHERE op_id = ?",
                                                       arguments: [entry.operation.id]))
            #expect(try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes) == entry)
            #expect(try PracticeBookingSync.variants(for: entry.operation.id, in: db) == [entry])
        }
    }

    @Test func portableRestoreKeepsTheUnsentAttendanceWithoutItsOldGenerationAddress() throws {
        let fixture = try Fixture()
        let phone = try fixture.author()
        let id = UUID()
        try phone.recordAttendance(.init(.attended), appointmentID: fixture.visit.id, soloAttendanceTrialBinding: fixture.binding, id: id)
        let typed = try #require(try phone.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).first)
        let backup = fixture.directory.appending(path: "Fake practice.slotitbackup")
        _ = try phone.exportBackup(to: backup)

        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try restored.restoreBackup(restored.previewRestore(from: backup))
        #expect(try restored.attendanceReview(appointmentID: fixture.visit.id).decision?.noCharge == true)
        #expect(try restored.sessionBalance(for: fixture.client.id) == phone.sessionBalance(for: fixture.client.id))
        #expect(try restored.syncInitializationStore.initializationState(for: fixture.binding.account).acceptedBinding == nil)
        try restored.db.read { db in
            let ledger = try #require(try PracticeLedgerSyncWire.stored(id, in: db))
            #expect(ledger.payload == (try PracticeSoloAttendanceSyncWire.decode(typed)).ledger.payload)
            #expect(try UUID.fetchAll(db, sql: "SELECT op_id FROM ledger_outbox WHERE op_id = ?", arguments: [id]) == [id])
            #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(PracticeSoloAttendanceTypedOutbox.table)") == 0)
            #expect(try PracticeBookingSync.variants(for: id, in: db).isEmpty)
        }
    }

    @Test func anUnconfirmedLocalBookingAndNoShowKeepTheirLegacyPaths() throws {
        let fixture = try Fixture()
        let phone = try fixture.author()
        let unconfirmed = try phone.book(clientID: fixture.client.id, at: Fixture.time(720))
        let legacyAttendance = UUID()
        try phone.recordAttendance(.init(.attended), appointmentID: unconfirmed.id, id: legacyAttendance)
        let noShowBooking = try phone.book(clientID: fixture.client.id, at: Fixture.time(840))
        let noShow = UUID()
        try phone.recordAttendance(.init(.noShow), appointmentID: noShowBooking.id, id: noShow)
        let pendingBookings = try phone.pendingBookingSyncOperations(for: fixture.binding)
        #expect(pendingBookings.count == 2)
        try phone.acknowledgeVerifiedPracticeSyncOperations(pendingBookings, for: fixture.binding, includesSessionNotes: false)
        #expect(try phone.pendingTypedSoloAttendanceSyncOperations(for: fixture.binding).isEmpty)
        let legacy = try phone.pendingSoloAttendanceSyncOperations(for: fixture.binding)
        #expect(Set(legacy.map(\.operation.id)) == [legacyAttendance, noShow])
        let stored = try #require(try phone.db.read { try PracticeLedgerSyncWire.stored(noShow, in: $0) })
        let noShowCreate = try #require(try phone.bookingHistory(appointmentID: noShowBooking.id).first?.id)
        let create = try #require(pendingBookings.first { $0.operation.id == noShowCreate })
        let unrelatedKind = try PracticeSoloAttendanceSyncWire.envelope(id: noShow, ledgerPayload: stored.payload,
                                                                        bookingCreate: create, for: fixture.binding)
        #expect(throws: PracticeSyncImportError.unsupportedPayload) {
            try fixture.mac.applyReceivedUnchangedNoChargeSoloAttendanceSyncOperations([unrelatedKind], for: fixture.binding)
        }
        #expect(try fixture.mac.db.read { try PracticeBookingSync.variants(for: noShow, in: $0).isEmpty })
    }

    private final class Fixture {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let client: Client
        let visit: Appointment
        let mac: PracticeStore
        let booking: PracticeSyncStoredOperation
        let binding: PracticeSyncBinding
        let otherGeneration: PracticeSyncBinding

        init() throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let host = try seed.addClientProfile(name: "Taylor Example", details: .init(noCharge: true)).client
            client = host
            try seed.recordPurchase(.init(date: "2026-12-01", sessions: 2, amount: 15000), clientID: host.id)
            let source = try seed.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "Fake Sequential Attendance")
            let binding = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
            self.binding = binding
            otherGeneration = PracticeSyncBinding(account: account, practiceID: source.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: account.userRecordName), baseline: source.baseline))
            let mac = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            self.mac = mac
            let phone = try PracticeStore(url: directory.appending(path: "Phone.sqlite"), initialTimeZone: .gmt, now: Self.clock)
            let initial = PracticeSyncDownload(binding: binding, baseline: source.baseline, laterOperations: [])
            for store in [mac, phone] { try store.importInitialSyncDownload(initial) }
            visit = try mac.book(clientID: host.id, at: Self.time(600))
            let creation = try #require(try mac.pendingBookingSyncOperations(for: binding).first)
            booking = creation
            try phone.applyReceivedPracticeSyncOperations([creation], for: binding)
            try mac.acknowledgeVerifiedPracticeSyncOperations([creation], for: binding, includesSessionNotes: false)
        }

        deinit { try? FileManager.default.removeItem(at: directory) }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        static func time(_ minute: Int) throws -> AppointmentTime {
            try AppointmentTime(civilDate: "2026-12-03", minuteOfDay: minute, zone: .gmt, duration: 60)
        }

        func author() throws -> PracticeStore {
            try PracticeStore(url: directory.appending(path: "Phone.sqlite"), initialTimeZone: .gmt, now: Self.clock)
        }

        func variant(of receipt: PracticeSyncStoredOperation) -> PracticeSyncStoredOperation {
            .init(operation: .init(id: receipt.operation.id, recordType: receipt.operation.recordType,
                                   payloadJSON: receipt.operation.payloadJSON + "\n"),
                  address: receipt.address, isBaseline: false)
        }
    }
}
