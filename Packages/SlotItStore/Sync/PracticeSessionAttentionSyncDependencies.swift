import Foundation
import GRDB
import SlotItDomain

struct PracticeSessionAttentionSyncDependencies {
    private enum Anchor {
        case booked([UUID])
        case proposed(AppointmentTime)
    }

    private let visit: UUID
    private let person: UUID?
    private let anchor: Anchor
    private let overlappingVisits: [UUID]
    private let attendanceHeads: [UUID]

    init(_ key: SessionAttention.Key, zone: TimeZone) throws {
        visit = key.visitID
        person = UUID(uuidString: key.subject)
        let fields = key.context.split(separator: "|", omittingEmptySubsequences: false)
        let expectedFields = key.kind == .needsNewTime ? 1 : 2
        guard fields.count == expectedFields else { throw PracticeSyncImportError.unsupportedPayload }
        let primary = String(fields[0])
        if primary.contains(":") {
            guard key.kind == .needsNewTime || key.kind == .attendanceReview
            else { throw PracticeSyncImportError.unsupportedPayload }
            let time = primary.split(separator: ":", omittingEmptySubsequences: false)
            guard time.count == 3, let minute = Int(time[1]), let duration = Int(time[2]),
                  String(minute) == time[1], String(duration) == time[2],
                  let occurrence = try? AppointmentTime(civilDate: String(time[0]), minuteOfDay: minute, zone: zone, duration: duration)
            else { throw PracticeSyncImportError.unsupportedPayload }
            anchor = .proposed(occurrence)
        } else {
            let heads = try Self.ids(primary)
            guard !heads.isEmpty else { throw PracticeSyncImportError.unsupportedPayload }
            anchor = .booked(heads)
        }
        let secondary = fields.count == 2 ? try Self.ids(String(fields[1])) : []
        if key.kind == .bookingConflict {
            guard !secondary.contains(visit) else { throw PracticeSyncImportError.unsupportedPayload }
            overlappingVisits = secondary
            attendanceHeads = []
        } else {
            if case .proposed = anchor, !secondary.isEmpty { throw PracticeSyncImportError.unsupportedPayload }
            overlappingVisits = []
            attendanceHeads = secondary
        }
    }

