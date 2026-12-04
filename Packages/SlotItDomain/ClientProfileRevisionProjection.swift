import Foundation

package enum ClientProfileRevisionField: String, CaseIterable, Codable, Hashable, Sendable {
    case name, phone, other
}

/// A profile revision records the fields it writes through its snapshot and
/// parents. A field choice writes a new value for just that field. The original
/// writers of every other field remain visible through the new revision.
package struct ClientProfileRevisionProjection<Value: Equatable> {
    package struct Values: Equatable {
        package let name: Value
        package let phone: Value
        package let other: Value

        package init(name: Value, phone: Value, other: Value) {
            self.name = name
            self.phone = phone
            self.other = other
        }

        package subscript(field: ClientProfileRevisionField) -> Value {
            switch field {
            case .name: name
            case .phone: phone
            case .other: other
            }
        }
    }

    package struct Frontier {
        fileprivate var writers: [ClientProfileRevisionField: Set<UUID>] = [:]

        package subscript(field: ClientProfileRevisionField) -> Set<UUID> {
            writers[field, default: []]
        }
    }

    private var parents: [UUID: Set<UUID>] = [:]
    private var values: [UUID: Values] = [:]
    private var frontiers: [UUID: Frontier] = [:]

    package init() {}

    package mutating func append(_ id: UUID, parents incoming: Set<UUID>, values snapshot: Values,
                                 writing explicit: Set<ClientProfileRevisionField>? = nil,
                                 retainingUnknownFields: Bool = false) {
        var next = frontier(for: incoming)
        for field in ClientProfileRevisionField.allCases {
            let candidates = next[field]
            let wrote = explicit.map { $0.contains(field) } ??
                (candidates.isEmpty || (field == .other && retainingUnknownFields) ||
                 candidates.contains { values[$0]?[field] != snapshot[field] })
            if wrote { next.writers[field] = [id] }
        }
        parents[id] = incoming
        values[id] = snapshot
        frontiers[id] = next
    }

    package func frontier(for heads: Set<UUID>) -> Frontier {
        if heads.count == 1, let head = heads.first { return frontiers[head] ?? Frontier() }
        var result = Frontier()
        for field in ClientProfileRevisionField.allCases {
            result.writers[field] = maximal(Set(heads.flatMap { frontiers[$0]?[field] ?? [] }))
        }
        return result
    }

    package func alternatives(for field: ClientProfileRevisionField, in frontier: Frontier) -> [[UUID]] {
        var groups: [[UUID]] = []
        for id in frontier[field].sorted(by: Self.ordered) {
            if let index = groups.firstIndex(where: { values[$0[0]]?[field] == values[id]?[field] }) {
                groups[index].append(id)
            } else {
                groups.append([id])
            }
        }
        return groups
    }

    package func source(for field: ClientProfileRevisionField, in frontier: Frontier, root: UUID) -> UUID {
        var shared = frontier
        while !shared[field].isEmpty {
            let options = alternatives(for: field, in: shared)
            if options.count == 1, let source = options.first?.first { return source }
            let histories = shared[field].map { ancestors(of: $0) }
            guard let first = histories.first else { break }
            let common = histories.dropFirst().reduce(first) { $0.intersection($1) }
            shared = self.frontier(for: maximal(common))
        }
        return root
    }

    private func maximal(_ ids: Set<UUID>) -> Set<UUID> {
        guard ids.count > 1 else { return ids }
        return ids.subtracting(ids.flatMap(ancestors))
    }

    private func ancestors(of id: UUID) -> Set<UUID> {
        var seen: Set<UUID> = []
        var pending = Array(parents[id, default: []])
        while let parent = pending.popLast() {
            if seen.insert(parent).inserted { pending.append(contentsOf: parents[parent, default: []]) }
        }
        return seen
    }

    private static func ordered(_ lhs: UUID, _ rhs: UUID) -> Bool { lhs.uuidString < rhs.uuidString }
}
