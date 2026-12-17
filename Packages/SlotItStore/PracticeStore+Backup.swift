import CryptoKit
import Foundation
import GRDB
import SlotItDomain

public enum PracticeBackupError: LocalizedError {
    case unsupported, damaged, occupied, attendanceChangesHeld, profileChangesHeld, pricingChangesHeld, groupChangesHeld, standingChangesHeld
    case reminderChangesHeld, noteChangesHeld, attendeeChangesHeld

    public var errorDescription: String? {
        switch self {
        case .unsupported: "This backup uses a format this version of SlotIt can’t open."
        case .damaged: "SlotIt couldn’t verify the backup. Choose another backup file."
        case .occupied: "SlotIt already has saved work here. Restore the backup in a fresh installation or an empty copy of SlotIt."
        case .attendanceChangesHeld: "Some attendance changes are waiting for sync. SlotIt can include them in a backup once they finish syncing."
        case .profileChangesHeld: "Some client profile changes are still waiting to sync. Try backing up again after they sync."
        case .standingChangesHeld: "Some repeating appointment changes are still waiting to sync. Try backing up again after they sync."
        case .reminderChangesHeld: "Some reminders are waiting for sync or review. Check the reminders and try backing up again."
        case .noteChangesHeld: "Some visit notes are waiting for sync or review. Check the notes and try backing up again."
        case .attendeeChangesHeld: "Some attendee changes are waiting for sync or review. Check Planned Attendees and try backing up again."
        case .pricingChangesHeld: "Finish syncing pricing changes and settle any pricing conflict before backing up."
        case .groupChangesHeld: "Some group changes are waiting to sync. Try backing up again after they sync."
        }
    }
}

public struct PracticeBackupSummary: Sendable {
    public let date: Date
    public let clients: Int
    public let bookings: Int
    public let pending: Int
    public let payments: [BillingCurrency: Int]
    public let remainingSessions: Decimal
    public let linkedFiles: [String]
}

public struct PracticeRestorePreview: Sendable {
    public let summary: PracticeBackupSummary
    fileprivate let content: BackupContent
}

/// Only a successful read-back of this export can produce the receipt.
public struct VerifiedBackupExport: Sendable {
    fileprivate let practiceID: UUID
    fileprivate let date: Date
}

extension PracticeBackupExport {
    public func verifySavedCopy(at url: URL) throws -> VerifiedBackupExport {
        try Task.checkCancellation()
        let written = try PracticeBackupFile.read(url)
        guard written.contentHash == contentHash else { throw PracticeBackupError.damaged }
        try Task.checkCancellation()
        return VerifiedBackupExport(practiceID: practiceID, date: summary.date)
    }
}

// Version 1 stores the product's local record streams. Relations, stream-local
// ordering, and individual pending intents are needed to reproduce the saved view.
private enum BackupSchema {
    static let operations = """
        appointment_op client_profile_op client_schedule_op practice_hours_op ledger_op
        client_group_revision standing_slot standing_slot_end standing_slot_revision standing_series_deletion
        standing_edit_operation trainer_block_op scheduled_drop_in scheduled_drop_in_stop scheduled_drop_in_stop_choice
        scheduled_drop_in_skip scheduled_drop_in_revision scheduled_drop_in_history planned_attendees_revision
        session_attention_op session_note_op
        """.split(whereSeparator: \.isWhitespace).map(String.init)
            + [PracticeStandingCommandSync.table, PracticePortableVisitReviews.table, PracticeGroupOwnerEligibilitySync.table]

    static let noteResolutionTables: Set<String> = [PracticeSessionNoteResolutionRecords.parentsTable,
                                                     PracticeSessionNoteResolutionRecords.evidenceTable]

    static let recurringStopRelations = ["scheduled_drop_in_stop_choice_parent", "scheduled_drop_in_stop_evidence", "scheduled_drop_in_stop_visible"]
    static let recurringStopTables = Set(recurringStopRelations + ["scheduled_drop_in_stop_choice", "scheduled_drop_in_stop_choice_outbox"])
    static let attendanceMoveRelations = [AttendanceMoveRecords.contextTable, AttendanceMoveRecords.keepTable]
    static let reviewedClear = AttendanceMoveClearRecords.table
    static let sequentialClear = AttendanceSequentialClearRecords.table
    static let clearRelations = [reviewedClear, sequentialClear]
    static let scopedPlanRoot = PracticeScopedRecurringPlanRootEvidence.table
    static let bookingWireEvidence = PracticeBookingWireEvidence.table
    static let paidAttendanceWireEvidence = PracticeSoloPrepaidAttendanceWireEvidence.table
    static let mixedAttendanceChoiceWireEvidence = PracticeSoloMixedAttendanceChoiceWireEvidence.table
    static let sessionPricingChoiceWireEvidence = PracticeSessionPricingChoiceWireEvidence.table
    static let sessionPricingFrontierWireEvidence = PracticeSessionPricingChoiceWireEvidence.frontierTable
    static let directPrepaidChoiceWireEvidence = PracticeDirectPrepaidChoiceWireEvidence.table
    static let attendanceMoveKeepWireEvidence = PracticeAttendanceMoveKeepWireEvidence.table
    static let profileChoices = ClientProfileConflictRecords.choiceTable
    static let optionalEvidence = attendanceMoveRelations + clearRelations +
        [scopedPlanRoot, bookingWireEvidence, paidAttendanceWireEvidence, mixedAttendanceChoiceWireEvidence,
         sessionPricingChoiceWireEvidence, sessionPricingFrontierWireEvidence, directPrepaidChoiceWireEvidence,
         attendanceMoveKeepWireEvidence, profileChoices, PracticePortableVisitReviews.table,
         PracticeGroupOwnerEligibilitySync.table, PracticeGroupOwnerEligibilitySync.outbox]

    static let tables = (operations + noteResolutionTables.sorted() + recurringStopRelations + attendanceMoveRelations +
        clearRelations +
        [scopedPlanRoot, bookingWireEvidence, paidAttendanceWireEvidence, mixedAttendanceChoiceWireEvidence,
         sessionPricingChoiceWireEvidence, sessionPricingFrontierWireEvidence, directPrepaidChoiceWireEvidence, attendanceMoveKeepWireEvidence,
         profileChoices, "scheduled_drop_in_stop_choice_outbox"] + """
        client_revision client_group client_group_member client_group_revision_member client_group_parent client_group_schedule_handover
        appointment_parent client_profile_parent planned_attendees_parent planned_attendees_restoration appointment_outbox client_schedule_outbox
        practice_data_outbox ledger_outbox client_group_outbox personal_standing_slot_outbox standing_slot_end_outbox
        standing_slot_revision_outbox standing_series_deletion_outbox standing_edit_outbox trainer_block_outbox
        scheduled_drop_in_outbox scheduled_drop_in_stop_outbox scheduled_drop_in_skip_outbox scheduled_drop_in_revision_outbox
        scheduled_drop_in_history_outbox planned_attendees_outbox session_attention_outbox session_attention_parent session_note_outbox
        """.split(whereSeparator: \.isWhitespace).map(String.init)
        + [PracticeStandingCommandSync.outbox, PracticeGroupOwnerEligibilitySync.outbox]).sorted()

    static func check(_ db: Database) throws {
        let names = try String.fetchAll(db, sql: "SELECT name FROM sqlite_master WHERE type='table' AND name NOT GLOB 'sqlite_*'")
        let required = Set(tables + [ClientProfileConflictRecords.projectionTable, "practice", "backup_state",
                                     "client_file_location", "grdb_migrations"])
        let allowed = required.union([
            "practice_sync_state", "local_practice_draft", "practice_sync_booking_outbox",
            "practice_sync_received", "practice_sync_engine", "practice_sync_profile_outbox",
            PracticeSessionNoteSyncOutbox.table,
            PracticeSessionNoteResolutionRecords.outboxTable,
            "practice_sync_recurring_stop_choice_outbox",
            PracticeRecurringAttendeeOutbox.planTable,
            PracticeRecurringAttendeeOutbox.stopTable,
            PracticeRecurringScopedPlanRootDelivery.table,
            PracticeSessionAttentionSyncOutbox.table,
            PracticeWeeklyScheduleSyncOutbox.availabilityTable,
            PracticeWeeklyScheduleSyncOutbox.hoursTable,
            PracticeClientAbsenceSync.table,
            PracticeLedgerSyncOutbox.table, PracticeSoloAttendanceTypedOutbox.table,
            PracticeAttendanceMoveKeepSync.table, PracticeSoloAttendanceClearDelivery.table,
            PracticeBlackoutSync.table,
            PracticeObsoletePendingInventory.table,
            PracticeReplacementWriters.table,
            PracticeInitiatingReplacementHoldRecords.table,
        ])
        let actual = Set(names)
        guard required.isSubset(of: actual), actual.isSubset(of: allowed) else {
            throw PracticeBackupError.unsupported
        }
    }
}

// JSON payload columns contain their original UTF-8 text, including unknown
// optional fields. Identifiers are UUID strings. No SQLite file or bookmark is embedded.
private enum BackupValue: Codable {
    case null, integer(Int64), real(Double), string(String)

    init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let n = try? value.decode(Int64.self) { self = .integer(n) }
        else if let n = try? value.decode(Double.self) { self = .real(n) }
        else { self = .string(try value.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var value = encoder.singleValueContainer()
        switch self {
        case .null: try value.encodeNil()
        case .integer(let n): try value.encode(n)
        case .real(let n): try value.encode(n)
        case .string(let s): try value.encode(s)
        }
    }

    init(_ value: DatabaseValue, column: ColumnInfo) throws {
        switch value.storage {
        case .null: self = .null
        case .int64(let n): self = .integer(n)
        case .double(let n): self = .real(n)
        case .string(let s): self = .string(s)
        case .blob(let data):
            if column.type.uppercased() == "BLOB", let json = String(data: data, encoding: .utf8) {
                self = .string(json)
            } else if let id = UUID.fromDatabaseValue(value) {
                self = .string(id.uuidString.lowercased())
            } else { throw PracticeBackupError.unsupported }
        }
    }

    func databaseValue(for column: ColumnInfo, table: String) throws -> DatabaseValue {
        switch (self, column.type.uppercased()) {
        case (.null, _) where !column.isNotNull && column.name != "sequence": return .null
        case (.integer(let n), "INTEGER"), (.integer(let n), "REAL"): return n.databaseValue
        case (.real(let n), "REAL"): return n.databaseValue
        case (.string(let s), "BLOB"): return Data(s.utf8).databaseValue
        case (.string(let s), "TEXT"):
            let idColumn = column.name == "id" || column.name.hasSuffix("_id")
            let revisionSubject = table == "scheduled_drop_in_history" && column.name == "subject" && !["plan", "stop"].contains(s)
            if idColumn || revisionSubject {
                guard let id = UUID(uuidString: s) else { throw PracticeBackupError.damaged }
                return id.databaseValue
            }
            return s.databaseValue
        default: throw PracticeBackupError.damaged
        }
    }
}

private struct BackupTable: Codable {
    static let orderedByArrival: Set<String> = ["scheduled_drop_in_revision", "scheduled_drop_in_history"]

