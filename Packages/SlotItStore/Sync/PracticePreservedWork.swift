import Foundation
import GRDB
import SlotItDomain

extension PracticeObsoleteRawPendingRows.Cell {
    var string: String? {
        guard case .text(let data) = self else { return nil }
        return String(data: data, encoding: .utf8)
    }

    var uuid: UUID? {
        if case .blob(let data) = self { return UUID.fromDatabaseValue(data.databaseValue) }
        return string.flatMap(UUID.init(uuidString:))
    }
}

/// Resolve archived identities without installing any part of an earlier copy.
struct PreservedWorkContext {
    struct Visit {
        let id: UUID
        let clientID: UUID
        let group: String?
        let time: AppointmentTime
        var skippedMissingTime = false
    }

    var names: [UUID: String] = [:]
    var operations: [UUID: Visit] = [:]
    var visits: [UUID: Visit] = [:]
    var slots: [UUID: UUID] = [:]
    let zone: TimeZone

    init(history: Data?, in db: Database) throws {
        guard let identifier = try String.fetchOne(db, sql: "SELECT time_zone FROM practice WHERE id = 1"),
              let zone = TimeZone(identifier: identifier) else { throw ScheduleError.invalidTime }
        self.zone = zone
        for row in try Row.fetchAll(db, sql: "SELECT client_id, name FROM current_client") {
            names[row["client_id"]] = row["name"]
        }
        for row in try Row.fetchAll(db, sql: "SELECT id, client_id FROM standing_slot") {
            slots[row["id"]] = row["client_id"]
        }
        var current: [UUID: Visit] = [:]
        var parents: Set<UUID> = []
        for op in try BookingRecords.operations(in: db) {
            let visit = Visit(id: op.appointmentID, clientID: op.clientID, group: op.group?.name, time: op.time,
                              skippedMissingTime: op.kind == .skipMissingTime)
            current[op.id] = visit
            parents.formUnion(op.predecessors)
        }
        index(current, parents: parents)
        if let history { try addHistory(history) }
    }

    /// A note references a visit, not a particular move. Use the surviving
    /// head of its archived history and never pick a side in a time conflict.
    mutating func index(_ records: [UUID: Visit], parents: Set<UUID>) {
        var seen: Set<UUID> = []
        for (id, visit) in records {
            operations[id] = visit
            guard !parents.contains(id) else { continue }
            if seen.insert(visit.id).inserted { visits[visit.id] = visit }
            else { visits[visit.id] = nil }
        }
    }

