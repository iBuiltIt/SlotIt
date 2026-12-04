import Foundation
import GRDB
import SlotItDomain

/// Exact historical choice proof. Ordinary receipt scope stays in the device journal.
enum PracticeSessionPricingChoiceWireEvidence {
    static let table = "ledger_session_pricing_choice_wire_evidence"
    static let migration = "session-pricing-choice-wire-evidence"
    static let baselineRecordType = "ledger-with-session-pricing-choice-wire-v1"

    static func migrate(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(table) (
                ledger_op_id TEXT PRIMARY KEY NOT NULL REFERENCES ledger_op(id) ON DELETE CASCADE,
                payload_json TEXT NOT NULL
            )
            """)
    }

    static func portableOperations(in db: Database) throws -> [PracticeSyncOperation] {
        do {
            let stored = try installed(in: db)
            var choices = Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0) })
            if let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db),
               binding.account.environment == .development {
                for current in try PracticeSessionPricingChoiceSync.acknowledgedChoices(for: binding, in: db) {
                    if let prior = choices[current.id], prior.operation != current.operation {
                        throw PracticeBackupError.pricingChangesHeld
                    }
                    choices[current.id] = current
                }
            } else if try PracticeSessionPricingChoiceSync.hasJournalEvidence(in: db) {
                throw PracticeBackupError.pricingChangesHeld
            }
            try validate(Array(choices.values), in: db)
            return choices.values.map(\.operation).sorted { $0.id.uuidString < $1.id.uuidString }
        } catch PracticeBackupError.damaged {
            throw PracticeBackupError.pricingChangesHeld
        } catch is PracticeSyncImportError {
            throw PracticeBackupError.pricingChangesHeld
        }
    }

    static func validateRestored(in db: Database) throws {
        do {
            try validate(installed(in: db), in: db)
        } catch is PracticeSyncImportError {
            throw PracticeBackupError.damaged
        }
    }

    private static func installed(in db: Database) throws -> [PracticeSessionPricingChoiceSync.Record] {
        try Row.fetchAll(db, sql: "SELECT ledger_op_id, payload_json FROM \(table)").map { row in
            let operation = PracticeSyncOperation(id: row["ledger_op_id"], recordType: PracticeSessionPricingChoiceSync.recordType,
                                                  payloadJSON: row["payload_json"])
            return try PracticeSessionPricingChoiceSync.decode(operation)
        }
    }

    private static func validate(_ choices: [PracticeSessionPricingChoiceSync.Record], in db: Database) throws {
        guard !choices.isEmpty else { return }
        let pricing = try LedgerRecords.entries(in: db).filter { entry in
            guard entry.clientID == nil, case .billing(let revision) = entry.fact,
                  case .sessionPricing = revision.change else { return false }
            return true
        }
        let byID = Dictionary(uniqueKeysWithValues: pricing.map { ($0.id, $0) })
        let parents: [UUID: Set<UUID>] = Dictionary(uniqueKeysWithValues: pricing.compactMap { entry in
            guard case .billing(let revision) = entry.fact else { return nil }
            return (entry.id, revision.predecessors)
        })
        let ids = Set(byID.keys)
        guard parents.values.allSatisfy({ $0.isSubset(of: ids) }),
              (try? PracticeLedgerSyncReplay.order(parents))?.count == ids.count,
              LedgerProjection.billingHeads(pricing).count == 1
        else { throw PracticeBackupError.damaged }

        for choice in choices {
            guard try PracticeLedgerSyncWire.stored(choice.id, in: db)?.payload == choice.payload,
                  try PracticeSessionPricingChoiceSync.matchesHistoricalOriginals(choice, in: db),
                  PracticeSessionPricingChoiceSync.independentPair(choice.heads, in: byID, predecessors: { parents[$0.id, default: []] })
            else { throw PracticeBackupError.damaged }
        }
    }
}
