import Foundation
import GRDB
import SlotItDomain

enum TrainerBlockRecords {
    static func migrateRules(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE trainer_block_op ADD COLUMN details BLOB")
    }

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE trainer_block_op (
                id TEXT PRIMARY KEY NOT NULL,
                civil_date TEXT,
                start_minute INTEGER,
                end_minute INTEGER,
                withdraws_id TEXT UNIQUE REFERENCES trainer_block_op(id),
                CHECK (
                    (withdraws_id IS NULL AND civil_date IS NOT NULL
                        AND start_minute IS NOT NULL AND end_minute IS NOT NULL)
                    OR (withdraws_id IS NOT NULL AND civil_date IS NULL
                        AND start_minute IS NULL AND end_minute IS NULL)
                )
            );
            CREATE TABLE trainer_block_outbox (
                op_id TEXT PRIMARY KEY NOT NULL REFERENCES trainer_block_op(id)
            );
            """)
    }

    static func active(in db: Database, zone: TimeZone) throws -> [TrainerBlock] {
        try Row.fetchAll(db, sql: """
            SELECT creation.* FROM trainer_block_op creation
            WHERE creation.withdraws_id IS NULL AND NOT EXISTS (
                SELECT 1 FROM trainer_block_op withdrawal WHERE withdrawal.withdraws_id = creation.id
            )
            ORDER BY creation.civil_date, creation.start_minute, creation.end_minute, creation.id
            """).map { row in
                let start: Int = row["start_minute"]
                let end: Int = row["end_minute"]
                guard start < end else { throw ScheduleError.invalidTime }
                let details: Data? = row["details"]
                if let details {
                    return try TrainerBlock(id: row["id"], civilDate: row["civil_date"], localMinutes: start..<end,
                                            zone: zone, details: JSONDecoder().decode(TrainerBlock.Details.self, from: details))
                }
                return try TrainerBlock(id: row["id"], civilDate: row["civil_date"], localMinutes: start..<end, zone: zone)
            }
    }

    static func contains(id: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM trainer_block_op WHERE id = ?)", arguments: [id]) ?? false
    }

    @discardableResult
    static func add(_ block: TrainerBlock, in db: Database) throws -> TrainerBlock {
        if let existing = try Row.fetchOne(db, sql: """
            SELECT civil_date, start_minute, end_minute, details FROM trainer_block_op WHERE id = ?
            """, arguments: [block.id]),
           existing["civil_date"] as String? == block.civilDate,
           existing["start_minute"] as Int? == block.localMinutes.lowerBound,
           existing["end_minute"] as Int? == block.localMinutes.upperBound {
            let saved: Data? = existing["details"]
            var details = try saved.map { try JSONDecoder().decode(TrainerBlock.Details.self, from: $0) } ?? .init()
            let recordedAt = details.recordedAt
            details.recordedAt = block.details.recordedAt
            if details == block.details {
                details.recordedAt = recordedAt
                return try TrainerBlock(id: block.id, civilDate: block.civilDate, localMinutes: block.localMinutes,
                                        zone: block.zone, details: details)
            }
        }
        let details = try JSONEncoder().encode(block.details)
        try db.execute(sql: """
            INSERT INTO trainer_block_op (id, civil_date, start_minute, end_minute, details) VALUES (?, ?, ?, ?, ?)
            """, arguments: [block.id, block.civilDate, block.localMinutes.lowerBound, block.localMinutes.upperBound, details])
        try enqueue(block.id, in: db)
        return block
    }

    static func withdraw(id: UUID, in db: Database) throws {
        let opID = UUID()
        try db.execute(sql: """
            INSERT INTO trainer_block_op (id, withdraws_id)
            SELECT ?, id FROM trainer_block_op creation
            WHERE creation.id = ? AND creation.withdraws_id IS NULL AND NOT EXISTS (
                SELECT 1 FROM trainer_block_op withdrawal WHERE withdrawal.withdraws_id = creation.id
            )
            """, arguments: [opID, id])
        if db.changesCount > 0 {
            try enqueue(opID, in: db)
        }
    }

    private static func enqueue(_ opID: UUID, in db: Database) throws {
        try db.execute(sql: "INSERT INTO trainer_block_outbox (op_id) VALUES (?)", arguments: [opID])
    }
}
