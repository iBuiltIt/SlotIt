import Foundation

public struct SessionNote: Equatable, Sendable {
    public let revisionID: UUID
    public let text: String?

    package init(revisionID: UUID, text: String?) {
        self.revisionID = revisionID
        self.text = text
    }

    public static func content(_ text: String) -> String? {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : text
    }
}

public struct PreviousSessionNote: Equatable, Sendable {
    public let time: AppointmentTime
    public let text: String
}

package struct SessionNoteVisit {
    package enum Subject: Hashable {
        case client(UUID), group(UUID)
    }

    package let id: UUID
    package let time: AppointmentTime
    package let subject: Subject

    package init(id: UUID, time: AppointmentTime, clientID: UUID, groupID: UUID?) {
        self.id = id
        self.time = time
        subject = groupID.map(Subject.group) ?? .client(clientID)
    }

    package init?(_ visit: StandingVisit) {
        guard let time = visit.time else { return nil }
        self.init(id: visit.id, time: time, clientID: visit.slot.client.id, groupID: visit.slot.group?.id)
    }

    package static func previousNotes(for targets: [Self], bookings: [Self], notes: [UUID: SessionNote],
                                      schedule: StandingSchedule, absences: [ClientAbsence]) -> [UUID: PreviousSessionNote] {
        let bySubject = Dictionary(grouping: bookings, by: \.subject)
        var previous: [UUID: PreviousSessionNote] = [:]
        for target in targets {
            let preceding = bySubject[target.subject]?.filter { $0.time.start < target.time.start }.max(by: earlier)
            guard let preceding, let text = notes[preceding.id]?.text,
                  preceding.time.end <= target.time.start,
                  !schedule.hasInterveningRepeat(after: preceding, before: target, during: absences) else { continue }
            previous[target.id] = PreviousSessionNote(time: preceding.time, text: text)
        }
        return previous
    }

    private static func earlier(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.time.start != rhs.time.start { return lhs.time.start < rhs.time.start }
        return lhs.id.uuidString < rhs.id.uuidString
    }
}