    func describe(_ edit: PreservedEdit, generation: Int) throws -> PracticePreservedWork.Entry {
        let id = edit.id.operation
        func entry(_ title: String, _ details: String, text: String? = nil) -> PracticePreservedWork.Entry {
            .init(generation: generation, operationID: id, title: title, details: details, text: text)
        }
        func label(_ visit: Visit) -> String {
            visit.group ?? names[visit.clientID] ?? "Client \(visit.clientID.uuidString)"
        }
        func appointment(_ id: UUID) -> String {
            guard let visit = visits[id] else { return "Visit \(id.uuidString)" }
            return "\(label(visit))\n\(visit.time.preservedTime)"
        }
        func booking(_ visit: Visit, parents: Set<UUID>) -> PracticePreservedWork.Entry {
            if visit.skippedMissingTime { return entry("Skipped repeat", "\(label(visit))\n\(visit.time.civilDate)") }
            guard edit.category == .move else { return entry("Booking change", "\(label(visit))\n\(visit.time.preservedTime)") }
            let earlier = parents.compactMap { operations[$0] }.filter { $0.id == visit.id }
                .map { "From \($0.time.preservedTime)" }.sorted()
            return entry("Visit move", ([label(visit)] + earlier + ["To \(visit.time.preservedTime)"]).joined(separator: "\n"))
        }
        switch edit.content {
        case .booking(let op):
            let visit = Visit(id: op.appointmentID, clientID: op.clientID, group: op.group?.name, time: op.time,
                              skippedMissingTime: op.kind == .skipMissingTime)
            return booking(visit, parents: op.predecessors)
        case .localBooking(let pending):
            let columns = pending.operation.columns
            guard columns["id"]?.uuid == id, let visit = operations[id],
                  visit.id == columns["appointment_id"]?.uuid, visit.clientID == columns["client_id"]?.uuid
            else { throw PracticeSyncImportError.unsupportedPayload }
            return booking(visit, parents: Set(pending.relations.compactMap { $0.columns["parent_id"]?.uuid }))
        case .ledger(let ledger):
            let client = ledger.clientID.flatMap { names[$0] }
            switch ledger.fact {
            case .outcome(let outcome):
                guard let decision = outcome.decision else {
                    return entry("Attendance cleared", appointment(outcome.appointmentID), text: outcome.note)
                }
                let name = client ?? visits[outcome.appointmentID].map(label) ?? "Visit \(outcome.appointmentID.uuidString)"
                return entry(decision.kind.preservedTitle, "\(name)\n\(decision.scheduled.preservedTime)", text: outcome.note)
            case .groupAttendance(let group):
                let title = group.decision == nil ? "Group attendance cleared" : "Group attendance"
                var lines = [group.roster.name, group.scheduled.preservedTime]
                if let decision = group.decision {
                    let people = decision.attendeeIDs.map { id in
                        group.roster.members.first { $0.id == id }?.name ?? names[id] ?? id.uuidString
                    }.sorted()
                    if !people.isEmpty { lines.append("Attended · " + people.joined(separator: ", ")) }
                    if let guests = decision.guestCount, guests > 0 { lines.append("Guests · \(guests)") }
                }
                return entry(title, lines.joined(separator: "\n"))
            case .purchase(let purchase):
                return entry("Session purchase", [client, purchase.date, "\(purchase.sessions) sessions"]
                    .compactMap { $0 }.joined(separator: "\n"), text: purchase.note)
            default:
                return entry("Payment or billing change", [client, ledger.recordedAt.formatted()].compactMap { $0 }.joined(separator: "\n"))
            }
        case .draft(let draft):
            let decoder = JSONDecoder()
            if draft.kind == .sessionNote, let note = try? decoder.decode(NoteDraft.self, from: draft.payload) {
                let visit = visits[note.visitID]
                let name = visit.map(label) ?? note.slotID.flatMap { slots[$0] }.flatMap { names[$0] }
                var calendar = Calendar(identifier: .gregorian)
                calendar.timeZone = visit?.time.zone ?? zone
                let minute = calendar.component(.hour, from: note.start) * 60 + calendar.component(.minute, from: note.start)
                let time = try AppointmentTime(day: note.start, minuteOfDay: minute, zone: calendar.timeZone, duration: note.duration)
                return entry("Unfinished visit note", "\(name ?? "Visit " + note.visitID.uuidString)\n\(time.preservedTime)", text: note.text)
            }
            if draft.kind == .clientProfile, let profile = try? decoder.decode(ProfileDraft.self, from: draft.payload) {
                return entry("Unfinished client profile", profile.draft.name, text: profile.draft.text)
            }
            // Older local drafts may contain just the original text.
            guard let text = String(data: draft.payload, encoding: .utf8),
                  (try? JSONSerialization.jsonObject(with: draft.payload)) == nil else { throw LocalPracticeDraftError.unreadable }
            return entry(draft.kind == .sessionNote ? "Unfinished visit note" : "Unfinished client profile",
                         "Draft \(id.uuidString)", text: text)
        case .note(let visit, let text):
            return entry(text == nil ? "Visit note cleared" : "Visit note", appointment(visit), text: text)
        case .profile(let name):
            return entry("Client profile", name)
        case nil:
            let title = switch edit.id.stream {
            case "client_schedule_op": "Client availability or absence"
            case "practice_hours_op": "Practice hours"
            case "trainer_block_op": "Blackout"
            case "session_attention_op": "Visit reminder"
            case "client_group_revision": "Group change"
            case "planned_attendees_revision": "Planned attendees"
            case "standing_slot", "standing_slot_revision", "standing_slot_end": "Standing appointment"
            default: "Other edit"
            }
            return entry(title, "Edit \(id.uuidString)")
        }
    }

    // Read only the fields used by the phone editors, excluding file locations
    // and the previous versions of profile and note text.
    private struct NoteDraft: Decodable {
        let visitID: UUID
        let slotID: UUID?
        let start: Date
        let duration: Int
        let text: String
    }

    private struct ProfileDraft: Decodable {
        let draft: Fields

        struct Fields: Decodable {
            struct Link: Decodable {
                let label: String
                let address: String
            }
            let firstName: String
            let lastName: String
            let address: ClientAddress
            let details: ClientDetails
            let webLinks: [Link]

            var name: String {
                let value = [firstName, lastName].filter { !$0.isEmpty }.joined(separator: " ")
                return value.isEmpty ? "New client" : value
            }

            var text: String {
                let contact = [details.nickname, details.phone, details.email, details.birthday].compactMap { $0 }
                let postal = [address.line1, address.line2, address.city, address.postalCode]
                let links = webLinks.map { [$0.label, $0.address].filter { !$0.isEmpty }.joined(separator: " · ") }
                return (contact + postal + links + [details.notes ?? ""]).filter { !$0.isEmpty }.joined(separator: "\n")
            }
        }
    }
}

private extension AppointmentTime {
    var preservedTime: String {
        let clock = String(format: "%02d:%02d", minuteOfDay / 60, minuteOfDay % 60)
        return "\(civilDate) \(clock) · \(zone.identifier) · \(duration) min"
    }
}

private extension AttendanceKind {
    var preservedTitle: String {
        switch self {
        case .attended: "Attended"
        case .noShow: "No-show"
        case .onTimeCancellation: "Cancelled on time"
        case .lateCancellation: "Late cancellation"
        case .professionalCancellation: "Cancelled by you"
        }
    }
}
