import Foundation
import GRDB
import SlotItDomain
@testable import SlotItStore
import Testing

@Suite struct PracticeAttendanceMoveKeepWireEvidenceTests {
    @Test func verifiedCopiesRetainTheExactKeepAndOriginalsWithoutDeliveryAuthority() throws {
        let fixture = try Fixture(optionalNoShowField: true)
        let store = fixture.store, id = fixture.visit.id
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try store.prepareBackupExport() }
        let keep = try fixture.saveKeep()
        #expect(throws: PracticeBackupError.attendanceChangesHeld) { try store.captureInitialSyncSource() }
        try fixture.acknowledge(keep)

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appending(path: "Fake reviewed visit.slotitbackup")
        _ = try store.exportBackup(to: file)
        let fileBytes = try Data(contentsOf: file)
        let header = try Self.object(fileBytes)
        #expect(header["appSchemaVersion"] as? Int == 12)
        #expect(!String(decoding: fileBytes, as: UTF8.self).contains(fixture.binding.account.userRecordName))

        let restored = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try restored.restoreBackup(restored.previewRestore(from: file))
        let baseline = try store.captureInitialSyncSource().baseline
        let target = fixture.target(for: baseline)
        let download = PracticeSyncDownload(binding: target, baseline: baseline, laterOperations: [])
        let fresh = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try fresh.importInitialSyncDownload(download)
        let head = PracticeSyncHeadRevision(head: .init(account: target.account, practiceID: target.practiceID,
            phase: .active(target.generation), highestAllocatedGeneration: target.generation.number,
            latestDisposition: .published(UUID())), changeTag: "Fake kept review replacement")
        try store.adoptVerifiedReplacement(download, from: fixture.binding, authenticatedHead: head)

