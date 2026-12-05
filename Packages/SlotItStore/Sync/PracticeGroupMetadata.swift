import CryptoKit
import Foundation
import GRDB
import SlotItDomain

public enum GroupMetadataField: String, Codable, CaseIterable, Sendable {
    case name, duration, members
}

public struct GroupMetadataReview: Equatable, Sendable {
    public struct FieldReview: Equatable, Identifiable, Sendable {
        public struct Option: Equatable, Identifiable, Sendable {
            public enum Value: Equatable, Sendable {
                case name(String?), duration(Int), members([UUID])
                case groupDisposition(members: [UUID], ownerID: UUID?, cutoffs: Int = 0, cancellations: Int = 0)
            }

            public struct DisbandDetails: Equatable, Sendable {
                public struct Cutoff: Equatable, Sendable {
                    public let standingID: UUID
                    public let effectiveDate: String
                }

                public struct Cancellation: Equatable, Sendable {
                    public let appointmentID: UUID
                    public let time: AppointmentTime
                }

                public let cutoffs: [Cutoff]
                public let cancellations: [Cancellation]
                public let hasStartedVisit: Bool
            }

            public let id: UUID
            public let sourceIDs: [UUID]
            public let value: Value
            public var disbandDetails: DisbandDetails? = nil
        }

        public let field: GroupMetadataField
        public let options: [Option]
        public let observedHeads: Set<UUID>
        public var id: GroupMetadataField { field }
    }

    public let groupID: UUID
    public let defaults: GroupDefaults
    public let fields: [FieldReview]
}

struct GroupMetadataChoice: Equatable, Codable {
    let field: GroupMetadataField
    let source: UUID
    let reviewed: [UUID]
    var disbandCredit: GroupDisbandCreditChoice? = nil
}

struct GroupDisbandCreditChoice: Equatable, Codable {
    let disbandID: UUID
    let credit: GroupDisbandCredit
    var otherDisbands: [UUID]? = nil

    private enum CodingKeys: String, CodingKey {
        case disbandID, credit
        case otherDisbands = "equivalentDisbands"
    }

    var observedDisbands: Set<UUID> { Set([disbandID] + (otherDisbands ?? [])) }

    var hasCanonicalDisbands: Bool {
        otherDisbands.map { disbands in
            disbands == Set(disbands).sorted(by: GroupMetadataHistory.less) &&
            !disbands.contains(disbandID)
        } ?? true
    }
}

struct GroupMetadataHistory {
    typealias Revision = PracticeGroupSync.Revision

    struct Structure: Equatable {
        let planID: UUID?
        let ownerID: UUID?
        let members: [Revision.Member]

        init(_ revision: Revision) {
            planID = revision.defaults.planID
            ownerID = revision.ownerID
            members = revision.members
        }
    }

    private enum Field: Hashable {
        case metadata(GroupMetadataField), structure

        init(_ field: GroupMetadataField) { self = field == .members ? .structure : .metadata(field) }
    }
    private enum Value: Equatable {
        case name(String?), duration(Int), structure(Structure)
    }
    private typealias Graph = RevisionFieldProjection<Field, Value>

    let root: UUID
    let revisions: [UUID: Revision]
    private let graph: Graph

    struct DisbandReview: Equatable {
        let active: UUID
        let alternatives: [[UUID]]

        var disbands: [UUID] { alternatives.joined().sorted(by: GroupMetadataHistory.less) }
        var sources: [UUID] { (disbands + [active]).sorted(by: GroupMetadataHistory.less) }
        var hasDifferentEffects: Bool { alternatives.count > 1 }

        func evidenceSource(for selected: UUID) -> UUID? {
            if selected == active { return alternatives.first?.first }
            return alternatives.compactMap(\.first).first { $0 == selected }
        }
    }

