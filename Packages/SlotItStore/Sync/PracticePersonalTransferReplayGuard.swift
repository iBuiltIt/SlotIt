import Foundation
import GRDB
import SlotItDomain

public enum PersonalTransferReplayAssessment: Equatable, Sendable {
    case ready
    case alreadyApplied
    case waitingForDependencies
    case unsupportedFunding
    case wouldDisplaceRecordedUse
    case unavailableCredit
}

extension PracticeStore {
    /// Checks a proposed transfer from directly purchased personal credit.
    /// This preview leaves the ledger and the outbox untouched.
    public func assessPersonalTransferReplay(_ entry: LedgerEntry) throws -> PersonalTransferReplayAssessment {
        try db.read { db in try assessPersonalTransferReplay(entry, in: db) }
    }

    /// A receiver must verify the ordinary envelope and standalone purchase
    /// evidence separately, then check and append in the same transaction.
    func assessPersonalTransferReplay(_ entry: LedgerEntry, in db: Database) throws -> PersonalTransferReplayAssessment {
        guard case .packageCreditMove(let move) = entry.fact else { throw AttendanceError.invalidEntry }
        guard move.sourceGroupID == nil else { return .unsupportedFunding }
        do {
            try validateLedgerEntry(entry, in: db)
        } catch ScheduleError.clientUnavailable {
            return .waitingForDependencies
        }
        let before = try ledgerSnapshot(db, entries: LedgerRecords.entries(in: db))
        let stored = before.byID[entry.id]
        guard stored == nil || stored == entry else { throw AttendanceError.invalidEntry }
        try validateDependencies(entry, with: before.byID)
        for id in move.allocations.keys {
            guard let source = before.byID[id] else { return .waitingForDependencies }
            guard PracticeLedgerSyncWire.isPersonalPurchase(source) else { return .unsupportedFunding }
        }
        if stored != nil {
            return before.credits.applied.contains(entry.id) ? .alreadyApplied : .unavailableCredit
        }
        let entries = (before.entries + [entry]).sorted {
            ($0.recordedAt.timeIntervalSince1970, $0.id.uuidString) < ($1.recordedAt.timeIntervalSince1970, $1.id.uuidString)
        }
        let after = try ledgerSnapshot(db, entries: entries)
        guard after.preservesPackageUses(from: before) else { return .wouldDisplaceRecordedUse }
        guard after.credits.applied.contains(entry.id) else { return .unavailableCredit }
        return .ready
    }
}
