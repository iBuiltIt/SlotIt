import Foundation
import GRDB
import SlotItDomain

/// Exact historical choice proof. Ordinary receipt scope stays in the device journal.
enum PracticeSessionPricingChoiceWireEvidence {
    static let table = "ledger_session_pricing_choice_wire_evidence"
    static let migration = "session-pricing-choice-wire-evidence"
    static let baselineRecordType = "ledger-with-session-pricing-choice-wire-v1"
    static let frontierTable = "ledger_session_pricing_choice_v2_wire_evidence"
    static let frontierMigration = "session-pricing-frontier-choice-wire-evidence"
    static let frontierBaselineRecordType = "ledger-with-session-pricing-choice-wire-v2"

    static func migrateFrontier(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE \(frontierTable) (
                ledger_op_id TEXT PRIMARY KEY NOT NULL REFERENCES ledger_op(id) ON DELETE CASCADE,
                payload_json TEXT NOT NULL
            )
            """)
    }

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
            var choices = try installed(in: db)
            if let binding = try PracticeSoloPrepaidAttendanceSyncInbox.acceptedBinding(in: db) {
                for current in try PracticeSessionPricingChoiceSync.portableChoices(for: binding, in: db) {
                    if let prior = choices[current.id], prior.operation != current.operation {
                        throw PracticeBackupError.pricingChangesHeld
                    }
                    choices[current.id] = current
                }
            } else if try PracticeSessionPricingChoiceSync.hasJournalEvidence(in: db) {
                throw PracticeBackupError.pricingChangesHeld
            }
            try validate(choices, in: db)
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

    static func operation(for id: UUID, in db: Database) throws -> PracticeSyncOperation? {
        let types = [(table, PracticeSessionPricingChoiceSync.recordType),
                     (frontierTable, PracticeSessionPricingChoiceSync.frontierRecordType)]
        for (table, type) in types {
            if let payload = try String.fetchOne(db, sql: "SELECT payload_json FROM \(table) WHERE ledger_op_id = ?", arguments: [id]) {
                return PracticeSyncOperation(id: id, recordType: type, payloadJSON: payload)
            }
        }
        return nil
    }

    private static func installed(in db: Database) throws -> [UUID: PracticeSessionPricingChoiceSync.Record] {
        var choices: [UUID: PracticeSessionPricingChoiceSync.Record] = [:]
        for (table, type) in [(table, PracticeSessionPricingChoiceSync.recordType),
                              (frontierTable, PracticeSessionPricingChoiceSync.frontierRecordType)] {
            for row in try Row.fetchAll(db, sql: "SELECT ledger_op_id, payload_json FROM \(table)") {
                let operation = PracticeSyncOperation(id: row["ledger_op_id"], recordType: type, payloadJSON: row["payload_json"])
                let choice = try PracticeSessionPricingChoiceSync.decode(operation)
                guard choices.updateValue(choice, forKey: choice.id) == nil else { throw PracticeBackupError.damaged }
            }
        }
        return choices
    }

    private static func validate(_ choices: [UUID: PracticeSessionPricingChoiceSync.Record], in db: Database) throws {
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
              let ordered = try? PracticeLedgerSyncReplay.order(parents), ordered.count == ids.count
        else { throw PracticeBackupError.damaged }

        // A typed choice parent has exact bytes only after its own evidence is verified.
        var verified: [UUID: PracticeSessionPricingChoiceSync.Record] = [:]
        for id in ordered {
            guard let choice = choices[id] else { continue }
            guard try PracticeLedgerSyncWire.stored(id, in: db)?.payload == choice.payload,
                  try PracticeSessionPricingChoiceSync.matchesHistoricalOriginals(choice, choicesByID: verified, in: db),
                  PracticeSessionPricingChoiceSync.independentPair(choice.heads, in: byID, predecessors: { parents[$0.id, default: []] })
            else { throw PracticeBackupError.damaged }
            verified[id] = choice
        }
        guard verified.count == choices.count else { throw PracticeBackupError.damaged }
    }
}
