import Foundation

package struct WeeklyScheduleRevisionProjection<Field: Hashable> {
    package struct Alternative {
        package let revisions: Set<UUID>
        package let windows: [Range<Int>]
    }

    private struct Revision {
        let parents: Set<UUID>
        let values: [Field: [Range<Int>]]
        let writers: [Field: Set<UUID>]
    }

    private let fields: Set<Field>
    private var revisions: [UUID: Revision] = [:]
    package private(set) var heads: Set<UUID> = []

    package init(fields: Set<Field>) {
        self.fields = fields
    }

    package mutating func append(_ id: UUID, parents: Set<UUID>, values: [Field: [Range<Int>]],
                                 writing explicit: Set<Field>? = nil) {
        var writers: [Field: Set<UUID>] = [:]
        for field in fields {
            let preceding = self.writers(for: field, at: parents)
            let writes = explicit?.contains(field) ?? (preceding.isEmpty ||
                preceding.contains { revisions[$0]?.values[field] != values[field] })
            writers[field] = writes ? [id] : preceding
        }
        revisions[id] = Revision(parents: parents, values: values, writers: writers)
        heads.subtract(parents)
        heads.insert(id)
    }

    package func alternatives(for field: Field) -> [Alternative] {
        alternatives(for: field, at: heads)
    }

    package func windows(for field: Field) -> [Range<Int>]? {
        windows(for: field, at: heads)
    }

    package func windows(for field: Field, at revisions: Set<UUID>) -> [Range<Int>]? {
        var candidates = revisions
        while !candidates.isEmpty {
            let options = alternatives(for: field, at: candidates)
            if options.count <= 1 { return options.first?.windows }
            let histories = options.flatMap(\.revisions).map(ancestors)
            guard let first = histories.first else { return nil }
            candidates = maximal(histories.dropFirst().reduce(first) { $0.intersection($1) })
        }
        return nil
    }

    package func alternatives(for field: Field, at heads: Set<UUID>) -> [Alternative] {
        let grouped = Dictionary(grouping: writers(for: field, at: heads)) { revisions[$0]?.values[field] ?? [] }
        return grouped.map { Alternative(revisions: Set($0.value), windows: $0.key) }
            .sorted { earliest($0.revisions) < earliest($1.revisions) }
    }

    private func earliest(_ ids: Set<UUID>) -> String {
        ids.map(\.uuidString).min() ?? ""
    }

    private func writers(for field: Field, at heads: Set<UUID>) -> Set<UUID> {
        maximal(Set(heads.flatMap { revisions[$0]?.writers[field] ?? [] }))
    }

    private func maximal(_ ids: Set<UUID>) -> Set<UUID> {
        guard ids.count > 1 else { return ids }
        return ids.subtracting(ids.flatMap(ancestors))
    }

    private func ancestors(_ id: UUID) -> Set<UUID> {
        var result: Set<UUID> = []
        var remaining = Array(revisions[id]?.parents ?? [])
        while let parent = remaining.popLast() {
            if result.insert(parent).inserted { remaining.append(contentsOf: revisions[parent]?.parents ?? []) }
        }
        return result
    }
}
