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
            let matching = try store.standingSlots(in: db).filter { slot in
                let occurrence = slot.visit(on: time.start, includingEnded: true)
                return occurrence?.id == visit && occurrence?.time == time
            }
            guard try matching.contains(where: { slot in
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

    /// Other markers can refer to standing or ledger facts with no ordinary
    /// receive path. A local row alone is also insufficient proof of a booking.
    func hasOrdinaryDeliveryEvidence(for kind: SessionAttention.Kind, binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        guard kind == .needsAttendance, case .booked = anchor, attendanceHeads.isEmpty else { return false }
        let hasReadyClient = try Bool.fetchOne(db, sql: """
            SELECT EXISTS(
                SELECT 1 FROM appointment_op booking JOIN client_profile_op profile ON profile.client_id = booking.client_id
                WHERE booking.appointment_id = ? AND booking.kind = 'create' AND profile.predecessor_id IS NULL
                  AND NOT EXISTS(SELECT 1 FROM practice_data_outbox WHERE client_op_id = profile.id)
                  AND NOT EXISTS(SELECT 1 FROM practice_sync_received WHERE op_id = profile.id AND quarantined)
            )
            """, arguments: [visit])
        guard hasReadyClient == true else { return false }

        let history = try Row.fetchAll(db, sql: """
            SELECT id, group_roster IS NULL AND standing_id IS NULL AS standalone
            FROM appointment_op WHERE appointment_id = ?
            """, arguments: [visit])
        for row in history {
            let id: UUID = try row.decode(forColumn: "id")
            let standalone: Bool = try row.decode(forColumn: "standalone")
            guard standalone, try !Self.isHeld(id, outbox: "appointment_outbox", forSend: true, db: db)
            else { return false }
            let receipts = try PracticeBookingSync.variants(for: id, in: db)
            guard receipts.count == 1, let receipt = receipts.first,
                  receipt.operation.recordType == PracticeBookingSyncWire.recordType else { return false }
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let booking = try PracticeBookingSyncWire.booking(receipt)
            guard booking.appointmentID == visit, booking.standingSlotID == nil else { return false }
        }
        return true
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
