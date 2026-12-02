import CloudKit
import XCTest
import SlotItPoCDomain
import SlotItPoCStore
@testable import SlotItPoCSync

final class SnapshotIntegrityTests: XCTestCase {
    private func visit() -> AppointmentOp {
        .manualCreate(opId: UUID(), appointmentId: UUID(), date: CivilDate(year: 2026, month: 12, day: 1),
                      minutes: 600, zone: "Europe/Amsterdam", duration: 60)
    }

    private func extend(_ json: String, number: String) -> String {
        String(json.dropLast()) + ",\"futureNumber\":" + number + "}"
    }

    func testCanonicalImmutableEnvelopeDigest() throws {
        let raw = #"{"opId":"00000000-0000-4000-8000-000000000002","appointmentId":"00000000-0000-4000-8000-000000000001","idempotencyKey":"é/A","reason":"attended","units":1,"resolvesOpIds":[],"future":"東"}"#
        let op = try JSONDecoder().decode(LedgerOp.self, from: Data(raw.utf8))
        XCTAssertEqual(try SnapshotEnvelope.digest(appointments: [], ledger: [op], rawPayloads: [op.opId: raw]),
                       "7cbf2e7b5d41d247604c784f5f05e1c37a263022b267a409fbb28c4af0e169df")
        XCTAssertEqual(try SnapshotEnvelope.digest(appointments: [], ledger: []),
                       "4f53cda18c2baa0c0354bb5f9a3ecbe5ed12ab4d8e11ba873c2f11161202b945")
    }

    func testFileAndReceivedLegacyPayloadTamperingLeaveAcceptedPracticeIntact() throws {
        let device = try LocalStore()
        let existing = visit()
        try device.commit(existing)
        try device.markGenerationUploaded(4)
        let old = try device.exportSnapshot()
        let new = visit()
        let charge = LedgerOp.attendance(appointmentId: new.appointmentId, reason: .attended, opId: UUID())
        let originalNumber = "123456789012345678901234567890"
        let editedNumber = "123456789012345678901234567891"
        let ordinary = CKRecord(recordType: "AppointmentOp", recordID: CKRecord.ID(recordName: new.opId.uuidString))
        ordinary["payloadJSON"] = extend(try SnapshotEnvelope.payload(new), number: originalNumber) as CKRecordValue
        let received = try XCTUnwrap(RecordCodec.decode(ordinary))
        let raw = try XCTUnwrap(received.rawPayload)
        let wire = [new.opId: raw, charge.opId: extend(try SnapshotEnvelope.payload(charge), number: originalNumber)]
        let hash = try SnapshotEnvelope.digest(appointments: [new], ledger: [charge], rawPayloads: wire)
        let snapshot = SnapshotEnvelope(generation: 5, appointmentOps: [new], ledgerOps: [charge], rawPayloads: wire, contentHash: hash)
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(SnapshotEnvelope.self, from: encoded)
        XCTAssertEqual(decoded.rawPayloads, wire)

        let damagedFile = String(decoding: encoded, as: UTF8.self).replacingOccurrences(of: originalNumber, with: editedNumber)
        XCTAssertThrowsError(try JSONDecoder().decode(SnapshotEnvelope.self, from: Data(damagedFile.utf8)))
        for id in [new.opId, charge.opId] {
            var edited = snapshot
            edited.rawPayloads[id] = wire[id]?.replacingOccurrences(of: originalNumber, with: editedNumber)
            XCTAssertThrowsError(try device.replaceWithSnapshot(edited))
            let records: [SyncRecord] = [received.record, .ledger(charge), .generation(generation: 5, contentHash: hash, opCount: 2)]
            let session = SyncSession(store: device)
            XCTAssertEqual(try session.applyFetched(records: records, rawPayloads: edited.rawPayloads, fetchIsFullSnapshot: true),
                           .waitForCompleteGeneration)
            XCTAssertFalse(session.mayUpload)
        }
        var changedNote = snapshot
        changedNote.appointmentOps[0].note = "different fake note"
        XCTAssertThrowsError(try device.replaceWithSnapshot(changedNote))
        XCTAssertEqual(try device.exportSnapshot().contentHash, old.contentHash)
        XCTAssertEqual(try device.outboxIds(), [existing.opId])
        XCTAssertEqual(try device.acceptedGeneration(), 4)
        XCTAssertTrue(try device.quarantinedIds().isEmpty)

        XCTAssertEqual(try device.adoptFetchedSnapshot(appointments: [new], ledger: [charge], generation: 5, contentHash: hash,
                                                      opCount: 2, sawZoneDeletion: false, fetchIsFullSnapshot: true, rawPayloads: wire),
                       .adoptRemoteAndQuarantine([existing.opId]))
        XCTAssertEqual(try device.exportSnapshot().rawPayloads, wire)
    }

