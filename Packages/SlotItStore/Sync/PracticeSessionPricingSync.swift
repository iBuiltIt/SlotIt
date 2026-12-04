import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    public func pendingSessionPricingSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeSessionPricingSync.pending(for: binding, in: $0) }
    }

    public func acknowledgeSessionPricingSyncOperations(_ receipts: [PracticeSyncStoredOperation],
                                                        for binding: PracticeSyncBinding) throws {
        try db.write { db in
            try PracticeSessionPricingSync.acknowledge(receipts, for: binding, in: db)
            try PracticeSessionPricingSync.applyReady(for: binding, in: self, db: db)
        }
    }

    @discardableResult
    public func applyReceivedSessionPricingSyncOperations(_ receipts: [PracticeSyncStoredOperation],
                                                          for binding: PracticeSyncBinding) throws -> Int {
        try db.write { db in
            try PracticeSessionPricingSync.remember(receipts, for: binding, in: db)
            return try PracticeSessionPricingSync.applyReady(for: binding, in: self, db: db)
        }
    }

    /// Returns the exact local bytes for review before enrolling a previously saved price.
    public func previewPendingSessionPricingRevision(_ revisionID: UUID,
                                                     for binding: PracticeSyncBinding) throws -> PracticeSyncOperation {
        try db.read { db in
            try PracticeSessionPricingSync.requireDevelopmentBinding(binding, in: db)
            return try PracticeSessionPricingSync.pendingLocalRevision(revisionID, for: binding, in: db).operation
        }
    }

    /// The caller explicitly reviewed this existing pending revision. A fresh
    /// authenticated download proves the ID is still unused in this generation.
    @discardableResult
    public func adoptPendingSessionPricingRevision(_ reviewed: PracticeSyncOperation,
                                                   from download: PracticeSyncDownload) throws -> PracticeSyncStoredOperation {
        let binding = download.binding
        guard let active = download.activeHead, active.head.practiceID == binding.practiceID,
              active.head.phase == .active(binding.generation),
              download.baseline.digest == binding.generation.baselineDigest,
              download.baseline.operations.count == binding.generation.baselineCount
        else { throw PracticeSyncError.invalidBaseline }
        try active.verify(for: binding.account)
        guard !download.baseline.operations.contains(where: { $0.id == reviewed.id }),
              !download.laterOperations.contains(where: { $0.operation.id == reviewed.id })
        else { throw PracticeSyncError.operationIdentityCollision }

        return try db.write { db in
            try PracticeSessionPricingSync.requireDevelopmentBinding(binding, in: db)
            guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil,
                  try ledgerSnapshot(db).billingHeads(for: .sessionPricing).map(\.id) == [reviewed.id]
            else { throw PracticeSyncError.sourceChanged }
            let local = try PracticeSessionPricingSync.pendingLocalRevision(reviewed.id, for: binding, in: db)
            guard local.operation == reviewed else { throw PracticeSyncError.sourceChanged }
            try PracticeSessionPricingSync.enroll(local, for: binding, in: db)
            return local
        }
    }
}

enum PracticeSessionPricingSync {
    static let recordType = "ledger-session-pricing-v1"

    struct Revision {
        let ledger: PracticeLedgerSyncWire.Record
        let predecessors: Set<UUID>

        var id: UUID { ledger.id }
        var payload: Data { ledger.payload }
    }

    static func decode(_ receipt: PracticeSyncStoredOperation) throws -> Revision {
        guard !receipt.isBaseline, receipt.operation.recordType == recordType else {
            throw PracticeSyncImportError.unsupportedStream(receipt.operation.recordType)
        }
        let ledger = try PracticeLedgerSyncWire.record(id: receipt.operation.id, payload: Data(receipt.operation.payloadJSON.utf8))
        guard let revision = revision(ledger) else { throw PracticeSyncImportError.unsupportedPayload }
        return revision
    }

    private static func revision(_ ledger: PracticeLedgerSyncWire.Record) -> Revision? {
        guard ledger.entry.clientID == nil, case .billing(let billing) = ledger.entry.fact,
              case .sessionPricing(let pricing) = billing.change,
              !billing.predecessors.contains(ledger.id), (try? pricing.validate()) != nil
        else { return nil }
        return Revision(ledger: ledger, predecessors: billing.predecessors)
    }

    static func requireDevelopmentBinding(_ binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard binding.account.environment == .development else { throw PracticeSyncError.wrongAccount }
    }

    static func requireEditable(_ binding: PracticeSyncBinding, in db: Database) throws {
        try requireDevelopmentBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil,
              try !hasHeldReceipts(for: binding, in: db),
              try !PracticeSessionPricingChoiceSync.hasHeldReceipts(for: binding, in: db)
        else { throw AttendanceError.billingTermsNeedReview }
    }

    /// Call from the feature-enabled authoring transaction, after its raw append.
    static func enrollNewRevision(_ id: UUID, for binding: PracticeSyncBinding, in db: Database) throws {
        try requireDevelopmentBinding(binding, in: db)
        let entry = try pendingLocalRevision(id, for: binding, in: db)
        try enroll(entry, for: binding, in: db)
    }

