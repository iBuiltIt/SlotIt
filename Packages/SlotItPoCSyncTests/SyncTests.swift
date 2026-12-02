import CloudKit
import XCTest
@testable import SlotItPoCDomain
@testable import SlotItPoCHarness
@testable import SlotItPoCStore
@testable import SlotItPoCSync

final class SyncTests: XCTestCase {
    private let date = CivilDate(year: 2026, month: 11, day: 18)
    private let zone = "Europe/Amsterdam"

    private func uid(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", value))!
    }

    private func create(id: UUID, opId: UUID, minutes: Int = 15 * 60) -> AppointmentOp {
        AppointmentOp.manualCreate(opId: opId, appointmentId: id, date: date, minutes: minutes, zone: zone, duration: 90)
    }

    private func move(_ appointment: UUID, opId: UUID, minutes: Int, predecessors: [UUID]) -> AppointmentOp {
        AppointmentOp(
            opId: opId,
            appointmentId: appointment,
            kind: .move,
            idempotencyKey: "move:\(opId.uuidString)",
            predecessorOpIds: predecessors,
            civilDate: date,
            minutesFromMidnight: minutes,
            timeZoneIdentifier: zone,
            durationMinutes: 90
        )
    }

    private func cancel(_ appointment: UUID, opId: UUID, predecessors: [UUID]) -> AppointmentOp {
        AppointmentOp(
            opId: opId,
            appointmentId: appointment,
            kind: .cancel,
            idempotencyKey: "cancel:\(opId.uuidString)",
            predecessorOpIds: predecessors
        )
    }

    private func syncedCreate() throws -> (LocalStore, LocalStore, AppointmentOp) {
        let left = try LocalStore()
        let right = try LocalStore()
        let op = create(id: uid(1), opId: uid(2))
        try left.commit(op)
        try TwoStoreSimulation.exchange(left, right)
        return (left, right, op)
    }

    func testSendFinishedClearsTheSendingPhase() throws {
        let store = try LocalStore()
        let session = SyncSession(store: store)
        session.noteSending()
        XCTAssertEqual(session.phase, .syncing)
        session.noteSendFinished()
        XCTAssertEqual(session.phase, .caughtUp)
        try store.commit(create(id: uid(1), opId: uid(2)))
        session.noteSending()
        session.noteSendFinished()
        XCTAssertEqual(session.phase, .pending)
        session.noteFailed("stopped")
        session.noteSendFinished()
        XCTAssertEqual(session.phase, .failed)
        XCTAssertEqual(session.lastEvent, "stopped")
    }

    func testUnsignedBuildDoesNotClaimTheCloudKitEntitlement() {
        #if os(macOS)
        XCTAssertFalse(CloudKitEntitlement.containerIsEntitled())
        #endif
    }

    func testZoneNotFoundDoesNotWipeTheLog() throws {
        let store = try LocalStore()
        let op = create(id: uid(1), opId: uid(2))
        try store.commit(op)
        try store.acknowledge([op.opId])
        try store.setHasFetchedZone(true)
        let session = SyncSession(store: store)
        let decision = try session.handleZoneNotFound(keychainReset: false)
        XCTAssertEqual(decision, ZoneNotFoundHandling(phase: .failed, saveZone: false, dropPendingSends: true))
        XCTAssertEqual(try store.appointmentOps().count, 1)

        let fresh = SyncSession(store: try LocalStore())
        let first = try fresh.handleZoneNotFound(keychainReset: false)
        XCTAssertTrue(first.saveZone)
        XCTAssertFalse(first.dropPendingSends)

        let reset = SyncSession(store: try LocalStore())
        let keychain = try reset.handleZoneNotFound(keychainReset: true)
        XCTAssertEqual(keychain.phase, .needsKeychainResetConfirmation)
        XCTAssertFalse(keychain.saveZone)
        XCTAssertFalse(reset.mayUpload)
        reset.confirmCloudUpload()
        XCTAssertTrue(reset.mayUpload)


    }

    func testSimulationCreateMoveCancelAndLedger() throws {
        let (mac, phone, created) = try syncedCreate()
        let appointment = created.appointmentId
        try phone.commit(move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [created.opId]))
        try TwoStoreSimulation.exchange(mac, phone)
        let moved = try mac.projection().schedule.appointments[0]
        guard case .confirmed(let noon) = moved.phase else { return XCTFail("expected 12:00") }
        XCTAssertEqual(noon.minutesFromMidnight, 12 * 60)