    let columns: [String]
    let rows: [[BackupValue]]

    init(columns: [String], rows: [[BackupValue]]) {
        self.columns = columns
        self.rows = rows
    }

    init(_ table: String, in db: Database) throws {
        let info = try db.columns(in: table)
        columns = info.map(\.name)
        // Preserve the original sequence of local recurring-plan edits.
        let order = Self.orderedByArrival.contains(table) ? "rowid" : columns.joined(separator: ", ")
        rows = try Row.fetchAll(db, sql: "SELECT * FROM \(table) ORDER BY \(order)").map { row in
            try info.map { try BackupValue(row[$0.name], column: $0) }
        }
    }

    static func bookingWireEvidence(in db: Database, including exactPayloads: [UUID: String] = [:]) throws -> Self {
        let columns = try db.columns(in: BackupSchema.bookingWireEvidence).map(\.name)
        var payloads = Dictionary(uniqueKeysWithValues: try PracticeBookingWireEvidence.snapshotPayloads(in: db).map { ($0.id, $0.payload) })
        for (id, payload) in exactPayloads {
            if let prior = payloads[id], !prior.utf8.elementsEqual(payload.utf8) { throw PracticeBackupError.damaged }
            payloads[id] = payload
        }
        let rows: [[BackupValue]] = payloads.sorted { $0.key.uuidString < $1.key.uuidString }.map {
            [.string($0.key.uuidString.lowercased()), .string($0.value)]
        }
        return Self(columns: columns, rows: rows)
    }

    static func portableVisitReviews(zone: TimeZone, in db: Database) throws -> Self {
        let records = try PracticePortableVisitReviews.capture(zone: zone, in: db)
        let columns = try db.columns(in: PracticePortableVisitReviews.table).map(\.name)
        return .init(columns: columns, rows: records.map {
            [.string($0.id.uuidString.lowercased()), .string($0.operation.id.uuidString.lowercased()),
             .string($0.operation.recordType), .string($0.operation.payloadJSON)]
        })
    }

    static func attendanceMoveKeepWireEvidence(_ evidence: [PracticeAttendanceMoveKeepWireEvidence.RowValue],
                                               in db: Database) throws -> Self {
        let columns = try db.columns(in: BackupSchema.attendanceMoveKeepWireEvidence).map(\.name)
        let rows: [[BackupValue]] = evidence.map {
            [.string($0.keep.id.uuidString.lowercased()), .string($0.noShow.id.uuidString.lowercased()),
             .string($0.keep.payloadJSON), .string($0.noShow.payloadJSON)]
        }
        return Self(columns: columns, rows: rows)
    }

    static func mixedAttendanceChoiceWireEvidence(_ evidence: [PracticeSoloMixedAttendanceChoiceWireEvidence.RowValue],
                                                  in db: Database) throws -> Self {
        let columns = try db.columns(in: BackupSchema.mixedAttendanceChoiceWireEvidence).map(\.name)
        let rows: [[BackupValue]] = evidence.sorted { $0.choiceID.uuidString < $1.choiceID.uuidString }.map {
            [.string($0.choiceID.uuidString.lowercased()), .string($0.noShowPayload), .string($0.choicePayload)]
        }
        return Self(columns: columns, rows: rows)
    }

    static func directPrepaidChoiceWireEvidence(_ choices: [PracticeDirectPrepaidChoiceSync.Record], in db: Database) throws -> Self {
        let columns = try db.columns(in: BackupSchema.directPrepaidChoiceWireEvidence).map(\.name)
        let rows: [[BackupValue]] = choices.map {
            [.string($0.id.uuidString.lowercased()), .string($0.operation.payloadJSON)]
        }
        return Self(columns: columns, rows: rows)
    }

    static func sessionPricingChoiceWireEvidence(_ choices: [PracticeSyncOperation], in db: Database) throws -> [String: Self] {
        let byType = Dictionary(grouping: choices, by: \.recordType)
        let tables = [
            PracticeSessionPricingChoiceSync.recordType: BackupSchema.sessionPricingChoiceWireEvidence,
            PracticeSessionPricingChoiceSync.frontierRecordType: BackupSchema.sessionPricingFrontierWireEvidence,
        ]
        guard Set(byType.keys).isSubset(of: tables.keys) else { throw PracticeBackupError.unsupported }
        return try Dictionary(uniqueKeysWithValues: tables.map { type, table in
            let columns = try db.columns(in: table).map(\.name)
            let rows: [[BackupValue]] = byType[type, default: []].map {
                [.string($0.id.uuidString.lowercased()), .string($0.payloadJSON)]
            }
            return (table, Self(columns: columns, rows: rows))
        })
    }

    func insert(into table: String, in db: Database) throws {
        let info = try db.columns(in: table)
        guard columns == info.map(\.name) else { throw PracticeBackupError.unsupported }
        let placeholders = Array(repeating: "?", count: info.count).joined(separator: ",")
        let insert = try db.makeStatement(sql: "INSERT INTO \(table) VALUES (\(placeholders))")
        for row in rows {
            guard row.count == info.count else { throw PracticeBackupError.damaged }
            let values = try zip(row, info).map { try $0.databaseValue(for: $1, table: table) }
            try insert.execute(arguments: StatementArguments(values))
        }
    }

    func omittedByReplacement(_ replacement: Self, keepsArrivalOrder: Bool) throws -> Self? {
        let encoder = JSONEncoder()
        let previousBytes = try rows.map { try encoder.encode($0) }
        let replacementBytes = try replacement.rows.map { try encoder.encode($0) }
        if keepsArrivalOrder {
            return previousBytes == replacementBytes ? nil : self
        }
        let replacements = Set(replacementBytes)
        let omitted = zip(rows, previousBytes).compactMap { replacements.contains($0.1) ? nil : $0.0 }
        return omitted.isEmpty ? nil : Self(columns: columns, rows: omitted)
    }
}

extension PreservedWorkContext {
    /// The replacement can omit the entire client or visit. Read the original
    /// identifiers and times directly from the archived rows, without replay.
    mutating func addHistory(_ data: Data) throws {
        struct History: Decodable {
            let appointment_op: BackupTable?
            let appointment_parent: BackupTable?
            let client_profile_op: BackupTable?
            let standing_slot: BackupTable?
        }
        let history = try JSONDecoder().decode(History.self, from: data)
        func rows(_ table: BackupTable?) throws -> [[String: BackupValue]] {
            guard let table else { return [] }
            guard Set(table.columns).count == table.columns.count else { throw PracticeBackupError.damaged }
            return try table.rows.map { values in
                guard values.count == table.columns.count else { throw PracticeBackupError.damaged }
                return Dictionary(uniqueKeysWithValues: zip(table.columns, values))
            }
        }
        func uuid(_ value: BackupValue?) throws -> UUID {
            guard case .string(let text) = value, let id = UUID(uuidString: text) else { throw PracticeBackupError.damaged }
            return id
        }
        for row in try rows(history.client_profile_op) {
            guard case .string(let name) = row["name"] else { throw PracticeBackupError.damaged }
            names[try uuid(row["client_id"])] = name
        }
        for row in try rows(history.standing_slot) {
            slots[try uuid(row["id"])] = try uuid(row["client_id"])
        }
        let parents = try Set(rows(history.appointment_parent).map { try uuid($0["parent_id"]) })
        var archived: [UUID: Visit] = [:]
        for row in try rows(history.appointment_op) {
            guard case .string(let day) = row["civil_date"], case .integer(let minute) = row["minute_of_day"],
                  case .integer(let duration) = row["duration"], case .string(let identifier) = row["time_zone"],
                  let zone = TimeZone(identifier: identifier) else { throw PracticeBackupError.damaged }
            let time = try AppointmentTime(civilDate: day, minuteOfDay: Int(minute), zone: zone, duration: Int(duration))
            var group: String?
            if case .string(let roster) = row["group_roster"] {
                group = try JSONDecoder().decode(GroupRoster.self, from: Data(roster.utf8)).name
            }
            var visit = try Visit(id: uuid(row["appointment_id"]), clientID: uuid(row["client_id"]), group: group, time: time)
            if case .string(let kind) = row["kind"] { visit.skippedMissingTime = kind == BookingOperation.Kind.skipMissingTime.rawValue }
            archived[try uuid(row["id"])] = visit
        }
        index(archived, parents: parents)
    }
}

/// The verified source for the Mac-led first publication. Device-only file
/// locations, local delivery intents, and backup timestamps stay on the source.
public struct PracticeSyncSource: Sendable {
    public let practiceID: UUID
    public let baseline: PracticeSyncBaseline
}

public enum PracticeSyncImportError: Error, Equatable, Sendable {
    case unsupportedStream(String)
    case unsupportedPayload
}

private enum InitialSyncRecords {
    // Complete streams supported by the verified baseline. Ordinary delivery
    // has its own wire format and enablement.
    static let streams = [
        "appointment_op": "visit-v1",
        "client_group_revision": "client-group-revision-v1",
        PracticeGroupOwnerEligibilitySync.table: "group-owner-eligibility-baseline-v1",
        "client_profile_op": "client-profile-v1",
        "client_schedule_op": "client-availability-v1",
        "practice_hours_op": "practice-hours-v1",
        "standing_slot": "standing-slot-v1",
        "standing_slot_end": "standing-slot-end-v1",
        "standing_series_deletion": "standing-series-deletion-v1",
        "standing_edit_operation": "standing-edit-v1",
        PracticeStandingCommandSync.table: "standing-schedule-command-baseline-v1",
        "trainer_block_op": "blackout-v1",
        "ledger_op": "ledger-v1",
        "session_attention_op": "session-attention-v1",
        "session_note_op": "session-note-v1",
        PracticePortableVisitReviews.table: PracticePortableVisitReviews.baselineType,
        "scheduled_drop_in": PracticeRecurringBaselineMembership.Kind.plan.rawValue,
        "scheduled_drop_in_stop": PracticeRecurringBaselineMembership.Kind.stop.rawValue,
        "scheduled_drop_in_stop_choice": PracticeRecurringBaselineMembership.Kind.choice.rawValue,
        "scheduled_drop_in_skip": "scheduled-drop-in-skip-v1",
        "scheduled_drop_in_revision": "scheduled-drop-in-revision-v1",
        "scheduled_drop_in_history": "scheduled-drop-in-history-v1",
        "planned_attendees_revision": "planned-attendees-revision-v1",
    ]
    static let relationOwners = [
        PracticeSessionNoteResolutionRecords.parentsTable: (operationTable: "session_note_op", key: "revision_id"),
        PracticeSessionNoteResolutionRecords.evidenceTable: (operationTable: "session_note_op", key: "revision_id"),
        "appointment_parent": (operationTable: "appointment_op", key: "child_id"),
        BackupSchema.bookingWireEvidence: (operationTable: "appointment_op", key: "booking_op_id"),
        AttendanceMoveRecords.contextTable: (operationTable: "appointment_op", key: "booking_op_id"),
        AttendanceMoveRecords.keepTable: (operationTable: "appointment_op", key: "booking_op_id"),
        BackupSchema.reviewedClear: (operationTable: "ledger_op", key: "ledger_op_id"),
        BackupSchema.sequentialClear: (operationTable: "ledger_op", key: "ledger_op_id"),
        BackupSchema.paidAttendanceWireEvidence: (operationTable: "ledger_op", key: "ledger_op_id"),
        BackupSchema.mixedAttendanceChoiceWireEvidence: (operationTable: "ledger_op", key: "ledger_op_id"),
        BackupSchema.sessionPricingChoiceWireEvidence: (operationTable: "ledger_op", key: "ledger_op_id"),
        BackupSchema.sessionPricingFrontierWireEvidence: (operationTable: "ledger_op", key: "ledger_op_id"),
        BackupSchema.directPrepaidChoiceWireEvidence: (operationTable: "ledger_op", key: "ledger_op_id"),
        BackupSchema.attendanceMoveKeepWireEvidence: (operationTable: "ledger_op", key: "outcome_op_id"),
        "client_group": (operationTable: "client_group_revision", key: "id"),
        "client_group_member": (operationTable: "client_group_revision", key: "added_revision_id"),
        "client_group_revision_member": (operationTable: "client_group_revision", key: "revision_id"),
        "client_group_parent": (operationTable: "client_group_revision", key: "revision_id"),
        "client_group_schedule_handover": (operationTable: "client_group_revision", key: "revision_id"),
        "client_profile_parent": (operationTable: "client_profile_op", key: "revision_id"),
        BackupSchema.profileChoices: (operationTable: "client_profile_op", key: "revision_id"),
        "client_revision": (operationTable: "client_profile_op", key: "id"),
        "planned_attendees_parent": (operationTable: "planned_attendees_revision", key: "revision_id"),
        "planned_attendees_restoration": (operationTable: "planned_attendees_revision", key: "id"),
        "session_attention_parent": (operationTable: "session_attention_op", key: "revision_id"),
        "standing_slot_revision": (operationTable: "standing_slot", key: "replacement_id"),
        "scheduled_drop_in_stop_choice_parent": (operationTable: "scheduled_drop_in_stop_choice", key: "choice_id"),
        "scheduled_drop_in_stop_evidence": (operationTable: "scheduled_drop_in_stop", key: "stop_id"),
        "scheduled_drop_in_stop_visible": (operationTable: "scheduled_drop_in", key: "schedule_id"),
        BackupSchema.scopedPlanRoot: (operationTable: "scheduled_drop_in", key: "schedule_id"),
    ]
    static let operationTables = Dictionary(uniqueKeysWithValues:
        streams.map { ($0.value, $0.key) } + [
            (AttendanceSequentialClearRecords.baselineRecordType, "ledger_op"),
            (PracticeScopedRecurringPlanRootEvidence.baselineRecordType, "scheduled_drop_in"),
            (PracticeBookingWireEvidence.baselineRecordType, "appointment_op"),
            (PracticeSoloPrepaidAttendanceWireEvidence.baselineRecordType, "ledger_op"),
            (PracticeSoloMixedAttendanceChoiceWireEvidence.baselineRecordType, "ledger_op"),
            (PracticeSessionPricingChoiceWireEvidence.baselineRecordType, "ledger_op"),
            (PracticeSessionPricingChoiceWireEvidence.frontierBaselineRecordType, "ledger_op"),
            (PracticeDirectPrepaidChoiceWireEvidence.baselineRecordType, "ledger_op"),
            (PracticeAttendanceMoveKeepWireEvidence.baselineRecordType, "ledger_op"),
        ])
    static let headerType = "practice-v1"