        for copy in [restored, fresh, store] {
            #expect(try copy.appointments().map(\.id) == [id])
            #expect(try copy.appointments().first?.time == fixture.moved.time)
            #expect(try copy.attendanceReview(appointmentID: id).decision?.kind == .noShow)
            #expect(try copy.attendanceMoveReview(appointmentID: id) == nil)
            #expect(try copy.sessionBalance(for: fixture.visit.client.id) == fixture.balance)
            try copy.db.read { db in
                #expect(try PracticeAttendanceMoveKeepWireEvidence.operation(for: keep.operation.id, in: db) == keep.operation)
                let noShow: String? = try String.fetchOne(db, sql: """
                    SELECT no_show_payload_json FROM \(PracticeAttendanceMoveKeepWireEvidence.table) WHERE keep_id = ?
                    """, arguments: [keep.operation.id])
                #expect(noShow?.utf8.elementsEqual(fixture.noShow.operation.payloadJSON.utf8) == true)
                for original in [fixture.create, fixture.move] {
                    let payload = try PracticeBookingWireEvidence.installedPayload(for: original.operation.id, in: db)
                    #expect(payload?.utf8.elementsEqual(original.operation.payloadJSON.utf8) == true)
                }
                #expect(try PracticeBookingSync.variants(for: fixture.noShow.operation.id, in: db).isEmpty)
                #expect(try PracticeBookingSync.variants(for: keep.operation.id, in: db).isEmpty)
                #expect(try Int.fetchOne(db, sql: "SELECT count(*) FROM \(PracticeAttendanceMoveKeepSync.table)") == 0)
            }
            #expect(try copy.captureInitialSyncSource().baseline == baseline)
        }
    }

    @Test func requiredBaselineProofRejectsStrippedAndMismatchedRecordsBeforeInstall() throws {
        let fixture = try Fixture()
        let legacy = try fixture.store.captureInitialSyncSource().baseline
        #expect(!legacy.operations.contains { $0.recordType == PracticeAttendanceMoveKeepWireEvidence.baselineRecordType })
        let legacyCopy = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
        try legacyCopy.importInitialSyncDownload(.init(binding: fixture.target(for: legacy), baseline: legacy, laterOperations: []))
        let localReview = try #require(try legacyCopy.attendanceMoveReview(appointmentID: fixture.visit.id))
        try legacyCopy.keepRecordedAttendanceAfterMove(localReview)
        let older = try #require(try Self.object(legacyCopy.prepareBackupExport().data)["appSchemaVersion"] as? Int)
        #expect(older <= 11)

        try fixture.acknowledge(fixture.saveKeep())
        let baseline = try fixture.store.captureInitialSyncSource().baseline
        let related = try #require(baseline.operations.first { $0.id == fixture.noShow.operation.id })
        #expect(related.recordType == PracticeAttendanceMoveKeepWireEvidence.baselineRecordType)
        let original = try Self.object(Data(related.payloadJSON.utf8))
        for removeEvidence in [true, false] {
            var changed = original
            var relations = try #require(original["relations"] as? [String: [[String: Any]]])
            if removeEvidence {
                relations.removeValue(forKey: PracticeAttendanceMoveKeepWireEvidence.table)
            } else {
                var rows = try #require(relations[PracticeAttendanceMoveKeepWireEvidence.table])
                rows[0]["no_show_payload_json"] = fixture.noShow.operation.payloadJSON + "\n"
                relations[PracticeAttendanceMoveKeepWireEvidence.table] = rows
            }
            changed["relations"] = relations
            let invalid = PracticeSyncOperation(id: related.id, recordType: related.recordType,
                payloadJSON: String(decoding: try JSONSerialization.data(withJSONObject: changed, options: [.sortedKeys]), as: UTF8.self))
            let replacement = try PracticeSyncBaseline(operations: baseline.operations.map { $0.id == invalid.id ? invalid : $0 })
            let destination = try PracticeStore(inMemoryWith: .gmt, now: Fixture.clock)
            let download = PracticeSyncDownload(binding: fixture.target(for: replacement), baseline: replacement, laterOperations: [])
            if removeEvidence {
                #expect(throws: PracticeSyncImportError.unsupportedPayload) { try destination.importInitialSyncDownload(download) }
            } else {
                #expect(throws: PracticeBackupError.damaged) { try destination.importInitialSyncDownload(download) }
            }
            #expect(try destination.appointments().isEmpty)
            #expect(try destination.ledgerHistory().isEmpty)
        }
    }

    private static func object(_ bytes: Data) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    private struct Fixture {
        let store: PracticeStore
        let binding: PracticeSyncBinding
        let visit: Appointment
        let moved: Appointment
        let create: PracticeSyncStoredOperation
        let move: PracticeSyncStoredOperation
        let noShow: PracticeSyncStoredOperation
        let balance: SessionBalance

        init(optionalNoShowField: Bool = false) throws {
            let seed = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let client = try seed.addClientProfile(name: "Alex Example", details: .init(noCharge: true)).client
            let baseline = try seed.captureInitialSyncSource()
            let account = PracticeSyncAccount(containerIdentifier: "iCloud.dev.slotit.Fake", environment: .development,
                                              userRecordName: "Fake Protected Attendance Keep Account")
            let binding = PracticeSyncBinding(account: account, practiceID: baseline.practiceID,
                generation: .init(number: 1, zone: .init(ownerName: account.userRecordName), baseline: baseline.baseline))
            let author = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            let store = try PracticeStore(inMemoryWith: .gmt, now: Self.clock)
            for peer in [author, store] {
                try peer.importInitialSyncDownload(.init(binding: binding, baseline: baseline.baseline, laterOperations: []))
            }
            let visit = try author.book(clientID: client.id, at: .init(civilDate: "2026-12-03", minuteOfDay: 600,
                                                                      zone: .gmt, duration: 60))
            let create = try #require(try author.pendingBookingSyncOperations(for: binding).first)
            for peer in [author, store] { try peer.applyReceivedBookingSyncOperations([create], for: binding) }
            try author.recordAttendance(.init(.noShow), appointmentID: visit.id, soloAttendanceTrialBinding: binding)
            let noShow = try #require(try author.pendingTypedSoloAttendanceSyncOperations(for: binding).first)
            let moved = try store.move(appointmentID: visit.id, to: .init(civilDate: "2026-12-03", minuteOfDay: 720,
                                                                        zone: .gmt, duration: 60))
            let move = try #require(try store.pendingBookingSyncOperations(for: binding).first)
            try store.applyReceivedBookingSyncOperations([move], for: binding)
            let proof: PracticeSyncStoredOperation
            if optionalNoShowField {
                let bytes = String(noShow.operation.payloadJSON.dropLast()) + ",\"fixture\":[2.9821734,true]}"
                proof = .init(operation: .init(id: noShow.operation.id, recordType: noShow.operation.recordType,
                                               payloadJSON: bytes), address: noShow.address, isBaseline: false)
            } else {
                proof = noShow
            }
            try store.applyReceivedPracticeSyncOperations([proof], for: binding, includesSoloAttendanceChoices: true,
                                                         allowsNoShowOnConcurrentStandaloneMove: true)
            self.store = store
            self.binding = binding
            self.visit = visit
            self.moved = moved
            self.create = create
            self.move = move
            self.noShow = proof
            self.balance = try store.sessionBalance(for: client.id)
        }

        static func clock() -> Date { Date(timeIntervalSince1970: 1_798_560_000) }

        func saveKeep() throws -> PracticeSyncStoredOperation {
            let review = try #require(try store.attendanceMoveReview(appointmentID: visit.id))
            let id = UUID()
            try store.keepConnectedRecordedAttendanceAfterMove(review, for: binding, id: id)
            return try #require(try store.db.read { try PracticeAttendanceMoveKeepSync.pending(for: binding, in: $0).first })
        }

        func acknowledge(_ keep: PracticeSyncStoredOperation) throws {
            try store.db.write { try PracticeAttendanceMoveKeepSync.acknowledge([keep], for: binding, in: $0) }
        }

        func target(for baseline: PracticeSyncBaseline) -> PracticeSyncBinding {
            PracticeSyncBinding(account: binding.account, practiceID: binding.practiceID,
                generation: .init(number: 2, zone: .init(ownerName: binding.account.userRecordName), baseline: baseline))
        }
    }
}