        try mac.commit(move(appointment, opId: uid(4), minutes: 16 * 60, predecessors: [created.opId, uid(3)]))
        try phone.commit(cancel(appointment, opId: uid(5), predecessors: [created.opId, uid(3)]))
        try TwoStoreSimulation.exchange(mac, phone)
        guard case .conflictHold(let holds) = try mac.projection().schedule.appointments[0].phase else {
            return XCTFail("expected a hold")
        }
        XCTAssertEqual(Set(holds.map(\.minutesFromMidnight)), [12 * 60, 16 * 60])
        XCTAssertEqual(try phone.projection().schedule, try mac.projection().schedule)

        let other = uid(8)
        try mac.commit(create(id: other, opId: uid(9)))
        try TwoStoreSimulation.exchange(mac, phone)
        try mac.commit(LedgerOp.attendance(appointmentId: other, reason: .attended, opId: uid(10)))
        try phone.commit(LedgerOp.attendance(appointmentId: other, reason: .attended, opId: uid(11)))
        try TwoStoreSimulation.exchange(mac, phone)
        XCTAssertEqual(try mac.materializedBalance(), -1)
        XCTAssertEqual(try phone.projection().ledger.suppressedOpIds.count, 1)

        let third = uid(12)
        try mac.commit(create(id: third, opId: uid(13)))
        try TwoStoreSimulation.exchange(mac, phone)
        try mac.commit(LedgerOp.attendance(appointmentId: third, reason: .attended, opId: uid(14)))
        try phone.commit(LedgerOp.attendance(appointmentId: third, reason: .noShow, opId: uid(15)))
        try TwoStoreSimulation.exchange(mac, phone)
        XCTAssertEqual(try mac.materializedBalance(), -1)
        XCTAssertEqual(try mac.projection().ledger.outcomes[third], .unresolved)
        XCTAssertEqual(try phone.projection().ledger.conflicts.count, 1)
    }

    func testSimulationAppointmentResolveLeavesAttendance() throws {
        let (mac, phone, created) = try syncedCreate()
        let appointment = created.appointmentId
        try mac.commit(move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [created.opId]))
        try mac.commit(LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(5)))
        try phone.commit(move(appointment, opId: uid(4), minutes: 16 * 60, predecessors: [created.opId]))
        try phone.commit(LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(6)))
        try TwoStoreSimulation.exchange(mac, phone)
        let before = try mac.projection().ledger
        XCTAssertEqual(before.balanceContribution, -1)
        XCTAssertTrue(try mac.projection().schedule.appointments[0].isConflict)
        try mac.commit(AppointmentOp(
            opId: uid(7),
            appointmentId: appointment,
            kind: .resolve,
            idempotencyKey: "resolve:schedule",
            predecessorOpIds: [uid(3), uid(4)],
            resolvesOpIds: [uid(4)]
        ))
        try TwoStoreSimulation.exchange(mac, phone)
        guard case .confirmed(let slot) = try phone.projection().schedule.appointments[0].phase else {
            return XCTFail("expected 16:00")
        }
        XCTAssertEqual(slot.minutesFromMidnight, 16 * 60)
        XCTAssertEqual(try mac.projection().ledger, before)
        XCTAssertEqual(try phone.projection().ledger, before)
        XCTAssertEqual(try phone.materializedBalance(), -1)
    }

    func testSimulationLedgerResolveLeavesTheAppointmentConflict() throws {
        let (mac, phone, created) = try syncedCreate()
        let appointment = created.appointmentId
        try mac.commit(move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [created.opId]))
        try mac.commit(LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(5)))
        try phone.commit(cancel(appointment, opId: uid(4), predecessors: [created.opId]))
        try phone.commit(LedgerOp.attendance(appointmentId: appointment, reason: .noShow, opId: uid(6)))
        try TwoStoreSimulation.exchange(mac, phone)
        let scheduleBefore = try mac.projection().schedule
        XCTAssertTrue(scheduleBefore.appointments[0].isConflict)
        XCTAssertEqual(try mac.materializedBalance(), 0)
        try phone.commit(LedgerOp(
            opId: uid(7),
            idempotencyKey: "resolve-ledger",
            appointmentId: appointment,
            reason: .resolve,
            units: 0,
            resolvesOpIds: [uid(5), uid(6)],
            chosenOpId: uid(5)
        ))
        try TwoStoreSimulation.exchange(mac, phone)
        XCTAssertEqual(try mac.projection().schedule, scheduleBefore)
        XCTAssertEqual(try phone.projection().schedule, scheduleBefore)
        XCTAssertEqual(try mac.materializedBalance(), -1)
        XCTAssertEqual(try phone.projection().ledger.outcomes[appointment], .attended)
    }

    func testFullZoneReadQuarantinesUnsentCreateWithoutDeletionEvent() throws {
        let phone = try LocalStore()
        let kept = create(id: uid(1), opId: uid(2))
        let extra = create(id: uid(3), opId: uid(4))
        try phone.commit(kept)
        try phone.acknowledge([kept.opId])
        try phone.commit(extra)
        let session = SyncSession(store: phone)
        let hash = try SnapshotEnvelope.digest(appointments: [kept], ledger: [])
        try DirectZoneRead.apply(
            records: [
                .appointment(kept),
                .generation(generation: 2, contentHash: hash, opCount: 1),
            ],
            knownOpIds: [kept.opId, extra.opId],
            truncated: false,
            to: session
        )
        XCTAssertEqual(try phone.appointmentOps().map(\.opId), [kept.opId])
        XCTAssertTrue(try phone.outboxIds().isEmpty)
        XCTAssertEqual(try phone.quarantineReason(opId: extra.opId), "obsolete-after-restore")
        XCTAssertEqual(try phone.acceptedGeneration(), 2)
        XCTAssertTrue(session.mayUpload)
    }

    func testFullZoneReadWithoutGenerationKeepsUnsentCreate() throws {
        let phone = try LocalStore()
        let kept = create(id: uid(1), opId: uid(2))
        let extra = create(id: uid(3), opId: uid(4))
        try phone.commit(kept)
        try phone.acknowledge([kept.opId])
        try phone.commit(extra)
        let session = SyncSession(store: phone)
        try DirectZoneRead.apply(
            records: [.appointment(kept)],
            knownOpIds: [kept.opId, extra.opId],
            truncated: false,
            to: session
        )
        XCTAssertEqual(Set(try phone.appointmentOps().map(\.opId)), [kept.opId, extra.opId])
        XCTAssertEqual(try phone.outboxIds(), [extra.opId])
        XCTAssertTrue(try phone.quarantinedIds().isEmpty)
    }

    func testSimulationReconnectAfterRestoreWithoutDeletion() throws {
        let phone = try LocalStore()
        let created = create(id: uid(1), opId: uid(2))
        try phone.commit(created)
        try phone.acknowledge([created.opId])
        try phone.markGenerationUploaded(1)
        let moved = move(created.appointmentId, opId: uid(3), minutes: 12 * 60, predecessors: [created.opId])
        let attended = LedgerOp.attendance(appointmentId: created.appointmentId, reason: .attended, opId: uid(4))
        try phone.commit(moved)
        try phone.commit(attended)
        let session = SyncSession(store: phone)
        let hash = try SnapshotEnvelope.digest(appointments: [created], ledger: [])
        let action = try session.applyFetched(
            records: [
                .appointment(created),
                .generation(generation: 2, contentHash: hash, opCount: 1),
            ],
            fetchIsFullSnapshot: true
        )
        XCTAssertEqual(action, .adoptRemoteAndQuarantine([moved.opId, attended.opId]))
        XCTAssertTrue(try phone.outboxIds().isEmpty)
        XCTAssertEqual(try phone.materializedBalance(), 0)
        XCTAssertEqual(try phone.quarantineReason(opId: attended.opId), "obsolete-after-restore")
        XCTAssertFalse(session.sawZoneDeletion)
    }

    func testDeletionWithoutACompleteCopySendsNothing() throws {
        let phone = try LocalStore()
        let created = create(id: uid(1), opId: uid(2))
        try phone.commit(created)
        try phone.acknowledge([created.opId])
        try phone.markGenerationUploaded(1)
        try phone.commit(move(created.appointmentId, opId: uid(3), minutes: 12 * 60, predecessors: [created.opId]))
        let session = SyncSession(store: phone)
        session.noteZoneDeletion()
        let action = try session.applyFetched(records: [], fetchIsFullSnapshot: false)
        XCTAssertEqual(action, .waitForCompleteGeneration)
        XCTAssertEqual(try phone.appointmentOps().count, 2)
        XCTAssertEqual(try phone.outboxIds().count, 1)
        XCTAssertFalse(session.mayUpload)
        XCTAssertEqual(try phone.acceptedGeneration(), 1)
    }

    func testCloudDataLossHoldsEveryUploadUntilThisAccountConfirms() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = try LocalStore(verifiedAccount: "fake-one", directory: folder)
        let op = create(id: uid(1), opId: uid(2))
        try store.commit(op)
        try store.setRotationJournal(Data([5]), paused: true)
        for reason in [CloudDataLoss.encryptionReset, .userPurge] {
            let sender = SyncSession(store: store)
            let observer = SyncSession(store: store)
            XCTAssertTrue(sender.rotationPermitted)
            observer.noteCloudDataLoss(reason)
            XCTAssertFalse(sender.rotationPermitted) // Even a turn that already started checks the persisted hold.
            observer.noteRotationState(paused: false)
            observer.noteOffline()
            XCTAssertEqual(observer.phase, reason == .encryptionReset ? .needsKeychainResetConfirmation : .needsPurgeConfirmation)
            let reopened = SyncSession(store: try LocalStore(verifiedAccount: "fake-one", directory: folder))
            XCTAssertFalse(reopened.mayUpload)
            XCTAssertFalse(reopened.rotationPermitted)
            XCTAssertTrue(reopened.needsUploadConfirmation)
            XCTAssertEqual(try reopened.store.outboxIds(), [op.opId])
            XCTAssertEqual(try reopened.store.rotationState().journal, Data([5]))
            let other = SyncSession(store: try LocalStore(verifiedAccount: "fake-two", directory: folder))
            other.confirmCloudUpload()
            XCTAssertTrue(other.rotationPermitted)
            XCTAssertFalse(reopened.rotationPermitted)
            reopened.confirmCloudUpload()
            XCTAssertTrue(reopened.rotationPermitted)
        }
        let purge = CKError(.userDeletedZone)
        let reset = CKError(.zoneNotFound, userInfo: [CKErrorUserDidResetEncryptedDataKey: true])
        XCTAssertEqual(CloudKitAdapter.cloudDataLoss(purge), .userPurge)
        XCTAssertEqual(CloudKitAdapter.cloudDataLoss(reset), .encryptionReset)
        let partial = CKError(.partialFailure, userInfo: [CKPartialErrorsByItemIDKey: ["fake": purge]])
        XCTAssertEqual(CloudKitAdapter.cloudDataLoss(partial), .userPurge)
        XCTAssertNil(CloudKitAdapter.cloudDataLoss(CKError(.zoneNotFound)))
    }

    func testInitialZoneFetchRetriesAndProcessesDeletionBeforeCoordinator() async throws {
        let session = SyncSession(store: try LocalStore())
        let gate = InitialZoneFetch()
        do {
            try await gate.require { throw CKError(.networkUnavailable) }
            XCTFail("A failed fetch cannot release the first coordinator turn")
        } catch {}
        let canRetry = await gate.canWakeCoordinator
        XCTAssertTrue(canRetry)
        try await gate.require {
            let mayWake = await gate.canWakeCoordinator
            XCTAssertFalse(mayWake)
            session.noteCloudDataLoss(.userPurge)
        }
        XCTAssertFalse(session.rotationPermitted)
        try await gate.require { XCTFail("The initial fetch already succeeded") }
    }

    func testRotatingZonesRequireProtectedRecordsAndDistinguishMissingFromReset() {
        let zone = CKRecordZone.ID(zoneName: "SlotItPoC-Data-" + UUID().uuidString, ownerName: CKCurrentUserDefaultName)
        let op = create(id: uid(1), opId: uid(2))
        let record = RecordCodec.appointmentRecord(op, zoneID: zone, systemFields: nil)
        record["transportGeneration"] = 1 as NSNumber
        record["isBaseline"] = true as NSNumber
        XCTAssertTrue(CloudKitRotationTransport.protectedOperation(record))
        record["note"] = "fake note" as NSString
        XCTAssertFalse(CloudKitRotationTransport.protectedOperation(record))
        record["note"] = nil
        record.encryptedValues["encryptedOperation"] = nil
        XCTAssertFalse(CloudKitRotationTransport.protectedOperation(record))

        XCTAssertTrue(CloudKitRotationTransport.zoneIsMissing(CKError(.zoneNotFound)))
        let reset = CKError(.zoneNotFound, userInfo: [CKErrorUserDidResetEncryptedDataKey: true])
        XCTAssertFalse(CloudKitRotationTransport.zoneIsMissing(reset))
        XCTAssertFalse(CloudKitRotationTransport.zoneIsMissing(CKError(.userDeletedZone)))
    }

    func testRecordRoundTripAndUnknownPayload() throws {
        let zoneID = CKRecordZone.ID(zoneName: PoCConstants.zoneName, ownerName: CKCurrentUserDefaultName)
        var op = create(id: uid(1), opId: uid(2))
        op.note = "bring the file"
        op.predecessorOpIds = [uid(9)]
        let encoded = RecordCodec.appointmentRecord(op, zoneID: zoneID, systemFields: nil)
        XCTAssertEqual(Set(encoded.allKeys()).subtracting(encoded.encryptedValues.allKeys()), ["payloadFormatVersion"])
        XCTAssertEqual(Set(encoded.encryptedValues.allKeys()), ["encryptedOperation"])
        XCTAssertNil(encoded["note"])
        XCTAssertNil(encoded["payloadJSON"])
        let decoded = try XCTUnwrap(RecordCodec.decode(encoded))
        guard case .appointment(let back) = decoded.record else { return XCTFail("appointment") }
        XCTAssertEqual(back.opId, op.opId)
        XCTAssertEqual(back.note, "bring the file")
        XCTAssertEqual(back.predecessorOpIds, [uid(9)])
        XCTAssertEqual(back.minutesFromMidnight, 15 * 60)

        let fields = RecordCodec.systemFieldData(encoded)
        let restored = RecordCodec.appointmentRecord(op, zoneID: zoneID, systemFields: fields)
        XCTAssertEqual(restored.recordID.recordName, op.opId.uuidString)
        XCTAssertEqual(Set(restored.allKeys()).subtracting(restored.encryptedValues.allKeys()), ["payloadFormatVersion"])
        XCTAssertEqual(Set(restored.encryptedValues.allKeys()), ["encryptedOperation"])

        let ledger = LedgerOp.attendance(appointmentId: uid(1), reason: .noShow, units: 1, opId: uid(4))
        let ledgerRecord = RecordCodec.ledgerRecord(ledger, zoneID: zoneID, systemFields: nil)
        guard case .ledger(let ledgerBack) = RecordCodec.decode(ledgerRecord)?.record else { return XCTFail("ledger") }
        XCTAssertEqual(ledgerBack, ledger)
        XCTAssertEqual(Set(ledgerRecord.allKeys()).subtracting(ledgerRecord.encryptedValues.allKeys()), ["payloadFormatVersion"])
        XCTAssertEqual(Set(ledgerRecord.encryptedValues.allKeys()), ["encryptedOperation"])
        let ledgerFields = RecordCodec.systemFieldData(ledgerRecord)
        let resavedLedger = RecordCodec.ledgerRecord(ledger, zoneID: zoneID, systemFields: ledgerFields)
        XCTAssertEqual(Set(resavedLedger.allKeys()).subtracting(resavedLedger.encryptedValues.allKeys()), ["payloadFormatVersion"])
        XCTAssertEqual(Set(resavedLedger.encryptedValues.allKeys()), ["encryptedOperation"])

        var payload = try XCTUnwrap(JSONSerialization.jsonObject(with: Data((decoded.rawPayload ?? "").utf8)) as? [String: Any])
        payload["futureField"] = "keep-me"
        let raw = String(decoding: try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]), as: UTF8.self)
        let store = try LocalStore()
        try store.importRemote([.appointment(back)], rawPayloads: [back.opId: raw])
        let stored = try XCTUnwrap(store.operationPayload(opId: back.opId))
        let resaved = RecordCodec.appointmentRecord(back, zoneID: zoneID, systemFields: fields, rawPayload: stored)
        XCTAssertEqual(RecordCodec.decode(resaved)?.rawPayload, raw)
        var ledgerJSON = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(ledger)) as? [String: Any])
        ledgerJSON["unknown"] = ["nested": "kept"]
        let rawLedger = String(decoding: try JSONSerialization.data(withJSONObject: ledgerJSON), as: UTF8.self)
        try store.importRemote([.ledger(ledger)], rawPayloads: [ledger.opId: rawLedger])
        let reencoded = RecordCodec.ledgerRecord(ledger, zoneID: zoneID, systemFields: ledgerFields,
                                                 rawPayload: try store.operationPayload(opId: ledger.opId))
        XCTAssertEqual(RecordCodec.decode(reencoded)?.rawPayload, rawLedger)
        XCTAssertNil(reencoded["payloadJSON"])

        let legacy = CKRecord(recordType: "AppointmentOp", recordID: encoded.recordID)
        legacy["payloadJSON"] = raw as CKRecordValue
        XCTAssertEqual(RecordCodec.decode(legacy)?.record, .appointment(op))
        let upgraded = RecordCodec.appointmentRecord(op, zoneID: zoneID, systemFields: RecordCodec.systemFieldData(legacy),
                                                      rawPayload: raw)
        XCTAssertEqual(Set(upgraded.allKeys()).subtracting(upgraded.encryptedValues.allKeys()), ["payloadFormatVersion"])
        XCTAssertTrue(upgraded.changedKeys().contains("payloadJSON"))
        XCTAssertEqual(RecordCodec.decode(upgraded)?.rawPayload, raw)
        payload.removeValue(forKey: "note")
        let huge = "123456789012345678901234567890123456789012345678901"
        let oldBody = String(decoding: try JSONSerialization.data(withJSONObject: payload), as: UTF8.self)
        let preciseBody = "{\"large\":" + huge + "," + oldBody.dropFirst()
        legacy["payloadJSON"] = preciseBody as CKRecordValue
        legacy["note"] = op.note as CKRecordValue?
        let migrated = try XCTUnwrap(RecordCodec.decode(legacy))
        let migratedJSON = try XCTUnwrap(migrated.rawPayload)
        XCTAssertTrue(migratedJSON.contains("keep-me"))
        XCTAssertTrue(migratedJSON.contains(huge))
        XCTAssertEqual(RecordCodec.decode(legacy)?.rawPayload, migratedJSON)
        XCTAssertEqual(try JSONDecoder().decode(AppointmentOp.self, from: Data(migratedJSON.utf8)), op)
        // A protected record with a missing or corrupt encrypted field never reads a plaintext substitute.
        upgraded["payloadJSON"] = raw as CKRecordValue
        upgraded.encryptedValues["encryptedOperation"] = nil
        XCTAssertNil(RecordCodec.decode(upgraded))
        upgraded.encryptedValues["encryptedOperation"] = "not JSON" as CKRecordValue
        XCTAssertNil(RecordCodec.decode(upgraded))
        let downgraded = CKRecord(recordType: "AppointmentOp", recordID: encoded.recordID)
        downgraded["payloadFormatVersion"] = 2 as CKRecordValue
        downgraded["encryptedOperation"] = raw as CKRecordValue
        XCTAssertFalse(downgraded.encryptedValues.allKeys().contains("encryptedOperation"))
        XCTAssertNil(RecordCodec.decode(downgraded))

        let userInfo: [String: Any] = [CKErrorUserDidResetEncryptedDataKey: NSNumber(value: true)]
        XCTAssertTrue(RecordCodec.cloudKitKeychainReset(userInfo))
        XCTAssertFalse(RecordCodec.cloudKitKeychainReset([:]))
        XCTAssertEqual(Array(OutboxBatch.prefix(Array(0..<300))).count, 250)
    }

    func testServerRecordChangedKeepsTheLocalLabel() throws {
        let store = try LocalStore()
        let op = create(id: uid(1), opId: uid(2))
        try store.commit(op)
        let session = SyncSession(store: store)
        try session.noteServerRecordChanged(opId: op.opId, recordType: "AppointmentOp", payload: "local")
        XCTAssertEqual(try store.outboxIds(), [])
        XCTAssertEqual(try store.appointmentOps().first?.clientLabel, "Stefan")
        XCTAssertEqual(try store.quarantineReason(opId: op.opId), "serverRecordChanged")
        XCTAssertEqual(session.phase, .conflict)
    }

    @MainActor
    func testHarnessButtonsKeepAttendanceWhenTheAppointmentIsResolved() throws {
        let model = HarnessModel(store: try LocalStore(), startSync: false)
        XCTAssertEqual(HarnessCopy.patternLine, "pattern not modified")
        model.createStefan()
        let appointment = try XCTUnwrap(model.rows.first?.id)
        model.selected = appointment
        model.moveSelected(to: 12 * 60)
        model.markAttendance(.attended)
        let phone = try LocalStore()
        try TwoStoreSimulation.exchange(model.session.store, phone)
        let created = try XCTUnwrap(model.session.store.appointmentOps().first { $0.kind == .create })
        try phone.commit(move(appointment, opId: uid(40), minutes: 16 * 60, predecessors: [created.opId]))
        try TwoStoreSimulation.exchange(model.session.store, phone)
        model.reload()
        XCTAssertFalse(model.conflictLines.isEmpty)
        let ledgerBefore = try model.session.store.projection().ledger
        model.resolveScheduleToLatestMove()
        XCTAssertEqual(try model.session.store.projection().ledger, ledgerBefore)
        XCTAssertEqual(model.balance, -1)
        XCTAssertTrue(model.rows[0].title.contains("16:00"))
        model.signOut()
        XCTAssertEqual(model.session.phase, .needsDiscardOrExport)
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertEqual(model.balance, 0)
        XCTAssertTrue(model.conflictLines.isEmpty && model.quarantineLines.isEmpty)
        XCTAssertNil(model.selected)
        XCTAssertFalse(model.session.mayUpload)
        model.createStefan()
        XCTAssertThrowsError(try model.session.store.exportSnapshot())
    }

    @MainActor
    func testFailedAccountOpeningClearsThePracticeAndFencesOldCallbacks() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = HarnessModel(store: try LocalStore())
        try model.openPractice(verifiedAccount: "fake A", directory: folder)
        model.createStefan()
        let visit = try XCTUnwrap(model.rows.first?.id)
        let old = model.session
        let blocked = folder.appending(path: "occupied")
        try Data([0]).write(to: blocked)
        XCTAssertThrowsError(try model.openPractice(verifiedAccount: "fake B", directory: blocked))
        XCTAssertTrue(model.rows.isEmpty)
        XCTAssertNil(model.selected)
        XCTAssertFalse(old.mayUpload)
        XCTAssertThrowsError(try old.store.acknowledge([visit]))
        try model.openPractice(verifiedAccount: "fake B", directory: folder)
        XCTAssertTrue(model.rows.isEmpty)
        model.createStefan()
        XCTAssertNotEqual(model.rows.first?.id, visit)
        try model.openPractice(verifiedAccount: "fake A", directory: folder)
        XCTAssertEqual(model.rows.map(\.id), [visit])
        XCTAssertEqual(try model.session.store.outboxIds().count, 1)
    }


    @MainActor
    func testOfflineOpeningRequiresTheSameLocalIdentityAndKeepsSendsPaused() throws {
        let token = NSString(string: "fake token A")
        let other = NSString(string: "fake token B")
        XCTAssertTrue(OfflineAccountBinding.identityUnchanged(from: nil, to: nil))
        XCTAssertTrue(OfflineAccountBinding.identityUnchanged(from: token, to: token))
        XCTAssertFalse(OfflineAccountBinding.identityUnchanged(from: token, to: other))
        XCTAssertFalse(OfflineAccountBinding.identityUnchanged(from: token, to: nil))
        XCTAssertFalse(OfflineAccountBinding.identityUnchanged(from: nil, to: other))
        XCTAssertNil(OfflineAccountBinding(account: "A", before: token, after: other))
        XCTAssertNil(OfflineAccountBinding(account: "A", before: nil, after: nil))
        let saved = try XCTUnwrap(OfflineAccountBinding(account: "A", before: token, after: token))
        let cached = try JSONDecoder().decode(OfflineAccountBinding.self, from: JSONEncoder().encode(saved))
        XCTAssertFalse(cached.matches(nil))
        XCTAssertFalse(cached.matches(other))
        XCTAssertTrue(cached.matches(NSString(string: "fake token A")))
        XCTAssertTrue(CloudKitAdapter.mayOpenOffline(after: CKError(.networkUnavailable)))
        XCTAssertFalse(CloudKitAdapter.mayOpenOffline(after: CKError(.permissionFailure)))

        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let online = HarnessModel(store: try LocalStore())
        try online.openPractice(verifiedAccount: cached.account, directory: folder)
        online.createStefan()
        let offline = HarnessModel(store: try LocalStore())
        try offline.openPractice(verifiedAccount: cached.account, directory: folder, allowCloudSends: false)
        XCTAssertEqual(offline.rows, online.rows)
        offline.markAttendance(.attended)
        XCTAssertFalse(offline.session.mayUpload)
        XCTAssertEqual(try offline.session.store.outboxIds().count, 2)
    }

}
