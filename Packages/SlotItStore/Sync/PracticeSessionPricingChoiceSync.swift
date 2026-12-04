import CryptoKit
import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    public func canResolveSessionPricingConflict(expectedHeads: Set<UUID>, for binding: PracticeSyncBinding) throws -> Bool {
        try db.read { db in
            try PracticeSessionPricingSync.requireEditable(binding, in: db)
            let heads = try ledgerSnapshot(db).billingHeads(for: .sessionPricing)
            guard expectedHeads.count == 2, Set(heads.map(\.id)) == expectedHeads,
                  let originals = try PracticeSessionPricingChoiceSync.originals(expectedHeads, for: binding, in: db),
                  let first = originals.values.first else { return false }
            return originals.values.contains { $0.settings != first.settings }
        }
    }

    @discardableResult
    public func resolveSessionPricingConflict(keeping: UUID, expectedHeads: Set<UUID>,
                                              for binding: PracticeSyncBinding, id: UUID = UUID()) throws -> SessionPricingSnapshot {
        try db.write { db in
            try PracticeSessionPricingSync.requireEditable(binding, in: db)
            let known = try PracticeBookingSync.variants(for: id, in: db)
            if !known.isEmpty {
                guard known.count == 1, let receipt = known.first,
                      receipt.operation.recordType == PracticeSessionPricingChoiceSync.recordType,
                      try !PracticeBookingSync.isQuarantined(id, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                try PracticeBookingSync.requireAddress(receipt, for: binding)
                let saved = try PracticeSessionPricingChoiceSync.decode(receipt)
                guard saved.keeping == keeping, saved.heads == expectedHeads,
                      try PracticeLedgerSyncWire.stored(id, in: db)?.payload == saved.payload,
                      try PracticeSessionPricingChoiceSync.matchesOriginals(saved, for: binding, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                return SessionPricingSnapshot(settings: saved.settings, revisionID: id)
            }
            guard id != binding.practiceID, try !Self.containsBaselineOperationID(id, in: db)
            else { throw PracticeSyncError.operationIdentityCollision }
            let snapshot = try ledgerSnapshot(db)
            let heads = snapshot.billingHeads(for: .sessionPricing)
            guard expectedHeads.count == 2, expectedHeads.contains(keeping), Set(heads.map(\.id)) == expectedHeads
            else { throw SessionPricingError.settingsChanged }
            guard let originals = try PracticeSessionPricingChoiceSync.originals(expectedHeads, for: binding, in: db),
                  let selected = originals[keeping],
                  originals.values.contains(where: { $0.settings != selected.settings })
            else { throw AttendanceError.billingTermsNeedReview }

            let entry = LedgerEntry(id: id, clientID: nil, recordedAt: now(),
                fact: .billing(BillingRevision(change: .sessionPricing(selected.settings), predecessors: expectedHeads)))
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: snapshot.byID)
            try LedgerRecords.append(entry, in: db)
            try PracticeSessionPricingChoiceSync.enroll(id, keeping: keeping, originals: originals, for: binding, in: db)
            return SessionPricingSnapshot(settings: selected.settings, revisionID: id)
        }
    }

    public func pendingSessionPricingChoiceSyncOperations(for binding: PracticeSyncBinding) throws -> [PracticeSyncStoredOperation] {
        try db.read { try PracticeSessionPricingChoiceSync.pending(for: binding, in: $0) }
    }

    public func acknowledgeSessionPricingChoiceSyncOperations(_ receipts: [PracticeSyncStoredOperation],
                                                              for binding: PracticeSyncBinding) throws {
        try db.write { try PracticeSessionPricingChoiceSync.acknowledge(receipts, for: binding, in: $0) }
    }

    @discardableResult
    public func applyReceivedSessionPricingChoiceSyncOperations(_ receipts: [PracticeSyncStoredOperation],
                                                                for binding: PracticeSyncBinding) throws -> Int {
        try db.write { db in
            try PracticeSessionPricingChoiceSync.remember(receipts, for: binding, in: db)
            return try PracticeSessionPricingChoiceSync.applyReady(for: binding, in: self, db: db)
        }
    }
}

enum PracticeSessionPricingChoiceSync {
    static let recordType = "ledger-session-pricing-choice-v1"

    fileprivate struct Witness: Codable, Equatable {
        let id: UUID
        let digest: Data
    }

    fileprivate struct Payload: Codable {
        let originals: [Witness]
        let keeping: UUID
        let ledgerPayload: Data
    }

    struct Record {
        let operation: PracticeSyncOperation
        let ledger: PracticeLedgerSyncWire.Record
        let settings: SessionPricing
        fileprivate let proof: Payload

        var id: UUID { ledger.id }
        var payload: Data { ledger.payload }
        var keeping: UUID { proof.keeping }
        var heads: Set<UUID> { Set(proof.originals.map(\.id)) }
    }

