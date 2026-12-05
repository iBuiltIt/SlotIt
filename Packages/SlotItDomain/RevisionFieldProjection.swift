import Foundation

/// A revision records the fields it writes through its snapshot and
/// parents. A field choice writes a new value for just that field. The original
/// writers of every other field remain visible through the new revision.
package struct RevisionFieldProjection<Field: Hashable, Value: Equatable> {
    package struct Frontier {
        fileprivate var writers: [Field: Set<UUID>] = [:]

        package subscript(field: Field) -> Set<UUID> {
            writers[field, default: []]
        }
    }

    private let fields: [Field]
    private var parents: [UUID: Set<UUID>] = [:]
    private var values: [UUID: [Field: Value]] = [:]
    private var frontiers: [UUID: Frontier] = [:]

    package init(fields: [Field]) { self.fields = fields }

    package mutating func append(_ id: UUID, parents incoming: Set<UUID>, values snapshot: [Field: Value],
                                 writing explicit: Set<Field>? = nil) {
        var next = frontier(for: incoming)
        for field in fields {
            let candidates = next[field]
            let wrote = explicit.map { $0.contains(field) } ??
                (candidates.isEmpty || candidates.contains { values[$0]?[field] != snapshot[field] })
            if wrote { next.writers[field] = [id] }
        }
        parents[id] = incoming
        values[id] = snapshot
        frontiers[id] = next
    }

    package func frontier(for heads: Set<UUID>) -> Frontier {
        if heads.count == 1, let head = heads.first { return frontiers[head] ?? Frontier() }
        var result = Frontier()
        for field in fields {
            result.writers[field] = maximal(Set(heads.flatMap { frontiers[$0]?[field] ?? [] }))
        }
        return result
    }

    package func alternatives(for field: Field, in frontier: Frontier) -> [[UUID]] {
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

    package func source(for field: Field, in frontier: Frontier, root: UUID) -> UUID {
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

    package func maximalWriters(_ ids: Set<UUID>) -> Set<UUID> {
        maximal(ids)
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
