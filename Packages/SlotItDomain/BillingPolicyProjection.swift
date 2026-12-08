import Foundation

public enum BillingPolicyField: String, CaseIterable, Codable, Sendable {
    case visitRate, guestPrice, guestUsage, allowsLateCancellationCharge, allowsNoShowCharge, guestAttending
    case tracksPayments
}

public enum BillingPolicyValue: Equatable, Codable, Sendable {
    case amount(Int?)
    case usage(GuestUsage?)
    case permitsCharge(Bool)
    case guestAttending(Bool)
    case tracksPayments(Bool)
}

public struct BillingPolicySelection: Equatable, Codable, Sendable {
    public let field: BillingPolicyField
    public let selectedRevisionID: UUID
    public let comparedRevisionIDs: Set<UUID>

    package init(field: BillingPolicyField, selectedRevisionID: UUID, comparedRevisionIDs: Set<UUID>) {
        self.field = field
        self.selectedRevisionID = selectedRevisionID
        self.comparedRevisionIDs = comparedRevisionIDs
    }
}

public struct BillingPolicyFieldReview: Equatable, Sendable {
    public struct Alternative: Equatable, Sendable {
        public let revisionIDs: Set<UUID>
        public let value: BillingPolicyValue
    }

    public let field: BillingPolicyField
    public let alternatives: [Alternative]
    public let headIDs: Set<UUID>
}

