import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    /// Closed replay for a paid first Attended result and a first uncharged
    /// No-show on one unchanged booking. Incomplete pairs stay staged.
    @discardableResult
    func applyReceivedSoloMixedAttendanceConflictOperations(_ operations: [PracticeSyncStoredOperation],
                                                             for binding: PracticeSyncBinding) throws -> Int {
        try db.write { db in
            try requireSoloAttendanceTrialBinding(binding, in: db)
            var paid: [PracticeSyncStoredOperation] = []
            var noShows: [PracticeSyncStoredOperation] = []
            for receipt in operations {
                try PracticeBookingSync.requireAddress(receipt, for: binding)
                switch receipt.operation.recordType {
                case PracticeSoloPrepaidAttendanceSyncWire.recordType:
                    paid.append(receipt)
                case PracticeSoloAttendanceSyncWire.recordType:
                    guard try PracticeSoloAttendanceSyncWire.decode(receipt).decision.kind == .noShow
                    else { throw PracticeSyncImportError.unsupportedPayload }
                    noShows.append(receipt)
                default:
                    throw PracticeSyncImportError.unsupportedStream(receipt.operation.recordType)
                }
            }
            try PracticeSoloPrepaidAttendanceSyncInbox.remember(paid, for: binding, in: db)
            try PracticeSoloAttendanceConflictSync.remember(noShows, for: binding, in: db)
            return try PracticeSoloMixedAttendanceConflictSync.applyReady(for: binding, in: self, db: db)
        }
    }
}

enum PracticeSoloMixedAttendanceConflictSync {
    struct Pair {
        let paid: PracticeSoloPrepaidAttendanceSyncInbox.Candidate
        let noShow: PracticeSoloAttendanceConflictSync.Witness

        var heads: Set<UUID> { [paid.id, noShow.id] }

        func matches(_ reviewed: Pair) -> Bool {
            paid.receipt == reviewed.paid.receipt && noShow.receipt == reviewed.noShow.receipt
        }