    init(revisions: [UUID: Revision]) throws {
        let roots = revisions.filter { $0.value.parents.isEmpty }
        guard roots.count == 1, let root = roots.keys.first,
              revisions.values.allSatisfy({ $0.parents.isSubset(of: revisions.keys) })
        else { throw PracticeSyncImportError.unsupportedPayload }
        self.root = root
        self.revisions = revisions
        let fields = GroupMetadataField.allCases.map(Field.init)
        var graph = Graph(fields: fields)
        for id in try PracticeLedgerSyncReplay.order(revisions.mapValues(\.parents)) {
            guard let revision = revisions[id] else { throw PracticeSyncImportError.unsupportedPayload }
            let frontier = graph.frontier(for: revision.parents)
            let values = Self.values(revision)
            if let choice = revision.metadataChoice {
                let field = Field(choice.field)
                let alternatives = graph.alternatives(for: field, in: frontier)
                let ordinary = alternatives.count > 1 && choice.reviewed == frontier[field].sorted(by: Self.less) &&
                    (field != .structure || Self.supportsRosterReview(frontier[.structure], in: revisions)) &&
                    alternatives.contains(where: { $0.first == choice.source })
                let compared = choice.disbandCredit.flatMap { evidence in
                    Self.disbandReview(for: evidence.credit.observations, heads: revision.parents,
                                       graph: graph, revisions: revisions, root: root)
                }
                let synthetic = field == .structure && compared?.evidenceSource(for: choice.source) == choice.disbandCredit?.disbandID &&
                    compared.map { Set($0.disbands) } == choice.disbandCredit?.observedDisbands && compared?.sources == choice.reviewed
                let latestComparison = compared?.disbands.compactMap { revisions[$0]?.disband?.recordedAt }.max()
                if synthetic, let latestComparison, let disband = revisions[choice.source]?.disband,
                   try disband.reviewDetails(asOf: latestComparison).hasStartedVisit {
                    throw PracticeSyncImportError.unsupportedPayload
                }
                guard ordinary || synthetic,
                      choice.disbandCredit.map({ evidence in
                          let closes = Self.disbandSources(for: choice.source, in: revisions).contains(evidence.disbandID)
                          return evidence.hasCanonicalDisbands && (synthetic || evidence.otherDisbands == nil) &&
                              evidence.credit.isCanonical && (compared?.hasDifferentEffects == true || !evidence.credit.sources.isEmpty) &&
                              (closes || synthetic) && revisions[evidence.disbandID]?.disband?.credit != nil
                      }) != false
                else { throw PracticeSyncImportError.unsupportedPayload }
                for key in fields {
                    let source = key == field ? choice.source : graph.source(for: key, in: frontier, root: root)
                    guard let prior = revisions[source], values[key] == Self.values(prior)[key]
                    else { throw PracticeSyncImportError.unsupportedPayload }
                }
            } else if revision.rosterEvidence?.kind == .merge {
                guard let merge = GroupRosterEvidence.merge(revision.parents, in: revisions),
                      merge.id == id, merge.revision == revision else { throw PracticeSyncImportError.unsupportedPayload }
            } else if !revision.parents.isEmpty {
                guard fields.allSatisfy({ graph.alternatives(for: $0, in: frontier).count <= 1 })
                else { throw PracticeSyncImportError.unsupportedPayload }
                if let evidence = revision.rosterEvidence, evidence.kind != .merge,
                   !GroupRosterEvidence.validatesOrdinaryEdit(revision, in: revisions) { throw PracticeSyncImportError.unsupportedPayload }
            }
            graph.append(id, parents: revision.parents, values: values,
                         writing: revision.metadataChoice.map { [Field($0.field)] })
        }
        self.graph = graph
    }

    init(groupID: UUID, in db: Database) throws {
        let ids = try UUID.fetchAll(db, sql: "SELECT id FROM client_group_revision WHERE group_id = ?", arguments: [groupID])
        let pairs = try ids.map { id -> (UUID, Revision) in
            guard let revision = try PracticeGroupSync.stored(id, in: db) else { throw PracticeSyncImportError.unsupportedPayload }
            return (id, revision)
        }
        try self.init(revisions: Dictionary(uniqueKeysWithValues: pairs))
    }

    var heads: Set<UUID> { Set(revisions.keys).subtracting(revisions.values.flatMap(\.parents)) }

