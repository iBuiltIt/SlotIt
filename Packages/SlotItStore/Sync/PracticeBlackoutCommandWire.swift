import Foundation
import GRDB
import SlotItDomain

struct PracticeBlackoutCommandWire: Codable {
    enum Kind: String, Codable { case edit, skip, restore, end, remove, choose }

    struct Part: Codable {
        let id: UUID
        let payload: PracticeBlackoutSyncWire.Payload

        init(id: UUID, _ operation: TrainerBlockRecords.Operation) throws {
            self.id = id
            payload = try PracticeBlackoutSyncWire.Payload(operation, id: id)
        }

        func operation(zone: TimeZone) throws -> TrainerBlockRecords.Operation {
            try payload.operation(id: id, zone: zone)
        }
    }

    let kind: Kind
    let sourceID: UUID
    let effectiveDate: String
    let parts: [Part]
    let keeping: UUID?
    let compared: [UUID]?
    let replacesChoices: [UUID]?
    let mergedSource: MergedSource?

    struct MergedSource: Codable, Equatable {
        let baseID: UUID
        let aliases: [UUID]
    }

    init(kind: Kind, sourceID: UUID, effectiveDate: String, parts: [Part], keeping: UUID? = nil,
         compared: [UUID]? = nil, replacesChoices: [UUID]? = nil, mergedSource: MergedSource? = nil) {
        self.kind = kind
        self.sourceID = sourceID
        self.effectiveDate = effectiveDate
        self.parts = parts
        self.keeping = keeping
        self.compared = compared
        self.replacesChoices = replacesChoices
        self.mergedSource = mergedSource
    }

    var withdrawals: Set<UUID> {
        Set(parts.compactMap(\.payload.withdrawsID))
    }

    var choiceDependencies: Set<UUID> {
        Set((compared ?? []) + (replacesChoices ?? []))
    }

    static func decode(_ entry: PracticeSyncStoredOperation, zone: TimeZone) throws -> Self {
        let wire = entry.operation
        guard wire.recordType == PracticeBlackoutSyncWire.commandType else { throw PracticeSyncImportError.unsupportedStream(wire.recordType) }
        return try decode(wire.payloadJSON, id: wire.id, zone: zone)
    }

    static func decode(_ payload: String, id: UUID, zone: TimeZone) throws -> Self {
        guard let command = try? JSONDecoder().decode(Self.self, from: Data(payload.utf8)),
              !command.parts.isEmpty,
              command.parts.first?.id == id,
              Set(command.parts.map(\.id)).count == command.parts.count,
              command.withdrawals.contains(command.sourceID),
              command.withdrawals.count == command.parts.filter({ $0.payload.withdrawsID != nil }).count,
              command.withdrawals.isDisjoint(with: command.parts.map(\.id)),
              (try? AppointmentTime(civilDate: command.effectiveDate, minuteOfDay: 720, zone: zone, duration: 1)) != nil
        else { throw PracticeSyncImportError.unsupportedPayload }
        for part in command.parts { _ = try part.operation(zone: zone) }
        if command.kind == .choose {
            guard let kept = command.keeping, let compared = command.compared, compared.contains(kept),
                  compared.count >= 2, Set(compared).count == compared.count,
                  Set(command.replacesChoices ?? []).count == (command.replacesChoices ?? []).count,
                  !command.choiceDependencies.contains(id), command.parts.count == 1, command.mergedSource == nil else {
                throw PracticeSyncImportError.unsupportedPayload
            }
        } else if command.keeping != nil || command.compared != nil || command.replacesChoices != nil {
            throw PracticeSyncImportError.unsupportedPayload
        }
        if let merged = command.mergedSource {
            guard !merged.aliases.isEmpty, Set(merged.aliases).count == merged.aliases.count,
                  command.withdrawals.isSuperset(of: merged.aliases), !merged.aliases.contains(command.sourceID),
                  !command.parts.contains(where: { $0.id == merged.baseID }) else {
                throw PracticeSyncImportError.unsupportedPayload
            }
        }
        return command
    }

    func entry(binding: PracticeSyncBinding) throws -> PracticeSyncStoredOperation {
        guard let id = parts.first?.id else { throw PracticeSyncImportError.unsupportedPayload }
        return try PracticeBlackoutSyncWire.entry(self, type: PracticeBlackoutSyncWire.commandType, id: id, binding: binding)
    }

    func payloadJSON() throws -> String {
        try PracticeBlackoutSyncWire.payloadJSON(self)
    }

