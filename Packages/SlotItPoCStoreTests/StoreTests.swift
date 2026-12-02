import CryptoKit
import GRDB
import XCTest
@testable import SlotItPoCDomain
@testable import SlotItPoCStore

final class StoreTests: XCTestCase {
    private let date = CivilDate(year: 2026, month: 11, day: 18)
    private let zone = "Europe/Amsterdam"
    private let duration = 90

    private func uid(_ value: Int) -> UUID {
        UUID(uuidString: String(format: "00000000-0000-4000-8000-%012x", value))!
    }

    private func create(id: UUID, opId: UUID, minutes: Int = 15 * 60) -> AppointmentOp {
        AppointmentOp.manualCreate(
            opId: opId,
            appointmentId: id,
            date: date,
            minutes: minutes,
            zone: zone,
            duration: duration
        )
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
            durationMinutes: duration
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

    private func phase(_ store: LocalStore, _ appointment: UUID) throws -> SchedulePhase {
        let row = try XCTUnwrap(store.projection().schedule.appointments.first { $0.appointmentId == appointment })
        return row.phase
    }

    func testReplayF1F1bF2ThroughTheStore() throws {
        let appointment = uid(1)
        let f1 = try LocalStore()
        let c = create(id: appointment, opId: uid(2))
        try f1.commit(c)
        try f1.commit(move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId]))
        try f1.commit(move(appointment, opId: uid(4), minutes: 16 * 60, predecessors: [c.opId]))
        guard case .conflictHold(let holds) = try phase(f1, appointment) else {
            return XCTFail("F1 should hold both moves")
        }
        XCTAssertEqual(Set(holds.map(\.minutesFromMidnight)), [12 * 60, 16 * 60])
        XCTAssertEqual(try f1.appointmentPhases().map(\.phase), ["conflict"])
        XCTAssertEqual(try f1.outboxIds().count, 3)