    func projectedStructure(for heads: Set<UUID>) -> Structure? {
        let frontier = graph.frontier(for: heads)
        guard graph.alternatives(for: .structure, in: frontier).count <= 1,
              let revision = revisions[graph.source(for: .structure, in: frontier, root: root)] else { return nil }
        return Structure(revision)
    }

    func visibleStructure(for heads: Set<UUID>) -> Structure? {
        visibleStructureSource(for: heads).flatMap { revisions[$0] }.map(Structure.init)
    }

    func visibleStructureSource(for heads: Set<UUID>) -> UUID? {
        let frontier = graph.frontier(for: heads)
        guard graph.alternatives(for: .structure, in: frontier).count <= 1 ||
                Self.supportsRosterReview(frontier[.structure], in: revisions) else { return nil }
        return graph.source(for: .structure, in: frontier, root: root)
    }

    private static func supportsRosterReview(_ writers: Set<UUID>, in revisions: [UUID: Revision]) -> Bool {
        GroupRosterEvidence.exceedsCapacity(writers, in: revisions) ||
            GroupRosterEvidence.descendantAdditionsExceedCapacity(writers, in: revisions) ||
            GroupRosterEvidence.mergedRosterAndLateAdditionExceedCapacity(writers, in: revisions) ||
            GroupRosterEvidence.removesProposedOwner(writers, in: revisions) ||
            supportsDisbandReview(writers, in: revisions) ||
            (writers.count > 1 && writers.allSatisfy { revisions[$0]?.metadataChoice?.field == .members })
    }

    var hasDescendantRosterReview: Bool {
        GroupRosterEvidence.descendantAdditionsExceedCapacity(graph.frontier(for: heads)[.structure], in: revisions)
    }

    var hasMergedRosterDescendantReview: Bool {
        GroupRosterEvidence.mergedRosterAndLateAdditionExceedCapacity(graph.frontier(for: heads)[.structure], in: revisions)
    }

    func hasDisbandRosterReview() -> Bool {
        Self.supportsDisbandReview(graph.frontier(for: heads)[.structure], in: revisions)
    }

    private static func supportsDisbandReview(_ writers: Set<UUID>, in revisions: [UUID: Revision]) -> Bool {
        let branches = writers.compactMap { revisions[$0] }
        guard branches.count == 2,
              let closed = branches.first(where: { $0.disband?.creditAssignments.isEmpty == true }),
              let active = branches.first(where: { !$0.members.isEmpty && $0.metadataChoice == nil }),
              closed.parents.count == 1, let common = closed.predecessorID
        else { return false }
        // The later roster must descend from the active roster the disband
        // reviewed. A separate reopening cannot supply this history.
        var pending = Array(active.parents)
        var seen: Set<UUID> = []
        while let id = pending.popLast() {
            guard seen.insert(id).inserted, let revision = revisions[id], !revision.members.isEmpty else { continue }
            if id == common { return true }
            guard revision.metadataChoice?.field != .members else { continue }
            pending.append(contentsOf: revision.parents)
        }
        return false
    }

    func originalDisband(for source: UUID) -> GroupDisbandEffects? {
        originalDisbandID(for: source).flatMap { revisions[$0]?.disband }
    }

    func originalDisbandID(for source: UUID) -> UUID? {
        let ids = Self.disbandSources(for: source, in: revisions)
        return ids.count == 1 ? ids.first : nil
    }

    func disbandProjection() -> (active: Set<UUID>, held: Set<UUID>) {
        let alternatives = graph.alternatives(for: .structure, in: graph.frontier(for: heads))
        let compared = Set(alternatives.joined().flatMap { Self.disbandSources(for: $0, in: revisions) })
        return alternatives.count > 1 ? ([], compared) : (compared, [])
    }

    func disbandReview(for observations: Set<GroupDisbandCredit.Observation>) -> DisbandReview? {
        Self.disbandReview(for: observations, heads: heads, graph: graph, revisions: revisions, root: root)
    }

