import CryptoKit
import Foundation
import GRDB
import SlotItPoCDomain

public enum StoreModuleMarker {
    public static let name = "SlotItPoCStore"
}

public struct SnapshotEnvelope: Equatable, Sendable, Codable {
    public var format: String
    public var formatVersion: Int
    public var appSchemaVersion: Int
    public var exportedAt: Date
    public var zoneName: String
    public var generation: Int
    public var appointmentOps: [AppointmentOp]
    public var ledgerOps: [LedgerOp]
    public var contentHash: String

    public init(
        format: String = "slotit-snapshot",
        formatVersion: Int = 1,
        appSchemaVersion: Int = 2,
        exportedAt: Date = Date(),
        zoneName: String = PoCConstants.zoneName,
        generation: Int,
        appointmentOps: [AppointmentOp],
        ledgerOps: [LedgerOp],
        contentHash: String
    ) {
        self.format = format
        self.formatVersion = formatVersion
        self.appSchemaVersion = appSchemaVersion
        self.exportedAt = exportedAt
        self.zoneName = zoneName
        self.generation = generation
        self.appointmentOps = appointmentOps
        self.ledgerOps = ledgerOps
        self.contentHash = contentHash
    }
}

public enum SignOutDecision: Equatable, Sendable {
    case hidPractice
    case needsDiscardOrExport
}

public enum AccountStoreError: Error {
    case verificationRequired, differentOwner
}

public final class LocalStore {
    public let filePath: String?
    public let accountID: String?
    private let access = NSLock()
    private var revoked = false
    private let db: DatabaseQueue
    public static let migrator = makeMigrator()

    public convenience init(path: String? = nil) throws {
        try self.init(path: path, owner: nil)
    }

    /// Only the verified CloudKit record name selects a database. Legacy unbound files stay in place.
    public convenience init(verifiedAccount: String, directory: URL) throws {
        guard !verifiedAccount.isEmpty else { throw AccountStoreError.verificationRequired }
        let digest = SHA256.hash(data: Data(verifiedAccount.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = directory.appending(path: "Accounts/").appending(path: digest).appending(path: "practice.sqlite")
        try self.init(path: url.path, owner: verifiedAccount)
    }

    private init(path: String?, owner: String?) throws {
        accountID = owner
        filePath = path
        if let path {
            let directory = (path as NSString).deletingLastPathComponent
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            db = try DatabaseQueue(path: path)
            try db.inDatabase { try $0.execute(sql: "PRAGMA journal_mode = WAL") }
            #if os(iOS)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                ofItemAtPath: path
            )
            #endif
        } else {
            db = try DatabaseQueue()
        }
        try copyBeforePendingMigration()
        try Self.migrator.migrate(db)
        try db.write { db in
            let saved = try String.fetchOne(db, sql: "SELECT owner FROM account_binding")
            if let saved {
                guard saved == owner else { throw AccountStoreError.differentOwner }
            } else if let owner {
                guard try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM appointment_op UNION ALL SELECT 1 FROM ledger_op)") == false
                else { throw AccountStoreError.differentOwner }
                try db.execute(sql: "INSERT INTO account_binding VALUES (?)", arguments: [owner])
            }
            if owner != nil { try db.execute(sql: "UPDATE practice_state SET hidden = 0 WHERE id = 1") }
        }
        revoked = try db.read { try Int.fetchOne($0, sql: "SELECT hidden FROM practice_state WHERE id = 1") == 1 }
    }

    public var canAccessPractice: Bool { access.withLock { !revoked } }

    public func revokeAccount() {
        access.withLock { revoked = true }
    }

    private func read<T>(_ body: (Database) throws -> T) throws -> T {
        try access.withLock {
            guard !revoked else { throw AccountStoreError.verificationRequired }
            return try db.read(body)
        }
    }

    private func write<T>(_ body: (Database) throws -> T) throws -> T {
        try access.withLock {
            guard !revoked else { throw AccountStoreError.verificationRequired }
            return try db.write(body)
        }
    }

    public static func makeMigrator() -> DatabaseMigrator {
        var migrator = DatabaseMigrator()
        migrator.registerMigration("v1", migrate: migrateV1)
        migrator.registerMigration("v2", migrate: migrateV2)
        migrator.registerMigration("account-binding") { db in
            try db.execute(sql: "CREATE TABLE account_binding (owner TEXT PRIMARY KEY NOT NULL)")
        }
        return migrator
    }