    fileprivate static func pendingLocalRevision(_ id: UUID, for binding: PracticeSyncBinding,
                                                 in db: Database) throws -> PracticeSyncStoredOperation {
        guard id != binding.practiceID, try isPending(id, in: db),
              var ledger = try PracticeLedgerSyncWire.stored(id, in: db),
              let revision = revision(ledger), revision.predecessors.count <= 1
        else { throw PracticeSyncError.sourceChanged }
        ledger.recordType = recordType
        return PracticeLedgerSyncWire.envelope(ledger, for: binding)
    }

    fileprivate static func enroll(_ entry: PracticeSyncStoredOperation, for binding: PracticeSyncBinding,
                                   in db: Database) throws {
        let id = entry.operation.id
        let variants = try PracticeBookingSync.variants(for: id, in: db)
        guard try !PracticeBookingSync.isQuarantined(id, in: db),
              variants.isEmpty || variants == [entry] else { throw PracticeSyncError.operationIdentityCollision }
        try PracticeBookingSync.remember(entry, asQuarantined: false, in: db)
    }

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try requireDevelopmentBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return [] }
        return try journal(for: binding, in: db).compactMap { item in
            guard item.installed, !item.quarantined, item.revision.predecessors.count <= 1,
                  try isPending(item.revision.id, in: db),
                  try ancestryIsReady(item.revision.predecessors, for: binding, in: db)
            else { return nil }
            return item.receipt
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                            in db: Database) throws {
        try requireDevelopmentBinding(binding, in: db)
        guard !receipts.isEmpty else { return }
        let sendable = try pending(for: binding, in: db)
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let revision = try decode(receipt)
            let known = try PracticeBookingSync.variants(for: revision.id, in: db)
            if !known.isEmpty, !known.contains(receipt) { throw PracticeSyncError.operationIdentityCollision }
            if sendable.contains(receipt) {
                try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [revision.id])
            }
        }
    }

    static func remember(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                         in db: Database) throws {
        try requireDevelopmentBinding(binding, in: db)
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let item = try decode(receipt)
            let known = try PracticeBookingSync.variants(for: item.id, in: db)
            if known.contains(receipt) { continue }
            if let prior = known.first {
                try PracticeBookingSync.quarantine(prior, and: receipt, for: binding, in: db)
            } else {
                // A normalized baseline or untyped local row cannot attest to an ordinary receipt.
                let collides = try item.id == binding.practiceID || PracticeStore.containsBaselineOperationID(item.id, in: db)
                try PracticeBookingSync.remember(receipt, asQuarantined: collides, in: db)
            }
        }
    }

    @discardableResult
    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Int {
        try requireDevelopmentBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return 0 }
        var waiting = try journal(for: binding, in: db).filter {
            !$0.installed && !$0.quarantined && $0.revision.predecessors.count <= 1
        }
        var applied = 0
        while !waiting.isEmpty {
            var deferred: [Receipt] = []
            for item in waiting {
                guard try ancestryIsReady(item.revision.predecessors, for: binding, in: db) else {
                    deferred.append(item)
                    continue
                }
                let record = item.revision.ledger
                try store.validateLedgerEntry(record.entry, in: db)
                try PracticeLedgerSyncWire.insert(record, in: db)
                applied += 1
            }
            if deferred.count == waiting.count { break }
            waiting = deferred
        }
        return applied
    }

    static func hasHeldReceipts(for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        try journal(for: binding, in: db).contains { !$0.installed || $0.quarantined }
    }

    private static func ancestryIsReady(_ predecessors: Set<UUID>, for binding: PracticeSyncBinding,
                                        in db: Database) throws -> Bool {
        var waiting = Array(predecessors)
        var seen: Set<UUID> = []
        while let id = waiting.popLast() {
            guard seen.insert(id).inserted else { continue }
            guard let ledger = try PracticeLedgerSyncWire.stored(id, in: db), let parent = revision(ledger),
                  try !isPending(id, in: db), try !PracticeBookingSync.isQuarantined(id, in: db)
            else { return false }
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            var typed = ledger
            typed.recordType = recordType
            if !variants.isEmpty && variants != [PracticeLedgerSyncWire.envelope(typed, for: binding)] {
                guard variants.count == 1, let choice = variants.first,
                      PracticeSessionPricingChoiceSync.recordTypes.contains(choice.operation.recordType),
                      try PracticeSessionPricingChoiceSync.decode(choice).payload == ledger.payload else { return false }
                try PracticeBookingSync.requireAddress(choice, for: binding)
            }
            waiting.append(contentsOf: parent.predecessors)
        }
        return true
    }

    private static func isPending(_ id: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)", arguments: [id]) == true
    }

    private struct Receipt {
        let receipt: PracticeSyncStoredOperation
        let revision: Revision
        let installed: Bool
        let quarantined: Bool
    }

    private static func journal(for binding: PracticeSyncBinding, in db: Database) throws -> [Receipt] {
        try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined, ledger.payload AS installed
            FROM practice_sync_received received LEFT JOIN ledger_op ledger ON ledger.id = received.op_id
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
            ORDER BY received.op_id
            """, arguments: [recordType]).map { row in
                let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
                try PracticeBookingSync.requireAddress(receipt, for: binding)
                let revision = try decode(receipt)
                return Receipt(receipt: receipt, revision: revision, installed: revision.ledger.payload == (row["installed"] as Data?),
                               quarantined: row["quarantined"])
            }
    }
}