    private static func disbandReview(for observations: Set<GroupDisbandCredit.Observation>, heads: Set<UUID>, graph: Graph,
                                      revisions: [UUID: Revision], root: UUID) -> DisbandReview? {
        guard let comparison = Self.disbandComparison(for: heads, graph: graph, revisions: revisions, root: root) else { return nil }
        if comparison.hasDifferentEffects { return comparison }
        let closure = graph.frontier(for: heads)[.structure].compactMap { revisions[$0]?.metadataChoice?.disbandCredit }
        // A single decision must have observed the credit it closes. Opposing
        // allocations can arrive with two distinct closure proofs.
        let candidates = Set(comparison.disbands)
        if candidates.allSatisfy({ id in
            revisions[id]?.disband?.credit.map { observations.isSubset(of: $0.observations) } == true
        }) || closure.contains(where: {
            candidates.isSubset(of: $0.observedDisbands) && observations.isSubset(of: $0.credit.observations)
        }) { return nil }
        return comparison
    }

    private static func disbandComparison(for heads: Set<UUID>, graph: Graph, revisions: [UUID: Revision], root: UUID)
        -> DisbandReview? {
        let structures = graph.alternatives(for: .structure, in: graph.frontier(for: heads))
        guard structures.count == 1, let sources = structures.first else { return nil }
        let ids = Set(sources.flatMap { disbandSources(for: $0, in: revisions) }).sorted(by: less)
        guard let id = ids.first, let original = revisions[id], original.disband?.credit != nil else { return nil }
        let frontier = graph.frontier(for: original.parents)
        let active = graph.source(for: .structure, in: frontier, root: root)
        guard revisions[active]?.members.isEmpty == false else { return nil }
        let effects = ids.compactMap { id -> (id: UUID, disband: GroupDisbandEffects)? in
            guard let revision = revisions[id], let disband = revision.disband, disband.credit != nil,
                  graph.source(for: .structure, in: graph.frontier(for: revision.parents), root: root) == active else { return nil }
            return (id, disband)
        }
        guard effects.count == ids.count else { return nil }
        if let covering = effects.first(where: { candidate in
            effects.allSatisfy { (try? candidate.disband.includesCalendarEffects(of: $0.disband)) == true }
        }) {
            return .init(active: active, alternatives: [[covering.id] + ids.filter { $0 != covering.id }])
        }
        var alternatives: [[UUID]] = []
        for candidate in effects {
            if let index = alternatives.firstIndex(where: { option in
                guard let first = option.first, let disband = revisions[first]?.disband else { return false }
                return (try? candidate.disband.hasSameCalendarEffects(as: disband)) == true
            }) {
                alternatives[index].append(candidate.id)
            } else {
                alternatives.append([candidate.id])
            }
        }
        return .init(active: active, alternatives: alternatives)
    }

    private static func disbandSources(for id: UUID, in revisions: [UUID: Revision]) -> Set<UUID> {
        guard let revision = revisions[id], revision.members.isEmpty else { return [] }
        if revision.disband != nil { return [id] }
        if let choice = revision.metadataChoice, choice.field == .members {
            return disbandSources(for: choice.source, in: revisions)
        }
        return Set(revision.parents.flatMap { disbandSources(for: $0, in: revisions) })
    }

    func structureSources(for heads: Set<UUID>) -> Set<UUID> {
        let frontier = graph.frontier(for: heads)
        if graph.alternatives(for: .structure, in: frontier).count > 1,
           let source = visibleStructureSource(for: heads) { return [source] }
        return Set(graph.alternatives(for: .structure, in: frontier).first ?? [root])
    }

    func projectedDefaults(for heads: Set<UUID>, choosing choice: GroupMetadataChoice? = nil) throws -> GroupDefaults {
        let frontier = graph.frontier(for: heads)
        func value(_ field: GroupMetadataField) throws -> GroupDefaults {
            let key = Field.metadata(field)
            let id = choice?.field == field ? choice?.source : graph.source(for: key, in: frontier, root: root)
            guard let id, let revision = revisions[id] else { throw PracticeSyncImportError.unsupportedPayload }
            return revision.defaults
        }
        let structure = choosingChoiceStructure(choice) ?? visibleStructure(for: heads)
        guard let structure else { throw PracticeSyncImportError.unsupportedPayload }
        return try GroupDefaults(planID: structure.planID, duration: value(.duration).duration, name: value(.name).name)
    }