    struct Header: Codable {
        let timeZone: String
    }

    struct Payload: Codable {
        let record: [String: BackupValue]
        let relations: [String: [[String: BackupValue]]]
        let arrivalOrder: Int?
    }

    static func encode<T: Encodable>(_ value: T) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(value), as: UTF8.self)
    }

    static func decode<T: Decodable>(_ type: T.Type, from operation: PracticeSyncOperation) throws -> T {
        guard let value = try? JSONDecoder().decode(type, from: Data(operation.payloadJSON.utf8)) else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        return value
    }

    static func id(_ value: BackupValue?) throws -> UUID {
        guard case .string(let string) = value, let id = UUID(uuidString: string) else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        return id
    }

    static func rows(_ table: String, in db: Database) throws -> [[String: BackupValue]] {
        let snapshot = try table == BackupSchema.bookingWireEvidence ? BackupTable.bookingWireEvidence(in: db) : BackupTable(table, in: db)
        return snapshot.rows.map { Dictionary(uniqueKeysWithValues: zip(snapshot.columns, $0)) }
    }

    static func record(_ table: String, id: UUID, in db: Database) throws -> [String: BackupValue]? {
        guard let row = try Table(table).filter(Column("id") == id).fetchOne(db) else { return nil }
        return try Dictionary(uniqueKeysWithValues: db.columns(in: table).map { column in
            (column.name, try BackupValue(row[column.name], column: column))
        })
    }

    static func capture(practiceID: UUID, timeZone: TimeZone, choiceEvidence: [String: BackupTable],
                        in db: Database) throws -> PracticeSyncBaseline {
        try PracticeRecurringAttendeeReplay.requirePortableProjection(zone: timeZone, in: db)
        let supported = Set(streams.keys).union(relationOwners.keys)
        for table in BackupSchema.tables where !supported.contains(table) && !table.hasSuffix("_outbox") {
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table))") == true {
                throw PracticeSyncImportError.unsupportedStream(table)
            }
        }
        try PracticeSyncSessionHistory.validate(in: db, zone: timeZone)
        let groupRoots = try PracticeSyncGroupHistory.validate(in: db, zone: timeZone)
        try PracticeSyncAttendeeHistory.validate(in: db, zone: timeZone)
        try PracticeScopedRecurringPlanRootEvidence.validateAll(zone: timeZone, in: db)
        let ledger = try LedgerRecords.entries(in: db)
        if ledger.contains(where: \.isDirectPrepaidSettlementEvidence) {
            try PracticeStore.validateDirectPrepaidHistory(
                ledger: Dictionary(uniqueKeysWithValues: ledger.map { ($0.id, $0) }),
                bookings: Dictionary(uniqueKeysWithValues: try BookingRecords.operations(in: db).map { ($0.id, $0) }))
        }

        var attached: [String: [UUID: [String: [[String: BackupValue]]]]] = [:]
        for (table, relation) in relationOwners {
            let relationRows: [[String: BackupValue]]
            if let evidence = choiceEvidence[table] {
                relationRows = evidence.rows.map { Dictionary(uniqueKeysWithValues: zip(evidence.columns, $0)) }
            } else {
                relationRows = try rows(table, in: db)
            }
            for row in relationRows {
                let related = try id(row[relation.key])
                // A group identity differs from its root revision's UUID.
                guard let owner = table == "client_group" ? groupRoots[related] : related
                else { throw PracticeSyncImportError.unsupportedPayload }
                attached[relation.operationTable, default: [:]][owner, default: [:]][table, default: []].append(row)
            }
        }
        var operations = [PracticeSyncOperation(id: practiceID, recordType: headerType,
            payloadJSON: try encode(Header(timeZone: timeZone.identifier)))]
        for (table, type) in streams {
            let operationRows = if let captured = choiceEvidence[table] {
                captured.rows.map { Dictionary(uniqueKeysWithValues: zip(captured.columns, $0)) }
            } else {
                try rows(table, in: db)
            }
            for (index, row) in operationRows.enumerated() {
                let id = try id(row["id"])
                let relations = attached[table]?.removeValue(forKey: id) ?? [:]
                let arrivalOrder = BackupTable.orderedByArrival.contains(table) ? index : nil
                let recordType = if relations[BackupSchema.scopedPlanRoot] != nil {
                    PracticeScopedRecurringPlanRootEvidence.baselineRecordType
                } else if relations[BackupSchema.sequentialClear] != nil {
                    AttendanceSequentialClearRecords.baselineRecordType
                } else if relations[BackupSchema.bookingWireEvidence] != nil {
                    PracticeBookingWireEvidence.baselineRecordType
                } else if relations[BackupSchema.directPrepaidChoiceWireEvidence] != nil {
                    PracticeDirectPrepaidChoiceWireEvidence.baselineRecordType
                } else if relations[BackupSchema.attendanceMoveKeepWireEvidence] != nil {
                    PracticeAttendanceMoveKeepWireEvidence.baselineRecordType
                } else if relations[BackupSchema.sessionPricingFrontierWireEvidence] != nil {
                    PracticeSessionPricingChoiceWireEvidence.frontierBaselineRecordType
                } else if relations[BackupSchema.sessionPricingChoiceWireEvidence] != nil {
                    PracticeSessionPricingChoiceWireEvidence.baselineRecordType
                } else if relations[BackupSchema.mixedAttendanceChoiceWireEvidence] != nil {
                    PracticeSoloMixedAttendanceChoiceWireEvidence.baselineRecordType
                } else if relations[BackupSchema.paidAttendanceWireEvidence] != nil {
                    PracticeSoloPrepaidAttendanceWireEvidence.baselineRecordType
                } else {
                    type
                }
                operations.append(PracticeSyncOperation(id: id, recordType: recordType,
                    payloadJSON: try encode(Payload(record: row, relations: relations, arrivalOrder: arrivalOrder))))
            }
        }
        guard attached.values.allSatisfy(\.isEmpty) else { throw PracticeSyncImportError.unsupportedPayload }
        return try PracticeSyncBaseline(operations: operations)
    }

    static func content(from baseline: PracticeSyncBaseline, practiceID: UUID, in db: Database) throws -> BackupContent {
        guard let header = baseline.operations.first(where: { $0.id == practiceID && $0.recordType == headerType }) else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        let zone = try decode(Header.self, from: header).timeZone
        var rows: [String: [[String: BackupValue]]] = [:]
        var orderedRows: [String: [Int: [String: BackupValue]]] = [:]
        for operation in baseline.operations where operation.id != practiceID {
            guard let table = operationTables[operation.recordType] else {
                throw PracticeSyncImportError.unsupportedStream(operation.recordType)
            }
            let value = try decode(Payload.self, from: operation)
            let bookingEvidence = value.relations[BackupSchema.bookingWireEvidence]
            if operation.recordType == PracticeBookingWireEvidence.baselineRecordType {
                guard bookingEvidence?.count == 1 else { throw PracticeSyncImportError.unsupportedPayload }
            } else {
                guard bookingEvidence == nil else { throw PracticeSyncImportError.unsupportedPayload }
            }
            let sequentialEvidence = value.relations[BackupSchema.sequentialClear]
            if operation.recordType == AttendanceSequentialClearRecords.baselineRecordType {
                guard sequentialEvidence?.count == 1 else { throw PracticeSyncImportError.unsupportedPayload }
            } else {
                guard sequentialEvidence == nil else { throw PracticeSyncImportError.unsupportedPayload }
            }
            let paidEvidence = value.relations[BackupSchema.paidAttendanceWireEvidence]
            if operation.recordType == PracticeSoloPrepaidAttendanceWireEvidence.baselineRecordType {
                guard paidEvidence?.count == 1 else { throw PracticeSyncImportError.unsupportedPayload }
            } else {
                guard paidEvidence == nil else { throw PracticeSyncImportError.unsupportedPayload }
            }
            let mixedChoiceEvidence = value.relations[BackupSchema.mixedAttendanceChoiceWireEvidence]
            if operation.recordType == PracticeSoloMixedAttendanceChoiceWireEvidence.baselineRecordType {
                guard mixedChoiceEvidence?.count == 1 else { throw PracticeSyncImportError.unsupportedPayload }
            } else {
                guard mixedChoiceEvidence == nil else { throw PracticeSyncImportError.unsupportedPayload }
            }
            let pricingChoiceEvidence = value.relations[BackupSchema.sessionPricingChoiceWireEvidence]
            if operation.recordType == PracticeSessionPricingChoiceWireEvidence.baselineRecordType {
                guard pricingChoiceEvidence?.count == 1 else { throw PracticeSyncImportError.unsupportedPayload }
            } else {
                guard pricingChoiceEvidence == nil else { throw PracticeSyncImportError.unsupportedPayload }
            }
            let pricingFrontierEvidence = value.relations[BackupSchema.sessionPricingFrontierWireEvidence]
            if operation.recordType == PracticeSessionPricingChoiceWireEvidence.frontierBaselineRecordType {
                guard pricingFrontierEvidence?.count == 1 else { throw PracticeSyncImportError.unsupportedPayload }
            } else {
                guard pricingFrontierEvidence == nil else { throw PracticeSyncImportError.unsupportedPayload }
            }
            let directPrepaidEvidence = value.relations[BackupSchema.directPrepaidChoiceWireEvidence]
            if operation.recordType == PracticeDirectPrepaidChoiceWireEvidence.baselineRecordType {
                guard directPrepaidEvidence?.count == 1 else { throw PracticeSyncImportError.unsupportedPayload }
            } else {
                guard directPrepaidEvidence == nil else { throw PracticeSyncImportError.unsupportedPayload }
            }
            let moveKeepEvidence = value.relations[BackupSchema.attendanceMoveKeepWireEvidence]
            if operation.recordType == PracticeAttendanceMoveKeepWireEvidence.baselineRecordType {
                guard moveKeepEvidence?.isEmpty == false else { throw PracticeSyncImportError.unsupportedPayload }
            } else {
                guard moveKeepEvidence == nil else { throw PracticeSyncImportError.unsupportedPayload }
            }
            let scopedPlanEvidence = value.relations[BackupSchema.scopedPlanRoot]
            if operation.recordType == PracticeScopedRecurringPlanRootEvidence.baselineRecordType {
                guard scopedPlanEvidence?.count == 1 else { throw PracticeSyncImportError.unsupportedPayload }
            } else {
                guard scopedPlanEvidence == nil else { throw PracticeSyncImportError.unsupportedPayload }
            }
            guard try id(value.record["id"]) == operation.id else { throw PracticeSyncImportError.unsupportedPayload }
            if BackupTable.orderedByArrival.contains(table) {
                guard let order = value.arrivalOrder, order >= 0,
                      orderedRows[table, default: [:]].updateValue(value.record, forKey: order) == nil
                else { throw PracticeSyncImportError.unsupportedPayload }
            } else {
                guard value.arrivalOrder == nil else { throw PracticeSyncImportError.unsupportedPayload }
                rows[table, default: []].append(value.record)
            }
            for (relatedTable, relationRows) in value.relations {
                guard let relation = relationOwners[relatedTable], relation.operationTable == table
                else { throw PracticeSyncImportError.unsupportedPayload }
                let owner: UUID
                if relatedTable == "client_group" {
                    guard case .null? = value.record["predecessor_id"] else { throw PracticeSyncImportError.unsupportedPayload }
                    owner = try id(value.record["group_id"])
                } else {
                    owner = operation.id
                }
                guard try relationRows.allSatisfy({ try id($0[relation.key]) == owner })
                else { throw PracticeSyncImportError.unsupportedPayload }
                rows[relatedTable, default: []].append(contentsOf: relationRows)
            }
        }
        for (table, sequence) in orderedRows {
            let positions = sequence.keys.sorted()
            guard positions == Array(0..<sequence.count) else { throw PracticeSyncImportError.unsupportedPayload }
            rows[table] = positions.compactMap { sequence[$0] }
        }
        let tables = try Dictionary(uniqueKeysWithValues: BackupSchema.tables.map { table in
            let columns = try db.columns(in: table).map(\.name)
            let values = try rows[table, default: []].map { row in
                guard row.count == columns.count else { throw PracticeSyncImportError.unsupportedPayload }
                return try columns.map { key in
                    guard let value = row[key] else { throw PracticeSyncImportError.unsupportedPayload }
                    return value
                }
            }
            return (table, BackupTable(columns: columns, rows: values))
        })
        return BackupContent(practiceID: practiceID, timeZone: zone, generation: 0, tables: tables, linkedFiles: [])
    }
}