    public func commit(_ op: AppointmentOp) throws {
        let existing = try appointmentOps()
        try validateAppointmentCommit(op, existing: existing)
        var stored = op
        if stored.authoredGeneration == nil {
            stored.authoredGeneration = try acceptedGeneration()
        }
        try write { db in
            try insertAppointment(db, stored, outbox: true)
            try rebuild(db)
        }
    }

    public func commit(_ op: LedgerOp) throws {
        var stored = op
        if stored.authoredGeneration == nil {
            stored.authoredGeneration = try acceptedGeneration()
        }
        try write { db in
            try insertLedger(db, stored, outbox: true)
            try rebuild(db)
        }
    }

    public func appointmentOps() throws -> [AppointmentOp] {
        try read { try fetchAppointments($0) }
    }

    public func ledgerOps() throws -> [LedgerOp] {
        try read { try fetchLedger($0) }
    }

    public func projection() throws -> PracticeProjection {
        try read { db in
            PracticeProjection.make(appointments: try fetchAppointments(db), ledger: try fetchLedger(db))
        }
    }

    public func outboxIds() throws -> Set<UUID> {
        try read { db in
            let rows = try String.fetchAll(db, sql: "SELECT op_id FROM outbox")
            return Set(rows.compactMap(UUID.init(uuidString:)))
        }
    }

    public func quarantinedIds() throws -> Set<UUID> {
        try read { db in
            let rows = try String.fetchAll(db, sql: "SELECT op_id FROM quarantine")
            return Set(rows.compactMap(UUID.init(uuidString:)))
        }
    }

    public func acceptedGeneration() throws -> Int? {
        try read { db in
            try Int.fetchOne(db, sql: "SELECT accepted_generation FROM practice_state WHERE id = 1")
        }
    }

    public func materializedBalance() throws -> Int {
        try read { db in
            try Int.fetchOne(db, sql: "SELECT balance FROM ledger_view WHERE id = 1") ?? 0
        }
    }

    public func exportSnapshot(now: Date = Date()) throws -> SnapshotEnvelope {
        let appointments = try appointmentOps()
        let ledger = try ledgerOps()
        let ids = appointments.map(\.opId) + ledger.map(\.opId)
        let generation = try acceptedGeneration() ?? 0
        return SnapshotEnvelope(
            exportedAt: now,
            generation: generation,
            appointmentOps: appointments,
            ledgerOps: ledger,
            contentHash: contentHash(opIds: ids)
        )
    }

    /// Install a snapshot locally and clear the outbox. The caller uploads it and then records the new generation.
    public func replaceWithSnapshot(_ snapshot: SnapshotEnvelope) throws {
        try write { db in
            try db.execute(sql: "DELETE FROM appointment_op")
            try db.execute(sql: "DELETE FROM ledger_op")
            try db.execute(sql: "DELETE FROM outbox")
            try db.execute(sql: "DELETE FROM quarantine")
            try db.execute(sql: "DELETE FROM sync_engine_state")
            try db.execute(sql: "DELETE FROM ck_system_field")
            for op in snapshot.appointmentOps { try insertAppointment(db, op, outbox: false) }
            for op in snapshot.ledgerOps { try insertLedger(db, op, outbox: false) }
            try db.execute(
                sql: "UPDATE practice_state SET accepted_generation = ?, restore_pending = 1 WHERE id = 1",
                arguments: [snapshot.generation]
            )
            try rebuild(db)
        }
    }