        let chain = try LocalStore()
        let c2 = create(id: appointment, opId: uid(2))
        let m12 = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c2.opId])
        try chain.commit(c2)
        try chain.commit(m12)
        try chain.commit(move(appointment, opId: uid(4), minutes: 16 * 60, predecessors: [m12.opId]))
        guard case .confirmed(let slot) = try phase(chain, appointment) else {
            return XCTFail("F1b should confirm 16:00")
        }
        XCTAssertEqual(slot.minutesFromMidnight, 16 * 60)

        let versus = try LocalStore()
        let c3 = create(id: appointment, opId: uid(2))
        try versus.commit(c3)
        try versus.commit(move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c3.opId]))
        try versus.commit(cancel(appointment, opId: uid(4), predecessors: [c3.opId]))
        guard case .conflictHold(let both) = try phase(versus, appointment) else {
            return XCTFail("F2 should hold the move and the original time")
        }
        XCTAssertEqual(Set(both.map(\.minutesFromMidnight)), [12 * 60, 15 * 60])
    }

    func testReplayF5F6AndGeneratedIdentity() throws {
        let appointment = uid(1)
        let debits = try LocalStore()
        try debits.commit(create(id: appointment, opId: uid(2)))
        try debits.commit(LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(3)))
        try debits.commit(LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(4)))
        let ledger = try debits.projection().ledger
        XCTAssertEqual(ledger.balanceContribution, -1)
        XCTAssertEqual(try debits.materializedBalance(), -1)
        XCTAssertEqual(ledger.suppressedOpIds.count, 1)

        let clash = try LocalStore()
        try clash.commit(LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(5)))
        try clash.commit(LedgerOp.attendance(appointmentId: appointment, reason: .noShow, opId: uid(6)))
        XCTAssertEqual(try clash.materializedBalance(), 0)
        XCTAssertEqual(try clash.projection().ledger.conflicts.count, 1)
        XCTAssertEqual(try clash.projection().ledger.outcomes[appointment], .unresolved)

        let pattern = uid(20)
        let generated = try LocalStore()
        let first = try XCTUnwrap(AppointmentOp.makeGenerated(
            opId: uid(21), patternId: pattern, date: date, minutes: 15 * 60, zone: zone, duration: duration
        ))
        let second = try XCTUnwrap(AppointmentOp.makeGenerated(
            opId: uid(22), patternId: pattern, date: date, minutes: 15 * 60, zone: zone, duration: duration
        ))
        try generated.commit(first)
        try generated.commit(second)
        XCTAssertEqual(try generated.projection().schedule.appointments.count, 1)
        var illegal = first
        illegal.opId = uid(23)
        illegal.appointmentId = uid(24)
        try generated.commit(illegal)
        let afterIllegal = try generated.projection().schedule
        XCTAssertEqual(afterIllegal.appointments.count, 1)
        XCTAssertEqual(afterIllegal.quarantinedOpIds, [illegal.opId])

        let overlap = try LocalStore()
        try overlap.commit(create(id: uid(30), opId: uid(31)))
        try overlap.commit(create(id: uid(32), opId: uid(33)))
        let rows = try overlap.projection().schedule.appointments
        XCTAssertEqual(rows.count, 2)
        XCTAssertTrue(rows.allSatisfy(\.overlap))
    }

    func testCommitRefusesAPartialResolveAndAMissingCivilTime() throws {
        let store = try LocalStore()
        let appointment = uid(1)
        let c = create(id: appointment, opId: uid(2))
        let m1 = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId])
        let m2 = move(appointment, opId: uid(4), minutes: 16 * 60, predecessors: [c.opId])
        try store.commit(c)
        try store.commit(m1)
        try store.commit(m2)
        let bad = AppointmentOp(
            opId: uid(5),
            appointmentId: appointment,
            kind: .resolve,
            idempotencyKey: "resolve:bad",
            predecessorOpIds: [m1.opId],
            resolvesOpIds: [m1.opId]
        )
        XCTAssertThrowsError(try store.commit(bad)) { error in
            guard case CommitError.resolveOmitsSide = error else {
                return XCTFail("unexpected \(error)")
            }
        }
        XCTAssertEqual(try store.appointmentOps().count, 3)

        let gap = AppointmentOp.manualCreate(
            opId: uid(6),
            appointmentId: uid(7),
            date: CivilDate(year: 2026, month: 3, day: 29),
            minutes: 2 * 60 + 30,
            zone: zone,
            duration: 30
        )
        XCTAssertThrowsError(try store.commit(gap)) { error in
            guard case CommitError.nonexistentCivilTime = error else {
                return XCTFail("unexpected \(error)")
            }
        }
        XCTAssertFalse(try store.appointmentOps().contains { $0.opId == gap.opId })
    }

    func testScheduleResolveDoesNotChangeTheLedger() throws {
        let store = try LocalStore()
        let appointment = uid(1)
        let c = create(id: appointment, opId: uid(2))
        let m12 = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId])
        let m16 = move(appointment, opId: uid(4), minutes: 16 * 60, predecessors: [c.opId])
        try store.commit(c)
        try store.commit(m12)
        try store.commit(m16)
        try store.commit(LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(5)))
        try store.commit(LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(6)))
        let before = try store.projection().ledger
        let resolve = AppointmentOp(
            opId: uid(7),
            appointmentId: appointment,
            kind: .resolve,
            idempotencyKey: "resolve:schedule",
            predecessorOpIds: [m12.opId, m16.opId],
            resolvesOpIds: [m16.opId]
        )
        try store.commit(resolve)
        guard case .confirmed(let slot) = try phase(store, appointment) else {
            return XCTFail("expected 16:00")
        }
        XCTAssertEqual(slot.minutesFromMidnight, 16 * 60)
        XCTAssertEqual(try store.projection().ledger, before)
        XCTAssertEqual(try store.materializedBalance(), -1)
    }

    func testV1DatabaseGainsNoteAndKeepsUnknownJSON() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let path = folder.appendingPathComponent("practice.sqlite").path
        do {
            var migrator = DatabaseMigrator()
            migrator.registerMigration("v1", migrate: LocalStore.migrateV1)
            let queue = try DatabaseQueue(path: path)
            try migrator.migrate(queue)
        }
        let store = try LocalStore(path: path)
        let copied = folder.appendingPathComponent("PreMigration/v2/practice.sqlite")
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied.path))
        let op = create(id: uid(1), opId: uid(2))
        try store.commit(op)
        let original = try XCTUnwrap(store.operationPayload(opId: op.opId))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(original.utf8)) as? [String: Any])
        var edited = object
        edited["futureField"] = "keep-me"
        let rewritten = try JSONSerialization.data(withJSONObject: edited, options: [.sortedKeys])
        try store.debugSetPayload(opId: op.opId, json: String(decoding: rewritten, as: UTF8.self))
        try store.resavePayloadPreservingUnknown(opId: op.opId)
        let saved = try XCTUnwrap(store.operationPayload(opId: op.opId))
        XCTAssertTrue(saved.contains("keep-me"))
        XCTAssertNil(try store.note(opId: op.opId))
        XCTAssertEqual(try store.appointmentOps().count, 1)
        XCTAssertFalse(try store.hasFetchedZone())
    }

    func testDiscardAfterUpgradingAFixedZoneAccountKeepsItsPossiblySubmittedEdit() throws {
        let account = "fake-fixed-zone-account"
        let digest = SHA256.hash(data: Data(account.utf8)).map { String(format: "%02x", $0) }.joined()
        for from in ["account-binding", "outbox-submission"] {
            let home = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: home) }
            let directory = home.appending(path: "Accounts").appending(path: digest)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let old = LedgerOp.attendance(appointmentId: uid(1), reason: .attended, opId: uid(2))
            do {
                let queue = try DatabaseQueue(path: directory.appending(path: "practice.sqlite").path)
                try LocalStore.migrator.migrate(queue, upTo: "account-binding")
                try queue.write { db in
                    try db.execute(sql: "INSERT INTO account_binding VALUES (?)", arguments: [account])
                    try db.execute(sql: """
                        INSERT INTO ledger_op (op_id, idempotency_key, appointment_id, reason, units, resolves_op_ids, payload_json)
                        VALUES (?, ?, ?, ?, ?, '', ?)
                        """, arguments: [old.opId.uuidString, old.idempotencyKey, old.appointmentId.uuidString,
                                         old.reason.rawValue, old.units, try SnapshotEnvelope.payload(old)])
                    // The fixed-zone sender left this row pending until the server acknowledged it.
                    try db.execute(sql: "INSERT INTO outbox VALUES (?, 'LedgerOp')", arguments: [old.opId.uuidString])
                }
                try LocalStore.migrator.migrate(queue, upTo: from)
            }
            let store = try LocalStore(verifiedAccount: account, directory: home)
            try store.commit(create(id: uid(3), opId: uid(4)))
            let result = try store.discardUnsent()
            XCTAssertEqual(result.discarded, 1, from)
            XCTAssertEqual(result.uploading, 1, from)
            let reopened = try LocalStore(verifiedAccount: account, directory: home)
            XCTAssertEqual(try reopened.outboxIds(), [old.opId], from)
            XCTAssertEqual(try reopened.exportSnapshot().ledgerOps, [old], from)
        }
    }

    func testAdoptRestoreWithoutADeletionEvent() throws {
        let store = try LocalStore()
        let appointment = uid(1)
        let c = create(id: appointment, opId: uid(2))
        try store.commit(c)
        try store.acknowledge([c.opId])
        try store.markGenerationUploaded(1)
        let moved = move(appointment, opId: uid(3), minutes: 12 * 60, predecessors: [c.opId])
        let attended = LedgerOp.attendance(appointmentId: appointment, reason: .attended, opId: uid(4))
        try store.commit(moved)
        try store.commit(attended)
        let hash = try SnapshotEnvelope.digest(appointments: [c], ledger: [])
        let action = try store.adoptFetchedSnapshot(
            appointments: [c],
            ledger: [],
            generation: 2,
            contentHash: hash,
            opCount: 1,
            sawZoneDeletion: false,
            fetchIsFullSnapshot: true
        )
        XCTAssertEqual(action, .adoptRemoteAndQuarantine([moved.opId, attended.opId]))
        XCTAssertTrue(try store.outboxIds().isEmpty)
        XCTAssertEqual(try store.quarantinedIds(), [moved.opId, attended.opId])
        XCTAssertEqual(try store.acceptedGeneration(), 2)
        XCTAssertEqual(try store.materializedBalance(), 0)
        XCTAssertEqual(try store.quarantineReason(opId: moved.opId), "obsolete-after-restore")

        let again = try LocalStore()
        try again.commit(c)
        try again.acknowledge([c.opId])
        try again.markGenerationUploaded(1)
        try again.commit(moved)
        try again.commit(attended)
        let same = try again.adoptFetchedSnapshot(
            appointments: [c],
            ledger: [],
            generation: 2,
            contentHash: hash,
            opCount: 1,
            sawZoneDeletion: true,
            fetchIsFullSnapshot: true
        )
        XCTAssertEqual(same, action)

        let waiting = try LocalStore()
        try waiting.commit(c)
        try waiting.acknowledge([c.opId])
        try waiting.markGenerationUploaded(1)
        try waiting.commit(moved)
        let waited = try waiting.adoptFetchedSnapshot(
            appointments: [c],
            ledger: [],
            generation: 2,
            contentHash: "not-the-hash",
            opCount: 1,
            sawZoneDeletion: false,
            fetchIsFullSnapshot: true
        )
        XCTAssertEqual(waited, .waitForCompleteGeneration)
        XCTAssertEqual(try waiting.outboxIds(), [moved.opId])
        XCTAssertEqual(try waiting.appointmentOps().count, 2)
        XCTAssertEqual(try waiting.acceptedGeneration(), 1)
    }

    func testSignOutLocksUnsentWorkUntilItsVerifiedAccountReturns() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = try LocalStore(verifiedAccount: "fake A", directory: folder)
        let op = create(id: uid(1), opId: uid(2))
        try a.commit(op)
        try a.saveSystemFields(recordName: "example", data: Data([1]))
        try a.saveEngineState(Data([2]))
        XCTAssertEqual(try a.signOutRequested(), .needsDiscardOrExport)
        XCTAssertTrue(try a.isHidden())
        XCTAssertThrowsError(try a.appointmentOps())
        XCTAssertThrowsError(try a.exportSnapshot())
        XCTAssertThrowsError(try a.unsentRecords())
        XCTAssertThrowsError(try a.acknowledge([op.opId]))
        XCTAssertThrowsError(try a.discardUnsent())
        XCTAssertThrowsError(try LocalStore(path: a.filePath))

        let b = try LocalStore(verifiedAccount: "fake B", directory: folder)
        XCTAssertNotEqual(a.filePath, b.filePath)
        XCTAssertTrue(try b.appointmentOps().isEmpty)
        XCTAssertTrue(try b.unsentRecords().isEmpty)
        XCTAssertNil(try b.systemFields(recordName: "example"))
        XCTAssertNil(try b.loadEngineState())
        XCTAssertTrue(try b.exportSnapshot().appointmentOps.isEmpty)
        XCTAssertEqual(try b.signOutRequested(), .hidPractice)
        let returned = try LocalStore(verifiedAccount: "fake A", directory: folder)
        XCTAssertEqual(try returned.exportSnapshot().appointmentOps.map(\.opId), [op.opId])
        XCTAssertEqual(try returned.outboxIds(), [op.opId])
        XCTAssertEqual(try returned.loadEngineState(), Data([2]))
        XCTAssertThrowsError(try a.unsentRecords())
    }

    func testImportDoesNotAcceptAGenerationByItself() throws {
        let store = try LocalStore()
        let op = create(id: uid(1), opId: uid(2))
        try store.importRemote([
            .appointment(op),
            .generation(generation: 4, contentHash: "abc", opCount: 1),
        ])
        XCTAssertNil(try store.acceptedGeneration())
        XCTAssertEqual(try store.appointmentOps().count, 1)
        XCTAssertTrue(try store.outboxIds().isEmpty)
    }
}
