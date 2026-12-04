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
    /// Counts local work kept by earlier restores in the selected practice.
    public func preservedWorkSummary(for binding: PracticeSyncBinding) throws -> PracticePreservedWorkSummary {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            let keys = try Data.fetchAll(db, sql: "SELECT DISTINCT source_binding FROM \(PracticeObsoletePendingInventory.table)")
            let decoder = JSONDecoder()
            let sources = try keys.map { try decoder.decode(PracticeSyncBinding.self, from: $0) }
            var countedSources: [PracticeSyncZoneID: PracticeSyncBinding] = [:]
            var totals: [PreservedEdit.Category: Int] = [:]
            for source in sources where source != binding {
                let zone = source.generation.zone
                guard zone.ownerName == binding.account.userRecordName else { throw PracticeSyncError.wrongAccount }
                if let counted = countedSources[zone] {
                    guard counted == source else { throw PracticeSyncError.headChanged }
                    continue
                }
                countedSources[zone] = source
                let items = try PracticeObsoletePendingInventory.items(from: source, accessedFrom: binding, in: db)
                var edits: [PreservedEdit.ID: PreservedEdit.Category] = [:]
                for item in items {
                    guard let edit = try PreservedEdit(item, source: source, decoder: decoder) else { continue }
                    // A local intent and its enrolled envelope can both be archived.
                    if edits[edit.id] == nil || edit.category != .other { edits[edit.id] = edit.category }
                }
                for category in edits.values { totals[category, default: 0] += 1 }
            }
            return PracticePreservedWorkSummary(moves: totals[.move, default: 0], attendanceChanges: totals[.attendance, default: 0],
                                                drafts: totals[.draft, default: 0], otherChanges: totals[.other, default: 0])
        }
    }
}

private struct PreservedEdit {
    struct ID: Hashable {
        let stream: String
        let operation: UUID
    }

    enum Category: Hashable { case move, attendance, draft, other }

    let id: ID
    let category: Category

    init?(_ item: PracticeObsoletePendingInventory.Item, source: PracticeSyncBinding, decoder: JSONDecoder) throws {
        let stream: String
        switch item.record {
        case .bookingEnvelope(let bytes):
            let entry = try Self.envelope(bytes, id: item.id, source: source, decoder: decoder)
            stream = "appointment_op"
            category = (try? PracticeBookingSyncWire.booking(entry).kind) == .move ? .move : .other
        case .profileEnvelope(let bytes):
            _ = try Self.envelope(bytes, id: item.id, source: source, decoder: decoder)
            stream = "client_profile_op"
            category = .other
        case .ledgerRow(let row):
            guard row.id == item.id else { throw PracticeSyncImportError.unsupportedPayload }
            stream = "ledger_op"
            category = Self.ledgerCategory(try? decoder.decode(LedgerEntry.self, from: row.payload).fact)
        case .enrolledEnvelope(let table, let bytes):
            let entry = try Self.envelope(bytes, id: item.id, source: source, decoder: decoder)
            if table == PracticeLedgerSyncOutbox.table {
                stream = "ledger_op"
                category = Self.ledgerCategory(try? PracticeLedgerSyncWire.decode(entry).entry.fact)
            } else if table == PracticeSoloAttendanceTypedOutbox.table {
                switch entry.operation.recordType {
                case PracticeSoloAttendanceSyncWire.recordType:
                    _ = try PracticeSoloAttendanceSyncWire.decode(entry)
                case PracticeSoloPrepaidAttendanceSyncWire.recordType:
                    _ = try PracticeSoloPrepaidAttendanceSyncWire.decode(entry)
                default:
                    throw PracticeSyncImportError.unsupportedStream(entry.operation.recordType)
                }
                stream = "ledger_op"
                category = .attendance
            } else {
                stream = Self.operationStream(for: table)
                category = .other
            }
        case .localPending(let pending):
            stream = pending.operation.table
            let move = PracticeObsoleteRawPendingRows.Cell.text(Data(BookingOperation.Kind.move.rawValue.utf8))
            category = stream == "appointment_op" && pending.operation.columns["kind"] == move ? .move : .other
        case .localDraft:
            stream = "local_practice_draft"
            category = .draft
        case .receivedEnvelope, .fileLocation, .priorHistory:
            return nil
        }
        id = ID(stream: stream, operation: item.id)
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