private struct BackupContent: Codable {
    let practiceID: UUID
    let timeZone: String
    let generation: Int // Zero denotes an unbound local practice.
    let tables: [String: BackupTable]
    let linkedFiles: [String]

    var appSchemaVersion: Int {
        if let reviews = tables[PracticePortableVisitReviews.table], let type = reviews.columns.firstIndex(of: "record_type"),
           reviews.rows.contains(where: { row in
               guard row.indices.contains(type), case .string(let record) = row[type] else { return false }
               return PracticeRecurringAttendeeChanges.Kind(rawValue: record) != nil
           }) { return 16 }
        if let revisions = tables["scheduled_drop_in_revision"], let merge = revisions.columns.firstIndex(of: "merged_with_id"),
           revisions.rows.contains(where: { row in
               guard row.indices.contains(merge), case .string = row[merge] else { return false }
               return true
           }) { return 16 }
        if tables[PracticeGroupOwnerEligibilitySync.table]?.rows.isEmpty == false { return 15 }
        if tables[PracticePortableVisitReviews.table]?.rows.isEmpty == false { return 14 }
        if tables[BackupSchema.profileChoices]?.rows.isEmpty == false { return 13 }
        if tables[BackupSchema.attendanceMoveKeepWireEvidence]?.rows.isEmpty == false { return 12 }
        if tables[BackupSchema.directPrepaidChoiceWireEvidence]?.rows.isEmpty == false { return 11 }
        if tables[BackupSchema.sessionPricingFrontierWireEvidence]?.rows.isEmpty == false { return 10 }
        if tables[BackupSchema.sessionPricingChoiceWireEvidence]?.rows.isEmpty == false { return 9 }
        if tables[BackupSchema.mixedAttendanceChoiceWireEvidence]?.rows.isEmpty == false { return 8 }
        if tables[BackupSchema.paidAttendanceWireEvidence]?.rows.isEmpty == false { return 7 }
        if let ledger = tables["ledger_op"], let payload = ledger.columns.firstIndex(of: "payload"),
           ledger.rows.contains(where: { row in
               guard row.indices.contains(payload), case .string(let json) = row[payload],
                     let entry = try? JSONDecoder().decode(LedgerEntry.self, from: Data(json.utf8))
               else { return false }
               return entry.isDirectPrepaidSettlementEvidence
           }) { return 6 }
        if tables[BackupSchema.bookingWireEvidence]?.rows.isEmpty == false { return 5 }
        if tables[BackupSchema.scopedPlanRoot]?.rows.isEmpty == false { return 4 }
        if tables[BackupSchema.sequentialClear]?.rows.isEmpty == false { return 3 }
        return tables[BackupSchema.reviewedClear]?.rows.isEmpty == false ? 2 : 1
    }

    var operationCount: Int { BackupSchema.operations.reduce(0) { $0 + (tables[$1]?.rows.count ?? 0) } }
    var pending: Int { tables.filter { $0.key.hasSuffix("_outbox") }.values.reduce(0) { $0 + $1.rows.count } }

    // The file checksum also covers local ordering, pending work, inventory, and
    // the date shown in the preview. A second digest identifies the business
    // records independently of local insertion order and acknowledgement state.
    func digest(exportedAt: Date) throws -> String {
        struct Contents: Encodable { let exportedAt: Date; let content: BackupContent }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return Self.hash(try encoder.encode(Contents(exportedAt: exportedAt, content: self)))
    }

