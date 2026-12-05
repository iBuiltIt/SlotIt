import Foundation
import GRDB
import SlotItDomain

enum TrainerBlockRecords {
    enum Operation: Equatable {
        case add(TrainerBlock)
        case withdraw(UUID)
    }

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
        try projection(in: db, zone: zone).active
    }

    static func projection(in db: Database, zone: TimeZone) throws -> PracticeBlackoutCommandProjection {
        let candidates = try Row.fetchAll(db, sql: """
            SELECT creation.* FROM trainer_block_op creation
            WHERE creation.withdraws_id IS NULL AND NOT EXISTS (
                SELECT 1 FROM trainer_block_op withdrawal
                LEFT JOIN trainer_block_op command ON command.id = withdrawal.blackout_command_id
                WHERE withdrawal.withdraws_id = creation.id
                  AND COALESCE(json_extract(command.blackout_command, '$.kind'), '') != 'choose'
            )
            ORDER BY creation.civil_date, creation.start_minute, creation.end_minute, creation.id
            """).map { try block($0, zone: zone) }
        return try PracticeBlackoutCommandProjection(blocks: candidates, zone: zone, in: db)
    }

    static func contains(id: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS (SELECT 1 FROM trainer_block_op WHERE id = ?)", arguments: [id]) ?? false
    }

    @discardableResult
    static func add(_ block: TrainerBlock, enrollForSync: Bool = true, in db: Database) throws -> TrainerBlock {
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
        try insert(block, in: db)
        try enqueue(block.id, in: db)
        if enrollForSync, PracticeBlackoutSyncWire.isStandalone(block.details) {
            try PracticeBlackoutSync.enroll(.add(block), id: block.id, in: db)
        }
        return block
    }

    static func insert(_ block: TrainerBlock, in db: Database) throws {
        let details = try JSONEncoder().encode(block.details)
        try db.execute(sql: """
            INSERT INTO trainer_block_op (id, civil_date, start_minute, end_minute, details) VALUES (?, ?, ?, ?, ?)
            """, arguments: [block.id, block.civilDate, block.localMinutes.lowerBound, block.localMinutes.upperBound, details])
    }

    @discardableResult
    static func withdraw(id: UUID, enrollForSync: Bool = true, in db: Database) throws -> UUID? {
        let opID = UUID()
        try db.execute(sql: """
            INSERT INTO trainer_block_op (id, withdraws_id)
            SELECT ?, id FROM trainer_block_op creation
            WHERE creation.id = ? AND creation.withdraws_id IS NULL AND NOT EXISTS (
                SELECT 1 FROM trainer_block_op withdrawal WHERE withdrawal.withdraws_id = creation.id
            )
            """, arguments: [opID, id])
        guard db.changesCount > 0 else { return nil }
        try enqueue(opID, in: db)
        if enrollForSync {
            try PracticeBlackoutSync.enroll(.withdraw(id), id: opID, in: db)
        }
        return opID
    }

    static func insertWithdrawal(_ id: UUID, target: UUID, in db: Database) throws {
        try db.execute(sql: "INSERT INTO trainer_block_op (id, withdraws_id) VALUES (?, ?)", arguments: [id, target])
    }

    static func appendChoice(_ id: UUID, target: UUID, in db: Database) throws {
        try insertWithdrawal(id, target: target, in: db)
        try enqueue(id, in: db)
    }

    static func storedOperation(_ id: UUID, zone: TimeZone, in db: Database) throws -> Operation? {
        try Row.fetchOne(db, sql: "SELECT * FROM trainer_block_op WHERE id = ?", arguments: [id]).map { row in
            let target: UUID? = try row.decode(forColumn: "withdraws_id")
            if let target { return .withdraw(target) }
            return try .add(block(row, zone: zone))
        }
    }

    private static func block(_ row: Row, zone: TimeZone) throws -> TrainerBlock {
        let start: Int = try row.decode(forColumn: "start_minute")
        let end: Int = try row.decode(forColumn: "end_minute")
        guard start < end else { throw ScheduleError.invalidTime }
        return try TrainerBlock(id: row["id"], civilDate: row["civil_date"], localMinutes: start..<end, zone: zone, details: details(row))
    }

    private static func details(_ row: Row) throws -> TrainerBlock.Details {
        let saved: Data? = try row.decode(forColumn: "details")
        return try saved.map { try JSONDecoder().decode(TrainerBlock.Details.self, from: $0) } ?? .init()
    }

    private static func enqueue(_ opID: UUID, in db: Database) throws {
        try db.execute(sql: "INSERT INTO trainer_block_outbox (op_id) VALUES (?)", arguments: [opID])
    }
}