    public func markGenerationUploaded(_ generation: Int) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE practice_state SET accepted_generation = ?, restore_pending = 0 WHERE id = 1",
                arguments: [generation]
            )
        }
    }

    @discardableResult
    public func adoptFetchedSnapshot(
        appointments: [AppointmentOp],
        ledger: [LedgerOp],
        generation: Int?,
        contentHash remoteHash: String?,
        opCount: Int?,
        sawZoneDeletion: Bool,
        fetchIsFullSnapshot: Bool,
        rawPayloads: [UUID: String] = [:]
    ) throws -> AdoptionAction {
        let localAppointments = try appointmentOps()
        let localLedger = try ledgerOps()
        let localIds = Set(localAppointments.map(\.opId) + localLedger.map(\.opId))
        let unsent = try outboxIds()
        let remoteIds = Set(appointments.map(\.opId) + ledger.map(\.opId))
        let complete: Bool
        if let generation, let remoteHash, let opCount {
            complete = generationIsComplete(contentHash: remoteHash, opCount: opCount, fetchedOpIds: Array(remoteIds))
            _ = generation
        } else {
            complete = false
        }
        let action = decideAdoption(AdoptionInput(
            acceptedGeneration: try acceptedGeneration(),
            remoteGeneration: complete ? generation : nil,
            remoteComplete: complete,
            remoteOpIds: remoteIds,
            localOpIds: localIds,
            unsentOpIds: unsent,
            sawZoneDeletion: sawZoneDeletion,
            fetchIsFullSnapshot: fetchIsFullSnapshot
        ))
        if case .adoptRemoteAndQuarantine(let obsolete) = action, let generation {
            try write { db in
                for id in obsolete.sorted(by: { $0.uuidString < $1.uuidString }) {
                    let appointmentPayload = try String.fetchOne(
                        db,
                        sql: "SELECT payload_json FROM appointment_op WHERE op_id = ?",
                        arguments: [id.uuidString]
                    )
                    let ledgerPayload = try String.fetchOne(
                        db,
                        sql: "SELECT payload_json FROM ledger_op WHERE op_id = ?",
                        arguments: [id.uuidString]
                    )
                    let payload = appointmentPayload ?? ledgerPayload ?? ""
                    let recordType = appointmentPayload == nil ? "LedgerOp" : "AppointmentOp"
                    try db.execute(
                        sql: """
                            INSERT OR REPLACE INTO quarantine (op_id, record_type, reason, payload_json)
                            VALUES (?, ?, 'obsolete-after-restore', ?)
                            """,
                        arguments: [id.uuidString, recordType, payload]
                    )
                    try db.execute(sql: "DELETE FROM outbox WHERE op_id = ?", arguments: [id.uuidString])
                    try db.execute(sql: "DELETE FROM appointment_op WHERE op_id = ?", arguments: [id.uuidString])
                    try db.execute(sql: "DELETE FROM ledger_op WHERE op_id = ?", arguments: [id.uuidString])
                }
                for op in appointments { try insertAppointment(db, op, outbox: false, rawPayload: rawPayloads[op.opId]) }
                for op in ledger { try insertLedger(db, op, outbox: false, rawPayload: rawPayloads[op.opId]) }
                try db.execute(
                    sql: "UPDATE practice_state SET accepted_generation = ?, restore_pending = 0 WHERE id = 1",
                    arguments: [generation]
                )
                try rebuild(db)
            }
        }
        return action
    }

    /// Inserts fetched ops. A generation record is ignored here. Only adoption or `markGenerationUploaded` moves the accepted generation.
    public func importRemote(_ records: [SyncRecord], rawPayloads: [UUID: String] = [:]) throws {
        try write { db in
            for record in records {
                switch record {
                case .appointment(let op):
                    try insertAppointment(db, op, outbox: false, rawPayload: rawPayloads[op.opId])
                case .ledger(let op):
                    try insertLedger(db, op, outbox: false, rawPayload: rawPayloads[op.opId])
                case .generation:
                    break
                }
            }
            try rebuild(db)
        }
    }

    public func unsentRecords() throws -> [SyncRecord] {
        let unsent = try outboxIds()
        let appointments = try appointmentOps().filter { unsent.contains($0.opId) }.map(SyncRecord.appointment)
        let ledger = try ledgerOps().filter { unsent.contains($0.opId) }.map(SyncRecord.ledger)
        return appointments + ledger
    }

    public func acknowledge(_ opIds: [UUID]) throws {
        try write { db in
            for id in opIds {
                try db.execute(sql: "DELETE FROM outbox WHERE op_id = ?", arguments: [id.uuidString])
            }
        }
    }

    public func signOutRequested() throws -> SignOutDecision {
        try access.withLock {
            guard !revoked else { return .hidPractice }
            // Revoke first, even if saving the hidden state fails.
            revoked = true
            return try db.write { db in
                let pending = try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM outbox)") == true
                try db.execute(sql: "UPDATE practice_state SET hidden = 1 WHERE id = 1")
                return pending ? .needsDiscardOrExport : .hidPractice
            }
        }
    }

    public func discardUnsent() throws {
        let unsent = try outboxIds()
        try write { db in
            for id in unsent {
                try db.execute(sql: "DELETE FROM appointment_op WHERE op_id = ?", arguments: [id.uuidString])
                try db.execute(sql: "DELETE FROM ledger_op WHERE op_id = ?", arguments: [id.uuidString])
                try db.execute(sql: "DELETE FROM outbox WHERE op_id = ?", arguments: [id.uuidString])
            }
            try rebuild(db)
        }
    }

    public func isHidden() throws -> Bool { !canAccessPractice }

    public func saveEngineState(_ data: Data) throws {
        try write { db in
            try db.execute(sql: "DELETE FROM sync_engine_state")
            try db.execute(sql: "INSERT INTO sync_engine_state (id, blob) VALUES (1, ?)", arguments: [data])
        }
    }

    public func loadEngineState() throws -> Data? {
        try read { db in
            try Data.fetchOne(db, sql: "SELECT blob FROM sync_engine_state WHERE id = 1")
        }
    }

    public func debugSetPayload(opId: UUID, json: String) throws {
        try write { db in
            try db.execute(sql: "UPDATE appointment_op SET payload_json = ? WHERE op_id = ?", arguments: [json, opId.uuidString])
        }
    }

    public func resavePayloadPreservingUnknown(opId: UUID) throws {
        try write { db in
            guard let json = try String.fetchOne(db, sql: "SELECT payload_json FROM appointment_op WHERE op_id = ?", arguments: [opId.uuidString]) else {
                return
            }
            let data = Data(json.utf8)
            let object = try JSONSerialization.jsonObject(with: data)
            let rewritten = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
            try db.execute(
                sql: "UPDATE appointment_op SET payload_json = ? WHERE op_id = ?",
                arguments: [String(decoding: rewritten, as: UTF8.self), opId.uuidString]
            )
        }
    }

    public func operationPayload(opId: UUID) throws -> String? {
        try read { db in
            try String.fetchOne(db, sql: """
                SELECT payload_json FROM appointment_op WHERE op_id = ?
                UNION ALL SELECT payload_json FROM ledger_op WHERE op_id = ?
                """, arguments: [opId.uuidString, opId.uuidString])
        }
    }

    public func note(opId: UUID) throws -> String? {
        try read { db in
            try String.fetchOne(db, sql: "SELECT note FROM appointment_op WHERE op_id = ?", arguments: [opId.uuidString])
        }
    }

    public func appointmentPhases() throws -> [(id: String, phase: String)] {
        try read { db in
            try Row.fetchAll(db, sql: "SELECT appointment_id, phase FROM appointment_view ORDER BY appointment_id").map { row in
                let id: String = row["appointment_id"]
                let phase: String = row["phase"]
                return (id, phase)
            }
        }
    }

    public func restorePending() throws -> Bool {
        try read { db in
            try Int.fetchOne(db, sql: "SELECT restore_pending FROM practice_state WHERE id = 1") == 1
        }
    }

    public func hasFetchedZone() throws -> Bool {
        try read { db in
            try Int.fetchOne(db, sql: "SELECT has_fetched_zone FROM practice_state WHERE id = 1") == 1
        }
    }

    public func setHasFetchedZone(_ value: Bool) throws {
        try write { db in
            try db.execute(
                sql: "UPDATE practice_state SET has_fetched_zone = ? WHERE id = 1",
                arguments: [value ? 1 : 0]
            )
        }
    }

    public func saveSystemFields(recordName: String, data: Data) throws {
        try write { db in
            try db.execute(
                sql: "INSERT OR REPLACE INTO ck_system_field (record_name, blob) VALUES (?, ?)",
                arguments: [recordName, data]
            )
        }
    }

    public func systemFields(recordName: String) throws -> Data? {
        try read { db in
            try Data.fetchOne(db, sql: "SELECT blob FROM ck_system_field WHERE record_name = ?", arguments: [recordName])
        }
    }

    /// Keeps the local op. Removes it from the outbox so it is not uploaded again and merged.
    public func quarantine(opId: UUID, recordType: String, reason: String, payload: String) throws {
        try write { db in
            try db.execute(
                sql: """
                    INSERT OR REPLACE INTO quarantine (op_id, record_type, reason, payload_json)
                    VALUES (?, ?, ?, ?)
                    """,
                arguments: [opId.uuidString, recordType, reason, payload]
            )
            try db.execute(sql: "DELETE FROM outbox WHERE op_id = ?", arguments: [opId.uuidString])
        }
    }

    public func quarantineReason(opId: UUID) throws -> String? {
        try read { db in
            try String.fetchOne(db, sql: "SELECT reason FROM quarantine WHERE op_id = ?", arguments: [opId.uuidString])
        }
    }

    private func copyBeforePendingMigration() throws {
        guard let filePath, FileManager.default.fileExists(atPath: filePath) else { return }
        let pending = try db.read { db -> [String] in
            let applied = try Self.migrator.appliedMigrations(db)
            return Self.migrator.migrations.filter { !applied.contains($0) }
        }
        guard let next = pending.first else { return }
        let folder = ((filePath as NSString).deletingLastPathComponent as NSString).appendingPathComponent("PreMigration/\(next)")
        try FileManager.default.createDirectory(atPath: folder, withIntermediateDirectories: true)
        let destination = (folder as NSString).appendingPathComponent("practice.sqlite")
        if !FileManager.default.fileExists(atPath: destination) {
            try FileManager.default.copyItem(atPath: filePath, toPath: destination)
        }
    }
}