    func operationDigest() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        var streams: [String: [String]] = [:]
        let jsonColumns: Set<String> = ["details", "defaults", "windows", "payload", "group_roster",
                                        "away", "drop_ins", "removed_recurring"]
        for (name, table) in tables where !name.hasSuffix("_outbox") {
            streams[name] = try table.rows.map { row in
                guard row.count == table.columns.count else { throw PracticeBackupError.damaged }
                var fields: [String: BackupValue] = [:]
                for (column, value) in zip(table.columns, row) where column != "sequence" {
                    if jsonColumns.contains(column), case .string(let json) = value {
                        let object = try JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
                        let bytes = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])
                        fields[column] = .string(String(decoding: bytes, as: UTF8.self))
                    } else { fields[column] = value }
                }
                return Self.hash(try encoder.encode(fields))
            }.sorted()
        }
        return Self.hash(try encoder.encode(streams))
    }

    private static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func install(in db: Database) throws {
        let optionalEvidence = BackupSchema.optionalEvidence
        let known = Set(BackupSchema.tables).subtracting(optionalEvidence)
        // Snapshots predating multi-parent resolutions contain only the
        // predecessor_id columns. They have no extra edges to restore.
        let previousSchema = known.subtracting(BackupSchema.noteResolutionTables).subtracting(BackupSchema.recurringStopTables)
        let singleParentSchema = previousSchema.subtracting(RevisionStream.allCases.map(\.parents))
        let roster = Set(tables.keys).subtracting(optionalEvidence)
        let previousRoster = roster.subtracting(BackupSchema.recurringStopTables)
        let recurring = roster.intersection(BackupSchema.recurringStopTables)
        guard generation == 0, TimeZone(identifier: timeZone) != nil,
              recurring.isEmpty || recurring == BackupSchema.recurringStopTables,
              [known.subtracting(BackupSchema.recurringStopTables), previousSchema, singleParentSchema].contains(previousRoster)
        else { throw PracticeBackupError.unsupported }
        try db.execute(sql: "PRAGMA defer_foreign_keys=ON")
        let legacyStopIDs = tables["scheduled_drop_in_stop"]?.columns == ["id", "effective_date"]
        for name in BackupSchema.tables {
            if legacyStopIDs, name == "scheduled_drop_in_stop", let stops = tables[name] {
                for row in stops.rows {
                    guard row.count == 2, case .string(let rawID) = row[0],
                          let scheduleID = UUID(uuidString: rawID), case .string(let date) = row[1] else {
                        throw PracticeBackupError.damaged
                    }
                    try ScheduledDropIns.insertInitialStop(scheduleID: scheduleID, date: date, pending: false, in: db)
                }
            } else if legacyStopIDs, name == "scheduled_drop_in_stop_outbox", let pending = tables[name] {
                guard pending.columns == ["op_id"] else { throw PracticeBackupError.unsupported }
                for row in pending.rows {
                    guard row.count == 1, case .string(let rawID) = row[0], let scheduleID = UUID(uuidString: rawID),
                          let stopID = try UUID.fetchOne(db, sql: "SELECT id FROM scheduled_drop_in_stop WHERE schedule_id = ?",
                                                         arguments: [scheduleID]) else { throw PracticeBackupError.damaged }
                    try db.execute(sql: "INSERT INTO scheduled_drop_in_stop_outbox VALUES (?)", arguments: [stopID])
                }
            } else {
                try tables[name]?.insert(into: name, in: db)
            }
        }
        try db.checkForeignKeys()
        try ClientProfileConflictRecords.refreshAll(in: db)
        try db.execute(sql: "UPDATE practice SET time_zone = ?", arguments: [timeZone])
        try db.execute(sql: "UPDATE backup_state SET practice_id = ?, verified_at = NULL", arguments: [practiceID])
    }
}

private struct PracticeBackupFile: Codable {
    let format: String
    let formatVersion: Int
    let appSchemaVersion: Int
    let exportedAt: Date
    let operationCount: Int
    let contentHash: String
    let operationHash: String
    let content: BackupContent

    static func read(_ url: URL) throws -> Self {
        let data = try Data(contentsOf: url)
        struct Header: Decodable { let format: String; let formatVersion: Int; let appSchemaVersion: Int }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let header = try? decoder.decode(Header.self, from: data) else { throw PracticeBackupError.damaged }
        guard header.format == "slotit-snapshot", header.formatVersion == 1, (1...16).contains(header.appSchemaVersion)
        else { throw PracticeBackupError.unsupported }
        guard let file = try? decoder.decode(Self.self, from: data),
              file.operationCount == file.content.operationCount,
              file.appSchemaVersion == file.content.appSchemaVersion, try file.content.digest(exportedAt: file.exportedAt) == file.contentHash,
              try file.content.operationDigest() == file.operationHash
        else { throw PracticeBackupError.damaged }
        return file
    }
}

extension PracticeStore {
    public func captureInitialSyncSource() throws -> PracticeSyncSource {
        try db.read(Self.captureInitialSyncSource(in:))
    }

    static func captureInitialSyncSource(in db: Database) throws -> PracticeSyncSource {
        try BackupSchema.check(db)
        guard try !Self.hasStagedProfileReceipts(in: db) else { throw PracticeBackupError.profileChangesHeld }
        try PracticeGroupSync.requirePortableProjection(in: db)
        try PracticeGroupOwnerEligibilitySync.requirePortableProjection(in: db)
        try Self.requirePortableStandingProjection(in: db)
        try Self.requirePortableVisitDetails(in: db)
        let pricingChoices = try requirePortablePricingProjection(in: db)
        let attendanceEvidence = try PracticeSoloPrepaidAttendanceSyncInbox.requirePortableProjection(in: db)
        try PracticeSoloAttendanceClearSyncInbox.requirePortableProjection(in: db)
        try GroupAttendanceMoveEvidence.requirePortableReceipts(in: db)
        try AttendanceMoveClearRecords.requirePortableTerminalChoices(in: db)
        try PracticeBookingSync.requirePortableAttendanceWitnessMoves(in: db)
        try PracticePersonalTransferSyncInbox.requirePortableProjection(in: db)
        let moveKeeps = try PracticeAttendanceMoveKeepWireEvidence.capture(in: db)
        guard try !PracticeSoloAttendanceConflictSync.hasHeldReceipts(in: db, preservingNoShowPayloads: moveKeeps.noShowPayloads)
        else { throw PracticeBackupError.attendanceChangesHeld }
        guard let practiceID = try UUID.fetchOne(db, sql: "SELECT practice_id FROM backup_state"),
              let zoneID = try String.fetchOne(db, sql: "SELECT time_zone FROM practice"),
              let zone = TimeZone(identifier: zoneID) else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        var evidence = try BackupTable.sessionPricingChoiceWireEvidence(pricingChoices, in: db)
        evidence[PracticePortableVisitReviews.table] = try BackupTable.portableVisitReviews(zone: zone, in: db)
        evidence[BackupSchema.mixedAttendanceChoiceWireEvidence] = try BackupTable.mixedAttendanceChoiceWireEvidence(attendanceEvidence.mixed, in: db)
        evidence[BackupSchema.directPrepaidChoiceWireEvidence] = try BackupTable.directPrepaidChoiceWireEvidence(attendanceEvidence.direct, in: db)
        evidence[BackupSchema.attendanceMoveKeepWireEvidence] = try BackupTable.attendanceMoveKeepWireEvidence(moveKeeps.rows, in: db)
        evidence[BackupSchema.bookingWireEvidence] = try BackupTable.bookingWireEvidence(in: db, including: moveKeeps.bookingPayloads)
        let baseline = try InitialSyncRecords.capture(practiceID: practiceID, timeZone: zone, choiceEvidence: evidence, in: db)
        return PracticeSyncSource(practiceID: practiceID, baseline: baseline)
    }

    static func directPrepaidPurchases(in baseline: PracticeSyncBaseline) throws -> [PracticeLedgerSyncWire.Record] {
        try standalonePackagePurchases(in: baseline).unusedSolo
    }

    static func standalonePackagePurchases(in baseline: PracticeSyncBaseline) throws
        -> (unusedSolo: [PracticeLedgerSyncWire.Record], revisionDependencies: [PracticeLedgerSyncWire.Record],
            ordinaryPaidClaims: [PracticeLedgerSyncWire.Record]) {
        let ordinary = Set(baseline.operations.filter { $0.recordType == InitialSyncRecords.streams["ledger_op"] }.map(\.id))
        let records = try baseline.operations.filter {
            $0.recordType == InitialSyncRecords.streams["ledger_op"] || $0.recordType == AttendanceSequentialClearRecords.baselineRecordType ||
                $0.recordType == PracticeSoloPrepaidAttendanceWireEvidence.baselineRecordType ||
                $0.recordType == PracticeSoloMixedAttendanceChoiceWireEvidence.baselineRecordType ||
                $0.recordType == PracticeSessionPricingChoiceWireEvidence.baselineRecordType ||
                $0.recordType == PracticeSessionPricingChoiceWireEvidence.frontierBaselineRecordType ||
                $0.recordType == PracticeDirectPrepaidChoiceWireEvidence.baselineRecordType
        }.map { operation in
            let payload = try InitialSyncRecords.decode(InitialSyncRecords.Payload.self, from: operation)
            guard try InitialSyncRecords.id(payload.record["id"]) == operation.id,
                  case .string(let ledger)? = payload.record["payload"]
            else { throw PracticeSyncImportError.unsupportedPayload }
            return try PracticeLedgerSyncWire.record(id: operation.id, payload: Data(ledger.utf8))
        }
        let referenced = Set(records.flatMap { PracticeLedgerSyncReplay.dependencies($0.entry, predecessors: []) })
        // A payment can create a receipt with the same buyer fields as a standalone purchase.
        // Exclude any receipt already linked to a payment or other ledger use in this baseline.
        let unusedSolo = records.filter { !referenced.contains($0.id) &&
            PracticeDirectPrepaidBaselineMembership.purchase(in: $0.entry) != nil }
        let standalone = Set(records.filter {
            PracticeLedgerSyncWire.isPersonalPurchase($0.entry) && $0.entry.paymentApplicationID == nil
        }.map(\.id))
        let revisionDependencies = records.filter { record in
            if standalone.contains(record.id) { return true }
            guard let revision = PracticeLedgerSyncWire.personalPurchaseRevision(record.entry) else { return false }
            return standalone.contains(revision.purchaseID)
        }
        let ordinaryPaidClaims = records.filter { record in
            guard ordinary.contains(record.id), case .outcome(let outcome) = record.entry.fact,
                  let funding = outcome.decision?.packagePayment?.purchaseID
            else { return false }
            return standalone.contains(funding)
        }
        return (unusedSolo, revisionDependencies, ordinaryPaidClaims)
    }