    /// Readiness uses recorded facts rather than the receiver's current clock.
    /// The regular attention projection decides when this exact marker applies.
    func isReady(in store: PracticeStore, forSend: Bool, db: Database) throws -> Bool {
        if let person {
            let found = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM client_revision root WHERE root.client_id = ?
                      AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = root.id AND quarantined)
                      AND (NOT ? OR NOT EXISTS(SELECT 1 FROM practice_data_outbox WHERE client_op_id = root.id))
                )
                """, arguments: [person, forSend])
            guard found == true else { return false }
        }
        switch anchor {
        case .booked(let heads):
            for id in heads {
                guard let owner = try UUID.fetchOne(db, sql: "SELECT appointment_id FROM appointment_op WHERE id = ?",
                                                    arguments: [id]) else { return false }
                guard owner == visit else { throw PracticeSyncImportError.unsupportedPayload }
                if try Self.isHeld(id, outbox: "appointment_outbox", forSend: forSend, db: db) { return false }
            }
            guard try PracticeBookingSync.hasReadyBooking(for: visit, in: db) else { return false }
        case .proposed(let time):
            guard try standingSlots(at: time, in: store, db: db).contains(where: { slot in
                if try Self.isHeld(slot.id, outbox: "personal_standing_slot_outbox", key: "standing_id", forSend: forSend, db: db) ||
                    Self.isHeld(slot.id, outbox: "standing_slot_revision_outbox", forSend: forSend, db: db) {
                    return false
                }
                return try !Self.isHeld(slot.id, outbox: "client_group_outbox", key: "standing_id", forSend: forSend, db: db)
            }) else { return false }
        }
        for overlap in overlappingVisits {
            let exists = try Bool.fetchOne(db, sql: """
                SELECT EXISTS(
                    SELECT 1 FROM appointment_op booking WHERE booking.appointment_id = ?
                      AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = booking.id AND quarantined)
                      AND (NOT ? OR NOT EXISTS(SELECT 1 FROM appointment_outbox WHERE op_id = booking.id))
                )
                """, arguments: [overlap, forSend])
            guard exists == true else { return false }
        }
        for id in attendanceHeads {
            guard let bytes = try Data.fetchOne(db, sql: "SELECT payload FROM ledger_op WHERE id = ?", arguments: [id])
            else { return false }
            let entry = try JSONDecoder().decode(LedgerEntry.self, from: bytes)
            let owner: UUID
            switch entry.fact {
            case .outcome(let outcome): owner = outcome.appointmentID
            case .groupAttendance(let outcome): owner = outcome.appointmentID
            default: throw PracticeSyncImportError.unsupportedPayload
            }
            guard entry.id == id, owner == visit else { throw PracticeSyncImportError.unsupportedPayload }
            if try Self.isHeld(id, outbox: "ledger_outbox", forSend: forSend, db: db) { return false }
        }
        return true
    }

    /// Locally replayed records can exist without evidence that this generation can deliver them.
    func hasOrdinaryDeliveryEvidence(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Bool {
        let baseline = try PracticeAttentionBaselineMembership.read(for: binding, in: db)
        switch anchor {
        case .booked(let heads):
            guard try Self.hasBookingRoot(visit, binding: binding, baseline: baseline, in: db),
                  try heads.allSatisfy({ try Self.hasBookingReceipt($0, visit: visit, binding: binding, baseline: baseline, in: db) })
            else { return false }
        case .proposed(let time):
            guard try standingSlots(at: time, in: store, db: db).contains(where: { slot in
                if baseline?.standing.contains(slot.id) == true { return true }
                if let receipt = try Self.receipt(slot.id, for: binding, in: db),
                   receipt.operation.recordType == PracticeStandingRootSync.recordType { return true }
                return try Bool.fetchOne(db, sql: """
                    SELECT EXISTS(
                        SELECT 1 FROM \(PracticeStandingCommandSync.table) command
                        WHERE json_extract(command.payload, '$.replacement.id') = ?
                          AND NOT EXISTS(SELECT 1 FROM \(PracticeStandingCommandSync.outbox) pending WHERE pending.op_id = command.id)
                          AND NOT EXISTS(SELECT 1 FROM practice_sync_received received WHERE received.op_id = command.id AND received.quarantined)
                    )
                    """, arguments: [slot.id.uuidString]) == true
            }) else { return false }
        }
        guard try overlappingVisits.allSatisfy({ try Self.hasBookingRoot($0, binding: binding, baseline: baseline, in: db) })
        else { return false }
        for head in attendanceHeads where baseline?.ledger.contains(head) != true {
            guard let receipt = try Self.receipt(head, for: binding, in: db) else { return false }
            switch receipt.operation.recordType {
            case PracticeSoloAttendanceSyncWire.recordType, PracticeSoloAttendanceClearSyncWire.recordType,
                 PracticeSoloPrepaidAttendanceSyncWire.recordType, PracticeSoloMixedAttendanceChoiceDelivery.recordType,
                 PracticeDirectPrepaidChoiceSync.recordType, PracticeAttendanceMoveKeepSync.recordType:
                continue
            default:
                if try PracticeLedgerSyncWire.isOrdinaryReceipt(receipt) { continue }
                return false
            }
        }
        return true
    }

    private func standingSlots(at time: AppointmentTime, in store: PracticeStore, db: Database) throws -> [StandingSlot] {
        try store.standingSlots(in: db).filter { slot in
            let occurrence = slot.visit(on: time.start, includingEnded: true)
            return occurrence?.id == visit && occurrence?.time == time
        }
    }

    private static func hasBookingRoot(_ visit: UUID, binding: PracticeSyncBinding,
                                       baseline: PracticeAttentionBaselineMembership?, in db: Database) throws -> Bool {
        guard let id = try UUID.fetchOne(db, sql: "SELECT id FROM appointment_op WHERE appointment_id = ? AND kind = 'create'",
                                        arguments: [visit]),
              try !isHeld(id, outbox: "appointment_outbox", forSend: true, db: db) else { return false }
        return try hasBookingReceipt(id, visit: visit, binding: binding, baseline: baseline, in: db)
    }

    private static func hasBookingReceipt(_ id: UUID, visit: UUID, binding: PracticeSyncBinding,
                                          baseline: PracticeAttentionBaselineMembership?, in db: Database) throws -> Bool {
        if baseline?.bookings.contains(id) == true { return true }
        guard let receipt = try receipt(id, for: binding, in: db),
              PracticeBookingSyncWire.recordTypes.contains(receipt.operation.recordType) else { return false }
        return try PracticeBookingSyncWire.booking(receipt).appointmentID == visit
    }

    private static func receipt(_ id: UUID, for binding: PracticeSyncBinding, in db: Database) throws -> PracticeSyncStoredOperation? {
        let receipts = try PracticeBookingSync.variants(for: id, in: db)
        guard receipts.count == 1, let receipt = receipts.first else { return nil }
        try PracticeBookingSync.requireAddress(receipt, for: binding)
        return receipt
    }

    private static func ids(_ text: String) throws -> [UUID] {
        if text.isEmpty { return [] }
        let parts = text.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        let ids = parts.compactMap(UUID.init(uuidString:))
        guard ids.map(\.uuidString) == parts, parts == Set(parts).sorted()
        else { throw PracticeSyncImportError.unsupportedPayload }
        return ids
    }

    private static func isHeld(_ id: UUID, outbox: String, key: String = "op_id", forSend: Bool, db: Database) throws -> Bool {
        if try PracticeBookingSync.isQuarantined(id, in: db) { return true }
        guard forSend else { return false }
        return try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM \(outbox) WHERE \(key) = ?)", arguments: [id]) == true
    }
}

/// Exact immutable dependency IDs from this generation's verified baseline.
struct PracticeAttentionBaselineMembership: Codable {
    static let migration = "verified-attention-baseline-membership"

    private let binding: PracticeSyncBinding
    let bookings: Set<UUID>
    let standing: Set<UUID>
    let ledger: Set<UUID>

    static func migrate(_ db: Database) throws {
        try db.execute(sql: "ALTER TABLE practice_sync_state ADD COLUMN attention_baseline_membership BLOB")
    }

    static func record(_ baseline: PracticeSyncBaseline, for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireBinding(binding, in: db)
        guard baseline.digest == binding.generation.baselineDigest,
              baseline.operations.count == binding.generation.baselineCount else { throw PracticeSyncError.invalidBaseline }
        let bookingTypes: Set<String> = ["visit-v1", PracticeBookingWireEvidence.baselineRecordType]
        let ledgerTypes: Set<String> = ["ledger-v1", AttendanceSequentialClearRecords.baselineRecordType,
            PracticeSoloPrepaidAttendanceWireEvidence.baselineRecordType, PracticeSoloMixedAttendanceChoiceWireEvidence.baselineRecordType,
            PracticeDirectPrepaidChoiceWireEvidence.baselineRecordType, PracticeAttendanceMoveKeepWireEvidence.baselineRecordType]
        let proof = Self(binding: binding,
                         bookings: Set(baseline.operations.filter { bookingTypes.contains($0.recordType) }.map(\.id)),
                         standing: Set(baseline.operations.filter { $0.recordType == "standing-slot-v1" }.map(\.id)),
                         ledger: Set(baseline.operations.filter { ledgerTypes.contains($0.recordType) }.map(\.id)))
        try db.execute(sql: "UPDATE practice_sync_state SET attention_baseline_membership = ? WHERE id = 1",
                       arguments: [try JSONEncoder().encode(proof)])
    }

    static func read(for binding: PracticeSyncBinding, in db: Database) throws -> Self? {
        guard let bytes = try Data.fetchOne(db, sql: "SELECT attention_baseline_membership FROM practice_sync_state WHERE id = 1")
        else { return nil }
        let proof = try JSONDecoder().decode(Self.self, from: bytes)
        return proof.binding == binding ? proof : nil
    }
}