extension LocalStore {
    static func migrateV1(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE appointment_op (
                op_id TEXT PRIMARY KEY,
                appointment_id TEXT NOT NULL,
                kind TEXT NOT NULL,
                idempotency_key TEXT NOT NULL,
                predecessor_op_ids TEXT NOT NULL,
                civil_date TEXT,
                minutes_from_midnight INTEGER,
                time_zone_identifier TEXT,
                duration_minutes INTEGER,
                pattern_id TEXT,
                client_id TEXT,
                resolves_op_ids TEXT NOT NULL,
                client_label TEXT,
                authored_generation INTEGER,
                payload_json TEXT NOT NULL
            );
            CREATE TABLE ledger_op (
                op_id TEXT PRIMARY KEY,
                idempotency_key TEXT NOT NULL,
                appointment_id TEXT NOT NULL,
                reason TEXT NOT NULL,
                units INTEGER NOT NULL,
                corrects_op_id TEXT,
                resolves_op_ids TEXT NOT NULL,
                chosen_op_id TEXT,
                authored_generation INTEGER,
                payload_json TEXT NOT NULL
            );
            CREATE TABLE outbox (op_id TEXT PRIMARY KEY, record_type TEXT NOT NULL);
            CREATE TABLE quarantine (
                op_id TEXT PRIMARY KEY,
                record_type TEXT NOT NULL,
                reason TEXT NOT NULL,
                payload_json TEXT NOT NULL
            );
            CREATE TABLE practice_state (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                accepted_generation INTEGER,
                restore_pending INTEGER NOT NULL DEFAULT 0,
                hidden INTEGER NOT NULL DEFAULT 0
            );
            INSERT INTO practice_state (id, accepted_generation, restore_pending, hidden) VALUES (1, NULL, 0, 0);
            CREATE TABLE sync_engine_state (id INTEGER PRIMARY KEY CHECK (id = 1), blob BLOB NOT NULL);
            CREATE TABLE ck_system_field (record_name TEXT PRIMARY KEY, blob BLOB NOT NULL);
            CREATE TABLE appointment_view (
                appointment_id TEXT PRIMARY KEY,
                phase TEXT NOT NULL,
                minutes INTEGER,
                overlap INTEGER NOT NULL,
                label TEXT
            );
            CREATE TABLE ledger_view (
                id INTEGER PRIMARY KEY CHECK (id = 1),
                balance INTEGER NOT NULL,
                conflict_count INTEGER NOT NULL
            );
            """)
    }

    static func migrateV2(_ db: Database) throws {
        try db.alter(table: "appointment_op") { table in
            table.add(column: "note", .text)
        }
        try db.alter(table: "practice_state") { table in
            table.add(column: "has_fetched_zone", .integer).notNull().defaults(to: 0)
        }
    }
}

private func insertAppointment(_ db: Database, _ op: AppointmentOp, outbox: Bool, rawPayload: String? = nil) throws {
    let payload: String
    if let raw = preservedPayload(rawPayload) {
        payload = raw
    } else {
        payload = String(decoding: try JSONEncoder().encode(op), as: UTF8.self)
    }
    try db.execute(
        sql: """
            INSERT INTO appointment_op (
                op_id, appointment_id, kind, idempotency_key, predecessor_op_ids, civil_date,
                minutes_from_midnight, time_zone_identifier, duration_minutes, pattern_id, client_id,
                resolves_op_ids, client_label, authored_generation, payload_json, note
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(op_id) DO NOTHING
            """,
        arguments: [
            op.opId.uuidString, op.appointmentId.uuidString, op.kind.rawValue, op.idempotencyKey,
            join(op.predecessorOpIds), op.civilDate?.iso, op.minutesFromMidnight, op.timeZoneIdentifier,
            op.durationMinutes, op.patternId?.uuidString, op.clientId?.uuidString, join(op.resolvesOpIds),
            op.clientLabel, op.authoredGeneration, payload, op.note,
        ]
    )
    if outbox {
        try db.execute(
            sql: "INSERT OR IGNORE INTO outbox (op_id, record_type) VALUES (?, 'AppointmentOp')",
            arguments: [op.opId.uuidString]
        )
    }
}

private func insertLedger(_ db: Database, _ op: LedgerOp, outbox: Bool, rawPayload: String? = nil) throws {
    let payload: String
    if let raw = preservedPayload(rawPayload) {
        payload = raw
    } else {
        payload = String(decoding: try JSONEncoder().encode(op), as: UTF8.self)
    }
    try db.execute(
        sql: """
            INSERT INTO ledger_op (
                op_id, idempotency_key, appointment_id, reason, units, corrects_op_id,
                resolves_op_ids, chosen_op_id, authored_generation, payload_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(op_id) DO NOTHING
            """,
        arguments: [
            op.opId.uuidString, op.idempotencyKey, op.appointmentId.uuidString, op.reason.rawValue,
            op.units, op.correctsOpId?.uuidString, join(op.resolvesOpIds), op.chosenOpId?.uuidString,
            op.authoredGeneration, payload,
        ]
    )
    if outbox {
        try db.execute(
            sql: "INSERT OR IGNORE INTO outbox (op_id, record_type) VALUES (?, 'LedgerOp')",
            arguments: [op.opId.uuidString]
        )
    }
}

private func fetchAppointments(_ db: Database) throws -> [AppointmentOp] {
    let rows = try Row.fetchAll(db, sql: "SELECT * FROM appointment_op ORDER BY op_id")
    return try rows.map { row in
        if let payload: String = row["payload_json"], let data = payload.data(using: .utf8) {
            var op = try JSONDecoder().decode(AppointmentOp.self, from: data)
            op.note = row["note"]
            return op
        }
        throw DatabaseError(resultCode: .SQLITE_ERROR, message: "appointment payload missing")
    }
}

private func fetchLedger(_ db: Database) throws -> [LedgerOp] {
    let rows = try Row.fetchAll(db, sql: "SELECT payload_json FROM ledger_op ORDER BY op_id")
    return try rows.map { row in
        let payload: String = row["payload_json"]
        return try JSONDecoder().decode(LedgerOp.self, from: Data(payload.utf8))
    }
}

private func rebuild(_ db: Database) throws {
    try db.execute(sql: "DELETE FROM appointment_view")
    try db.execute(sql: "DELETE FROM ledger_view")
    let projection = PracticeProjection.make(
        appointments: try fetchAppointments(db),
        ledger: try fetchLedger(db)
    )
    for row in projection.schedule.appointments {
        let minutes: Int?
        let phase: String
        switch row.phase {
        case .confirmed(let slot):
            phase = "confirmed"
            minutes = slot.minutesFromMidnight
        case .cancelled:
            phase = "cancelled"
            minutes = nil
        case .conflictHold:
            phase = "conflict"
            minutes = nil
        }
        try db.execute(
            sql: "INSERT INTO appointment_view (appointment_id, phase, minutes, overlap, label) VALUES (?, ?, ?, ?, ?)",
            arguments: [row.appointmentId.uuidString, phase, minutes, row.overlap ? 1 : 0, row.clientLabel]
        )
    }
    try db.execute(
        sql: "INSERT INTO ledger_view (id, balance, conflict_count) VALUES (1, ?, ?)",
        arguments: [projection.ledger.balanceContribution, projection.ledger.conflicts.count]
    )
}

private func join(_ ids: [UUID]) -> String {
    ids.map(\.uuidString).joined(separator: ",")
}

private func preservedPayload(_ raw: String?) -> String? {
    guard let raw, let data = raw.data(using: .utf8), (try? JSONSerialization.jsonObject(with: data)) != nil else {
        return nil
    }
    return raw
}
