import CryptoKit
import Foundation
import GRDB
import SlotItDomain

extension PracticeStore {
    public func canResolveSessionPricingConflict(expectedHeads: Set<UUID>, for binding: PracticeSyncBinding,
                                                 field: SessionPricingField? = nil) throws -> Bool {
        try db.read { db in
            try PracticeSessionPricingSync.requireEditable(binding, in: db)
            let snapshot = try ledgerSnapshot(db)
            let heads = snapshot.billingHeads(for: .sessionPricing)
            guard !expectedHeads.isEmpty, Set(heads.map(\.id)) == expectedHeads,
                  let originals = try PracticeSessionPricingChoiceSync.originals(expectedHeads, for: binding,
                                                                                  includingPending: field != nil, in: db)
            else { return false }
            if let field {
                let projection = try PracticeSessionPricingSync.projection(for: expectedHeads, in: snapshot.byID)
                return projection?.fieldOptions(for: expectedHeads)?[field] != nil
            }
            return PracticeSessionPricingChoiceSync.choiceType(for: originals) != nil
        }
    }

    @discardableResult
    public func resolveSessionPricingConflict(keeping: UUID, expectedHeads: Set<UUID>,
                                              for binding: PracticeSyncBinding, field: SessionPricingField? = nil,
                                              id: UUID = UUID()) throws -> SessionPricingSnapshot {
        try db.write { db in
            try PracticeSessionPricingSync.requireEditable(binding, in: db)
            let known = try PracticeBookingSync.variants(for: id, in: db)
            if !known.isEmpty {
                guard known.count == 1, let receipt = known.first,
                      PracticeSessionPricingChoiceSync.recordTypes.contains(receipt.operation.recordType),
                      try !PracticeBookingSync.isQuarantined(id, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                try PracticeBookingSync.requireAddress(receipt, for: binding)
                let saved = try PracticeSessionPricingChoiceSync.decode(receipt)
                guard saved.keeping == keeping, saved.heads == expectedHeads, saved.selection?.field == field,
                      try PracticeLedgerSyncWire.stored(id, in: db)?.payload == saved.payload,
                      try PracticeSessionPricingChoiceSync.matchesOriginals(saved, for: binding,
                                                                             includingPending: field != nil, in: db)
                else { throw PracticeSyncError.operationIdentityCollision }
                return SessionPricingSnapshot(settings: saved.settings, revisionID: id)
            }
            guard id != binding.practiceID, try !Self.containsBaselineOperationID(id, in: db)
            else { throw PracticeSyncError.operationIdentityCollision }
            let snapshot = try ledgerSnapshot(db)
            let heads = snapshot.billingHeads(for: .sessionPricing)
            guard !expectedHeads.isEmpty, Set(heads.map(\.id)) == expectedHeads
            else { throw SessionPricingError.settingsChanged }
            guard let originals = try PracticeSessionPricingChoiceSync.originals(expectedHeads, for: binding,
                                                                                  includingPending: field != nil, in: db)
            else { throw AttendanceError.billingTermsNeedReview }
            let selection = field.map { SessionPricingFieldSelection(field: $0, source: keeping) }
            let settings: SessionPricing
            let type: String
            if let selection {
                let projection = try PracticeSessionPricingSync.projection(for: expectedHeads, in: snapshot.byID)
                guard let resolved = projection?.settings(for: expectedHeads, choosing: selection)
                else { throw SessionPricingError.settingsChanged }
                settings = resolved
                type = PracticeSessionPricingChoiceSync.frontierRecordType
            } else {
                guard expectedHeads.contains(keeping), let selected = originals[keeping],
                      let wholeType = PracticeSessionPricingChoiceSync.choiceType(for: originals)
                else { throw SessionPricingError.settingsChanged }
                settings = selected.settings
                type = wholeType
            }

            let entry = LedgerEntry(id: id, clientID: nil, recordedAt: now(),
                fact: .billing(BillingRevision(change: .sessionPricing(settings), predecessors: expectedHeads,
                                               pricingSelection: selection)))
            try validateLedgerEntry(entry, in: db)
            try validateDependencies(entry, with: snapshot.byID)
            try LedgerRecords.append(entry, in: db)
            try PracticeSessionPricingChoiceSync.enroll(id, keeping: keeping, originals: originals,
                                                        recordType: type, for: binding, in: db)
            return SessionPricingSnapshot(settings: settings, revisionID: id)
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
    static let frontierRecordType = "ledger-session-pricing-choice-v2"
    static let recordTypes: Set<String> = [recordType, frontierRecordType]

    private struct PairWitness: Codable {
        let id: UUID
        let digest: Data
    }

    private struct PairPayload: Codable {
        let originals: [PairWitness]
        let keeping: UUID
        let ledgerPayload: Data
    }

    fileprivate struct HeadWitness: Codable, Equatable {
        let id: UUID
        let recordType: String
        let digest: Data
    }

    private struct FrontierPayload: Codable {
        let version: Int
        let originals: [HeadWitness]
        let keeping: UUID
        let ledgerPayload: Data
    }

    struct Record {
        let operation: PracticeSyncOperation
        let ledger: PracticeLedgerSyncWire.Record
        let settings: SessionPricing
        let keeping: UUID
        let selection: SessionPricingFieldSelection?
        fileprivate let originals: [HeadWitness]

        var id: UUID { ledger.id }
        var payload: Data { ledger.payload }
        var heads: Set<UUID> { Set(originals.map(\.id)) }
    }

    fileprivate struct Original {
        let witness: HeadWitness
        let settings: SessionPricing
    }

    static func decode(_ receipt: PracticeSyncStoredOperation) throws -> Record {
        guard !receipt.isBaseline else { throw PracticeSyncImportError.unsupportedStream(receipt.operation.recordType) }
        return try decode(receipt.operation)
    }

    static func decode(_ operation: PracticeSyncOperation) throws -> Record {
        let bytes = Data(operation.payloadJSON.utf8)
        let originals: [HeadWitness]
        let keeping: UUID
        let ledgerPayload: Data
        switch operation.recordType {
        case recordType:
            guard let proof = try? JSONDecoder().decode(PairPayload.self, from: bytes), proof.originals.count == 2
            else { throw PracticeSyncImportError.unsupportedPayload }
            originals = proof.originals.map { HeadWitness(id: $0.id, recordType: PracticeSessionPricingSync.recordType, digest: $0.digest) }
            keeping = proof.keeping
            ledgerPayload = proof.ledgerPayload
        case frontierRecordType:
            guard let proof = try? JSONDecoder().decode(FrontierPayload.self, from: bytes), proof.version == 2,
                  !proof.originals.isEmpty,
                  proof.originals.allSatisfy({ $0.recordType == PracticeSessionPricingSync.recordType || recordTypes.contains($0.recordType) })
            else { throw PracticeSyncImportError.unsupportedPayload }
            originals = proof.originals
            keeping = proof.keeping
            ledgerPayload = proof.ledgerPayload
        default:
            throw PracticeSyncImportError.unsupportedStream(operation.recordType)
        }
        guard zip(originals, originals.dropFirst()).allSatisfy({ $0.0.id.uuidString < $0.1.id.uuidString }),
              originals.allSatisfy({ $0.digest.count == SHA256.Digest.byteCount && $0.id != operation.id })
        else { throw PracticeSyncImportError.unsupportedPayload }

        let ledger = try PracticeLedgerSyncWire.record(id: operation.id, payload: ledgerPayload)
        guard ledger.entry.clientID == nil, case .billing(let revision) = ledger.entry.fact,
              case .sessionPricing(let settings) = revision.change, (try? settings.validate()) != nil,
              revision.predecessors == Set(originals.map(\.id))
        else { throw PracticeSyncImportError.unsupportedPayload }
        if let selection = revision.pricingSelection {
            guard operation.recordType == frontierRecordType, selection.source == keeping, selection.source != operation.id
            else { throw PracticeSyncImportError.unsupportedPayload }
        } else {
            guard originals.count > 1, originals.contains(where: { $0.id == keeping })
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
        return Record(operation: operation, ledger: ledger, settings: settings, keeping: keeping,
                      selection: revision.pricingSelection, originals: originals)
    }

    fileprivate static func choiceType(for originals: [UUID: Original]) -> String? {
        guard originals.count > 1, let first = originals.values.first else { return nil }
        if originals.count > 2 || originals.values.contains(where: { recordTypes.contains($0.witness.recordType) }) {
            return frontierRecordType
        }
        return originals.values.contains(where: { $0.settings != first.settings }) ? recordType : frontierRecordType
    }

    fileprivate static func originals(_ heads: Set<UUID>, for binding: PracticeSyncBinding, includingPending: Bool = false,
                                      in db: Database)
        throws -> [UUID: Original]? {
        var result: [UUID: Original] = [:]
        for id in heads {
            let variants = try PracticeBookingSync.variants(for: id, in: db)
            guard variants.count <= 1, let ledger = try PracticeLedgerSyncWire.stored(id, in: db),
                  try !PracticeBookingSync.isQuarantined(id, in: db)
            else { return nil }
            let pending = try isPending(id, in: db)
            let operation: PracticeSyncOperation
            if let receipt = variants.first {
                guard !pending || includingPending else { return nil }
                try PracticeBookingSync.requireAddress(receipt, for: binding)
                operation = receipt.operation
            } else {
                // A verified baseline has the original ledger bytes and choice proof.
                guard !pending else { return nil }
                if let archived = try PracticeSessionPricingChoiceWireEvidence.operation(for: id, in: db) {
                    operation = archived
                } else {
                    var ordinary = ledger
                    ordinary.recordType = PracticeSessionPricingSync.recordType
                    operation = PracticeLedgerSyncWire.envelope(ordinary, for: binding).operation
                }
            }
            let type = operation.recordType
            if type == PracticeSessionPricingSync.recordType {
                let receipt = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
                let original = try PracticeSessionPricingSync.decode(receipt)
                guard original.payload == ledger.payload,
                      case .billing(let revision) = ledger.entry.fact, case .sessionPricing(let settings) = revision.change
                else { return nil }
                result[id] = Original(witness: witness(operation), settings: settings)
            } else if recordTypes.contains(type) {
                let original = try decode(operation)
                guard original.payload == ledger.payload else { return nil }
                result[id] = Original(witness: witness(operation), settings: original.settings)
            } else {
                return nil
            }
        }
        return result
    }

    fileprivate static func matchesOriginals(_ choice: Record, for binding: PracticeSyncBinding, includingPending: Bool = false,
                                             in db: Database) throws -> Bool {
        guard let parents = try originals(choice.heads, for: binding, includingPending: includingPending, in: db)
        else { return false }
        if let selection = choice.selection, try PracticeBookingSync.isQuarantined(selection.source, in: db) { return false }
        return try matches(choice, originals: parents, in: db)
    }

    static func matchesHistoricalOriginals(_ choice: Record, choicesByID: [UUID: Record] = [:], in db: Database) throws -> Bool {
        var parents: [UUID: Original] = [:]
        for original in choice.originals {
            let id = original.id
            guard let ledger = try PracticeLedgerSyncWire.stored(id, in: db) else { return false }
            if original.recordType == PracticeSessionPricingSync.recordType {
                guard ledger.entry.clientID == nil, case .billing(let revision) = ledger.entry.fact,
                      revision.pricingSelection == nil, case .sessionPricing(let settings) = revision.change,
                      (try? settings.validate()) != nil else { return false }
                let proof = HeadWitness(id: id, recordType: original.recordType, digest: Data(SHA256.hash(data: ledger.payload)))
                parents[id] = Original(witness: proof, settings: settings)
            } else {
                guard let archived = choicesByID[id], archived.id == id, archived.payload == ledger.payload else { return false }
                parents[id] = Original(witness: witness(archived.operation), settings: archived.settings)
            }
        }
        return try matches(choice, originals: parents, in: db)
    }

    private static func witness(_ operation: PracticeSyncOperation) -> HeadWitness {
        HeadWitness(id: operation.id, recordType: operation.recordType,
                    digest: Data(SHA256.hash(data: Data(operation.payloadJSON.utf8))))
    }

    private static func matches(_ choice: Record, originals parents: [UUID: Original], in db: Database) throws -> Bool {
        guard choice.originals.allSatisfy({ parents[$0.id]?.witness == $0 }) else { return false }
        if let selection = choice.selection {
            let entries = try LedgerRecords.entries(in: db)
            let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
            let projection = try PracticeSessionPricingSync.projection(for: choice.heads, in: byID)
            return projection?.settings(for: choice.heads, choosing: selection) == choice.settings
        }
        guard let selected = parents[choice.keeping], selected.settings == choice.settings,
              choiceType(for: parents) == choice.operation.recordType
        else { return false }
        return true
    }

    fileprivate static func enroll(_ id: UUID, keeping: UUID, originals: [UUID: Original],
                                   recordType type: String, for binding: PracticeSyncBinding, in db: Database) throws {
        guard let ledger = try PracticeLedgerSyncWire.stored(id, in: db) else { throw PracticeSyncError.sourceChanged }
        let parents = originals.values.map(\.witness).sorted { $0.id.uuidString < $1.id.uuidString }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let payload: Data
        if type == recordType {
            let pair = parents.map { PairWitness(id: $0.id, digest: $0.digest) }
            payload = try encoder.encode(PairPayload(originals: pair, keeping: keeping, ledgerPayload: ledger.payload))
        } else {
            payload = try encoder.encode(FrontierPayload(version: 2, originals: parents, keeping: keeping, ledgerPayload: ledger.payload))
        }
        let operation = PracticeSyncOperation(id: id, recordType: type, payloadJSON: String(decoding: payload, as: UTF8.self))
        let receipt = PracticeSyncStoredOperation(operation: operation, address: binding.address(for: id), isBaseline: false)
        let choice = try decode(receipt)
        guard try matchesOriginals(choice, for: binding, includingPending: choice.selection != nil, in: db)
        else { throw PracticeSyncError.sourceChanged }
        try PracticeBookingSync.remember(receipt, asQuarantined: false, in: db)
    }

    static func remember(_ receipts: [PracticeSyncStoredOperation], for binding: PracticeSyncBinding, in db: Database) throws {
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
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
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
        guard try PracticeBookingSyncEngineState.replayBlockReason(for: binding, in: db) == nil else { return 0 }
        var applied = 0
        var waiting = try journal(for: binding, in: db).filter { !$0.installed && !$0.quarantined }
        while !waiting.isEmpty {
            var deferred: [JournalRow] = []
            for item in waiting {
                let choice = item.record
                let snapshot = try store.ledgerSnapshot(db)
                guard try matchesOriginals(choice, for: binding, in: db),
                      independentPair(choice.heads, in: snapshot.byID, predecessors: store.previousEntries(for:))
                else {
                    deferred.append(item)
                    continue
                }
                try store.validateLedgerEntry(choice.ledger.entry, in: db)
                try store.validateDependencies(choice.ledger.entry, with: snapshot.byID)
                // A choice subsumes its reviewed heads. Other branches remain.
                try PracticeLedgerSyncWire.insert(choice.ledger, in: db)
                applied += 1
            }
            if deferred.count == waiting.count { break }
            waiting = deferred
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
        try PracticeBookingSync.requireActiveBinding(binding, in: db)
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
            try !$0.installed || $0.quarantined || !matchesOriginals($0.record, for: binding,
                                                                      includingPending: true, in: db)
        }
    }

    static func portableChoices(for binding: PracticeSyncBinding, in db: Database) throws -> [Record] {
        try journal(for: binding, in: db).map { item in
            let choice = item.record
            guard item.installed, !item.quarantined,
                  try PracticeBookingSync.variants(for: choice.id, in: db) == [item.receipt],
                  try matchesOriginals(choice, for: binding, includingPending: true, in: db)
            else { throw PracticeBackupError.pricingChangesHeld }
            return choice
        }
    }

    static func hasJournalEvidence(in db: Database) throws -> Bool {
        try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM practice_sync_received
            WHERE json_extract(CAST(envelope AS TEXT), '$.operation.recordType') IN (?, ?))
            """, arguments: [recordType, frontierRecordType]) == true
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
            WHERE json_extract(CAST(received.envelope AS TEXT), '$.operation.recordType') IN (?, ?)
            ORDER BY received.op_id
            """, arguments: [recordType, frontierRecordType]).map { row in
                let receipt = try JSONDecoder().decode(PracticeSyncStoredOperation.self, from: row.decode(forColumn: "envelope"))
                try PracticeBookingSync.requireAddress(receipt, for: binding)
                let choice = try decode(receipt)
                return JournalRow(receipt: receipt, record: choice, installed: choice.payload == (row["installed"] as Data?),
                                  quarantined: row["quarantined"])
            }
    }
}
