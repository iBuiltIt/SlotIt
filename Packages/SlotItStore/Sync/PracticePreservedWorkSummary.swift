import Foundation
import GRDB
import SlotItDomain

public struct PracticePreservedWorkSummary: Equatable, Sendable {
    public let moves: Int
    public let attendanceChanges: Int
    public let drafts: Int
    public let otherChanges: Int

    public var total: Int { moves + attendanceChanges + drafts + otherChanges }
}

extension PracticeStore {
    public func preservedWorkSummary(for binding: PracticeSyncBinding) throws -> PracticePreservedWorkSummary {
        try db.read { try PracticePreservedWork.read(binding, in: $0, summaryOnly: true).summary }
    }

    public func preservedWork(for binding: PracticeSyncBinding) throws -> PracticePreservedWork {
        try db.read { db in
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
            return try PracticePreservedWork.read(binding, in: db)
        }
    }

    public func exportPreservedWork(_ review: PracticePreservedWork) throws -> Data {
        guard try preservedWork(for: review.binding) == review else { throw PracticeSyncError.headChanged }
        let sections = review.entries.map { entry in
            ([entry.title, entry.details] + [entry.text].compactMap { $0 } +
                ["Earlier copy \(entry.generation) · Edit \(entry.operationID.uuidString)"]).joined(separator: "\n")
        }
        return Data((["SlotIt preserved work"] + sections).joined(separator: "\n\n").utf8)
    }

    /// Remove only the exact archived rows behind the confirmed list. Received
    /// evidence, file locations, prior history and live outboxes stay untouched.
    public func discardPreservedWork(_ review: PracticePreservedWork) throws {
        try db.write { db in
            try PracticeBookingSync.requireActiveBinding(review.binding, in: db)
            guard try PracticePreservedWork.read(review.binding, in: db) == review else { throw PracticeSyncError.headChanged }
            for row in review.rows {
                try db.execute(sql: """
                    DELETE FROM \(PracticeObsoletePendingInventory.table)
                    WHERE source_binding = ? AND op_id = ? AND record = ?
                    """, arguments: [row.source, row.id, row.record])
                guard db.changesCount == 1 else { throw PracticeSyncError.headChanged }
            }
        }
    }
}

public struct PracticePreservedWork: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let generation: Int
        public let operationID: UUID
        public let title: String
        public let details: String
        public let text: String?
    }

    public let binding: PracticeSyncBinding
    public let summary: PracticePreservedWorkSummary
    public let entries: [Entry]
    fileprivate let rows: [ArchivedRow]

    fileprivate struct ArchivedRow: Equatable, Sendable {
        let source: Data
        let id: UUID
        let record: Data
    }

    fileprivate static func read(_ binding: PracticeSyncBinding, in db: Database, summaryOnly: Bool = false) throws -> Self {
        try PracticeBookingSync.requireBinding(binding, in: db)
        let table = PracticeObsoletePendingInventory.table
        let keys = try Data.fetchAll(db, sql: "SELECT DISTINCT source_binding FROM \(table) ORDER BY source_binding")
        let decoder = JSONDecoder()
        var zones: Set<PracticeSyncZoneID> = []
        var rows: [ArchivedRow] = []
        var entries: [Entry] = []
        var totals: [PreservedEdit.Category: Int] = [:]
        for key in keys {
            let source = try decoder.decode(PracticeSyncBinding.self, from: key)
            if source == binding { continue }
            try PracticeObsoletePendingInventory.requireReplacement(binding, of: source)
            guard source.generation.zone.ownerName == binding.account.userRecordName else { throw PracticeSyncError.wrongAccount }
            guard zones.insert(source.generation.zone).inserted else { throw PracticeSyncError.headChanged }
            var edits: [PreservedEdit.ID: PreservedEdit] = [:]
            var history: Data?
            let records = try Row.fetchCursor(db, sql: """
                SELECT op_id, record FROM \(table) WHERE source_binding = ? ORDER BY op_id, record
                """, arguments: [key])
            while let row = try records.next() {
                let bytes: Data = try row.decode(forColumn: "record")
                let item = try PracticeObsoletePendingInventory.Item(id: row.decode(forColumn: "op_id"),
                    record: decoder.decode(PracticeObsoletePendingInventory.Record.self, from: bytes))
                if case .priorHistory(let data) = item.record { history = data }
                guard let edit = try PreservedEdit(item, source: source, decoder: decoder) else { continue }
                if !summaryOnly { rows.append(ArchivedRow(source: key, id: item.id, record: bytes)) }
                // A local intent and its enrolled envelope can both be archived.
                if let previous = edits[edit.id] {
                    if previous.content == nil { edits[edit.id] = edit }
                    else if let content = edit.content, previous.content != content { throw PracticeSyncError.operationIdentityCollision }
                } else {
                    edits[edit.id] = edit
                }
            }
            for edit in edits.values { totals[edit.category, default: 0] += 1 }
            if !summaryOnly && !edits.isEmpty {
                let context = try PreservedWorkContext(history: history, in: db)
                for edit in edits.values.sorted(by: { $0.id < $1.id }) {
                    entries.append(try context.describe(edit, generation: source.generation.number))
                }
            }
        }
        let summary = PracticePreservedWorkSummary(moves: totals[.move, default: 0], attendanceChanges: totals[.attendance, default: 0],
            drafts: totals[.draft, default: 0], otherChanges: totals[.other, default: 0])
        return Self(binding: binding, summary: summary, entries: entries.sorted { $0.generation > $1.generation }, rows: rows)
    }
}