    static func recurringSoloStandingProof(in baseline: PracticeSyncBaseline)
        throws -> [UUID: PracticeRecurringBaselineMembership.SoloStandingProof] {
        var roots: [UUID: [(operation: PracticeSyncOperation, matchesOwner: Bool)]] = [:]
        for operation in baseline.operations where operation.recordType == InitialSyncRecords.streams["client_profile_op"] {
            let payload = try InitialSyncRecords.decode(InitialSyncRecords.Payload.self, from: operation)
            guard case .null? = payload.record["predecessor_id"],
                  payload.relations["client_profile_parent"]?.isEmpty != false else { continue }
            let owner = try InitialSyncRecords.id(payload.record["client_id"])
            let clients = payload.relations["client_revision", default: []]
            let matchesOwner = try InitialSyncRecords.id(payload.record["id"]) == operation.id &&
                clients.count == 1 && InitialSyncRecords.id(clients[0]["id"]) == operation.id &&
                InitialSyncRecords.id(clients[0]["client_id"]) == owner
            roots[owner, default: []].append((operation, matchesOwner))
        }

        var scopes: [UUID: PracticeRecurringBaselineMembership.SoloStandingProof] = [:]
        for operation in baseline.operations where operation.recordType == InitialSyncRecords.streams["standing_slot"] {
            let payload = try InitialSyncRecords.decode(InitialSyncRecords.Payload.self, from: operation)
            guard case .null? = payload.record["group_id"],
                  payload.relations["standing_slot_revision"]?.isEmpty != false else { continue }
            let owner = try InitialSyncRecords.id(payload.record["client_id"])
            guard try InitialSyncRecords.id(payload.record["id"]) == operation.id
            else { throw PracticeSyncImportError.unsupportedPayload }
            guard let candidates = roots[owner], candidates.count == 1, let root = candidates.first, root.matchesOwner
            else { continue }
            let exactScope = try PracticeSyncBaseline(operations: [operation, root.operation])
            scopes[operation.id] = .init(ownerClientID: owner, ownerRootID: root.operation.id, digest: exactScope.digest)
        }
        return scopes
    }

    static func currentRecurringSoloStandingDigest(for slotID: UUID, ownerRootID: UUID, in db: Database) throws -> String? {
        guard let slot = try InitialSyncRecords.record("standing_slot", id: slotID, in: db),
              let root = try InitialSyncRecords.record("client_profile_op", id: ownerRootID, in: db),
              let client = try InitialSyncRecords.record("client_revision", id: ownerRootID, in: db),
              let slotType = InitialSyncRecords.streams["standing_slot"],
              let profileType = InitialSyncRecords.streams["client_profile_op"]
        else { return nil }
        let standing = InitialSyncRecords.Payload(record: slot, relations: [:], arrivalOrder: nil)
        let owner = InitialSyncRecords.Payload(record: root, relations: ["client_revision": [client]], arrivalOrder: nil)
        return try PracticeSyncBaseline(operations: [
            .init(id: slotID, recordType: slotType, payloadJSON: InitialSyncRecords.encode(standing)),
            .init(id: ownerRootID, recordType: profileType, payloadJSON: InitialSyncRecords.encode(owner)),
        ]).digest
    }

