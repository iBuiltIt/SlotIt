import Foundation
import GRDB
import SlotItDomain

public struct RecurringAttendeeStopInventoryEntry: Equatable, Identifiable, Sendable {
    public let review: RecurringAttendeeStopReview

    /// Installed context is withheld while the record identity is disputed.
    public let plan: ScheduledDropIn?

    public var id: UUID { review.planID }
}

extension PracticeStore {
    /// Includes held stop evidence even when its plan has ended, is hidden, or has not arrived.
    public func unresolvedRecurringAttendeeStops(binding: PracticeSyncBinding) throws -> [RecurringAttendeeStopInventoryEntry] {
        try db.read { db in
            try PracticeBookingSync.requireBinding(binding, in: db)
            let received = try PracticeRecurringAttendeeReplay.receivedStops(for: binding, zone: timeZone, in: db)
            // A restored baseline can carry competing installed heads without ordinary receipts.
            let installedIDs = try UUID.fetchAll(db, sql: """
                SELECT schedule_id FROM scheduled_drop_in_stop
                UNION
                SELECT schedule_id FROM scheduled_drop_in_stop_choice
                """)
            let planIDs = Set(installedIDs).union(received.keys).sorted { $0.uuidString < $1.uuidString }
            let unresolved = try planIDs.compactMap { planID -> RecurringAttendeeStopReview? in
                let review = try PracticeRecurringAttendeeReplay.review(planID: planID, stops: received[planID, default: []], in: db)
                switch review.status {
                case .noStop, .installed:
                    return nil
                case .waitingForDependencies, .competingDates, .stopHistoryNeedsReview, .identityConflict:
                    return review
                }
            }
            guard !unresolved.isEmpty else { return [] }

            let plans = try ScheduledDropIns.schedules(in: db, seriesID: nil, includingHidden: true)
            let installedPlans = Dictionary(uniqueKeysWithValues: plans.map { ($0.id, $0) })
            return unresolved.map { review in
                RecurringAttendeeStopInventoryEntry(review: review,
                                                     plan: review.status == .identityConflict ? nil : installedPlans[review.planID])
            }
        }
    }
}