    fileprivate struct Original {
        let witness: Witness
        let settings: SessionPricing
    }

    static func decode(_ receipt: PracticeSyncStoredOperation) throws -> Record {
        guard !receipt.isBaseline else { throw PracticeSyncImportError.unsupportedStream(receipt.operation.recordType) }
        return try decode(receipt.operation)
    }

    static func decode(_ operation: PracticeSyncOperation) throws -> Record {
        guard operation.recordType == recordType else { throw PracticeSyncImportError.unsupportedStream(operation.recordType) }
        guard let proof = try? JSONDecoder().decode(Payload.self, from: Data(operation.payloadJSON.utf8)),
              proof.originals.count == 2, proof.originals[0].id.uuidString < proof.originals[1].id.uuidString,
              proof.originals.allSatisfy({ $0.digest.count == SHA256.Digest.byteCount && $0.id != operation.id }),
              proof.originals.contains(where: { $0.id == proof.keeping })
        else { throw PracticeSyncImportError.unsupportedPayload }

        let ledger = try PracticeLedgerSyncWire.record(id: operation.id, payload: proof.ledgerPayload)
        guard ledger.entry.clientID == nil, case .billing(let revision) = ledger.entry.fact,
              case .sessionPricing(let settings) = revision.change, (try? settings.validate()) != nil,
              revision.predecessors == Set(proof.originals.map(\.id))
        else { throw PracticeSyncImportError.unsupportedPayload }
        return Record(operation: operation, ledger: ledger, settings: settings, proof: proof)
    }

    fileprivate static func originals(_ heads: Set<UUID>, for binding: PracticeSyncBinding, in db: Database)
        throws -> [UUID: Original]? {
        var result: [UUID: Original] = [:]
        for id in heads {
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            guard variants.count == 1, let receipt = variants.first,
                  receipt.operation.recordType == PracticeSessionPricingSync.recordType,
                  try !isPending(id, in: db), try !PracticeBookingSync.isQuarantined(id, in: db)
            else { return nil }
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let original = try PracticeSessionPricingSync.decode(receipt)
            guard original.predecessors.count <= 1, try PracticeLedgerSyncWire.stored(id, in: db)?.payload == original.payload,
                  case .billing(let revision) = original.ledger.entry.fact, case .sessionPricing(let settings) = revision.change
            else { return nil }
            let digest = Data(SHA256.hash(data: original.payload))
            result[id] = Original(witness: Witness(id: id, digest: digest), settings: settings)
        }
        return result
    }

    fileprivate static func matchesOriginals(_ choice: Record, for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        guard let parents = try originals(choice.heads, for: binding, in: db) else { return false }
        return matches(choice, originals: parents)
    }

    static func matchesHistoricalOriginals(_ choice: Record, in db: Database) throws -> Bool {
        var parents: [UUID: Original] = [:]
        for id in choice.heads {
            guard let ledger = try PracticeLedgerSyncWire.stored(id, in: db), ledger.entry.clientID == nil,
                  case .billing(let revision) = ledger.entry.fact, revision.predecessors.count <= 1,
                  case .sessionPricing(let settings) = revision.change, (try? settings.validate()) != nil
            else { return false }
            parents[id] = Original(witness: Witness(id: id, digest: Data(SHA256.hash(data: ledger.payload))), settings: settings)
        }
        return matches(choice, originals: parents)
    }

    private static func matches(_ choice: Record, originals parents: [UUID: Original]) -> Bool {
        guard let selected = parents[choice.keeping], selected.settings == choice.settings,
              parents.values.contains(where: { $0.settings != selected.settings })
        else { return false }
        return choice.proof.originals.allSatisfy { parents[$0.id]?.witness == $0 }
    }

    fileprivate static func enroll(_ id: UUID, keeping: UUID, originals: [UUID: Original],
                                   for binding: PracticeSyncBinding, in db: Database) throws {
        guard let ledger = try PracticeLedgerSyncWire.stored(id, in: db) else { throw PracticeSyncError.sourceChanged }
        let parents = originals.values.map(\.witness).sorted { $0.id.uuidString < $1.id.uuidString }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let proof = Payload(originals: parents, keeping: keeping, ledgerPayload: ledger.payload)
        let operation = PracticeSyncOperation(id: id, recordType: recordType,
            payloadJSON: String(decoding: try encoder.encode(proof), as: UTF8.self))
        let receipt = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
        guard try matchesOriginals(decode(receipt), for: binding, in: db) else { throw PracticeSyncError.sourceChanged }
        try PracticeBookingSync.remember(receipt, asQuarantined: false, in: db)
    }

