import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneAttendeeRosterState: Sendable {
    enum Status: Sendable {
        case current, stale, disputed, unavailable

        var label: String? {
            switch self {
            case .current: nil
            case .stale: "Planned attendees may be out of date"
            case .disputed: "Attendee plan needs review"
            case .unavailable: "Planned attendees are unavailable"
            }
        }
    }

    let status: Status
    var away: Set<PlannedAttendeeID> = []
    var dropIns: [PlannedDropIn] = []

    var canRecordAttendance: Bool { status == .current }

    static func day(_ latest: DayAttendeePlans?, lastSeen: DayAttendeePlans?, for visitID: UUID) -> Self {
        if let latest {
            if latest.conflicts.contains(visitID) {
                let settled = lastSeen.flatMap {
                    $0.conflicts.contains(visitID) ? nil : $0
                }
                return roster(.disputed, plans: settled, visitID: visitID)
            }
            return roster(.current, plans: latest, visitID: visitID)
        }
        if let lastSeen {
            let status: Status = lastSeen.conflicts.contains(visitID) ? .disputed : .stale
            return roster(status, plans: lastSeen, visitID: visitID)
        }
        return Self(status: .unavailable)
    }

    private static func roster(_ status: Status, plans: DayAttendeePlans?, visitID: UUID) -> Self {
        Self(status: status, away: plans?.away[visitID] ?? [], dropIns: plans?.dropIns[visitID] ?? [])
    }
}

struct PhoneAttendeeRosterSummary: View {
    let state: PhoneAttendeeRosterState
    let group: GroupRoster
    var names: [UUID: String] = [:]

    var body: some View {
        let away = group.members.filter { state.away.contains(.client($0.id)) }.map(\.name)
        let additions = state.dropIns.filter { !state.away.contains($0.attendeeID) }.map { dropIn -> String in
            switch dropIn.person {
            case .client(let id): names[id] ?? "Drop-in"
            case .guest: "Guest"
            }
        }
        VStack(alignment: .leading, spacing: 4) {
            if let label = state.status.label {
                Label(label, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if !away.isEmpty {
                Text("Away: \(ListFormatter.localizedString(byJoining: away))")
            }
            if !additions.isEmpty {
                Text("Other attendees: \(ListFormatter.localizedString(byJoining: additions))")
            }
        }
        .font(.subheadline)
        .accessibilityElement(children: .combine)
    }
}

enum PhoneAttendeeEditReceipt: Sendable {
    case visit(UUID, before: PlannedAttendeesHistoryState, after: PlannedAttendeesHistoryState)
    case recurring(UUID, before: ScheduledDropInPlan, after: ScheduledDropInPlan)
}
