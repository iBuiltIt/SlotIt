import CryptoKit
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
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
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
            try PracticeBookingSync.requireActiveBinding(binding, in: db)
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

    static func projectedSettings(from snapshot: LedgerSnapshot) throws -> SessionPricingSnapshot {
        let heads = snapshot.billingHeads(for: .sessionPricing)
        if let first = heads.first {
            if heads.allSatisfy({ pricingRevision($0)?.selection == nil }),
               let settled = try? snapshot.settledBilling(for: .sessionPricing),
               let revision = pricingRevision(settled) {
                return SessionPricingSnapshot(settings: revision.settings, revisionID: first.id)
            }
            let headIDs = Set(heads.map(\.id))
            guard let settings = try mergedSettings(for: headIDs, in: snapshot.byID) else {
                throw AttendanceError.billingTermsNeedReview
            }
            let revisionID = heads.count == 1 ? first.id : mergedRevisionID(for: headIDs)
            return SessionPricingSnapshot(settings: settings, revisionID: revisionID)
        }
        return SessionPricingSnapshot(settings: SessionPricing(), revisionID: nil)
    }

    static func mergedSettings(for heads: Set<UUID>, in history: [UUID: LedgerEntry]) throws -> SessionPricing? {
        try projection(for: heads, in: history)?.settings(for: heads)
    }

    static func projection(for heads: Set<UUID>, in history: [UUID: LedgerEntry]) throws -> SessionPricingRevisionProjection? {
        var byID: [UUID: SessionPricingRevisionProjection.Revision] = [:]
        var parentsByID: [UUID: Set<UUID>] = [:]
        var waiting = Array(heads)
        while let id = waiting.popLast() {
            guard byID[id] == nil else { continue }
            guard let entry = history[id], let revision = pricingRevision(entry) else { return nil }
            byID[id] = .init(id: id, parents: revision.parents, settings: revision.settings, selection: revision.selection)
            parentsByID[id] = revision.parents
            waiting.append(contentsOf: revision.parents)
        }
        let ordered = try PracticeLedgerSyncReplay.order(parentsByID).compactMap { byID[$0] }
        return SessionPricingRevisionProjection(ordered)
    }

    static func pricingRevision(_ entry: LedgerEntry)
        -> (settings: SessionPricing, parents: Set<UUID>, selection: SessionPricingFieldSelection?)? {
        guard entry.clientID == nil, case .billing(let revision) = entry.fact,
              case .sessionPricing(let settings) = revision.change else { return nil }
        return (settings, revision.predecessors, revision.pricingSelection)
    }

    private static func mergedRevisionID(for heads: Set<UUID>) -> UUID {
        let inputs = "pricing:" + heads.map(\.uuidString).sorted().joined()
        var bytes = Array(SHA256.hash(data: Data(inputs.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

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
              billing.pricingSelection == nil, !billing.predecessors.contains(ledger.id), (try? pricing.validate()) != nil
        else { return nil }
        return Revision(ledger: ledger, predecessors: billing.predecessors)
    }

    static func editingBinding(in db: Database) throws -> PracticeSyncBinding? {
        guard let data = try Data.fetchOne(db, sql: "SELECT state FROM practice_sync_state WHERE id = 1"),
              let binding = try JSONDecoder().decode(PracticeSyncInitializationState.self, from: data).acceptedBinding
        else { return nil }
        try requireEditable(binding, in: db)
        return binding
    }

    static func requireEditable(_ binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil,
              try !hasHeldReceipts(for: binding, in: db),
              try !PracticeSessionPricingChoiceSync.hasHeldReceipts(for: binding, in: db)
        else { throw AttendanceError.billingTermsNeedReview }
    }

    /// Capture the exact envelope as part of the same transaction as the ledger revision.
    static func enrollNewRevision(_ id: UUID, for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        let entry = try pendingLocalRevision(id, for: binding, in: db)
        try enroll(entry, for: binding, in: db)
    }

    fileprivate static func pendingLocalRevision(_ id: UUID, for binding: PracticeSyncBinding,
                                                 in db: Database) throws -> PracticeSyncStoredOperation {
        guard id != binding.practiceID, try isPending(id, in: db),
              var ledger = try PracticeLedgerSyncWire.stored(id, in: db),
              revision(ledger) != nil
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
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return [] }
        return try journal(for: binding, in: db).compactMap { item in
            guard item.installed, !item.quarantined,
                  try isPending(item.revision.id, in: db),
                  try ancestryIsReady(item.revision.predecessors, for: binding, in: db)
            else { return nil }
            return item.receipt
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding,
                            in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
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
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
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
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return 0 }
        var waiting = try journal(for: binding, in: db).filter {
            !$0.installed && !$0.quarantined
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
                if !item.revision.predecessors.isEmpty {
                    let snapshot = try store.ledgerSnapshot(db)
                    let parents = item.revision.predecessors
                    guard PracticeSessionPricingChoiceSync.independentPair(parents, in: snapshot.byID,
                                                                         predecessors: store.previousEntries(for:)),
                          try mergedSettings(for: parents, in: snapshot.byID) != nil else {
                        deferred.append(item)
                        continue
                    }
                }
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
            guard let ledger = try PracticeLedgerSyncWire.stored(id, in: db), let parent = pricingRevision(ledger.entry),
                  !parent.parents.contains(id), (try? parent.settings.validate()) != nil,
                  try !isPending(id, in: db), try !PracticeBookingSync.isQuarantined(id, in: db)
            else { return false }
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            var typed = ledger
            typed.recordType = recordType
            if variants.isEmpty, parent.selection != nil {
                guard try PracticeSessionPricingChoiceWireEvidence.operation(for: id, in: db) != nil else { return false }
            } else if !variants.isEmpty && (parent.selection != nil || variants != [PracticeLedgerSyncWire.envelope(typed, for: binding)]) {
                guard variants.count == 1, let choice = variants.first,
                      PracticeSessionPricingChoiceSync.recordTypes.contains(choice.operation.recordType),
                      try PracticeSessionPricingChoiceSync.decode(choice).payload == ledger.payload else { return false }
                try PracticeBookingSync.requireAddress(choice, for: binding)
            }
            waiting.append(contentsOf: parent.parents)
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
