import Foundation
import GRDB
import SlotItDomain

public struct BlackoutSyncConflict: Equatable, Identifiable, Sendable {
    public struct Option: Equatable, Identifiable, Sendable {
        public enum OccurrenceChange: Equatable, Sendable { case skip(String), restore(String) }

        public let id: UUID
        public let blocks: [TrainerBlock]
        public let occurrenceChange: OccurrenceChange?
    }

    public let id: UUID
    public let original: TrainerBlock
    public let options: [Option]
    public let comparedChoices: Set<UUID>
    let comparedBranches: Set<UUID>
}

struct PracticeBlackoutCommandProjection {
    struct MergedScope: Equatable {
        let baseID: UUID
        let aliasIDs: Set<UUID>

        var wire: PracticeBlackoutCommandWire.MergedSource {
            .init(baseID: baseID, aliases: aliasIDs.sorted { $0.uuidString < $1.uuidString })
        }
    }

    private struct Command {
        let id: UUID
        let wire: PracticeBlackoutCommandWire

        var occurrenceChange: BlackoutSyncConflict.Option.OccurrenceChange? {
            switch wire.kind {
            case .skip: .skip(wire.effectiveDate)
            case .restore: .restore(wire.effectiveDate)
            default: nil
            }
        }
    }

    let active: [TrainerBlock]
    let conflicts: [BlackoutSyncConflict]
    let mergedScopes: [UUID: MergedScope]

    init(blocks: [TrainerBlock], zone: TimeZone, in db: Database) throws {
        let commands: [Command] = try Row.fetchAll(db, sql: """
            SELECT id, blackout_command FROM trainer_block_op WHERE blackout_command IS NOT NULL ORDER BY id
            """).map { row in
                let id: UUID = try row.decode(forColumn: "id")
                return try Command(id: id, wire: PracticeBlackoutCommandWire.decode(row["blackout_command"], id: id, zone: zone))
            }
        let edits = commands.filter { $0.wire.kind != .choose }
        let choices = Dictionary(grouping: commands.filter { $0.wire.kind == .choose }, by: \.wire.sourceID)
        let blocksByID = Dictionary(uniqueKeysWithValues: blocks.map { ($0.id, $0) })
        let editsByTarget = Dictionary(grouping: edits.flatMap { command in
            command.wire.withdrawals.map { (target: $0, command: command) }
        }, by: \.target)
        var hidden: Set<UUID> = []
        var reviews: [BlackoutSyncConflict] = []
        var compared: Set<Set<UUID>> = []
        var merged: [UUID: TrainerBlock] = [:]
        var mergedScopes: [UUID: MergedScope] = [:]

        for (source, candidates) in editsByTarget.sorted(by: { $0.key.uuidString < $1.key.uuidString }) {
            guard candidates.count > 1 else { continue }
            let branches = Set(candidates.map(\.command.id))
            let primarySources = Set(candidates.map(\.command.wire.sourceID))
            if primarySources.count == 1, !primarySources.contains(source) { continue }
            guard compared.insert(branches).inserted else { continue }
            guard case .add(let original)? = try TrainerBlockRecords.storedOperation(source, zone: zone, in: db) else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            let received = choices[source, default: []]
            let superseded = Set(received.flatMap { $0.wire.replacesChoices ?? [] })
            let terminal = received.filter { !superseded.contains($0.id) }
            let selected = Set(terminal.compactMap(\.wire.keeping))
            let covered = Set(terminal.flatMap { $0.wire.compared ?? [] })
            var visible: [BlackoutSyncConflict.Option] = []
            var keptBlocks: Set<UUID> = []
            var removedBlocks: Set<UUID> = []
            for candidate in candidates {
                let memberIDs = Self.liveBlocks(of: candidate.command, blocksByID: blocksByID, editsByTarget: editsByTarget)
                if selected.count == 1, covered.contains(candidate.command.id), !selected.contains(candidate.command.id) {
                    removedBlocks.formUnion(memberIDs)
                } else {
                    keptBlocks.formUnion(memberIDs)
                    visible.append(.init(id: candidate.command.id, blocks: memberIDs.compactMap { blocksByID[$0] }.sorted(by: Self.order),
                        occurrenceChange: candidate.command.occurrenceChange))
                }
            }
            hidden.formUnion(removedBlocks.subtracting(keptBlocks))
            guard visible.count > 1, let first = visible.first else { continue }
            let sharedBlocks = visible.dropFirst().reduce(Set(first.blocks.map(\.id))) { shared, option in
                shared.intersection(option.blocks.map(\.id))
            }
            let differing = visible.map { option in
                BlackoutSyncConflict.Option(id: option.id, blocks: option.blocks.filter { !sharedBlocks.contains($0.id) },
                                            occurrenceChange: option.occurrenceChange)
            }
            if differing.allSatisfy({ $0.blocks.isEmpty }) { continue }
            let direct = candidates.allSatisfy { candidate in
                let parts = Set(candidate.command.wire.parts.map(\.id))
                guard candidate.command.wire.sourceID == source else { return false }
                return differing.first { $0.id == candidate.command.id }.map { $0.blocks.allSatisfy { parts.contains($0.id) } } == true
            }
            let actions = Set(candidates.map(\.command.wire.kind))
            let dates = Set(candidates.map(\.command.wire.effectiveDate))
            let scopes = candidates.map(\.command.wire.mergedSource)
            let updatesSkippedDates = actions.isSubset(of: [.skip, .restore])
            let amendments = candidates.map(\.command.wire).filter { $0.kind == .skip || $0.kind == .restore }
            let singleStructuralAction = actions.isSubset(of: [.edit, .skip, .restore]) || actions.isSubset(of: [.end, .skip, .restore])
            let revisesOneSegment = singleStructuralAction && !amendments.isEmpty &&
                differing.allSatisfy { $0.blocks.count == 1 }
            if terminal.isEmpty, direct, let author = candidates.first?.command.wire,
               updatesSkippedDates || revisesOneSegment || (actions.count == 1 && dates.count == 1),
               scopes.allSatisfy({ $0 == author.mergedSource }), let segmentOrder = differing.first?.blocks.indices,
               differing.allSatisfy({ $0.blocks.indices == segmentOrder }) {
                let segments = segmentOrder.map { index in differing.map { $0.blocks[index] }.sorted(by: Self.order) }
                if let base = try? author.observedSource(original, zone: zone, in: db),
                   let combined = try? segments.map({ try Self.combine($0, from: base, zone: zone) }),
                   amendments.allSatisfy({ Self.keepsAmendment($0, in: combined, zone: zone) }) {
                    for (block, alternatives) in zip(combined, segments) {
                        let aliases = Set(alternatives.map(\.id)).subtracting([block.id])
                        merged[block.id] = block
                        mergedScopes[block.id] = MergedScope(baseID: source, aliasIDs: aliases)
                        hidden.formUnion(aliases)
                    }
                    continue
                }
            }
            reviews.append(.init(id: source, original: original,
                options: visible.sorted { $0.id.uuidString < $1.id.uuidString },
                comparedChoices: Set(terminal.map(\.id)), comparedBranches: branches))
        }
        self.active = blocks.filter { !hidden.contains($0.id) }.map { merged[$0.id] ?? $0 }.sorted(by: Self.order)
        self.conflicts = reviews
        self.mergedScopes = mergedScopes
    }

