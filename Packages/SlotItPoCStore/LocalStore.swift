import CryptoKit
import Foundation
import GRDB
import SlotItPoCDomain

public enum StoreModuleMarker {
    public static let name = "SlotItPoCStore"
}

package struct PracticeZoneBinding: Codable, Equatable, Sendable {
    package let generation: Int
    package let zone: String
    package let count: Int
    package let digest: String

    package init(generation: Int, zone: String, count: Int, digest: String) {
        self.generation = generation
        self.zone = zone
        self.count = count
        self.digest = digest
    }
}

package struct LocalPracticeBinding: Codable, Equatable {
    package let practice: UUID
    package let zone: PracticeZoneBinding

    package init(practice: UUID, zone: PracticeZoneBinding) {
        self.practice = practice
        self.zone = zone
    }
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
    public var rawPayloads: [UUID: String]
    public var contentHash: String

    public init(
        format: String = "slotit-snapshot",
        formatVersion: Int = 2,
        appSchemaVersion: Int = 2,
        exportedAt: Date = Date(),
        zoneName: String = PoCConstants.zoneName,
        generation: Int,
        appointmentOps: [AppointmentOp],
        ledgerOps: [LedgerOp],
        rawPayloads: [UUID: String] = [:],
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
        self.rawPayloads = rawPayloads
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

public enum CloudDataLoss: String, Error, Sendable {
    case encryptionReset, userPurge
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
        migrator.registerMigration("rotating-practice") { db in
            try db.execute(sql: """
                CREATE TABLE practice_rotation (
                    id INTEGER PRIMARY KEY CHECK (id = 1), binding BLOB, journal BLOB,
                    paused INTEGER NOT NULL DEFAULT 0, upload_hold TEXT, wake_state BLOB
                );
                INSERT INTO practice_rotation(id) VALUES (1);
                ALTER TABLE outbox ADD COLUMN rotation_binding BLOB;
                """)
        }
        migrator.registerMigration("outbox-submission") { db in
            // Older bound rows may already have reached iCloud without an acknowledgement.
            try db.execute(sql: """
                ALTER TABLE outbox ADD COLUMN upload_started INTEGER NOT NULL DEFAULT 0;
                UPDATE outbox SET upload_started = 1 WHERE rotation_binding IS NOT NULL;
                """)
        }
        migrator.registerMigration("observed-practice-head") { db in
            try db.execute(sql: """
                ALTER TABLE practice_rotation ADD COLUMN observed_practice TEXT;
                ALTER TABLE practice_rotation ADD COLUMN highest_observed INTEGER;
                """)
        }
        migrator.registerMigration("fixed-zone-pending-submissions") { db in
            // The account-bound fixed-zone sender had no per-row submission marker.
            // Its unacknowledged rows can survive an earlier upgrade with a NULL zone binding.
            try db.execute(sql: """
                UPDATE outbox SET upload_started = 1
                WHERE rotation_binding IS NULL AND EXISTS (SELECT 1 FROM account_binding)
                """)
        }
        return migrator
    }

    public func rotationWakeState() throws -> Data? {
        try read { try Data.fetchOne($0, sql: "SELECT wake_state FROM practice_rotation WHERE id = 1") }
    }

    public func saveRotationWakeState(_ data: Data) throws {
        try write { try $0.execute(sql: "UPDATE practice_rotation SET wake_state = ? WHERE id = 1", arguments: [data]) }
    }

    public func cloudUploadHold() throws -> CloudDataLoss? {
        try read { db in
            guard let value = try String.fetchOne(db, sql: "SELECT upload_hold FROM practice_rotation WHERE id = 1") else { return nil }
            guard let reason = CloudDataLoss(rawValue: value) else { throw AccountStoreError.verificationRequired }
            return reason
        }
    }

    public func setCloudUploadHold(_ reason: CloudDataLoss?) throws {
        try write { try $0.execute(sql: "UPDATE practice_rotation SET upload_hold = ? WHERE id = 1", arguments: [reason?.rawValue]) }
    }

    public func rotationState() throws -> (binding: Data?, journal: Data?, paused: Bool) {
        try read { db in
            let row = try Row.fetchOne(db, sql: "SELECT binding, journal, paused FROM practice_rotation WHERE id = 1")!
            return (row["binding"], row["journal"], row["paused"])
        }
    }

    public func setRotationPaused(_ paused: Bool) throws {
        try write { try $0.execute(sql: "UPDATE practice_rotation SET paused = ? WHERE id = 1", arguments: [paused]) }
    }

    package func hasObservedControlHead() throws -> Bool {
        try read { db in
            try Bool.fetchOne(db, sql: "SELECT observed_practice IS NOT NULL FROM practice_rotation WHERE id = 1") == true
        }
    }

    /// Keep this evidence through an abort to Uninitialized, even when the device has no adopted zone.
    package func observeControlHead(practice: UUID, highest: Int, pauseEdits: Bool) throws -> Bool {
        try write { db in
            let row = try Row.fetchOne(db, sql: "SELECT observed_practice, highest_observed, paused FROM practice_rotation WHERE id = 1")!
            let observed: String? = row["observed_practice"]
            let previous: Int? = row["highest_observed"]
            if let observed, observed != practice.uuidString || highest < (previous ?? 0) {
                try db.execute(sql: "UPDATE practice_rotation SET paused = 1 WHERE id = 1")
                return false
            }
            if observed == nil || previous != highest || (pauseEdits && !(row["paused"] as Bool)) {
                try db.execute(sql: """
                    UPDATE practice_rotation SET observed_practice = ?, highest_observed = ?, paused = MAX(paused, ?) WHERE id = 1
                    """, arguments: [practice.uuidString, highest, pauseEdits])
            }
            return true
        }
    }

    public func setRotationJournal(_ journal: Data?, paused: Bool) throws {
        try write { try $0.execute(sql: "UPDATE practice_rotation SET journal = ?, paused = ? WHERE id = 1",
                                   arguments: [journal, paused]) }
    }

    private func generationForEdit(_ db: Database) throws -> Int? {
        guard try Bool.fetchOne(db, sql: "SELECT paused FROM practice_rotation WHERE id = 1") == false
        else { throw RotationWriteError.waitForRestore }
        return try Int.fetchOne(db, sql: "SELECT accepted_generation FROM practice_state WHERE id = 1")
    }

    public func commit(_ op: AppointmentOp) throws {
        try write { db in
            let generation = try generationForEdit(db)
            try validateAppointmentCommit(op, existing: fetchAppointments(db))
            var stored = op
            guard stored.authoredGeneration == nil || stored.authoredGeneration == generation
            else { throw RotationWriteError.waitForRestore }
            stored.authoredGeneration = generation
            try insertAppointment(db, stored, outbox: true)
            try rebuild(db)
        }
    }

    public func commit(_ op: LedgerOp) throws {
        try write { db in
            let generation = try generationForEdit(db)
            var stored = op
            guard stored.authoredGeneration == nil || stored.authoredGeneration == generation
            else { throw RotationWriteError.waitForRestore }
            stored.authoredGeneration = generation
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
        try read { db in
            let appointments = try fetchAppointments(db)
            let ledger = try fetchLedger(db)
            let raw = try operationPayloads(db)
            let generation = try Int.fetchOne(db, sql: "SELECT accepted_generation FROM practice_state WHERE id = 1") ?? 0
            let encoded = try Data.fetchOne(db, sql: "SELECT binding FROM practice_rotation WHERE id = 1")
            let binding = try encoded.map { try JSONDecoder().decode(LocalPracticeBinding.self, from: $0) }
            if let binding, binding.zone.generation != generation { throw SnapshotIntegrityError.damaged }
            return try SnapshotEnvelope(exportedAt: now, zoneName: binding?.zone.zone ?? PoCConstants.zoneName,
                                        generation: generation, appointmentOps: appointments, ledgerOps: ledger,
                                        rawPayloads: raw, contentHash: SnapshotEnvelope.digest(appointments: appointments, ledger: ledger,
                                                                                              rawPayloads: raw))
        }
    }

    /// Install a snapshot locally and clear the outbox. The caller uploads it and then records the new generation.
    public func replaceWithSnapshot(_ snapshot: SnapshotEnvelope) throws {
        try snapshot.verified()
        try write { db in
            try db.execute(sql: "DELETE FROM appointment_op")
            try db.execute(sql: "DELETE FROM ledger_op")
            try db.execute(sql: "DELETE FROM outbox")
            try db.execute(sql: "DELETE FROM sync_engine_state")
            try db.execute(sql: "DELETE FROM ck_system_field")
            for op in snapshot.appointmentOps { try insertAppointment(db, op, outbox: false, rawPayload: snapshot.rawPayloads[op.opId]) }
            for op in snapshot.ledgerOps { try insertLedger(db, op, outbox: false, rawPayload: snapshot.rawPayloads[op.opId]) }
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
        rawPayloads: [UUID: String] = [:],
        rotationBinding: Data? = nil,
        laterRecords: [SyncRecord] = [],
        laterPayloads: [UUID: String] = [:]
    ) throws -> AdoptionAction {
        let hasManifest = generation != nil || remoteHash != nil || opCount != nil || rotationBinding != nil
        if hasManifest {
            guard fetchIsFullSnapshot, let generation, generation >= 0,
                  let remoteHash, opCount == appointments.count + ledger.count,
                  (try? SnapshotEnvelope.digest(appointments: appointments, ledger: ledger, rawPayloads: rawPayloads)) == remoteHash
            else { return .waitForCompleteGeneration }
        } else if sawZoneDeletion { return .waitForCompleteGeneration }

        var allAppointments = appointments
        var allLedger = ledger
        for record in laterRecords {
            guard let generation, record.authoredGeneration == generation else { return .stopAndAsk }
            switch record {
            case .appointment(let op): allAppointments.append(op)
            case .ledger(let op): allLedger.append(op)
            case .generation: return .stopAndAsk
            }
        }
        let allRaw = rawPayloads.merging(laterPayloads) { baseline, _ in baseline }
        let remoteIDs = Set(allAppointments.map(\.opId) + allLedger.map(\.opId))
        guard remoteIDs.count == allAppointments.count + allLedger.count,
              Set(laterPayloads.keys).isSubset(of: Set(laterRecords.compactMap(\.opId))),
              laterRecords.isEmpty || (try? SnapshotEnvelope.digest(appointments: allAppointments, ledger: allLedger, rawPayloads: allRaw)) != nil
        else { return .stopAndAsk }

        return try write { db in
            let localRaw = try operationPayloads(db)
            let localIDs = Set(localRaw.keys)
            let accepted = try Int.fetchOne(db, sql: "SELECT accepted_generation FROM practice_state WHERE id = 1")
            let unsent = try String.fetchAll(db, sql: "SELECT op_id FROM outbox")
            var action = decideAdoption(AdoptionInput(
                acceptedGeneration: accepted, remoteGeneration: generation, remoteComplete: hasManifest,
                remoteOpIds: remoteIDs, localOpIds: localIDs, unsentOpIds: Set(unsent.compactMap(UUID.init(uuidString:))),
                sawZoneDeletion: sawZoneDeletion, fetchIsFullSnapshot: fetchIsFullSnapshot
            ))
            if let rotationBinding, action != .stopAndAsk {
                let binding = try Data.fetchOne(db, sql: "SELECT binding FROM practice_rotation WHERE id = 1")
                if binding != rotationBinding { action = .adoptRemoteAndQuarantine(localIDs.subtracting(remoteIDs)) }
            }
            guard case .adoptRemoteAndQuarantine(let obsolete) = action, let generation else { return action }

            // Repeated immutable identities must agree, including fields unknown to this build.
            for op in allAppointments {
                if let local = localRaw[op.opId], try !local.utf8.elementsEqual((allRaw[op.opId] ?? SnapshotEnvelope.payload(op)).utf8) { return .stopAndAsk }
            }
            for op in allLedger {
                if let local = localRaw[op.opId], try !local.utf8.elementsEqual((allRaw[op.opId] ?? SnapshotEnvelope.payload(op)).utf8) { return .stopAndAsk }
            }
            for id in obsolete {
                for (table, type) in [("appointment_op", "AppointmentOp"), ("ledger_op", "LedgerOp")] {
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO quarantine (op_id, record_type, reason, payload_json)
                        SELECT op_id, ?, 'obsolete-after-restore', payload_json FROM \(table) WHERE op_id = ?
                        """, arguments: [type, id.uuidString])
                    try db.execute(sql: "DELETE FROM \(table) WHERE op_id = ?", arguments: [id.uuidString])
                }
            }
            try db.execute(sql: "DELETE FROM outbox")
            for op in allAppointments { try insertAppointment(db, op, outbox: false, rawPayload: allRaw[op.opId]) }
            for op in allLedger { try insertLedger(db, op, outbox: false, rawPayload: allRaw[op.opId]) }
            try db.execute(sql: "UPDATE practice_state SET accepted_generation = ?, restore_pending = 0 WHERE id = 1", arguments: [generation])
            if let rotationBinding {
                try db.execute(sql: "UPDATE practice_rotation SET binding = ?, journal = NULL, paused = 0 WHERE id = 1",
                               arguments: [rotationBinding])
                try db.execute(sql: "DELETE FROM sync_engine_state")
                try db.execute(sql: "DELETE FROM ck_system_field")
            }
            try rebuild(db)
            return action
        }
    }

    /// Inserts fetched ops. A generation record is ignored here. Only adoption or `markGenerationUploaded` moves the accepted generation.
    public func importRemote(_ records: [SyncRecord], rawPayloads: [UUID: String] = [:]) throws {
        try write { db in
            try insertRemote(db, records, rawPayloads: rawPayloads)
            try rebuild(db)
        }
    }

    /// Accept a full read of the currently bound zone. A remote echo acknowledges
    /// a matching write, and an acknowledged identity may never disappear.
    public func refreshActiveGeneration(_ generation: Int, binding: Data, journal: Data?,
                                        baselineIDs: Set<UUID>, later: [SyncRecord],
                                        rawPayloads: [UUID: String]) throws {
        try write { db in
            guard let state = try Row.fetchOne(db, sql: "SELECT binding, journal FROM practice_rotation WHERE id = 1"),
                  state["binding"] as Data? == binding, state["journal"] as Data? == journal,
                  try Int.fetchOne(db, sql: "SELECT accepted_generation FROM practice_state WHERE id = 1") == generation
            else { throw RotationWriteError.waitForRestore }
            let laterIDs = Set(later.compactMap(\.opId))
            let acknowledged = try String.fetchAll(db, sql: """
                SELECT op_id FROM appointment_op UNION SELECT op_id FROM ledger_op EXCEPT SELECT op_id FROM outbox
                """)
            let present = baselineIDs.union(laterIDs)
            guard laterIDs.isDisjoint(with: baselineIDs), laterIDs.count == later.count,
                  later.allSatisfy({ $0.authoredGeneration == generation }),
                  acknowledged.allSatisfy({ UUID(uuidString: $0).map(present.contains) == true })
            else { throw SnapshotIntegrityError.damaged }
            for record in later {
                guard let id = record.opId else { throw SnapshotIntegrityError.damaged }
                do {
                    try insertRemote(db, [record], rawPayloads: rawPayloads)
                } catch SnapshotIntegrityError.identityCollision {
                    guard let remote = rawPayloads[id] else { throw SnapshotIntegrityError.damaged }
                    let kind: String
                    switch record {
                    case .appointment: kind = "AppointmentOp"
                    case .ledger: kind = "LedgerOp"
                    case .generation: throw SnapshotIntegrityError.damaged
                    }
                    try db.execute(sql: """
                        INSERT OR REPLACE INTO quarantine (op_id, record_type, reason, payload_json)
                        VALUES (?, ?, 'serverRecordChanged', ?)
                        """, arguments: [id.uuidString, kind, remote])
                }

                try db.execute(sql: "DELETE FROM outbox WHERE op_id = ? AND rotation_binding = ?", arguments: [id.uuidString, binding])
            }
            try db.execute(sql: "UPDATE practice_rotation SET journal = NULL, paused = 0 WHERE id = 1")
            try rebuild(db)
        }
    }

    public func unsentRecords(boundTo binding: Data? = nil) throws -> [SyncRecord] {
        try read { db in
            // Local writes enter the outbox in causal order. Preserve it across batches
            // so a submitted correction keeps the original operation it depends on.
            let rows = try Row.fetchAll(db, sql: """
                SELECT o.record_type, COALESCE(a.payload_json, l.payload_json) AS payload, a.note
                FROM outbox o LEFT JOIN appointment_op a ON a.op_id = o.op_id
                LEFT JOIN ledger_op l ON l.op_id = o.op_id
                WHERE ? IS NULL OR o.rotation_binding = ? ORDER BY o.rowid
                """, arguments: [binding, binding])
            return try rows.map { row in
                guard let payload: String = row["payload"] else { throw SnapshotIntegrityError.damaged }
                let bytes = Data(payload.utf8)
                switch row["record_type"] as String {
                case "AppointmentOp":
                    var op = try JSONDecoder().decode(AppointmentOp.self, from: bytes)
                    op.note = row["note"]
                    return .appointment(op)
                case "LedgerOp": return .ledger(try JSONDecoder().decode(LedgerOp.self, from: bytes))
                default: throw SnapshotIntegrityError.damaged
                }
            }
        }
    }

    /// Reserve only operations still pending at dispatch. A lost acknowledgement leaves
    /// the reservation in place across relaunch until a retry or cloud echo settles it.
    package func reserveUpload(_ ids: [UUID], boundTo binding: Data) throws -> Set<UUID> {
        try write { db in
            _ = try generationForEdit(db)
            guard try Data.fetchOne(db, sql: "SELECT binding FROM practice_rotation WHERE id = 1") == binding
            else { throw RotationWriteError.waitForRestore }
            var reserved: Set<UUID> = []
            for id in ids {
                try db.execute(sql: "UPDATE outbox SET upload_started = 1 WHERE op_id = ? AND rotation_binding = ?",
                               arguments: [id.uuidString, binding])
                if db.changesCount > 0 { reserved.insert(id) }
            }
            return reserved
        }
    }

    public func acknowledge(_ opIds: [UUID], boundTo binding: Data? = nil) throws {
        try write { db in
            for id in opIds {
                try db.execute(sql: "DELETE FROM outbox WHERE op_id = ? AND (? IS NULL OR rotation_binding = ?)",
                               arguments: [id.uuidString, binding, binding])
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

    @discardableResult public func discardUnsent() throws -> (discarded: Int, uploading: Int) {
        try write { db in
            _ = try generationForEdit(db)
            let unsent = try String.fetchAll(db, sql: """
                SELECT op_id FROM outbox
                WHERE upload_started = 0 AND rotation_binding IS (SELECT binding FROM practice_rotation WHERE id = 1)
                """)
            for id in unsent {
                try db.execute(sql: "DELETE FROM appointment_op WHERE op_id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM ledger_op WHERE op_id = ?", arguments: [id])
                try db.execute(sql: "DELETE FROM outbox WHERE op_id = ?", arguments: [id])
            }
            try rebuild(db)
            let uploading = try Int.fetchOne(db, sql: """
                SELECT count(*) FROM outbox WHERE upload_started = 1
                AND rotation_binding IS (SELECT binding FROM practice_rotation WHERE id = 1)
                """) ?? 0
            return (unsent.count, uploading)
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

    public func hasImmutableConflict() throws -> Bool {
        try read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM quarantine WHERE reason = 'serverRecordChanged')") == true }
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

private func insertRemote(_ db: Database, _ records: [SyncRecord], rawPayloads: [UUID: String]) throws {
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
}

/// An immutable identity spans both streams. An exact retry needs no new
/// row or outbox entry. Any other reuse aborts the calling transaction.
private func isNewOperation(_ db: Database, id: UUID, kind: String, payload: String) throws -> Bool {
    let rows = try Row.fetchAll(db, sql: """
        SELECT 'AppointmentOp' AS kind, payload_json FROM appointment_op WHERE op_id = ?
        UNION ALL SELECT 'LedgerOp', payload_json FROM ledger_op WHERE op_id = ?
        """, arguments: [id.uuidString, id.uuidString])
    guard let row = rows.first else { return true }
    let storedKind: String = row["kind"]
    let storedPayload: String = row["payload_json"]
    guard rows.count == 1, storedKind == kind, storedPayload.utf8.elementsEqual(payload.utf8)
    else { throw SnapshotIntegrityError.identityCollision }
    return false
}

private func insertAppointment(_ db: Database, _ op: AppointmentOp, outbox: Bool, rawPayload: String? = nil) throws {
    let payload = try SnapshotEnvelope.wirePayload(op, raw: rawPayload)
    guard try isNewOperation(db, id: op.opId, kind: "AppointmentOp", payload: payload) else { return }
    try db.execute(
        sql: """
            INSERT INTO appointment_op (
                op_id, appointment_id, kind, idempotency_key, predecessor_op_ids, civil_date,
                minutes_from_midnight, time_zone_identifier, duration_minutes, pattern_id, client_id,
                resolves_op_ids, client_label, authored_generation, payload_json, note
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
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
            sql: "INSERT OR IGNORE INTO outbox (op_id, record_type, rotation_binding) SELECT ?, 'AppointmentOp', binding FROM practice_rotation WHERE id = 1",
            arguments: [op.opId.uuidString]
        )
    }
}

private func insertLedger(_ db: Database, _ op: LedgerOp, outbox: Bool, rawPayload: String? = nil) throws {
    let payload = try SnapshotEnvelope.wirePayload(op, raw: rawPayload)
    guard try isNewOperation(db, id: op.opId, kind: "LedgerOp", payload: payload) else { return }
    try db.execute(
        sql: """
            INSERT INTO ledger_op (
                op_id, idempotency_key, appointment_id, reason, units, corrects_op_id,
                resolves_op_ids, chosen_op_id, authored_generation, payload_json
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            """,
        arguments: [
            op.opId.uuidString, op.idempotencyKey, op.appointmentId.uuidString, op.reason.rawValue,
            op.units, op.correctsOpId?.uuidString, join(op.resolvesOpIds), op.chosenOpId?.uuidString,
            op.authoredGeneration, payload,
        ]
    )
    if outbox {
        try db.execute(
            sql: "INSERT OR IGNORE INTO outbox (op_id, record_type, rotation_binding) SELECT ?, 'LedgerOp', binding FROM practice_rotation WHERE id = 1",
            arguments: [op.opId.uuidString]
        )
    }
}

private func operationPayloads(_ db: Database) throws -> [UUID: String] {
    let rows = try Row.fetchAll(db, sql: """
        SELECT op_id, payload_json FROM appointment_op UNION ALL SELECT op_id, payload_json FROM ledger_op
        """)
    var payloads: [UUID: String] = [:]
    for row in rows {
        guard let id = UUID(uuidString: row["op_id"]), payloads.updateValue(row["payload_json"], forKey: id) == nil
        else { throw SnapshotIntegrityError.damaged }
    }
    return payloads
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

public enum RotationWriteError: LocalizedError {
    case waitForRestore
    public var errorDescription: String? { "The previous practice is read-only while a restore is in progress." }
}