    private func choosingChoiceStructure(_ choice: GroupMetadataChoice?) -> Structure? {
        guard let choice, choice.field == .members, let revision = revisions[choice.source] else { return nil }
        return Structure(revision)
    }

    func review(for groupID: UUID, creditObservations: Set<GroupDisbandCredit.Observation> = [], now: Date = .distantPast) throws -> GroupMetadataReview {
        let heads = self.heads
        let frontier = graph.frontier(for: heads)
        let fields = try GroupMetadataField.allCases.compactMap { field -> GroupMetadataReview.FieldReview? in
            if field == .members, let compared = disbandReview(for: creditObservations) {
                let latest = max(now, compared.disbands.compactMap { revisions[$0]?.disband?.recordedAt }.max() ?? now)
                let options = try (compared.alternatives + [[compared.active]]).compactMap { sources -> GroupMetadataReview.FieldReview.Option? in
                    guard let id = sources.first, let revision = revisions[id] else { return nil }
                    let effects = revision.disband
                    return try .init(id: id, sourceIDs: sources.sorted(by: Self.less),
                        value: .groupDisposition(members: revision.members.map(\.clientID), ownerID: revision.ownerID,
                                                 cutoffs: effects?.ends.count ?? 0, cancellations: effects?.cancellations.count ?? 0),
                        disbandDetails: effects.map { try $0.reviewDetails(asOf: latest) })
                }
                return .init(field: field, options: options, observedHeads: heads)
            }
            let alternatives = graph.alternatives(for: Field(field), in: frontier)
            guard alternatives.count > 1, field != .members || Self.supportsRosterReview(frontier[.structure], in: revisions) else { return nil }
            let comparingDisband = field == .members && alternatives.contains { sources in
                sources.first.flatMap { revisions[$0] }?.members.isEmpty == true
            }
            let comparingOwners = field == .members && Set(alternatives.map { sources in
                sources.first.flatMap { revisions[$0]?.ownerID }
            }).count > 1
            let options = try alternatives.compactMap { sources -> GroupMetadataReview.FieldReview.Option? in
                guard let id = sources.first, let revision = revisions[id] else { return nil }
                let disband = comparingDisband ? originalDisband(for: id) : nil
                let value: GroupMetadataReview.FieldReview.Option.Value = switch field {
                case .name: .name(revision.defaults.name)
                case .duration: .duration(revision.defaults.duration)
                case .members where comparingDisband || comparingOwners:
                    .groupDisposition(members: revision.members.map(\.clientID), ownerID: revision.ownerID,
                                      cutoffs: disband?.ends.count ?? 0, cancellations: disband?.cancellations.count ?? 0)
                case .members:
                    .members(revision.members.map(\.clientID))
                }
                return try .init(id: id, sourceIDs: sources, value: value,
                                 disbandDetails: disband.map { try $0.reviewDetails(asOf: now) })
            }
            return .init(field: field, options: options, observedHeads: heads)
        }
        return .init(groupID: groupID, defaults: try projectedDefaults(for: heads), fields: fields)
    }

    static func token(for groupID: UUID, heads: Set<UUID>) -> UUID {
        if heads.count == 1, let head = heads.first { return head }
        let inputs = "group:\(groupID):" + heads.map(\.uuidString).sorted().joined()
        var bytes = Array(SHA256.hash(data: Data(inputs.utf8)).prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x80
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
                           bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }

    private static func values(_ revision: Revision) -> [Field: Value] {
        [.metadata(.name): .name(revision.defaults.name), .metadata(.duration): .duration(revision.defaults.duration),
         .structure: .structure(Structure(revision))]
    }

    static func less(_ first: UUID, _ second: UUID) -> Bool { first.uuidString < second.uuidString }
}
