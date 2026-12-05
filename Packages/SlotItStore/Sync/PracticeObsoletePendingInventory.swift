import Foundation
import GRDB

/// Device-local inventory of pending edits from a replaced practice generation.
/// An archived record is evidence for recovery and is never a send intent.
enum PracticeObsoletePendingInventory {
    static let table = "practice_obsolete_pending"
    static let migration = "practice-obsolete-pending-inventory"

    struct LedgerRow: Codable, Hashable {
        let id: UUID
        let clientID: UUID?
        let createdAt: Double
        let payload: Data

        init(id: UUID, clientID: UUID?, createdAt: Double, payload: Data) {
            self.id = id
            self.clientID = clientID
            self.createdAt = createdAt
            self.payload = payload
        }

        fileprivate init(row: Row) {
            self.init(id: row["id"], clientID: row["client_id"], createdAt: row["created_at"], payload: row["payload"])
        }
    }

    enum Record: Codable, Equatable {
        case bookingEnvelope(Data)
        case profileEnvelope(Data)
        case ledgerRow(LedgerRow)
        case enrolledEnvelope(table: String, bytes: Data)
        case receivedEnvelope(Data, quarantined: Bool)
        case localPending(PracticeObsoleteRawPendingRows.Pending)
        case localDraft(kind: String, payload: Data)
        case fileLocation(clientID: UUID, url: String, bookmark: Data?)
        case priorHistory(Data)
    }