    func testEmptyBaselineAndLaterEditsSwitchTogether() throws {
        let device = try LocalStore()
        let obsolete = visit()
        try device.commit(obsolete)
        try device.saveEngineState(Data([1]))
        try device.saveSystemFields(recordName: "old", data: Data([2]))
        try device.setRotationJournal(Data([3]), paused: true)
        let binding = Data([4])
        var later = visit()
        later.authoredGeneration = 1
        let hash = try SnapshotEnvelope.digest(appointments: [], ledger: [])
        func adopt(_ raw: String) throws -> AdoptionAction {
            try device.adoptFetchedSnapshot(appointments: [], ledger: [], generation: 1, contentHash: hash,
                                            opCount: 0, sawZoneDeletion: false, fetchIsFullSnapshot: true,
                                            rotationBinding: binding, laterRecords: [.appointment(later)],
                                            laterPayloads: [later.opId: raw])
        }
        XCTAssertEqual(try adopt(SnapshotEnvelope.payload(obsolete)), .stopAndAsk)
        XCTAssertEqual(try device.outboxIds(), [obsolete.opId])
        XCTAssertEqual(try device.rotationState().journal, Data([3]))
        XCTAssertEqual(try device.loadEngineState(), Data([1]))
        let raw = try SnapshotEnvelope.payload(later)
        XCTAssertEqual(try adopt(raw), .adoptRemoteAndQuarantine([obsolete.opId]))
        XCTAssertEqual(try device.appointmentOps(), [later])
        XCTAssertEqual(try device.operationPayload(opId: later.opId), raw)
        XCTAssertTrue(try device.outboxIds().isEmpty)
        XCTAssertEqual(try device.quarantinedIds(), [obsolete.opId])
        let state = try device.rotationState()
        XCTAssertEqual(state.binding, binding)
        XCTAssertNil(state.journal)
        XCTAssertFalse(state.paused)
        XCTAssertNil(try device.loadEngineState())
        XCTAssertNil(try device.systemFields(recordName: "old"))
    }

    func testOrdinaryFactsMustBelongToTheTargetGeneration() throws {
        let device = try LocalStore()
        let local = visit()
        try device.commit(local)
        let hash = try SnapshotEnvelope.digest(appointments: [], ledger: [])
        let binding = PracticeZoneBinding(generation: 2, zone: "fake target", count: 0, digest: hash)
        for generation in [nil, 1, 3] as [Int?] {
            var other = visit()
            other.authoredGeneration = generation
            let charge = LedgerOp.attendance(appointmentId: other.appointmentId, reason: .attended, generation: generation)
            for fact in [SyncRecord.appointment(other), .ledger(charge)] {
                var contents = PracticeZoneContents()
                contents.manifest = .generation(generation: 2, contentHash: hash, opCount: 0)
                contents.later = [fact]
                XCTAssertThrowsError(try contents.checkedBaseline(binding, requireManifest: true))
                XCTAssertEqual(try device.adoptFetchedSnapshot(appointments: [], ledger: [], generation: 2,
                                                               contentHash: hash, opCount: 0, sawZoneDeletion: false,
                                                               fetchIsFullSnapshot: true, laterRecords: [fact]), .stopAndAsk)
            }
        }
        XCTAssertEqual(try device.appointmentOps(), [local])
        XCTAssertEqual(try device.outboxIds(), [local.opId])
        XCTAssertNil(try device.acceptedGeneration())
    }

