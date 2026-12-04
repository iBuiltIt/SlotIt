import Foundation
import SlotItDomain

public struct SessionPricingConflictReview: Equatable, Sendable {
    public struct Version: Equatable, Identifiable, Sendable {
        public let id: UUID
        public let recordedAt: Date
        public let settings: SessionPricing
    }

    public let versions: [Version]

    public var hasDifferentSettings: Bool {
        guard let first = versions.first else { return false }
        return versions.dropFirst().contains { $0.settings != first.settings }
    }
}

extension PracticeStore {
    public func reviewSessionPricingConflict() throws -> SessionPricingConflictReview? {
        try db.read { db in
            let heads = try ledgerSnapshot(db).billingHeads(for: .sessionPricing)
            guard heads.count > 1 else { return nil }
            let versions = try heads.map { entry in
                guard case .billing(let billing) = entry.fact, case .sessionPricing(let settings) = billing.change
                else { throw AttendanceError.invalidEntry }
                return SessionPricingConflictReview.Version(id: entry.id, recordedAt: entry.recordedAt, settings: settings)
            }.sorted { left, right in
                if left.recordedAt != right.recordedAt { return left.recordedAt < right.recordedAt }
                return left.id.uuidString < right.id.uuidString
            }
            return SessionPricingConflictReview(versions: versions)
        }
    }
}