    struct Item: Equatable {
        let id: UUID
        let record: Record
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                source_binding BLOB NOT NULL,
                op_id TEXT NOT NULL,
                record BLOB NOT NULL,
                PRIMARY KEY (source_binding, op_id, record)
            );
            """)
    }

    /// Call inside the transaction that will install an independently verified
    /// replacement. The supplied matches must come from that verified content.
    /// Keep a record if the two storage formats don't establish an exact match.
    static func capture(from source: PracticeSyncBinding, replacingWith replacement: PracticeSyncBinding,
                        replacementOperations: [PracticeSyncOperation] = [], replacementLedgerRows: [LedgerRow] = [],
                        in db: Database) throws {
        guard db.isInsideTransaction else { throw PracticeSyncError.headChanged }
        try PracticeBookingSync.requireBinding(source, in: db)
        try requireReplacement(replacement, of: source)
        let sourceKey = try encode(source)
        let operationsByID = Dictionary(grouping: replacementOperations, by: \.id)
        let ledgerByID = Dictionary(grouping: replacementLedgerRows, by: \.id)
        var savedEnvelopes: Set<Data> = []

        for stream in try EnvelopeStream.all(in: db) {
            // Include blocked and disputed pending entries. The send queries
            // hide them, but their original envelopes still belong to the owner.
            let rows = try Row.fetchAll(db, sql: "SELECT op_id, envelope FROM \(PracticeObsoleteRawPendingRows.quoted(stream.table))")
            for row in rows {
                let id: UUID = row["op_id"]
                let bytes: Data = row["envelope"]
                let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
                guard entry.operation.id == id else { throw PracticeSyncImportError.unsupportedPayload }
                if let types = stream.recordTypes, !types.contains(entry.operation.recordType) {
                    throw PracticeSyncImportError.unsupportedPayload
                }
                try PracticeBookingSync.requireAddress(entry, for: source)
                guard operationsByID[id] != [entry.operation] else { continue }
                try insert(Item(id: id, record: stream.record(bytes)), sourceKey: sourceKey, in: db)
                savedEnvelopes.insert(bytes)
            }
        }

        let received = try Row.fetchAll(db, sql: "SELECT op_id, envelope, quarantined FROM practice_sync_received")
        for row in received {
            let id: UUID = row["op_id"]
            let bytes: Data = row["envelope"]
            let quarantined: Bool = row["quarantined"]
            let entry = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: bytes)
            guard entry.operation.id == id else { throw PracticeSyncImportError.unsupportedPayload }
            try PracticeBookingSync.requireAddress(entry, for: source, allowBaseline: true)
            if quarantined || (operationsByID[id] != [entry.operation] && !savedEnvelopes.contains(bytes)) {
                try insert(Item(id: id, record: .receivedEnvelope(bytes, quarantined: quarantined)), sourceKey: sourceKey, in: db)
            }
        }

        for entry in try PracticeBookingSyncEngineState.readReplayBlock(for: source, in: db) {
            guard operationsByID[entry.operation.id] != [entry.operation] else { continue }
            let bytes = try encode(entry)
            try insert(Item(id: entry.operation.id, record: .receivedEnvelope(bytes, quarantined: false)),
                       sourceKey: sourceKey, in: db)
        }

        let rows = try Row.fetchAll(db, sql: """
            SELECT entry.id, entry.client_id, entry.created_at, entry.payload
            FROM ledger_outbox pending JOIN ledger_op entry ON entry.id = pending.op_id
            """)
        for row in rows {
            let entry = LedgerRow(row: row)
            guard ledgerByID[entry.id] != [entry] else { continue }
            try insert(Item(id: entry.id, record: .ledgerRow(entry)), sourceKey: sourceKey, in: db)
        }

        // Keep the underlying rows when an exact portable match is unavailable.
        for (id, pending) in try PracticeObsoleteRawPendingRows.capture(in: db) {
            try insert(Item(id: id, record: .localPending(pending)), sourceKey: sourceKey, in: db)
        }
        if let row = try Row.fetchOne(db, sql: "SELECT draft_id, kind, payload FROM local_practice_draft WHERE slot = 1") {
            let draft = Item(id: row["draft_id"], record: .localDraft(kind: row["kind"], payload: row["payload"]))
            try insert(draft, sourceKey: sourceKey, in: db)
        }
    }

    static func preserveDisputedLocation(clientID: UUID, referenceID: UUID, url: String, bookmark: Data?,
                                          from source: PracticeSyncBinding, in db: Database) throws {
        guard db.isInsideTransaction else { throw PracticeSyncError.headChanged }
        let item = Item(id: referenceID, record: .fileLocation(clientID: clientID, url: url, bookmark: bookmark))
        try insert(item, sourceKey: encode(source), in: db)
    }

    static func preserveHistory(_ bytes: Data, from source: PracticeSyncBinding, in db: Database) throws {
        guard db.isInsideTransaction else { throw PracticeSyncError.headChanged }
        try insert(Item(id: source.practiceID, record: .priorHistory(bytes)), sourceKey: encode(source), in: db)
    }

    static func discardEarlierWork(through generation: Int, for binding: PracticeSyncBinding, in db: Database) throws {
        guard db.isInsideTransaction else { throw PracticeSyncError.headChanged }
        let keys = try Data.fetchAll(db, sql: "SELECT DISTINCT source_binding FROM \(table)")
        let decoder = JSONDecoder()
        for key in keys {
            let source = try decoder.decode(PracticeSyncBinding.self, from: key)
            guard source.account == binding.account, source.practiceID == binding.practiceID,
                  source.generation.number <= generation else { continue }
            try db.execute(sql: "DELETE FROM \(table) WHERE source_binding = ?", arguments: [key])
        }
    }

    /// Require the selected accepted copy. A source binding alone does not
    /// authorize access, even when its old generation still exists locally.
    static func items(from source: PracticeSyncBinding, accessedFrom current: PracticeSyncBinding,
                      in db: Database) throws -> [Item] {
        try PracticeBookingSync.requireBinding(current, in: db)
        if source != current { try requireReplacement(current, of: source) }
        let rows = try Row.fetchAll(db, sql: """
            SELECT op_id, record FROM \(table) WHERE source_binding = ? ORDER BY op_id, record
            """, arguments: [try encode(source)])
        return try rows.map { row in
            let record = try JSONDecoder().decode(Record.self, from: row["record"])
            return Item(id: row["op_id"], record: record)
        }
    }

    private static func requireReplacement(_ replacement: PracticeSyncBinding, of source: PracticeSyncBinding) throws {
        guard replacement.account == source.account else { throw PracticeSyncError.wrongAccount }
        guard replacement.practiceID == source.practiceID else { throw PracticeSyncError.wrongPractice }
        guard source.generation.isValid, replacement.generation.isValid,
              replacement.generation.number > source.generation.number,
              replacement.generation.zone != source.generation.zone
        else { throw PracticeSyncError.headChanged }
    }

    private static func insert(_ item: Item, sourceKey: Data, in db: Database) throws {
        try db.execute(sql: """
            INSERT INTO \(table) (source_binding, op_id, record) VALUES (?, ?, ?)
            ON CONFLICT (source_binding, op_id, record) DO NOTHING
            """, arguments: [sourceKey, item.id, try encode(item.record)])
    }

    private static func encode(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value)
    }

    private enum EnvelopeStream {
        case booking, profile, other(String)

        static func all(in db: Database) throws -> [Self] {
            try String.fetchAll(db, sql: """
                SELECT name FROM sqlite_master WHERE type = 'table' AND name GLOB 'practice_sync_*_outbox' ORDER BY name
                """).map { name in
                switch name {
                case "practice_sync_booking_outbox": .booking
                case "practice_sync_profile_outbox": .profile
                default: .other(name)
                }
            }
        }

        var table: String {
            switch self {
            case .booking: "practice_sync_booking_outbox"
            case .profile: "practice_sync_profile_outbox"
            case .other(let table): table
            }
        }

        var recordTypes: Set<String>? {
            switch self {
            case .booking: PracticeBookingSyncWire.recordTypes
            case .profile: [PracticeProfileSyncWire.recordType]
            case .other: nil
            }
        }

        func record(_ bytes: Data) -> Record {
            switch self {
            case .booking: .bookingEnvelope(bytes)
            case .profile: .profileEnvelope(bytes)
            case .other(let table): .enrolledEnvelope(table: table, bytes: bytes)
            }
        }
    }
}
