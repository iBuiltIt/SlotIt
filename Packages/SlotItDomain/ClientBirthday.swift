import Foundation

/// A client whose birthday falls on a calendar day.
///
/// February 29 is observed on March 1 when that year has no February 29.
public struct ClientBirthday: Equatable, Sendable, Identifiable {
    public let clientID: UUID
    public let name: String

    public var id: UUID { clientID }

    public init(clientID: UUID, name: String) {
        self.clientID = clientID
        self.name = name
    }

    public struct Candidate: Equatable, Sendable {
        public let client: Client
        public let birthday: String?

        public init(client: Client, birthday: String?) {
            self.client = client
            self.birthday = birthday
        }
    }

    /// A visit that can carry the birthday mark. A missing id still counts its people as having a session.
    public struct Visit: Equatable, Sendable {
        public let id: UUID?
        public let participantIDs: [UUID]

        public init(id: UUID?, participantIDs: [UUID]) {
            self.id = id
            self.participantIDs = participantIDs
        }
    }

    public struct Placement: Equatable, Sendable {
        public var people: [ClientBirthday]
        public var onVisits: [UUID: [ClientBirthday]]
        public var unscheduled: [ClientBirthday]

        public static let none = Self(people: [], onVisits: [:], unscheduled: [])

        public var isEmpty: Bool { people.isEmpty }

        public func phrase(for visitID: UUID) -> String? {
            guard let named = onVisits[visitID], !named.isEmpty else { return nil }
            return ClientBirthday.phrase(for: named)
        }

        public static func place(_ people: [ClientBirthday], on visits: [Visit]) -> Self {
            var onVisits: [UUID: [ClientBirthday]] = [:]
            var covered = Set<UUID>()
            for visit in visits {
                let named = people.filter { visit.participantIDs.contains($0.clientID) }
                guard !named.isEmpty else { continue }
                if let id = visit.id { onVisits[id] = named }
                covered.formUnion(named.map(\.clientID))
            }
            return Self(people: people, onVisits: onVisits,
                        unscheduled: people.filter { !covered.contains($0.clientID) })
        }
    }

    public static func occurs(_ birthday: String, on day: String) -> Bool {
        guard let born = monthDay(birthday), let today = monthDay(day) else { return false }
        if born.month == 2, born.day == 29 {
            if isLeapYear(today.year) { return today.month == 2 && today.day == 29 }
            return today.month == 3 && today.day == 1
        }
        return born.month == today.month && born.day == today.day
    }

    /// Active clients whose birthday is `day`. An empty `included` set shows everyone.
    public static func matching(on day: String, candidates: [Candidate], included: Set<UUID> = []) -> [ClientBirthday] {
        candidates.compactMap { candidate in
            guard candidate.client.isActive(on: day),
                  included.isEmpty || included.contains(candidate.client.id),
                  let birthday = candidate.birthday, occurs(birthday, on: day) else { return nil }
            return ClientBirthday(clientID: candidate.client.id, name: candidate.client.name)
        }
        .sorted { lhs, rhs in
            let order = lhs.name.localizedStandardCompare(rhs.name)
            if order == .orderedSame { return lhs.clientID.uuidString < rhs.clientID.uuidString }
            return order == .orderedAscending
        }
    }

    public static func phrase(for people: [ClientBirthday]) -> String {
        let names = people.map(\.name)
        switch names.count {
        case 0: return ""
        case 1: return "\(names[0])’s birthday"
        case 2: return "\(names[0]) and \(names[1])’s birthdays"
        default:
            let leading = names.dropLast().joined(separator: ", ")
            return "\(leading), and \(names[names.count - 1])’s birthdays"
        }
    }

    public static func sessionIDs(_ primary: some Sequence<UUID>, dropIns: [PlannedDropIn]) -> [UUID] {
        primary + dropIns.compactMap { dropIn in
            if case .client(let id) = dropIn.person { return id }
            return nil
        }
    }

    private static func monthDay(_ civilDate: String) -> (year: Int, month: Int, day: Int)? {
        let parts = civilDate.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              (1...12).contains(month), (1...31).contains(day) else { return nil }
        return (year, month, day)
    }

    private static func isLeapYear(_ year: Int) -> Bool {
        year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
    }
}