    func testMissingAcknowledgedFactAndStaleRefreshPreserveOutboxAndJournal() throws {
        let device = try LocalStore()
        let binding = Data([4])
        let baseline = visit()
        let hash = try SnapshotEnvelope.digest(appointments: [baseline], ledger: [])
        _ = try device.adoptFetchedSnapshot(appointments: [baseline], ledger: [], generation: 2, contentHash: hash,
                                            opCount: 1, sawZoneDeletion: false, fetchIsFullSnapshot: true, rotationBinding: binding)
        let authored = visit()
        try device.commit(authored)
        let echo = try XCTUnwrap(device.appointmentOps().first { $0.opId == authored.opId })
        let raw = try XCTUnwrap(device.operationPayload(opId: echo.opId))
        func refresh(_ later: [SyncRecord], journal: Data? = nil) throws {
            try device.refreshActiveGeneration(2, binding: binding, journal: journal, baselineIDs: [baseline.opId],
                                               later: later, rawPayloads: [echo.opId: raw])
        }
        try refresh([.appointment(echo)])
        XCTAssertTrue(try device.outboxIds().isEmpty)
        let pending = visit()
        try device.commit(pending)
        let journal = Data([5])
        try device.setRotationJournal(journal, paused: true)
        XCTAssertThrowsError(try refresh([.appointment(echo)]))
        XCTAssertThrowsError(try refresh([], journal: journal))
        XCTAssertEqual(try device.rotationState().journal, journal)
        XCTAssertTrue(try device.rotationState().paused)
        XCTAssertEqual(try device.outboxIds(), [pending.opId])
        XCTAssertEqual(try device.appointmentOps().count, 3)
    }

    func testSameGenerationConflictKeepsBothCopiesAndDropsOnlyTheConflictingSend() throws {
        let device = try LocalStore()
        let binding = Data([3])
        let empty = try SnapshotEnvelope.digest(appointments: [], ledger: [])
        _ = try device.adoptFetchedSnapshot(appointments: [], ledger: [], generation: 2, contentHash: empty,
                                            opCount: 0, sawZoneDeletion: false, fetchIsFullSnapshot: true, rotationBinding: binding)
        let first = visit(), second = visit()
        try device.commit(first)
        try device.commit(second)
        let op = try XCTUnwrap(device.appointmentOps().first { $0.opId == first.opId })
        let local = try XCTUnwrap(device.operationPayload(opId: op.opId))
        let other = extend(local, number: "1")
        for _ in 0..<2 {
            try device.refreshActiveGeneration(2, binding: binding, journal: nil, baselineIDs: [], later: [.appointment(op)],
                                               rawPayloads: [op.opId: other])
            XCTAssertTrue(try device.hasImmutableConflict())
            XCTAssertEqual(try device.quarantineReason(opId: op.opId), "serverRecordChanged")
            XCTAssertEqual(try device.operationPayload(opId: op.opId), local)
            XCTAssertEqual(try device.outboxIds(), [second.opId])
        }
    }

