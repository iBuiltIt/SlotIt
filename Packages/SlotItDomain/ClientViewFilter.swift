import Foundation

/// The client chooser shared by Calendar and Overview.
///
/// Names turn blue in `selected` while the chooser is open. Closing the chooser
/// copies that selection into `applied`. An empty selection shows everyone.
public struct ClientViewFilter: Equatable, Sendable {
    public var selected: Set<UUID> = []
    public var applied: Set<UUID> = []
    public var chooserOpen = false
    public var search = ""

    public var isActive: Bool { !applied.isEmpty }

    public init() {}

    public mutating func toggleChooser() {
        if chooserOpen {
            applied = selected
            search = ""
            chooserOpen = false
        } else {
            chooserOpen = true
        }
    }

    public mutating func toggle(_ id: UUID) {
        if selected.contains(id) {
            selected.remove(id)
        } else {
            selected.insert(id)
        }
    }

    /// Clears the blue names and the applied filter. The chooser stays as it is.
    public mutating func clear() {
        selected.removeAll()
        applied.removeAll()
    }

    public func includes(_ participantIDs: some Sequence<UUID>) -> Bool {
        Self.includes(participantIDs, selected: applied)
    }

    public static func includes(_ participantIDs: some Sequence<UUID>, selected clientIDs: Set<UUID>) -> Bool {
        clientIDs.isEmpty || participantIDs.contains { clientIDs.contains($0) }
    }

    /// Keep planned clients even when the saved attendance differs from the plan.
    public static func visitClients(_ primary: some Sequence<UUID>, dropIns: [PlannedDropIn],
                                    attended: Set<UUID>) -> Set<UUID> {
        var clients = Set(primary)
        for dropIn in dropIns {
            if case .client(let id) = dropIn.person { clients.insert(id) }
        }
        clients.formUnion(attended)
        return clients
    }

    /// Active clients narrowed by name or nickname, in the same order as Clients.
    public func listed(_ clients: [Client]) -> [Client] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return clients.filter { query.isEmpty || $0.matchesName(query) }.sorted { first, second in
            let order = first.name.localizedStandardCompare(second.name)
            if order == .orderedSame { return first.id.uuidString < second.id.uuidString }
            return order == .orderedAscending
        }
    }
}