    func validateTargets(zone: TimeZone, in db: Database) throws {
        guard case .add(let installedSource)? = try TrainerBlockRecords.storedOperation(sourceID, zone: zone, in: db),
              let selected = try? AppointmentTime(civilDate: effectiveDate, minuteOfDay: 720, zone: zone, duration: 1)
        else { throw PracticeSyncImportError.unsupportedPayload }
        let source = try observedSource(installedSource, zone: zone, in: db)
        let occurrence = kind == .restore ? source.skippedOccurrence(on: selected.start) : source.occurrence(on: selected.start)
        guard kind == .choose || occurrence != nil else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        let additions = try parts.compactMap { part -> TrainerBlock? in
            guard case .add(let block) = try part.operation(zone: zone) else { return nil }
            guard block.details.seriesID == source.seriesID else { throw PracticeSyncImportError.unsupportedPayload }
            return block
        }
        var following: [TrainerBlock] = []
        for target in withdrawals.subtracting([sourceID]).subtracting(mergedSource?.aliases ?? []) {
            guard source.recurrence != nil,
                  case .add(let later)? = try TrainerBlockRecords.storedOperation(target, zone: zone, in: db),
                  later.seriesID == source.seriesID, later.civilDate >= effectiveDate else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            following.append(later)
        }
        switch kind {
        case .choose:
            guard let compared, let keeping, additions.isEmpty, following.isEmpty,
                  try compared.allSatisfy({ id in
                      guard let choice = try Self.stored(id, zone: zone, in: db) else { return false }
                      return choice.kind != .choose && choice.withdrawals.contains(sourceID)
                  }), compared.contains(keeping),
                  try (replacesChoices ?? []).allSatisfy({ id in
                      guard let choice = try Self.stored(id, zone: zone, in: db) else { return false }
                      return choice.kind == .choose && choice.sourceID == sourceID
                  }) else { throw PracticeSyncImportError.unsupportedPayload }
        case .skip, .restore:
            guard following.isEmpty, source.recurrence != nil, additions.count == 1, let replacement = additions.first else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            var details = source.details
            details.seriesID = source.seriesID
            if kind == .restore { details.skippedDates.removeAll { $0 == effectiveDate } }
            else { details.skippedDates = (details.skippedDates + [effectiveDate]).sorted() }
            guard replacement.civilDate == source.civilDate, replacement.localMinutes == source.localMinutes,
                  replacement.details == details else { throw PracticeSyncImportError.unsupportedPayload }
        case .remove:
            guard source.recurrence == nil, additions.isEmpty, following.isEmpty else {
                throw PracticeSyncImportError.unsupportedPayload
            }
        case .edit, .end:
            let keepsPrefix = source.recurrence != nil && source.civilDate < effectiveDate
            let expectedCount = (keepsPrefix ? 1 : 0) + (kind == .edit ? 1 : 0)
            guard additions.count == expectedCount, kind == .edit || source.recurrence != nil || mergedSource != nil else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            if keepsPrefix {
                var details = source.details
                details.seriesID = source.seriesID
                details.endsBefore = effectiveDate
                guard let prefix = additions.last, prefix.civilDate == source.civilDate,
                      prefix.localMinutes == source.localMinutes, prefix.details == details else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
            }
            if kind == .edit, source.recurrence != nil, let replacement = additions.first {
                let expectedSkips = Set(([source] + following).flatMap(\.details.skippedDates)
                    .filter { $0 >= effectiveDate && $0 != replacement.civilDate }).sorted()
                guard replacement.civilDate >= effectiveDate, replacement.details.skippedDates == expectedSkips else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
            }
        }
    }

    func observedSource(_ source: TrainerBlock, zone: TimeZone, in db: Database, visited: Set<UUID> = []) throws -> TrainerBlock {
        guard let mergedSource else { return source }
        guard !visited.contains(mergedSource.baseID),
              case .add(let base)? = try TrainerBlockRecords.storedOperation(mergedSource.baseID, zone: zone, in: db) else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        var generatingCommands: [PracticeBlackoutCommandWire] = []
        let versions = try ([sourceID] + mergedSource.aliases).map { id in
            guard case .add(let value)? = try TrainerBlockRecords.storedOperation(id, zone: zone, in: db),
                  let owner = try UUID.fetchOne(db, sql: "SELECT blackout_command_id FROM trainer_block_op WHERE id = ?", arguments: [id]),
                  let command = try Self.stored(owner, zone: zone, in: db), command.sourceID == mergedSource.baseID,
                  command.kind != .choose else { throw PracticeSyncImportError.unsupportedPayload }
            generatingCommands.append(command)
            return value
        }
        guard let related = generatingCommands.first,
              generatingCommands.allSatisfy({ $0.mergedSource == related.mergedSource }),
              let original = try? related.observedSource(base, zone: zone, in: db, visited: visited.union([mergedSource.baseID])),
              let result = try? PracticeBlackoutCommandProjection.combine(versions, from: original, zone: zone) else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        return result
    }

    static func stored(_ id: UUID, zone: TimeZone, in db: Database) throws -> Self? {
        try String.fetchOne(db, sql: "SELECT blackout_command FROM trainer_block_op WHERE id = ?", arguments: [id])
            .map { try decode($0, id: id, zone: zone) }
    }
}