    func testConcurrentAtomicBatchesAlwaysExportMatchingStreams() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appending(path: "practice.sqlite").path
        let reader = try LocalStore(path: path)
        let started = DispatchSemaphore(value: 0)
        let reading = DispatchSemaphore(value: 0)
        let writer = DispatchWorkItem {
            do {
                let other = try LocalStore(path: path)
                for n in 0..<32 {
                    let op = AppointmentOp.manualCreate(opId: UUID(), appointmentId: UUID(), date: CivilDate(year: 2026, month: 12, day: 2),
                                                        minutes: 500 + n, zone: "Europe/Amsterdam", duration: 5)
                    try other.importRemote([.appointment(op), .ledger(.attendance(appointmentId: op.appointmentId, reason: .attended))])
                    if n == 0 {
                        started.signal()
                        reading.wait()
                    }
                }
            } catch {
                XCTFail("Concurrent writer failed: \(error)")
                started.signal()
            }
        }
        DispatchQueue.global().async(execute: writer)
        started.wait()
        let first = try? reader.exportSnapshot()
        reading.signal()
        XCTAssertEqual(first?.opCount, 2)
        for _ in 0..<32 {
            let snapshot = try reader.exportSnapshot()
            try snapshot.verified()
            XCTAssertEqual(Set(snapshot.appointmentOps.map(\.appointmentId)), Set(snapshot.ledgerOps.map(\.appointmentId)))
        }
        writer.wait()
        XCTAssertEqual(try reader.exportSnapshot().opCount, 64)
    }

    func testConflictingOrdinaryImportRollsBackTheWholeBatch() throws {
        let device = try LocalStore()
        let local = visit(), another = visit()
        try device.commit(local)
        let exact = try XCTUnwrap(device.operationPayload(opId: local.opId))
        try device.importRemote([.appointment(local), .appointment(local)], rawPayloads: [local.opId: exact])
        let changed = extend(exact, number: "1")
        XCTAssertThrowsError(try device.importRemote([.appointment(another), .appointment(local)], rawPayloads: [local.opId: changed]))
        let otherKind = LedgerOp.attendance(appointmentId: local.appointmentId, reason: .attended, opId: local.opId)
        XCTAssertThrowsError(try device.importRemote([.ledger(otherKind)]))
        XCTAssertEqual(try device.appointmentOps(), [local])
        XCTAssertTrue(try device.ledgerOps().isEmpty)
        XCTAssertEqual(try device.outboxIds(), [local.opId])
        XCTAssertEqual(try device.operationPayload(opId: local.opId), exact)

        var separate = otherKind
        separate.opId = UUID()
        try device.importRemote([.ledger(separate)])
        let ledger = try XCTUnwrap(device.ledgerOps().first)
        let raw = try XCTUnwrap(device.operationPayload(opId: ledger.opId))
        try device.importRemote([.ledger(ledger)], rawPayloads: [ledger.opId: raw])
        XCTAssertThrowsError(try device.importRemote([.ledger(ledger)], rawPayloads: [ledger.opId: extend(raw, number: "3")]))
        XCTAssertEqual(try device.ledgerOps(), [ledger])
    }

    func testIncompleteManifestHoldsFirstLaunchAndRejectsIdentityCollisions() throws {
        let device = try LocalStore()
        let op = visit()
        let session = SyncSession(store: device)
        let hash = try SnapshotEnvelope.digest(appointments: [op], ledger: [])
        let manifest = SyncRecord.generation(generation: 1, contentHash: hash, opCount: 1)
        XCTAssertEqual(try session.applyFetched(records: [.appointment(op), manifest], fetchIsFullSnapshot: false),
                       .waitForCompleteGeneration)
        XCTAssertEqual(try session.applyFetched(records: [manifest], fetchIsFullSnapshot: true), .waitForCompleteGeneration)
        XCTAssertEqual(try session.applyFetched(records: [manifest, manifest], fetchIsFullSnapshot: true), .stopAndAsk)
        XCTAssertTrue(try device.appointmentOps().isEmpty)
        XCTAssertNil(try device.acceptedGeneration())
        let colliding = LedgerOp.attendance(appointmentId: op.appointmentId, reason: .attended, opId: op.opId)
        XCTAssertThrowsError(try SnapshotEnvelope.digest(appointments: [op], ledger: [colliding]))
        try device.commit(op)
        let raw = extend(try SnapshotEnvelope.payload(op), number: "8")
        let different = try SnapshotEnvelope.digest(appointments: [op], ledger: [], rawPayloads: [op.opId: raw])
        XCTAssertEqual(try device.adoptFetchedSnapshot(appointments: [op], ledger: [], generation: 1, contentHash: different,
                                                      opCount: 1, sawZoneDeletion: false, fetchIsFullSnapshot: true,
                                                      rawPayloads: [op.opId: raw]), .stopAndAsk)
        XCTAssertEqual(try device.outboxIds(), [op.opId])
        XCTAssertNil(try device.acceptedGeneration())
    }
}