    static func remember(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeSessionPricingSync.requireDevelopmentBinding(binding, in: db)
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let record = try decode(receipt)
            let variants = try PracticeBookingSync.variants(for: record.id, in: db)
            if variants.contains(receipt) { continue }
            if let prior = variants.first {
                try PracticeBookingSync.quarantine(prior, and: receipt, for: binding, in: db)
            } else {
                let collision = try record.id == binding.practiceID || PracticeStore.containsBaselineOperationID(record.id, in: db)
                try PracticeBookingSync.remember(receipt, asQuarantined: collision, in: db)
            }
        }
    }

    @discardableResult
    static func applyReady(for binding: PracticeSyncBinding, in store: PracticeStore, db: Database) throws -> Int {
        try PracticeSessionPricingSync.requireDevelopmentBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return 0 }
        var applied = 0
        for item in try journal(for: binding, in: db) where !item.installed && !item.quarantined {
            let choice = item.record
            guard try matchesOriginals(choice, for: binding, in: db) else { continue }
            let snapshot = try store.ledgerSnapshot(db)
            guard independentPair(choice.heads, in: snapshot.byID, predecessors: store.previousEntries(for:)) else { continue }
            try store.validateLedgerEntry(choice.ledger.entry, in: db)
            try store.validateDependencies(choice.ledger.entry, with: snapshot.byID)
            // This revision subsumes only its two original heads. An independently
            // authored choice or a later branch stays a head of its own.
            try PracticeLedgerSyncWire.insert(choice.ledger, in: db)
            applied += 1
        }
        return applied
    }

    static func independentPair(_ heads: Set<UUID>, in entries: [UUID: LedgerEntry],
                                predecessors: (LedgerEntry) -> Set<UUID>) -> Bool {
        for head in heads {
            guard let entry = entries[head] else { return false }
            var pending = Array(predecessors(entry))
            var seen: Set<UUID> = []
            while let id = pending.popLast() {
                guard !heads.contains(id), let parent = entries[id] else { return false }
                if seen.insert(id).inserted { pending.append(contentsOf: predecessors(parent)) }
            }
        }
        return true
    }

    static func pending(for binding: PracticeSyncBinding, in db: Database) throws -> [PracticeSyncStoredOperation] {
        try PracticeSessionPricingSync.requireDevelopmentBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return [] }
        return try journal(for: binding, in: db).compactMap { item in
            guard item.installed, !item.quarantined, try isPending(item.record.id, in: db),
                  try matchesOriginals(item.record, for: binding, in: db) else { return nil }
            return item.receipt
        }
    }

    static func acknowledge(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        let sendable = try pending(for: binding, in: db)
        for receipt in receipts {
            try PracticeBookingSync.requireAddress(receipt, for: binding)
            let choice = try decode(receipt)
            guard try PracticeBookingSync.variants(for: choice.id, in: db).contains(receipt)
            else { throw PracticeSyncError.operationIdentityCollision }
            if sendable.contains(receipt) {
                try db.execute(sql: "DELETE FROM ledger_outbox WHERE op_id = ?", arguments: [choice.id])
            }
        }
    }

    static func hasHeldReceipts(for binding: PracticeSyncBinding, in db: Database) throws -> Bool {
        try journal(for: binding, in: db).contains {
            try !$0.installed || $0.quarantined || !matchesOriginals($0.record, for: binding, in: db)
        }
    }

    static func acknowledgedChoices(for binding: PracticeSyncBinding, in db: Database) throws -> [Record] {
        try journal(for: binding, in: db).map { item in
            let choice = item.record
            guard item.installed, !item.quarantined, try !isPending(choice.id, in: db),
                  try PracticeBookingSync.variants(for: choice.id, in: db) == [item.receipt],
                  try matchesOriginals(choice, for: binding, in: db)
            else { throw PracticeBackupError.pricingChangesHeld }
            return choice
        }
    }

    static func hasJournalEvidence(in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') = ?)
            """, arguments: [recordType]) == true
    }

    private static func isPending(_ id: UUID, in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)", arguments: [id]) == true
    }

    private struct JournalRow {
        let receipt: PracticeSyncStoredOperation
        let record: Record
        let installed: Bool
        let quarantined: Bool
    }

    private static func journal(for binding: PracticeSyncBinding, in db: Database) throws -> [JournalRow] {
        try Row.fetchAll(db, sql: """
            SELECT received.envelope, received.quarantined, ledger.payload AS installed
            FROM practice_sync_received received LEFT JOIN ledger_op ledger ON ledger.id = received.op_id
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') = ?
            ORDER BY received.op_id
            """, arguments: [recordType]).map { row in
                let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
                try PracticeBookingSync.requireAddress(receipt, for: binding)
                let choice = try decode(receipt)
                return JournalRow(receipt: receipt, record: choice, installed: choice.payload == (row["installed"] as Data?),
                                  quarantined: row["quarantined"])
            }
    }
}
