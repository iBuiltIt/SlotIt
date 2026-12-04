import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeSoloPrepaidAttendanceWireEvidenceTests {
    private typealias WireTests = PracticeSoloPrepaidAttendanceSyncWireTests

    @Test(arguments: [true, false], [1, 5])
    func exactPaidBookingSurvivesBackupAndConnectedAdoption(hasUnknownBookingField: Bool, sessions: Int) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let database = directory.appending(path: "Fake connected receiver.sqlite")
        let example = try Example(hasUnknownBookingField: hasUnknownBookingField, receiverAt: database, sessions: sessions)
        let original = try example.receiver.captureInitialSyncSource()
        let paidID = example.receipt.operation.id
        let paid = try #require(original.baseline.operations.first { $0.id == paidID })
        let booked = try #require(original.baseline.operations.first { $0.id == example.booking.operation.id })
        #expect(paid.recordType == PracticeSoloPrepaidAttendanceWireEvidence.baselineRecordType)
        #expect(booked.recordType == PracticeBookingWireEvidence.baselineRecordType)
        #expect(try !PracticeStore.directPrepaidPurchases(in: original.baseline).contains { $0.id == example.fixture.purchaseID })

        let backup = directory.appending(path: "Paid attendance.json")
        _ = try example.receiver.exportBackup(to: backup)
        let data = try Data(contentsOf: backup)
        let header = try Self.object(data)
        #expect(header["appSchemaVersion"] as? Int == 7)
        let fileContents = String(decoding: data, as: UTF8.self)
        #expect(!fileContents.contains(example.fixture.binding.account.userRecordName))
        #expect(!fileContents.contains(example.fixture.binding.generation.zone.zoneName))

        let unbound = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
        try unbound.restoreBackup(unbound.previewRestore(from: backup))
        try assertOriginalEvidence(in: unbound, example: example)
        #expect(try unbound.captureInitialSyncSource().baseline == original.baseline)
        #expect(try unbound.soloPackageBalances()[example.fixture.clientID]?[example.fixture.package] == sessions - 1)
        try unbound.correctAttendance(appointmentID: example.visit.id, expectedHeads: [paidID], replacement: nil,
                                      note: "Fake local clear")
        #expect(try unbound.attendanceReview(appointmentID: example.visit.id).decision == nil)
        #expect(try unbound.soloPackageBalances()[example.fixture.clientID]?[example.fixture.package] == sessions)
        let changedBackup = directory.appending(path: "Locally corrected.json")
        _ = try unbound.exportBackup(to: changedBackup)
        let secondLocal = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
        try secondLocal.restoreBackup(secondLocal.previewRestore(from: changedBackup))
        try assertOriginalEvidence(in: secondLocal, example: example)
        #expect(try secondLocal.attendanceReview(appointmentID: example.visit.id).decision == nil)

        let target = example.binding(for: original.baseline)
        let head = PracticeSyncHeadRevision(head: .init(account: target.account, practiceID: target.practiceID,
            phase: .active(target.generation), highestAllocatedGeneration: target.generation.number, latestDisposition: .published(UUID())),
            changeTag: "fake-paid-attendance-adopted")
        try example.receiver.adoptVerifiedReplacement(.init(binding: target, baseline: original.baseline, laterOperations: []),
                                                       from: example.fixture.binding, authenticatedHead: head)
        let connected = try PracticeStore(url: database, initialTimeZone: .gmt, now: WireTests.clock)
        try assertOriginalEvidence(in: connected, example: example)
        #expect(try connected.db.read { try PracticeBookingSync.variants(for: paidID, in: $0) }.isEmpty)
        #expect(try connected.attendanceReview(appointmentID: example.visit.id).headIDs == [paidID])
        #expect(try connected.reviewVisitPayment(for: example.visit).first?.status == .covered)
        #expect(try connected.soloPackageBalances()[example.fixture.clientID]?[example.fixture.package] == sessions - 1)
        #expect(throws: AttendanceError.outcomeNeedsReview) {
            try connected.correctAttendance(appointmentID: example.visit.id, expectedHeads: [paidID],
                                            replacement: nil, note: "Fake connected clear")
        }
        #expect(try connected.attendanceCorrectionMenus(for: [example.visit.id])[example.visit.id, default: []].isEmpty)
        #expect(try connected.captureInitialSyncSource().baseline == original.baseline)
    }

    @Test func missingRelationAndDivergentKnownOriginalsFailBeforeInstall() throws {
        let example = try Example(hasUnknownBookingField: true)
        let baseline = try example.receiver.captureInitialSyncSource().baseline
        let missing = try revise(baseline, id: example.receipt.operation.id) { body in
            var relations = try #require(body["relations"] as? [String: Any])
            relations.removeValue(forKey: PracticeSoloPrepaidAttendanceWireEvidence.table)
            body["relations"] = relations
        }
        let changedBooking = try revise(baseline, id: example.booking.operation.id) { body in
            var relations = try #require(body["relations"] as? [String: Any])
            var evidence = try #require(relations[PracticeBookingWireEvidence.table] as? [[String: Any]])
            let bytes = try #require(evidence[0]["payload_json"] as? String)
            evidence[0]["payload_json"] = bytes.replacingOccurrences(of: "Old fake booking label", with: "Other fake booking label")
            relations[PracticeBookingWireEvidence.table] = evidence
            body["relations"] = relations
        }
        let changedPurchase = try revise(baseline, id: example.fixture.purchaseID) { body in
            var record = try #require(body["record"] as? [String: Any])
            let bytes = try #require(record["payload"] as? String)
            record["payload"] = String(bytes.dropLast()) + ",\"futureReceiptLabel\":true}"
            body["record"] = record
        }
        for candidate in [missing, changedBooking, changedPurchase] {
            let destination = try PracticeStore(inMemoryWith: .gmt, now: WireTests.clock)
            #expect(throws: (any Error).self) {
                try destination.importInitialSyncDownload(.init(binding: example.binding(for: candidate),
                                                                 baseline: candidate, laterOperations: []))
            }
            #expect(try destination.ledgerHistory().isEmpty)
            #expect(try destination.appointments().isEmpty)
            #expect(try destination.syncInitializationStore.initializationState(for: example.fixture.binding.account)
                .acceptedBinding == nil)
        }
    }

    @Test func anUnacknowledgedOrQuarantinedPaidWrapperCannotBeExported() throws {
        let example = try Example(hasUnknownBookingField: false)
        let id = example.receipt.operation.id
        try example.receiver.db.write { db in
            try db.execute(sql: "INSERT INTO ledger_outbox VALUES (?)", arguments: [id])
        }
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try example.receiver.prepareBackupExport() }
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try example.receiver.captureInitialSyncSource() }
        try example.receiver.db.write { db in
            try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [id])
        }
        _ = try example.receiver.prepareBackupExport()
        let variant = Self.changed(example.receipt, payload: String(example.receipt.operation.payloadJSON.dropLast())
            + ",\"otherReceiptNote\":true}")
        #expect(try example.receiver.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([variant],
                                                                                            for: example.fixture.binding) == 0)
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try example.receiver.prepareBackupExport() }
    }

    private func assertOriginalEvidence(in store: PracticeStore, example: Example) throws {
        let expected = example.receipt.operation
        try store.db.read { db in
            let payload = try #require(try String.fetchOne(db, sql: """
                SELECT payload_json FROM ledger_paid_attendance_wire_evidence WHERE ledger_op_id = ?
                """, arguments: [expected.id]))
            #expect(payload.utf8.elementsEqual(expected.payloadJSON.utf8))
            let booked = try #require(try PracticeBookingWireEvidence.installedPayload(for: example.booking.operation.id, in: db))
            #expect(booked.utf8.elementsEqual(example.booking.operation.payloadJSON.utf8))
            let ledger = try #require(try PracticeLedgerSyncWire.stored(expected.id, in: db))
            #expect(ledger.payload == (try PracticeSoloPrepaidAttendanceSyncWire.decode(expected)).ledger.payload)
        }
    }

    private func revise(_ baseline: PracticeSyncBaseline, id: UUID,
                        change: (inout [String: Any]) throws -> Void) throws -> PracticeSyncBaseline {
        try PracticeSyncBaseline(operations: baseline.operations.map { op in
            guard op.id == id else { return op }
            var body = try Self.object(Data(op.payloadJSON.utf8))
            try change(&body)
            let changed = String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys]), as: UTF8.self)
            return .init(id: id, recordType: op.recordType, payloadJSON: changed)
        })
    }

    private static func object(_ data: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private static func changed(_ receipt: PracticeSyncStoredOperation, payload: String) -> PracticeSyncStoredOperation {
        .init(operation: .init(id: receipt.operation.id, recordType: receipt.operation.recordType, payloadJSON: payload),
              address: receipt.address, isBaseline: receipt.isBaseline)
    }

    private struct Example {
        let fixture: WireTests.Fixture
        let visit: Appointment
        let booking: PracticeSyncStoredOperation
        let receipt: PracticeSyncStoredOperation
        let receiver: PracticeStore

        init(hasUnknownBookingField: Bool, receiverAt file: URL? = nil, sessions: Int = 1) throws {
            let fixture = try WireTests.Fixture(sessions: sessions)
            self.fixture = fixture
            let visit = try fixture.author.book(clientID: fixture.clientID, at: WireTests.time(540))
            self.visit = visit
            let create = try #require(try fixture.author.pendingBookingSyncOperations(for: fixture.binding).first)
            let extra = hasUnknownBookingField ? ", \"futureBookingLabel\": \"Old fake booking label\"" : ""
            let originalBooking = " " + String(create.operation.payloadJSON.dropLast()) + extra + " } "
            let booking = PracticeSoloPrepaidAttendanceWireEvidenceTests.changed(create, payload: originalBooking)
            self.booking = booking
            let author = try fixture.openPeer()
            try author.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
            let id = UUID()
            try author.recordAttendance(.init(.attended), appointmentID: visit.id, id: id)
            let wrapped = try fixture.envelope(id, fixture.raw(id, in: author).payload, booking: booking)
            let receipt = PracticeSoloPrepaidAttendanceWireEvidenceTests.changed(wrapped,
                payload: String(wrapped.operation.payloadJSON.dropLast()) + ", \"futurePaidLabel\": \"Fake archived attendance\"}")
            self.receipt = receipt
            let receiver = try fixture.openPeer(at: file)
            self.receiver = receiver
            try receiver.applyReceivedPracticeSyncOperations([booking], for: fixture.binding)
            #expect(try receiver.applyReceivedFirstSoloPrepaidAttendanceSyncOperations([receipt], for: fixture.binding) == 1)
        }

        func binding(for baseline: PracticeSyncBaseline) -> PracticeSyncBinding {
            let old = fixture.binding
            return .init(account: old.account, practiceID: old.practiceID,
                         generation: .init(number: old.generation.number + 1,
                                           zone: .init(ownerName: old.account.userRecordName), baseline: baseline))
        }
    }
}