    static func containsBaselineOperationID(_ id: UUID, in db: Database) throws -> Bool {
        try InitialSyncRecords.streams.keys.contains { table in
            try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table) WHERE id = ?)", arguments: [id]) == true
        }
    }

    private static func requirePortableStandingProjection(in db: Database) throws {
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM practice_sync_received received
                WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
                  AND (received.quarantined OR NOT EXISTS (
                      SELECT 1 FROM \(PracticeStandingCommandSync.table) command WHERE command.id = received.op_id
                  ))
            )
            """, arguments: [PracticeStandingCommandSync.recordType]) != true else {
            throw PracticeBackupError.standingChangesHeld
        }
    }

    private static func requirePortableVisitDetails(in db: Database) throws {
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM practice_sync_received received
                WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
                  AND (received.quarantined OR NOT EXISTS (
                      SELECT 1 FROM planned_attendees_revision revision WHERE revision.id = received.op_id
                  ))
            )
            """, arguments: [PracticePlannedAttendeeSync.recordType]) != true else {
            throw PracticeBackupError.attendeeChangesHeld
        }
    }

    public func importInitialSyncBaseline(_ contents: PracticeSyncZoneContents, for binding: PracticeSyncBinding) throws {
        let baseline = try contents.verifiedBaseline(for: binding)
        try importInitialSyncDownload(PracticeSyncDownload(binding: binding, baseline: baseline,
            laterOperations: contents.operations.filter { !$0.isBaseline }))
    }

    public func installSyncedPractice(_ download: PracticeSyncDownload) throws {
        try importInitialSyncDownload(download, includesSoloAttendanceChoices: true,
            includesFirstSoloPrepaidAttendance: true, allowsNoShowOnConcurrentStandaloneMove: true,
            includesSequentialNoShowClear: true, includesScopedRecurringPlanRoots: true, includesSessionPricing: true)
    }

    public func importInitialSyncDownload(_ download: PracticeSyncDownload, includesSoloAttendanceChoices: Bool = false,
                                          includesFirstSoloPrepaidAttendance: Bool = false,
                                          allowsNoShowOnConcurrentStandaloneMove: Bool = false,
                                          includesSequentialNoShowClear: Bool = false,
                                          includesScopedRecurringPlanRoots: Bool = false,
                                          includesSessionPricing: Bool = false) throws {
        let binding = download.binding
        let content = try db.read { db in
            try requireEmptyForRestore(db)
            return try InitialSyncRecords.content(from: download.baseline, practiceID: binding.practiceID, in: db)
        }
        let staging = try validatedSyncStaging(for: content)
        try db.write { db in
            try requireEmptyForRestore(db)
            try content.install(in: db)
            try PracticeSyncLocalStore.acceptDownloadedBinding(binding, in: db)
            try PracticeSoloAttendanceClearDelivery.markVerifiedBaseline(in: db)
            try PracticeRecurringBaselineMembership.record(download.baseline, for: binding, in: db)
            try PracticeDirectPrepaidBaselineMembership.record(download.baseline, for: binding, in: db)
            try PracticeAttentionBaselineMembership.record(download.baseline, for: binding, in: db)
            try PracticePortableVisitReviews.reattach(for: binding, zone: staging.timeZone, in: db)
            if !download.laterOperations.isEmpty {
                try staging.applyReceivedPracticeSyncOperations(download.laterOperations, for: binding,
                    includesSoloAttendanceChoices: includesSoloAttendanceChoices,
                    includesFirstSoloPrepaidAttendance: includesFirstSoloPrepaidAttendance,
                    allowsNoShowOnConcurrentStandaloneMove: allowsNoShowOnConcurrentStandaloneMove,
                    includesSequentialNoShowClear: includesSequentialNoShowClear,
                    includesScopedRecurringPlanRoots: includesScopedRecurringPlanRoots,
                    includesSessionPricing: includesSessionPricing, in: db)
            }
        }
        timeZone = staging.timeZone
    }

    /// The caller authenticates this fresh head and detaches the old engine
    /// before installing. A validated restore pause survives a failed install.
    public func installSyncedPracticeReplacement(_ download: PracticeSyncDownload, from source: PracticeSyncBinding,
                                                 authenticatedHead head: PracticeSyncHeadRevision) throws {
        try adoptVerifiedReplacement(download, from: source, authenticatedHead: head, includesSoloAttendanceChoices: true,
            includesFirstSoloPrepaidAttendance: true, allowsNoShowOnConcurrentStandaloneMove: true,
            includesSequentialNoShowClear: true, includesScopedRecurringPlanRoots: true, includesSessionPricing: true)
    }

    public func adoptVerifiedReplacement(_ download: PracticeSyncDownload, from source: PracticeSyncBinding,
                                         authenticatedHead head: PracticeSyncHeadRevision,
                                         includesSoloAttendanceChoices: Bool = false,
                                         includesFirstSoloPrepaidAttendance: Bool = false,
                                         allowsNoShowOnConcurrentStandaloneMove: Bool = false,
                                         includesSequentialNoShowClear: Bool = false,
                                         includesScopedRecurringPlanRoots: Bool = false,
                                         includesSessionPricing: Bool = false) throws {
        let unlock = try databaseURL.map { try MigrationBackups.lockDirectory(for: $0) }
        defer { unlock?() }
        let replacement = download.binding
        guard replacement.account == source.account else { throw PracticeSyncError.wrongAccount }
        guard replacement.practiceID == source.practiceID else { throw PracticeSyncError.wrongPractice }
        guard try observeBookingSyncHead(head, for: source, verifiedAccount: source.account) == .adoptionRequired(replacement)
        else { throw PracticeSyncError.headChanged }
        if let downloadedHead = download.activeHead, downloadedHead != head { throw PracticeSyncError.headChanged }
        guard download.baseline.digest == replacement.generation.baselineDigest,
              download.baseline.operations.count == replacement.generation.baselineCount else { throw PracticeSyncError.invalidBaseline }

        let content = try db.read { db in
            try BackupSchema.check(db)
            return try InitialSyncRecords.content(from: download.baseline, practiceID: replacement.practiceID, in: db)
        }
        let staging = try validatedSyncStaging(for: content)
        try db.write { db in
            guard try PracticeBookingSyncEngineState.observe(head, for: source, verifiedAccount: source.account, in: db)
                == .adoptionRequired(replacement),
                  let sourceFence = try PracticeBookingSyncEngineState.readFence(for: source, in: db)
            else { throw PracticeSyncError.headChanged }
            let cutoff = replacement.generation.discardUnsentThroughGeneration ?? 0
            let discardUnsent = source.generation.number <= cutoff
            if cutoff > 0 {
                try PracticeObsoletePendingInventory.discardEarlierWork(through: cutoff, for: replacement, in: db)
            }
            if !discardUnsent {
                try PracticeObsoletePendingInventory.capture(from: source, replacingWith: replacement,
                    replacementOperations: download.baseline.operations + download.laterOperations.map(\.operation), in: db)
            }
            let localFiles = try Row.fetchAll(db, sql: "SELECT client_id, reference_id, url, bookmark FROM client_file_location")
            let previousHistory = try discardUnsent ? [] : BackupSchema.tables.filter { !$0.hasSuffix("_outbox") }
                .map { ($0, try BackupTable($0, in: db)) }
            try PracticeInitiatingReplacementHoldRecords.clearForAdoption(from: source, replacingWith: replacement, in: db)
            try clearReplacedProjection(in: db)
            try content.install(in: db)
            try PracticeSyncLocalStore.acceptReplacementBinding(replacement, from: source, in: db)
            try PracticeSoloAttendanceClearDelivery.markVerifiedBaseline(in: db)
            try PracticeRecurringBaselineMembership.record(download.baseline, for: replacement, in: db)
            try PracticeDirectPrepaidBaselineMembership.record(download.baseline, for: replacement, in: db)
            try PracticeAttentionBaselineMembership.record(download.baseline, for: replacement, in: db)
            try PracticeBookingSyncEngineState.rebind(sourceFence, to: replacement, in: db)
            try PracticePortableVisitReviews.reattach(for: replacement, zone: staging.timeZone, in: db)
            if !download.laterOperations.isEmpty {
                try staging.applyReceivedPracticeSyncOperations(download.laterOperations, for: replacement,
                    includesSoloAttendanceChoices: includesSoloAttendanceChoices,
                    includesFirstSoloPrepaidAttendance: includesFirstSoloPrepaidAttendance,
                    allowsNoShowOnConcurrentStandaloneMove: allowsNoShowOnConcurrentStandaloneMove,
                    includesSequentialNoShowClear: includesSequentialNoShowClear,
                    includesScopedRecurringPlanRoots: includesScopedRecurringPlanRoots,
                    includesSessionPricing: includesSessionPricing, in: db)
            }
            try Self.restoreSurvivingFileLocations(localFiles, from: source, in: db)
            var omittedHistory: [String: BackupTable] = [:]
            for (table, previous) in previousHistory {
                let new = try BackupTable(table, in: db)
                omittedHistory[table] = try previous.omittedByReplacement(new, keepsArrivalOrder: BackupTable.orderedByArrival.contains(table))
            }
            if !omittedHistory.isEmpty {
                let bytes = try JSONEncoder().encode(omittedHistory)
                try PracticeObsoletePendingInventory.preserveHistory(bytes, from: source, in: db)
            }
            try PracticeReplacementWriters.advance(in: db)
        }
        timeZone = staging.timeZone
    }

    private func validatedSyncStaging(for content: BackupContent) throws -> PracticeStore {
        guard let zone = TimeZone(identifier: content.timeZone) else {
            throw PracticeSyncImportError.unsupportedPayload
        }

        let staging = try PracticeStore(inMemoryWith: zone, now: now)
        try staging.db.write { db in
            try content.install(in: db)
            try PracticeSyncSessionHistory.validate(in: db, zone: zone)
            try PracticeSyncGroupHistory.validate(in: db, zone: zone)
            try PracticeSyncAttendeeHistory.validate(in: db, zone: zone)
            try staging.validateRestoredHistory(db)
        }
        return staging
    }

    private func clearReplacedProjection(in db: Database) throws {
        let enrolledOutboxes = try String.fetchAll(db, sql: """
            SELECT name FROM sqlite_master WHERE type = 'table' AND name GLOB 'practice_sync_*_outbox'
            """)
        try db.execute(sql: "PRAGMA defer_foreign_keys = ON")
        for table in enrolledOutboxes + ["practice_sync_received", "client_file_location", "local_practice_draft"] + BackupSchema.tables {
            try db.execute(sql: "DELETE FROM \(PracticeObsoleteRawPendingRows.quoted(table))")
        }
    }

    private static func restoreSurvivingFileLocations(_ rows: [Row], from source: PracticeSyncBinding, in db: Database) throws {
        guard !rows.isEmpty else { return }
        let clients = try Set(UUID.fetchAll(db, sql: "SELECT client_id FROM current_client"))
        let disputed = try Set(UUID.fetchAll(db, sql: "SELECT client_id FROM current_client WHERE has_profile_conflict"))
        for row in rows {
            let clientID: UUID = row["client_id"]
            let referenceID: UUID = row["reference_id"]
            let url: String = row["url"]
            let bookmark: Data? = row["bookmark"]
            if disputed.contains(clientID) {
                try PracticeObsoletePendingInventory.preserveDisputedLocation(clientID: clientID, referenceID: referenceID,
                    url: url, bookmark: bookmark, from: source, in: db)
                continue
            }
            guard clients.contains(clientID), try PracticeDataRecords.profile(for: clientID, in: db).details.references
                .contains(where: { $0.id == referenceID && $0.target == .desktopFile }) else { continue }
            try db.execute(sql: "INSERT INTO client_file_location (client_id, reference_id, url, bookmark) VALUES (?, ?, ?, ?)",
                           arguments: [clientID, referenceID, url, bookmark])
        }
    }

    private func requireEmptyForRestore(_ db: Database) throws {
        try BackupSchema.check(db)
        guard try !PracticeSyncLocalStore.preventsLocalRestore(in: db) else { throw PracticeBackupError.occupied }
        for table in BackupSchema.tables + ["client_file_location", "local_practice_draft"] {
            if try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(table))") == true {
                throw PracticeBackupError.occupied
            }
        }
    }

    public func lastVerifiedBackup() throws -> Date? {
        try db.read { try Double.fetchOne($0, sql: "SELECT verified_at FROM backup_state").map(Date.init(timeIntervalSince1970:)) }
    }

    public func exportBackup(to url: URL) throws -> PracticeBackupSummary {
        let draft = try prepareBackupExport()
        try draft.data.write(to: url, options: .atomic)
        try acknowledgeBackupExport(draft, from: url)
        return draft.summary
    }

    public func prepareBackupExport() throws -> PracticeBackupExport {
        let date = now()
        let content = try db.read { db in
            try BackupSchema.check(db)
            guard try !Self.hasStagedProfileReceipts(in: db) else { throw PracticeBackupError.profileChangesHeld }
            try PracticeGroupSync.requirePortableProjection(in: db)
            try PracticeGroupOwnerEligibilitySync.requirePortableProjection(in: db)
            try Self.requirePortableStandingProjection(in: db)
            try Self.requirePortableVisitDetails(in: db)
            let pricingChoices = try Self.requirePortablePricingProjection(in: db)
            let attendanceEvidence = try PracticeSoloPrepaidAttendanceSyncInbox.requirePortableProjection(in: db)
            try PracticeSoloAttendanceClearSyncInbox.requirePortableProjection(in: db)
            try GroupAttendanceMoveEvidence.requirePortableReceipts(in: db)
            try AttendanceMoveClearRecords.requirePortableTerminalChoices(in: db)
            try PracticeBookingSync.requirePortableAttendanceWitnessMoves(in: db)
            try PracticePersonalTransferSyncInbox.requirePortableProjection(in: db)
            let moveKeeps = try PracticeAttendanceMoveKeepWireEvidence.capture(in: db)
            guard try !PracticeSoloAttendanceConflictSync.hasHeldReceipts(in: db, preservingNoShowPayloads: moveKeeps.noShowPayloads)
            else { throw PracticeBackupError.attendanceChangesHeld }
            try PracticeRecurringAttendeeReplay.requirePortableProjection(zone: timeZone, in: db)
            guard let id = try UUID.fetchOne(db, sql: "SELECT practice_id FROM backup_state") else {
                throw PracticeBackupError.damaged
            }
            let profiles = try Row.fetchAll(db, sql: "SELECT *, id AS revision_id FROM client_profile_head")
                .map(PracticeDataRecords.profile)
            var files: [UUID: [UUID: Set<String>]] = [:]
            for profile in profiles {
                for reference in profile.details.references where reference.target == .desktopFile {
                    let location = try String.fetchOne(db, sql: """
                        SELECT url FROM client_file_location WHERE client_id=? AND reference_id=?
                        """, arguments: [profile.client.id, reference.id])
                    let path = location.flatMap(URL.init(string:))?.path
                    let label = [profile.client.name, reference.label, path].compactMap { $0 }.joined(separator: " · ")
                    files[profile.client.id, default: [:]][reference.id, default: []].insert(label)
                }
            }
            var tables = try Dictionary(uniqueKeysWithValues: BackupSchema.tables.map { ($0, try BackupTable($0, in: db)) })
            tables[PracticePortableVisitReviews.table] = try BackupTable.portableVisitReviews(zone: timeZone, in: db)
            tables[BackupSchema.bookingWireEvidence] = try BackupTable.bookingWireEvidence(in: db, including: moveKeeps.bookingPayloads)
            let pricingEvidence = try BackupTable.sessionPricingChoiceWireEvidence(pricingChoices, in: db)
            for (table, evidence) in pricingEvidence { tables[table] = evidence }
            tables[BackupSchema.mixedAttendanceChoiceWireEvidence] =
                try BackupTable.mixedAttendanceChoiceWireEvidence(attendanceEvidence.mixed, in: db)
            tables[BackupSchema.directPrepaidChoiceWireEvidence] =
                try BackupTable.directPrepaidChoiceWireEvidence(attendanceEvidence.direct, in: db)
            tables[BackupSchema.attendanceMoveKeepWireEvidence] = try BackupTable.attendanceMoveKeepWireEvidence(moveKeeps.rows, in: db)
            for optional in [BackupSchema.noteResolutionTables, BackupSchema.recurringStopTables,
                             Set(BackupSchema.attendanceMoveRelations), [BackupSchema.reviewedClear], [BackupSchema.sequentialClear],
                             [BackupSchema.scopedPlanRoot], [BackupSchema.bookingWireEvidence], [BackupSchema.paidAttendanceWireEvidence],
                             [BackupSchema.mixedAttendanceChoiceWireEvidence], [BackupSchema.sessionPricingChoiceWireEvidence],
                             [BackupSchema.sessionPricingFrontierWireEvidence], [BackupSchema.directPrepaidChoiceWireEvidence],
                             [BackupSchema.attendanceMoveKeepWireEvidence], [BackupSchema.profileChoices], [PracticePortableVisitReviews.table],
                             [PracticeGroupOwnerEligibilitySync.table, PracticeGroupOwnerEligibilitySync.outbox]]
                where optional.allSatisfy({ tables[$0]?.rows.isEmpty == true }) {
                for name in optional { tables.removeValue(forKey: name) }
            }
            let inventory = files.values.flatMap { $0.values.flatMap { $0 } }.sorted()
            return BackupContent(practiceID: id, timeZone: timeZone.identifier, generation: 0, tables: tables, linkedFiles: inventory)
        }
        let file = try PracticeBackupFile(format: "slotit-snapshot", formatVersion: 1,
                                          appSchemaVersion: content.appSchemaVersion, exportedAt: date,
                                          operationCount: content.operationCount, contentHash: content.digest(exportedAt: date),
                                          operationHash: content.operationDigest(), content: content)
        let summary = try stage(file).summary
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .prettyPrinted, .withoutEscapingSlashes]
        return try PracticeBackupExport(summary: summary, data: encoder.encode(file), contentHash: file.contentHash,
                                        practiceID: file.content.practiceID)
    }

    public func acknowledgeBackupExport(_ draft: PracticeBackupExport, from url: URL) throws {
        try acknowledgeBackupExport(draft.verifySavedCopy(at: url))
    }

    public func acknowledgeBackupExport(_ verified: VerifiedBackupExport) throws {
        try Task.checkCancellation()
        let date = verified.date.timeIntervalSince1970
        try db.write { db in
            try db.execute(sql: "UPDATE backup_state SET verified_at = MAX(COALESCE(verified_at, ?), ?) WHERE practice_id = ?",
                           arguments: [date, date, verified.practiceID])
            guard db.changesCount == 1 else { throw PracticeSyncError.headChanged }
        }
    }

    public func previewRestore(from url: URL) throws -> PracticeRestorePreview {
        try db.read(requireEmptyForRestore)
        return try stage(PracticeBackupFile.read(url))
    }

    private func stage(_ file: PracticeBackupFile) throws -> PracticeRestorePreview {
        guard let zone = TimeZone(identifier: file.content.timeZone) else { throw PracticeBackupError.damaged }
        let staging = try PracticeStore(inMemoryWith: zone, now: now)
        do {
            let summary = try staging.db.write { db in
                try file.content.install(in: db)
                try PracticeSyncSessionHistory.validateNotes(in: db)
                try PracticeRecurringStopChoices.validate(in: db, zone: zone)
                try staging.validateRestoredHistory(db)
                return try staging.backupSummary(file.content, date: file.exportedAt, in: db)
            }
            return PracticeRestorePreview(summary: summary, content: file.content)
        } catch let error as PracticeBackupError { throw error }
        catch { throw PracticeBackupError.damaged }
    }

    public func restoreBackup(_ preview: PracticeRestorePreview) throws {
        guard let zone = TimeZone(identifier: preview.content.timeZone) else { throw PracticeBackupError.damaged }
        try db.write { db in
            try requireEmptyForRestore(db)
            try preview.content.install(in: db)
            try LocalPracticeRegistration.start(in: db)
        }
        timeZone = zone
    }

    private func backupSummary(_ content: BackupContent, date: Date, in db: Database) throws -> PracticeBackupSummary {
        let ledger = try ledgerSnapshot(db)
        let clients = try UUID.fetchAll(db, sql: "SELECT client_id FROM current_client")
        let legacyQuarterUnits = clients.reduce(0) { $0 + ledger.balance(for: $1).remainingQuarterUnits }
        let packages = ledger.groupPurchases + ledger.soloPurchases.values.flatMap { $0 }
        let packageSessions = packages.reduce(ledger.groupCreditAssignmentHeldUnits) { $0 + ledger.remainingCredit(in: $1) }
        return try PracticeBackupSummary(date: date, clients: clients.count,
                                  bookings: Int.fetchOne(db, sql: "SELECT COUNT(DISTINCT appointment_id) FROM appointment_op") ?? 0,
                                  pending: content.pending, payments: ledger.payments(),
                                  remainingSessions: Decimal(packageSessions) + Decimal(legacyQuarterUnits) / 4,
                                  linkedFiles: content.linkedFiles)
    }

    private static func requirePortablePricingProjection(in db: Database) throws -> [PracticeSyncOperation] {
        if let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db) {
            let blocked = try PracticeBookingSyncEngineState.readReplayBlock(for: binding, in: db)
            let pricingTypes = PracticeSessionPricingChoiceSync.recordTypes.union([PracticeSessionPricingSync.recordType])
            guard !blocked.contains(where: { pricingTypes.contains($0.operation.recordType) }),
                  try !PracticeSessionPricingSync.hasHeldReceipts(for: binding, in: db)
            else { throw PracticeBackupError.pricingChangesHeld }
        }
        return try PracticeSessionPricingChoiceWireEvidence.portableOperations(in: db)
    }
}