    private static func keepsAmendment(_ command: PracticeBlackoutCommandWire, in blocks: [TrainerBlock], zone: TimeZone) -> Bool {
        guard let date = try? AppointmentTime(civilDate: command.effectiveDate, minuteOfDay: 720, zone: zone, duration: 1)
        else { return false }
        return blocks.contains { block in
            if command.kind == .restore { return block.occurrence(on: date.start) != nil }
            return block.skippedOccurrence(on: date.start) != nil
        }
    }

    static func combine(_ blocks: [TrainerBlock], from base: TrainerBlock, zone: TimeZone) throws -> TrainerBlock {
        guard let first = blocks.first, blocks.allSatisfy({ $0.details.seriesID == base.seriesID }) else {
            throw BlackoutError.conflictingChanges
        }
        let civilDate = try merged(base.civilDate, blocks.map(\.civilDate))
        let localMinutes = try merged(base.localMinutes, blocks.map(\.localMinutes))
        var details = base.details
        details.seriesID = base.seriesID
        details.title = try merged(base.title, blocks.map(\.title))
        details.lastDate = try merged(base.lastDate, blocks.map(\.lastDate))
        details.recurrence = try merged(base.recurrence, blocks.map(\.recurrence))
        details.endsBefore = try merged(base.details.endsBefore, blocks.map(\.details.endsBefore))
        guard details.endsBefore.map({ $0 > civilDate }) != false else { throw BlackoutError.conflictingChanges }
        let baseSkips = Set(base.details.skippedDates)
        let added = Set(blocks.flatMap { Set($0.details.skippedDates).subtracting(baseSkips) })
        let removed = Set(blocks.flatMap { baseSkips.subtracting($0.details.skippedDates) })
        details.skippedDates = baseSkips.union(added).subtracting(removed).filter { $0 >= civilDate }.sorted()
        details.recordedAt = blocks.contains { $0.details.recordedAt == nil } ? nil : blocks.compactMap(\.details.recordedAt).min()
        return try TrainerBlock(id: first.id, civilDate: civilDate, localMinutes: localMinutes, zone: zone, details: details)
    }

    private static func merged<Value: Equatable>(_ base: Value, _ values: [Value]) throws -> Value {
        let written = values.filter { $0 != base }
        guard let value = written.first else { return base }
        guard written.allSatisfy({ $0 == value }) else { throw BlackoutError.conflictingChanges }
        return value
    }

    private static func liveBlocks(of root: Command, blocksByID: [UUID: TrainerBlock],
                                   editsByTarget: [UUID: [(target: UUID, command: Command)]]) -> Set<UUID> {
        var result: Set<UUID> = []
        var remaining = [root]
        var seen: Set<UUID> = []
        while let command = remaining.popLast() {
            guard seen.insert(command.id).inserted else { continue }
            for part in command.wire.parts where part.payload.block != nil {
                if blocksByID[part.id] != nil { result.insert(part.id) }
                else { remaining.append(contentsOf: editsByTarget[part.id, default: []].map(\.command)) }
            }
        }
        return result
    }

    private static func order(_ lhs: TrainerBlock, _ rhs: TrainerBlock) -> Bool {
        (lhs.civilDate, lhs.localMinutes.lowerBound, lhs.id.uuidString) <
            (rhs.civilDate, rhs.localMinutes.lowerBound, rhs.id.uuidString)
    }
}