        init?(paid: PracticeSoloPrepaidAttendanceSyncInbox.Candidate, noShow: PracticeSoloAttendanceConflictSync.Witness) {
            let first = paid.record, second = noShow.record
            guard first.id != second.id, second.decision.kind == .noShow,
                  first.clientID == second.clientID, first.appointmentID == second.appointmentID,
                  first.decision.scheduled == second.decision.scheduled,
                  first.proof.bookingCreateID == second.proof.bookingCreateID,
                  first.proof.bookingCreateDigest == second.proof.bookingCreateDigest
            else { return nil }
            self.paid = paid
            self.noShow = noShow
        }
    }

    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Int {
        let paidReceipts = try PracticeSoloPrepaidAttendanceSyncInbox.records(for: binding, in: db)
        guard !paidReceipts.isEmpty else { return 0 }
        let noShows = try PracticeSoloAttendanceConflictSync.witnesses(for: binding, in: db)
        let observed = try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)
        let staged = try PracticeLedgerSyncReplay.unprojectedRecords(for: binding, includingQuarantined: true, in: db).map(\.entry)
        let bookings = Dictionary(uniqueKeysWithValues: try store.bookingStates(in: db).map { ($0.id, $0) })
        var inserted = 0
        for paid in paidReceipts {
            let visit = paid.visit
            guard !paid.quarantined, let rivals = noShows[visit], rivals.count == 1, let noShow = rivals.first,
                  let pair = Pair(paid: paid, noShow: noShow), !paid.installed || !noShow.installed,
                  observed[visit] == [noShow.id],
                  paidReceipts.filter({ $0.visit == visit || $0.purchase == paid.purchase }).count == 1,
                  try hasExactEvidence(pair, booking: bookings[visit], binding: binding, in: store, db: db)
            else { continue }

            let entries = try LedgerRecords.entries(in: db)
            let installed = Set([paid.installed ? paid.id : nil, noShow.installed ? noShow.id : nil].compactMap { $0 })
            let uses = PracticeSoloPrepaidAttendanceSyncInbox.relatedLedgerIDs(in: entries + staged, purchase: paid.purchase,
                                                                                visits: [visit], store: store)
            guard uses == installed else { continue }
            var missing: [PracticeLedgerSyncWire.Record] = []
            if !paid.installed { missing.append(paid.record.ledger) }
            if !noShow.installed { missing.append(noShow.record.ledger) }
            let after = try store.ledgerSnapshot(db, entries: entries + missing.map(\.entry))
            guard let outcome = after.outcomes[visit], outcome.headIDs == pair.heads, outcome.decision == nil,
                  outcome.needsResolution, !outcome.hasPendingOperations,
                  after.soloPackageClaims[paid.purchase, default: 0] == 0
            else { continue }
            for record in missing {
                try store.validateLedgerEntry(record.entry, in: db)
                try store.validateDependencies(record.entry, with: after.byID)
                try PracticeLedgerSyncWire.insert(record, in: db)
            }
            try PracticeSoloPrepaidAttendanceWireEvidence.record(paid.receipt, for: binding, in: db)
            inserted += missing.count
        }
        return inserted
    }

    /// The exact open pair can also prove delivery of its original receipts
    /// while either of those originals is still waiting for acknowledgment.
    static func exactOpenPair(for visit: UUID, binding: PracticeSyncBinding, snapshot: LedgerSnapshot,
                              allowingHeldChoice: Bool = false, in store: PracticeStore, db: Database) throws -> Pair? {
        guard let pair = try installedPair(for: visit, binding: binding, in: store, db: db),
              let outcome = snapshot.outcomes[visit], outcome.headIDs == pair.heads, outcome.decision == nil,
              outcome.needsResolution, !snapshot.hasPendingOutcome(visit, ignoringSoloPrepaidHold: allowingHeldChoice),
              snapshot.heldAttendanceReviewPurchasesByVisit[visit] == pair.paid.purchase,
              try hasOnlyLedgerIDs(pair.heads, for: pair, binding: binding, snapshot: snapshot, in: store, db: db)
        else { return nil }
        return pair
    }

    static func installedPair(for visit: UUID, binding: PracticeSyncBinding, in store: PracticeStore,
                              db: Database) throws -> Pair? {
        let paid = try PracticeSoloPrepaidAttendanceSyncInbox.records(for: binding, in: db)
        let visitReceipts = paid.filter { $0.visit == visit }
        let noShows = try PracticeSoloAttendanceConflictSync.witnesses(for: binding, in: db)[visit, default: []]
        guard visitReceipts.count == 1, let first = visitReceipts.first, first.installed,
              paid.filter({ $0.visit == visit || $0.purchase == first.purchase }).count == 1,
              noShows.count == 1, let noShow = noShows.first, noShow.installed,
              let pair = Pair(paid: first, noShow: noShow),
              try PracticeSoloAttendanceSyncDelivery.receivedAttendanceIDs(for: binding, in: db)[visit] == [noShow.id],
              let booking = try store.bookingStates(in: db).first(where: { $0.id == visit }),
              try PracticeSoloPrepaidAttendanceWireEvidence.matches(first.receipt, in: db),
              try hasExactEvidence(pair, booking: booking, binding: binding, in: store, db: db)
        else { return nil }
        return pair
    }

    static func hasOnlyLedgerIDs(_ expected: Set<UUID>, for pair: Pair, binding: PracticeSyncBinding,
                                 snapshot: LedgerSnapshot, in store: PracticeStore, db: Database) throws -> Bool {
        let staged = try PracticeLedgerSyncReplay.unprojectedRecords(for: binding, includingQuarantined: true, in: db).map(\.entry)
        return PracticeSoloPrepaidAttendanceSyncInbox.relatedLedgerIDs(in: snapshot.entries + staged,
            purchase: pair.paid.purchase, visits: [pair.paid.visit], store: store) == expected
    }

    private static func hasExactEvidence(_ pair: Pair, booking: BookingState?, binding: PracticeSyncBinding,
                                         in store: PracticeStore, db: Database) throws -> Bool {
        guard let purchase = try PracticeLedgerSyncWire.stored(pair.paid.purchase, in: db),
              PracticeDirectPrepaidBaselineMembership.purchase(in: purchase.entry)?.sessions == 1,
              try PracticeDirectPrepaidBaselineMembership.confirms(purchase, for: binding, in: db)
        else { return false }
        return try !pair.paid.quarantined && PracticeBookingSync.variants(for: pair.paid.id, in: db) == [pair.paid.receipt] &&
            PracticeSoloAttendanceConflictSync.hasExactEvidence([pair.noShow], for: binding, state: booking, in: db) &&
            PracticeSoloPrepaidAttendanceSyncWire.hasExactDependencies(pair.paid.receipt, for: binding, in: store, db: db)
    }

    private static func usesSingleSessionPurchase(_ id: UUID, in db: Database) throws -> Bool {
        guard let row = try PracticeLedgerSyncWire.stored(id, in: db) else { return false }
        return PracticeDirectPrepaidBaselineMembership.purchase(in: row.entry)?.sessions == 1
    }

    /// A later quarantined variant must not replenish credit held by the
    /// original installed pair. Only use exact installed raw evidence here.
    static func heldPurchasesByVisit(snapshot: LedgerSnapshot, in db: Database) throws -> [UUID: UUID] {
        guard snapshot.outcomes.values.contains(where: \.needsResolution),
              let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db)
        else { return [:] }
        let paid = try PracticeSoloPrepaidAttendanceSyncInbox.records(for: binding, in: db)
        guard !paid.isEmpty else { return [:] }
        let noShows = try PracticeSoloAttendanceConflictSync.witnesses(for: binding, in: db)
        var held: [UUID: UUID] = [:]
        for first in paid where first.installed {
            let visit = first.visit
            guard try usesSingleSessionPurchase(first.purchase, in: db),
                  let outcome = snapshot.outcomes[visit], outcome.needsResolution, outcome.decision == nil,
                  outcome.headIDs.contains(first.id), try PracticeSoloPrepaidAttendanceWireEvidence.matches(first.receipt, in: db)
            else { continue }
            for other in noShows[visit, default: []] where other.installed && outcome.headIDs.contains(other.id) {
                guard Pair(paid: first, noShow: other) != nil,
                      try PracticeLedgerSyncWire.stored(other.id, in: db)?.payload == other.record.ledger.payload
                else { continue }
                held[visit] = first.purchase
            }
        }
        return held
    }
}