struct PreservedEdit {
    struct ID: Hashable, Comparable {
        let stream: String
        let operation: UUID

        static func < (lhs: Self, rhs: Self) -> Bool {
            (lhs.stream, lhs.operation.uuidString) < (rhs.stream, rhs.operation.uuidString)
        }
    }

    enum Content: Equatable {
        case booking(BookingOperation)
        case localBooking(PracticeObsoleteRawPendingRows.Pending)
        case ledger(LedgerEntry)
        case draft(LocalPracticeDraft)
        case note(UUID, String?)
        case profile(String)
    }

    enum Category: Hashable { case move, attendance, draft, other }

    let id: ID
    let category: Category
    let content: Content?

    init?(_ item: PracticeObsoletePendingInventory.Item, source: PracticeSyncBinding, decoder: JSONDecoder) throws {
        let stream: String
        var detail: Content?
        switch item.record {
        case .bookingEnvelope(let bytes):
            let entry = try Self.envelope(bytes, id: item.id, source: source, decoder: decoder)
            stream = "appointment_op"
            detail = .booking(try PracticeBookingSyncWire.booking(entry))
        case .profileEnvelope(let bytes):
            let entry = try Self.envelope(bytes, id: item.id, source: source, decoder: decoder)
            guard entry.operation.recordType == PracticeProfileSyncWire.recordType else { throw PracticeSyncImportError.unsupportedPayload }
            detail = .profile(try decoder.decode(PracticeProfileSyncWire.self, from: Data(entry.operation.payloadJSON.utf8)).name)
            stream = "client_profile_op"
        case .ledgerRow(let row):
            let ledger = try PracticeLedgerSyncWire.record(id: item.id, payload: row.payload).entry
            guard row.id == item.id, row.clientID == ledger.clientID else { throw PracticeSyncImportError.unsupportedPayload }
            stream = "ledger_op"
            detail = .ledger(ledger)
        case .enrolledEnvelope(let table, let bytes):
            let entry = try Self.envelope(bytes, id: item.id, source: source, decoder: decoder)
            if table == PracticeLedgerSyncOutbox.table {
                stream = "ledger_op"
                detail = .ledger(try PracticeLedgerSyncWire.decode(entry).entry)
            } else if table == PracticeSoloAttendanceTypedOutbox.table {
                switch entry.operation.recordType {
                case PracticeSoloAttendanceSyncWire.recordType:
                    detail = .ledger(try PracticeSoloAttendanceSyncWire.decode(entry).ledger.entry)
                case PracticeSoloPrepaidAttendanceSyncWire.recordType:
                    detail = .ledger(try PracticeSoloPrepaidAttendanceSyncWire.decode(entry).ledger.entry)
                default:
                    throw PracticeSyncImportError.unsupportedStream(entry.operation.recordType)
                }
                stream = "ledger_op"
            } else {
                stream = Self.operationStream(for: table)
                if stream == "session_note_op" {
                    let note = try PracticeSessionNoteReplayRevision.decode(entry)
                    detail = .note(note.visitID, note.body)
                }
            }
        case .localPending(let pending):
            stream = pending.operation.table
            let columns = pending.operation.columns
            if stream == "appointment_op" {
                detail = .localBooking(pending)
            } else if stream == "session_note_op" {
                guard let visit = columns["visit_id"]?.uuid else { throw PracticeSyncImportError.unsupportedPayload }
                detail = .note(visit, columns["body"]?.string)
            } else if stream == "client_profile_op", let name = columns["name"]?.string {
                detail = .profile(name)
            }
        case .localDraft(let kind, let payload):
            guard let type = LocalPracticeDraft.Kind(rawValue: kind) else { throw LocalPracticeDraftError.unreadable }
            detail = .draft(LocalPracticeDraft(id: item.id, kind: type, payload: payload))
            stream = "local_practice_draft"
        case .receivedEnvelope, .fileLocation, .priorHistory:
            return nil
        }
        id = ID(stream: stream, operation: item.id)
        content = detail
        switch detail {
        case .booking(let op) where op.kind == .move: category = .move
        case .localBooking(let row) where row.operation.columns["kind"]?.string == "move": category = .move
        case .ledger(let entry): category = Self.ledgerCategory(entry.fact)
        case .draft: category = .draft
        default: category = .other
        }
    }

    private static func envelope(_ bytes: Data, id: UUID, source: PracticeSyncBinding,
                                 decoder: JSONDecoder) throws -> PracticeSyncStoredOperation {
        let entry = try decoder.decode(PracticeSyncStoredOperation.self, from: bytes)
        guard entry.operation.id == id else { throw PracticeSyncImportError.unsupportedPayload }
        try PracticeBookingSync.requireAddress(entry, for: source)
        return entry
    }

    private static func ledgerCategory(_ fact: LedgerEntry.Fact?) -> Category {
        switch fact {
        case .outcome, .groupAttendance: .attendance
        default: .other
        }
    }

    private static func operationStream(for outbox: String) -> String {
        switch outbox {
        case PracticeSessionNoteSyncOutbox.table, PracticeSessionNoteResolutionRecords.outboxTable: "session_note_op"
        case PracticeSessionAttentionSyncOutbox.table: "session_attention_op"
        case PracticeWeeklyScheduleSyncOutbox.availabilityTable, PracticeClientAbsenceSync.table: "client_schedule_op"
        case PracticeWeeklyScheduleSyncOutbox.hoursTable: "practice_hours_op"
        case PracticeBlackoutSync.table: "trainer_block_op"
        default: outbox
        }
    }
}
