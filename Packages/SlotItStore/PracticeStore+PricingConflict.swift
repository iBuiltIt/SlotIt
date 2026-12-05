import Foundation
import SlotItDomain

public struct SessionPricingConflictReview: Equatable, Sendable {
    public struct Version: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let recordedAt: Date
        public let settings: SessionPricing
    }

    public struct FieldReview: Equatable, Identifiable, Sendable {
        public let field: SessionPricingField
        public let alternatives: [Version]
        public let includesDefaultPlan: Bool
        public let dependentRates: [SessionPricingField]
        public let groupedRateDimensions: [SessionPricingField]
        public let currencyPlanMemberships: [UUID]
        public let replacementDiscountThreshold: Int?
        public let affectedDiscountThresholds: Set<Int?>
        public var id: SessionPricingField { field }
    }

    public let versions: [Version]
    public let fields: [FieldReview]
    public var observedHeads: Set<UUID> { Set(versions.map(\.id)) }

    public var hasDifferentSettings: Bool {
        guard let first = versions.first else { return false }
        return versions.dropFirst().contains { $0.settings != first.settings }
    }
}

extension PracticeStore {
    public func reviewSessionPricingConflict() throws -> SessionPricingConflictReview? {
        try db.read { db in
            let ledger = try ledgerSnapshot(db)
            let heads = ledger.billingHeads(for: .sessionPricing)
            let ids = Set(heads.map(\.id))
            guard !ids.isEmpty, let projection = try PracticeSessionPricingSync.projection(for: ids, in: ledger.byID),
                  projection.settings(for: ids) == nil else { return nil }
            func version(_ entry: LedgerEntry) throws -> SessionPricingConflictReview.Version {
                guard let revision = PracticeSessionPricingSync.pricingRevision(entry)
                else { throw AttendanceError.invalidEntry }
                return .init(id: entry.id, recordedAt: entry.recordedAt, settings: revision.settings)
            }
            let versions = try heads.map(version).sorted { left, right in
                if left.recordedAt != right.recordedAt { return left.recordedAt < right.recordedAt }
                return left.id.uuidString < right.id.uuidString
            }
            let options = projection.fieldOptions(for: ids) ?? [:]
            let fields = try options.keys.sorted { $0.sortKey < $1.sortKey }.map { field in
                let choices = try options[field, default: []].compactMap { ledger.byID[$0] }.map(version)
                return SessionPricingConflictReview.FieldReview(field: field, alternatives: choices,
                    includesDefaultPlan: projection.includesDefaultPlan(in: field, at: ids),
                    dependentRates: projection.dependentRates(for: field, at: ids),
                    groupedRateDimensions: projection.groupedRateDimensions(for: field, at: ids),
                    currencyPlanMemberships: field == .currencyTerms ? projection.currencyPlanMemberships(at: ids) : [],
                    replacementDiscountThreshold: projection.replacementDiscountThreshold(for: field, at: ids),
                    affectedDiscountThresholds: projection.affectedDiscountThresholds(for: field, at: ids))
            }
            return SessionPricingConflictReview(versions: versions, fields: fields)
        }
    }
}