package struct BillingPolicyProjection {
    package enum Scope {
        case practice, client
        case visit(UUID)

        var fields: [BillingPolicyField] {
            switch self {
            case .practice: [.visitRate, .guestPrice, .guestUsage, .allowsLateCancellationCharge, .allowsNoShowCharge, .tracksPayments]
            case .client: [.visitRate, .guestPrice, .guestUsage]
            case .visit: [.guestAttending, .guestPrice, .guestUsage]
            }
        }

        var initialChange: BillingChange {
            switch self {
            case .practice: .practice(.init())
            case .client: .client(.init())
            case .visit(let id): .visit(appointmentID: id, .init(attending: false))
            }
        }

        func values(_ change: BillingChange) -> [BillingPolicyField: BillingPolicyValue]? {
            switch (self, change) {
            case (.practice, .practice(let settings)):
                [.visitRate: .amount(settings.visitRate), .guestPrice: .amount(settings.guest.price),
                 .guestUsage: .usage(settings.guest.usage), .allowsLateCancellationCharge: .permitsCharge(settings.allowsLateCancellationCharge),
                 .allowsNoShowCharge: .permitsCharge(settings.allowsNoShowCharge),
                 .tracksPayments: .tracksPayments(settings.tracksPayments)]
            case (.client, .client(let settings)):
                [.visitRate: .amount(settings.visitRate), .guestPrice: .amount(settings.guest.price), .guestUsage: .usage(settings.guest.usage)]
            case (.visit(let id), .visit(let appointment, let settings)) where id == appointment:
                [.guestAttending: .guestAttending(settings.attending), .guestPrice: .amount(settings.terms.price),
                 .guestUsage: .usage(settings.terms.usage)]
            default: nil
            }
        }

        func change(_ values: [BillingPolicyField: BillingPolicyValue]) -> BillingChange {
            let rate = values[.visitRate]?.amount
            let guest = GuestTerms(price: values[.guestPrice]?.amount, usage: values[.guestUsage]?.usage)
            switch self {
            case .practice:
                return .practice(.init(visitRate: rate ?? 0, guest: guest,
                    allowsLateCancellationCharge: values[.allowsLateCancellationCharge] == .permitsCharge(true),
                    allowsNoShowCharge: values[.allowsNoShowCharge] == .permitsCharge(true),
                    tracksPayments: values[.tracksPayments] != .tracksPayments(false)))
            case .client:
                return .client(.init(visitRate: rate, guest: guest))
            case .visit(let id):
                return .visit(appointmentID: id, .init(attending: values[.guestAttending] == .guestAttending(true), terms: guest))
            }
        }
    }

    private typealias Values = [BillingPolicyField: BillingPolicyValue]
    private let scope: Scope
    private let graph: LedgerAncestry
    private let projection: RevisionFieldProjection<BillingPolicyField, BillingPolicyValue>
    private let values: [UUID: Values]
    private let defaultRevisionID: UUID

    package init(_ entries: [LedgerEntry], scope: Scope) {
        self.scope = scope
        let revisions = Dictionary(uniqueKeysWithValues: entries.compactMap { entry -> (UUID, BillingRevision)? in
            guard case .billing(let revision) = entry.fact, scope.values(revision.change) != nil else { return nil }
            return (entry.id, revision)
        })
        let graph = LedgerAncestry(revisions.mapValues(\.predecessors))
        // The unsaved defaults are a common ancestor for independent first edits.
        var defaultRevisionID = UUID()
        while revisions[defaultRevisionID] != nil { defaultRevisionID = UUID() }
        let defaults = scope.values(scope.initialChange) ?? [:]
        var projection = RevisionFieldProjection<BillingPolicyField, BillingPolicyValue>(fields: scope.fields)
        projection.append(defaultRevisionID, parents: [], values: defaults)
        var values: [UUID: Values] = [defaultRevisionID: defaults]
        var remaining = graph.ready
        var applied: Set<UUID> = []
        while !remaining.isEmpty {
            let next = remaining.filter { id in revisions[id]?.predecessors.isSubset(of: applied) == true }
            for id in next {
                guard let revision = revisions[id], let change = scope.values(revision.change) else { continue }
                let parents = revision.predecessors.isEmpty ? [defaultRevisionID] : revision.predecessors
                projection.append(id, parents: parents, values: change,
                                  writing: revision.policySelection.map { [$0.field] })
                values[id] = change
            }
            remaining.subtract(next)
            applied.formUnion(next)
        }
        self.graph = graph
        self.projection = projection
        self.values = values
        self.defaultRevisionID = defaultRevisionID
    }

    package var heads: Set<UUID> { graph.heads(in: graph.ready) }

    package func contains(_ revisions: Set<UUID>) -> Bool {
        revisions.isSubset(of: graph.ready)
    }

    package var reviews: [BillingPolicyFieldReview] {
        scope.fields.compactMap { review(for: $0, at: heads) }
    }

    private func review(for field: BillingPolicyField, at heads: Set<UUID>) -> BillingPolicyFieldReview? {
        let options = projection.alternatives(for: field, in: projection.frontier(for: heads)).compactMap { ids in
            ids.first.flatMap { values[$0]?[field] }.map { BillingPolicyFieldReview.Alternative(revisionIDs: Set(ids), value: $0) }
        }
        guard options.count > 1 else { return nil }
        return .init(field: field, alternatives: options, headIDs: heads)
    }

    package var settled: BillingChange? {
        reviews.isEmpty ? scope.change(projectedValues(at: heads)) : nil
    }

    package var tracksPayments: Bool {
        // If devices disagree, avoid new charges while the owner reviews the setting.
        review(for: .tracksPayments, at: heads) == nil &&
            projectedValues(at: heads)[.tracksPayments] != .tracksPayments(false)
    }

    package func chargingWitness(for kind: AttendanceKind?) -> UUID? {
        let field: BillingPolicyField
        switch kind {
        case .noShow: field = .allowsNoShowCharge
        case .lateCancellation: field = .allowsLateCancellationCharge
        default: return heads.min { $0.uuidString < $1.uuidString }
        }
        let writer = projection.alternatives(for: field, in: projection.frontier(for: heads)).first?.first
        return writer == defaultRevisionID ? nil : writer
    }

    package func change(selecting selection: BillingPolicySelection, at heads: Set<UUID>) -> BillingChange? {
        guard let review = review(for: selection.field, at: heads),
              Set(review.alternatives.flatMap(\.revisionIDs)) == selection.comparedRevisionIDs,
              let option = review.alternatives.first(where: { $0.revisionIDs.contains(selection.selectedRevisionID) })
        else { return nil }
        var result = projectedValues(at: heads)
        result[selection.field] = option.value
        return scope.change(result)
    }

    private func projectedValues(at heads: Set<UUID>) -> Values {
        var result = scope.values(scope.initialChange) ?? [:]
        let current = projection.frontier(for: heads)
        for field in scope.fields {
            let options = projection.alternatives(for: field, in: current)
            if options.count == 1, let writer = options.first?.first {
                result[field] = values[writer]?[field]
            } else if let root = current[field].min(by: { $0.uuidString < $1.uuidString }) {
                // Disputed values have no effect on a different field's choice.
                // Retain a stable value in its snapshot until that field is chosen.
                let witness = projection.source(for: field, in: current, root: root)
                result[field] = values[witness]?[field]
            }
        }
        return result
    }
}

private extension BillingPolicyValue {
    var amount: Int? {
        if case .amount(let value) = self { return value }
        return nil
    }

    var usage: GuestUsage? {
        if case .usage(let value) = self { return value }
        return nil
    }
}
