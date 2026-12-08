import Foundation
import GRDB
import SlotItDomain

struct PracticeStandingCommandWire: Codable {
    enum Kind: String, Codable { case end, revise, delete, toggle, choose }

    struct End: Codable {
        let id: UUID
        let standingID: UUID
        let effectiveDate: String
        let revisionID: UUID?
        let keptAppointmentID: UUID?
    }

    struct Replacement: Codable {
        struct Handover: Codable {
            let revisionID: UUID
            let effectiveDate: String
        }

        let id: UUID
        let sourceID: UUID
        let clientID: UUID
        let groupID: UUID?
        let firstDate: String
        let minute: Int
        let duration: Int
        let recurrence: StandingRecurrence
        let effectiveDate: String
        let firstCycle: Int?
        let handover: Handover?
    }

    struct Deletion: Codable {
        let id: UUID
        let effectiveDate: String
    }

    struct Toggle: Codable {
        let id: UUID
        let effectID: UUID
        let predecessorID: UUID?
        let enabled: Bool
    }

    let kind: Kind
    let seriesID: UUID
    let timeZone: String
    let parents: [UUID]
    let ends: [End]
    let replacement: Replacement?
    let deletion: Deletion?
    let toggles: [Toggle]
    let effectiveDate: String
    let keeping: UUID?
    let bookings: [PracticeSyncOperation]?

    var effects: Set<UUID> {
        Set(ends.filter { $0.revisionID == nil }.map(\.id) + toggles.map(\.id)
            + (replacement.map { [$0.id] } ?? []) + (deletion.map { [$0.id] } ?? []))
    }

    static func decode(_ input: String, id: UUID, zone: TimeZone) throws -> Self {
        guard let value = try? JSONDecoder().decode(Self.self, from: Data(input.utf8)),
              value.timeZone == zone.identifier, Set(value.parents).count == value.parents.count,
              !value.parents.contains(id), !value.effects.contains(id),
              value.kind == .choose || (!value.effects.isEmpty && value.keeping == nil),
              Set(value.ends.map(\.id)).count == value.ends.count,
              Set(value.toggles.map(\.id)).count == value.toggles.count,
              Self.isCivilDate(value.effectiveDate, zone: zone),
              value.ends.allSatisfy({ Self.isCivilDate($0.effectiveDate, zone: zone) }),
              value.deletion.map({ Self.isCivilDate($0.effectiveDate, zone: zone) }) != false
        else { throw PracticeSyncImportError.unsupportedPayload }
        switch value.kind {
        case .end:
            guard !value.ends.isEmpty, value.replacement == nil, value.deletion == nil, value.toggles.isEmpty,
                  value.ends.allSatisfy({ $0.revisionID == nil }),
                  Set(value.ends.compactMap(\.keptAppointmentID)).count <= 1,
                  value.effectiveDate == value.ends.map(\.effectiveDate).min() else {
                throw PracticeSyncImportError.unsupportedPayload
            }
        case .revise:
            guard let replacement = value.replacement, value.deletion == nil, value.toggles.isEmpty,
                  value.effectiveDate == replacement.effectiveDate,
                  value.ends.allSatisfy({ $0.revisionID == replacement.id && $0.keptAppointmentID == nil }),
                  replacement.sourceID != replacement.id,
                  replacement.firstCycle.map({ $0 >= 0 }) != false,
                  replacement.handover.map({ Self.isCivilDate($0.effectiveDate, zone: zone) }) != false,
                  let scheduled = try? AppointmentTime(civilDate: replacement.firstDate, minuteOfDay: replacement.minute,
                                                       zone: zone, duration: replacement.duration),
                  replacement.recurrence.acceptsFirstDate(scheduled.start, calendar: StandingSlot.weekCalendar(in: zone))
            else { throw PracticeSyncImportError.unsupportedPayload }
        case .delete:
            guard value.ends.isEmpty, value.replacement == nil, value.toggles.isEmpty,
                  value.deletion?.effectiveDate == value.effectiveDate else { throw PracticeSyncImportError.unsupportedPayload }
        case .toggle:
            guard value.ends.isEmpty, value.replacement == nil, value.deletion == nil, !value.toggles.isEmpty,
                  value.toggles.allSatisfy({ $0.predecessorID != $0.id && $0.effectID != $0.id })
            else { throw PracticeSyncImportError.unsupportedPayload }
        case .choose:
            guard value.ends.isEmpty, value.replacement == nil, value.deletion == nil, value.toggles.isEmpty,
                  let keeping = value.keeping, value.parents.count > 1, value.parents.contains(keeping) else {
                throw PracticeSyncImportError.unsupportedPayload
            }
        }
        if let bookings = value.bookings {
            guard value.kind != .choose, !bookings.isEmpty,
                  Set(bookings.map(\.id)).count == bookings.count,
                  !bookings.map(\.id).contains(id), value.effects.isDisjoint(with: bookings.map(\.id))
            else { throw PracticeSyncImportError.unsupportedPayload }
            let expected: BookingOperation.Kind = value.kind == .revise ? .move : .cancel
            for record in bookings {
                let booking = try PracticeBookingSyncWire.booking(record)
                guard booking.standingSlotID != nil,
                      value.kind == .toggle || (booking.kind == expected && !booking.predecessors.isEmpty) else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
            }
        }
        return value
    }

    private static func isCivilDate(_ date: String, zone: TimeZone) -> Bool {
        (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)) != nil
    }

    func payloadJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return String(decoding: try encoder.encode(self), as: UTF8.self)
    }

    func entry(id: UUID, binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        .init(operation: .init(id: id, recordType: PracticeStandingCommandSync.recordType, payloadJSON: try payloadJSON()),
              address: binding.address(for: id), isBaseline: false)
    }
}