extension PracticeStore {
    private func validateRestoredHistory(_ db: Database) throws {
        try PracticePortableVisitReviews.validate(zone: timeZone, in: db)
        try PracticeGroupOwnerEligibilitySync.validateRestoredChoices(zone: timeZone, in: db)
        try PracticeScopedRecurringPlanRootEvidence.validateAll(zone: timeZone, in: db)
        try PracticeBookingWireEvidence.validateRestored(in: db)
        try PracticeAttendanceMoveKeepWireEvidence.validateRestored(in: db)
        try PracticeSessionPricingChoiceWireEvidence.validateRestored(in: db)
        let verifiedMixedPaidIDs = try PracticeSoloMixedAttendanceChoiceWireEvidence.validateRestored(in: db)
        let verifiedDirectPaidIDs = try PracticeDirectPrepaidChoiceWireEvidence.validateRestored(in: db)
        try PracticeSoloPrepaidAttendanceWireEvidence.validateRestored(
            verifiedSettledPaidIDs: verifiedMixedPaidIDs.union(verifiedDirectPaidIDs), in: db)
        let bookings = try BookingRecords.operations(in: db)
        let byID = Dictionary(uniqueKeysWithValues: bookings.map { ($0.id, $0) })
        let visitIDs = Set(bookings.map(\.appointmentID))
        for booking in bookings {
            if booking.kind == .skipMissingTime {
                guard booking.standingSlotID != nil, booking.occurrenceDate != nil,
                      booking.predecessors.allSatisfy({ byID[$0]?.kind == .withdraw }) else { throw PracticeBackupError.damaged }
                try validateScheduleIdentity(booking, matching: nil, in: db)
            }
            guard booking.time.zone == timeZone,
                  booking.predecessors.allSatisfy({ byID[$0]?.appointmentID == booking.appointmentID }),
                  booking.chosenOperationID.map(booking.predecessors.contains) ?? true else {
                throw PracticeBackupError.damaged
            }
        }
        for history in Dictionary(grouping: bookings, by: \.appointmentID).values {
            var applied: Set<UUID> = []
            var remaining = history
            while !remaining.isEmpty {
                let ready = remaining.filter { $0.predecessors.isSubset(of: applied) }
                guard !ready.isEmpty else { throw PracticeBackupError.damaged }
                applied.formUnion(ready.map(\.id))
                remaining.removeAll { applied.contains($0.id) }
            }
        }

        var ledger: [UUID: LedgerEntry] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT * FROM ledger_op") {
            let entry = try JSONDecoder().decode(LedgerEntry.self, from: row["payload"])
            guard entry.id == row["id"], entry.clientID == row["client_id"],
                  ledger.updateValue(entry, forKey: entry.id) == nil else { throw PracticeBackupError.damaged }
        }
        try AttendanceMoveRecords.validateRestoredContext(bookings: byID, ledger: ledger, in: db)
        try AttendanceMoveClearRecords.validateRestoredContext(bookings: byID, ledger: ledger, in: db)
        try AttendanceSequentialClearRecords.validateRestoredContext(bookings: byID, in: db)
        try Self.validateDirectPrepaidHistory(ledger: ledger, bookings: byID)
        for entry in ledger.values {
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: ledger)
            var required = previousEntries(for: entry)
            switch entry.fact {
            case .refund(let refund):
                required.insert(refund.purchaseID)
                required.formUnion(refund.creditReleases ?? [])
                if let funding = refund.funding {
                    required.formUnion(funding.purchases)
                    required.formUnion(funding.charges)
                }
            case .resolveRefunds(let resolution):
                required.insert(resolution.purchaseID)
                if let funding = resolution.funding {
                    required.formUnion(funding.credit.purchases)
                    required.formUnion(funding.credit.charges)
                    required.formUnion(funding.outcomes)
                }
            case .reviseGroupPurchase(let revision): required.insert(revision.purchaseID)
            case .packageCreditMove(let move):
                required.formUnion(move.allocations.keys)
                for heads in move.purchaseRevisions.values { required.formUnion(heads) }
                for heads in move.assignmentDecisions.values { required.formUnion(heads) }
            case .settleDirectPrepaid(let settlement):
                required.formUnion(settlement.fundingEntries.union([settlement.releaseID]))
            case .settleGroupAssignmentReuse(let settlement):
                required.formUnion(settlement.dependencies)
                guard settlement.claims.allSatisfy({ byID[$0.bookingID]?.appointmentID == $0.visitID }) else {
                    throw PracticeBackupError.damaged
                }
            case .resolveGroupCreditAssignment(let decision):
                required.formUnion(decision.dependencies)
            case .settlePersonalTransfer(let settlement):
                required.formUnion(settlement.fundingEntries)
                required.insert(settlement.releaseID)
            case .outcome(let outcome):
                if let settlement = outcome.personalTransferSettlementID { required.insert(settlement) }
                if let settlement = outcome.directPrepaidSettlementID { required.insert(settlement) }
                if let context = outcome.refundContext {
                    required.formUnion(context.purchases)
                    required.formUnion(context.appliedRefunds)
                }
                guard visitIDs.contains(outcome.appointmentID) else { throw PracticeBackupError.damaged }
                if let observed = outcome.observedBookingHeads {
                    guard observed.allSatisfy({ byID[$0]?.appointmentID == outcome.appointmentID })
                    else { throw PracticeBackupError.damaged }
                }
                if let id = outcome.decision?.packagePayment?.purchaseID { required.insert(id) }
                if let id = outcome.decision?.policyRevision { required.insert(id) }
            case .groupAttendance(let outcome):
                guard outcome.bookingHeads.allSatisfy({ byID[$0]?.appointmentID == outcome.appointmentID })
                else { throw PracticeBackupError.damaged }
                if let id = outcome.decision?.purchaseID { required.insert(id) }
                if let decision = outcome.decision { required.formUnion(decision.attendeePayments.values.compactMap(\.purchaseID)) }
            case .groupPurchase:
                if let id = entry.paymentApplicationID {
                    guard let application = ledger[id], entry.matchesPaymentApplication(application) else {
                        throw PracticeBackupError.damaged
                    }
                }
            case .billing, .purchase: break
            }
            guard required.allSatisfy({ ledger[$0] != nil }) else { throw PracticeBackupError.damaged }
        }

        for stream in RevisionStream.allCases { try stream.validateHistory(in: db) }
        try ClientProfileConflictRecords.validateRestoredChoices(in: db)
        _ = try Row.fetchAll(db, sql: "SELECT *, id AS revision_id FROM client_profile_op").map(PracticeDataRecords.profile)
        _ = try ScheduledDropIns.schedules(in: db, seriesID: nil, includingHidden: true)
        _ = try ScheduledDropIns.revisions(in: db, seriesID: nil, includingHidden: true)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        _ = try SessionAttentionRecords.current(in: db, calendar: calendar)
        _ = try PracticeDataRecords.hours(in: db)
        _ = try ClientScheduleRecords(in: db, zone: timeZone)
        _ = try TrainerBlockRecords.active(in: db, zone: timeZone)
        _ = try standingSlots(in: db)
        _ = try Self.currentBookings(db)
        let notes = try SessionNoteRecords.current(in: db)
        guard notes.keys.allSatisfy(visitIDs.contains) else { throw PracticeBackupError.damaged }
        for row in try Row.fetchAll(db, sql: "SELECT * FROM planned_attendees_revision") {
            _ = try PlannedAttendeeRecords.decodeAway(row)
            _ = try PlannedAttendeeRecords.decodeDropIns(row)
            _ = try PlannedAttendeeRecords.decodeRemovals(row)
        }
        for visitID in try UUID.fetchAll(db, sql: "SELECT DISTINCT visit_id FROM planned_attendees_revision WHERE sync_choice IS NOT NULL") {
            _ = try PlannedAttendeeRecords.fieldConflicts(for: visitID, in: db)
        }
    }
}
