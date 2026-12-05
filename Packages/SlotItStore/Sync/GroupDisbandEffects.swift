import Foundation
import GRDB
import SlotItDomain

struct GroupDisbandCredit: Codable, Equatable {
    enum Observation: Hashable {
        case operation(UUID)
        case assignment(kept: Set<UUID>, compared: Set<UUID>)
    }

    private struct AssignmentChoice: Codable, Equatable {
        let id: UUID
        let kept: UUID
        let compared: [UUID]
        let keptSet: [UUID]?

        init(id: UUID, choice: GroupCreditAssignmentDecision) {
            self.id = id
            kept = choice.keptAssignmentID
            compared = choice.assignmentIDs.sorted(by: GroupMetadataHistory.less)
            keptSet = choice.keptAssignmentIDs.count > 1 ? choice.keptAssignmentIDs.sorted(by: GroupMetadataHistory.less) : nil
        }

        var effect: Observation { .assignment(kept: Set(keptSet ?? [kept]), compared: Set(compared)) }
    }

    let sources: [UUID]
    let assignments: [UUID]
    private var observedAllocations: [UUID]? = nil
    private var attendanceReleases: [UUID]? = nil
    private var assignmentChoices: [AssignmentChoice]? = nil

    static func capture(groupID: UUID, entries: [LedgerEntry], applied: Set<UUID>) -> Self {
        let purchases = sourcesByGroup(entries)[groupID, default: []]
        let assignments = entries.filter { entry in
            guard case .packageCreditMove(let move) = entry.fact else { return false }
            return move.sourceGroupID == groupID
        }.map(\.id)
        let choices = assignmentChoicesByGroup(entries)[groupID, default: []].sorted { GroupMetadataHistory.less($0.id, $1.id) }
        return .init(sources: purchases.sorted(by: GroupMetadataHistory.less),
                     assignments: assignments.filter(applied.contains).sorted(by: GroupMetadataHistory.less),
                     observedAllocations: assignments.sorted(by: GroupMetadataHistory.less),
                     attendanceReleases: releasesByGroup(entries)[groupID, default: []].sorted(by: GroupMetadataHistory.less),
                     assignmentChoices: choices.isEmpty ? nil : choices)
    }

    private static func sourcesByGroup(_ entries: [LedgerEntry]) -> [UUID: Set<UUID>] {
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var roots: [UUID: UUID] = [:]
        var groups: [UUID: Set<UUID>] = [:]
        for entry in entries {
            guard entry.clientID == nil, case .groupPurchase(let purchase) = entry.fact else { continue }
            roots[entry.id] = purchase.groupID
            groups[purchase.groupID, default: []].insert(entry.id)
        }
        for entry in entries {
            // A date choice carries a receipt draft without writing its quantity or package.
            guard case .reviseGroupPurchase(let revision) = entry.fact, let group = roots[revision.purchaseID],
                  revision.keptScope != .date, let purchase = revision.purchase else { continue }
            let predecessors = revision.predecessors.isEmpty ? [revision.purchaseID] : revision.predecessors
            let affectsCredit = predecessors.contains { id in
                let preceding: GroupPackagePurchase? = switch byID[id]?.fact {
                case .groupPurchase(let original): original
                case .reviseGroupPurchase(let saved): saved.purchase
                default: nil
                }
                return preceding?.sessions != purchase.sessions || preceding?.package != purchase.package
            }
            if affectsCredit { groups[group, default: []].insert(entry.id) }
        }
        return groups
    }

    static func observationsByGroup(_ entries: [LedgerEntry]) -> [UUID: Set<Observation>] {
        var groups = sourcesByGroup(entries)
        for (group, releases) in releasesByGroup(entries) {
            groups[group, default: []].formUnion(releases)
        }
        for entry in entries {
            guard case .packageCreditMove(let move) = entry.fact, let group = move.sourceGroupID else { continue }
            groups[group, default: []].insert(entry.id)
        }
        var observations = groups.mapValues { Set($0.map(Observation.operation)) }
        for (group, choices) in assignmentChoicesByGroup(entries) {
            observations[group, default: []].formUnion(choices.map(\.effect))
        }
        return observations
    }

    private static func assignmentChoicesByGroup(_ entries: [LedgerEntry]) -> [UUID: [AssignmentChoice]] {
        entries.reduce(into: [:]) { groups, entry in
            if case .resolveGroupCreditAssignment(let choice) = entry.fact {
                groups[choice.groupID, default: []].append(.init(id: entry.id, choice: choice))
            }
        }
    }

    private static func releasesByGroup(_ entries: [LedgerEntry]) -> [UUID: Set<UUID>] {
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        var groups: [UUID: Set<UUID>] = [:]
        for entry in entries {
            guard case .groupAttendance(let operation) = entry.fact,
                  let group = releasedGroup(for: operation, lookup: { byID[$0] }) else { continue }
            groups[group, default: []].insert(entry.id)
        }
        return groups
    }

    static func releasedGroup(for operation: GroupAttendanceOperation, lookup: (UUID) throws -> LedgerEntry?) rethrows -> UUID? {
        guard operation.soloHostID == nil else { return nil }
        for id in operation.predecessors {
            guard case .groupAttendance(let earlier)? = try lookup(id)?.fact,
                  earlier.appointmentID == operation.appointmentID, earlier.roster.id == operation.roster.id,
                  let debit = earlier.decision?.purchaseID, debit != operation.decision?.purchaseID,
                  let source = try lookup(debit), source.clientID == nil,
                  case .groupPurchase(let purchase) = source.fact, purchase.groupID == operation.roster.id else { continue }
            return purchase.groupID
        }
        return nil
    }

    private var observedCredit: [UUID] { sources + (observedAllocations ?? assignments) + (attendanceReleases ?? []) }

    var observedIDs: Set<UUID> {
        Set(observedCredit + (assignmentChoices ?? []).map(\.id))
    }

    var observations: Set<Observation> {
        Set(observedCredit.map(Observation.operation) + (assignmentChoices ?? []).map(\.effect))
    }

    var isCanonical: Bool {
        sources == Set(sources).sorted(by: GroupMetadataHistory.less) &&
        assignments == Set(assignments).sorted(by: GroupMetadataHistory.less) && (observedAllocations.map { observed in
            observed == Set(observed).sorted(by: GroupMetadataHistory.less) && Set(assignments).isSubset(of: observed)
        } ?? true) && Set(sources).isDisjoint(with: observedAllocations ?? assignments) &&
        (attendanceReleases.map { releases in
            releases == Set(releases).sorted(by: GroupMetadataHistory.less) &&
            Set(sources + (observedAllocations ?? assignments)).isDisjoint(with: releases)
        } ?? true) && (assignmentChoices.map { choices in
            let ids = choices.map(\.id)
            return !ids.isEmpty && ids == Set(ids).sorted(by: GroupMetadataHistory.less) &&
                Set(observedCredit).isDisjoint(with: ids) && choices.allSatisfy { choice in
                    choice.compared.contains(choice.kept) && choice.compared == Set(choice.compared).sorted(by: GroupMetadataHistory.less) &&
                        (choice.keptSet.map { kept in
                            kept.count > 1 && kept.first == choice.kept && kept == Set(kept).sorted(by: GroupMetadataHistory.less) &&
                                Set(kept).isSubset(of: choice.compared)
                        } ?? true) &&
                        Set(choice.compared).isSubset(of: Set(observedAllocations ?? assignments))
                }
        } ?? true)
    }

    func dependenciesReady(groupID: UUID, forSend: Bool, in db: Database) throws -> Bool {
        for id in observedIDs {
            guard let record = try PracticeLedgerSyncWire.stored(id, in: db),
                  try !PracticeBookingSync.isQuarantined(id, in: db) else { return false }
            if forSend, try Bool.fetchOne(db, sql: "SELECT EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ?)",
                                          arguments: [id]) == true { return false }
            switch record.entry.fact {
            case .groupPurchase(let purchase) where sources.contains(id) && record.entry.clientID == nil && purchase.groupID == groupID:
                break
            case .reviseGroupPurchase(let revision) where sources.contains(id) && revision.purchase != nil:
                guard let root = try PracticeLedgerSyncWire.stored(revision.purchaseID, in: db), root.entry.clientID == nil,
                      case .groupPurchase(let purchase) = root.entry.fact, purchase.groupID == groupID else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
            case .packageCreditMove(let move) where (observedAllocations ?? assignments).contains(id) && move.sourceGroupID == groupID:
                break
            case .groupAttendance(let operation) where attendanceReleases?.contains(id) == true:
                guard try Self.releasedGroup(for: operation, lookup: { try PracticeLedgerSyncWire.stored($0, in: db)?.entry }) == groupID
                else { throw PracticeSyncImportError.unsupportedPayload }
            case .resolveGroupCreditAssignment(let choice) where choice.groupID == groupID:
                guard assignmentChoices?.contains(.init(id: id, choice: choice)) == true else {
                    throw PracticeSyncImportError.unsupportedPayload
                }
            default:
                throw PracticeSyncImportError.unsupportedPayload
            }
        }
        return true
    }
}

struct GroupDisbandEffects: Codable, Equatable {
    struct RepeatEnd: Codable, Equatable {
        let id: UUID
        let standingID: UUID
        let effectiveDate: String
    }

    struct Cancellation: Codable, Equatable {
        let operation: PracticeSyncOperation
        let confirmations: [UUID]
    }

    let recordedAt: Date
    let ends: [RepeatEnd]
    let cancellations: [Cancellation]
    let creditAssignments: [UUID]
    var credit: GroupDisbandCredit? = nil

    var bookingReceipts: [PracticeSyncOperation] { cancellations.map(\.operation) }
    var effectIDs: [UUID] { ends.map(\.id) + bookingReceipts.map(\.id) }
    var requiresNoFurtherGroupEffects: Bool { ends.isEmpty && cancellations.isEmpty && creditAssignments.isEmpty }

    func hasSameCalendarEffects(as other: Self) throws -> Bool {
        guard ends.count == other.ends.count, cancellations.count == other.cancellations.count else { return false }
        return try includesCalendarEffects(of: other)
    }

    func includesCalendarEffects(of other: Self) throws -> Bool {
        let cutoffs = Dictionary(uniqueKeysWithValues: ends.map { ($0.standingID, $0.effectiveDate) })
        guard other.ends.allSatisfy({ cutoffs[$0.standingID] == $0.effectiveDate }) else { return false }
        let owned = try Dictionary(uniqueKeysWithValues: cancellations.map { cancellation in
            let booking = try PracticeBookingSyncWire.booking(cancellation.operation)
            return (booking.appointmentID, (booking, cancellation.confirmations))
        })
        return try other.cancellations.allSatisfy { cancellation in
            let booking = try PracticeBookingSyncWire.booking(cancellation.operation)
            guard let (compared, confirmations) = owned[booking.appointmentID] else { return false }
            return booking.kind == compared.kind && booking.time == compared.time && booking.clientID == compared.clientID &&
                booking.group == compared.group && booking.reason == compared.reason && booking.predecessors == compared.predecessors &&
                booking.standingSlotID == compared.standingSlotID && booking.occurrenceDate == compared.occurrenceDate &&
                cancellation.confirmations == confirmations
        }
    }

    func reviewDetails(asOf date: Date) throws -> GroupMetadataReview.FieldReview.Option.DisbandDetails {
        let visits = try bookingReceipts.map(PracticeBookingSyncWire.booking).sorted {
            ($0.time.start, $0.appointmentID.uuidString) < ($1.time.start, $1.appointmentID.uuidString)
        }
        return .init(cutoffs: ends.map { .init(standingID: $0.standingID, effectiveDate: $0.effectiveDate) },
                     cancellations: visits.map { .init(appointmentID: $0.appointmentID, time: $0.time) },
                     hasStartedVisit: visits.contains { $0.time.start < date })
    }

    func validate(groupID: UUID, revisionID: UUID, zone: TimeZone) throws {
        let ids = Set(effectIDs)
        guard recordedAt.timeIntervalSince1970.isFinite, ids.count == effectIDs.count, !ids.contains(revisionID),
              creditAssignments == Set(creditAssignments).sorted(by: GroupMetadataHistory.less),
              !creditAssignments.contains(revisionID), ids.isDisjoint(with: creditAssignments),
              credit.map({ $0.isCanonical && $0.assignments == creditAssignments &&
                  ids.isDisjoint(with: $0.observedIDs) && !$0.observedIDs.contains(revisionID) }) != false,
              Set(ends.map(\.standingID)).count == ends.count,
              ends.map(\.standingID) == ends.map(\.standingID).sorted(by: GroupMetadataHistory.less),
              bookingReceipts.map(\.id) == bookingReceipts.map(\.id).sorted(by: GroupMetadataHistory.less)
        else { throw PracticeSyncImportError.unsupportedPayload }
        let firstDate = AppointmentTime.dayKey(recordedAt, in: StandingSlot.weekCalendar(in: zone))
        for end in ends {
            guard end.effectiveDate >= firstDate,
                  (try? AppointmentTime(civilDate: end.effectiveDate, minuteOfDay: 720, zone: zone, duration: 1)) != nil
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
        var visits: Set<UUID> = []
        for item in cancellations {
            let booking = try PracticeBookingSyncWire.booking(item.operation)
            guard booking.kind == .cancel, booking.group?.id == groupID, booking.time.zone == zone,
                  booking.reason == GroupRecords.disbandReason, booking.time.start >= recordedAt,
                  booking.recordedAt >= recordedAt, !booking.predecessors.isEmpty,
                  visits.insert(booking.appointmentID).inserted,
                  item.confirmations == Set(item.confirmations).sorted(by: GroupMetadataHistory.less),
                  ids.isDisjoint(with: booking.predecessors.union(item.confirmations))
            else { throw PracticeSyncImportError.unsupportedPayload }
        }
    }

    func dependenciesReady(groupID: UUID, forSend: Bool, in db: Database) throws -> Bool {
        guard try credit?.dependenciesReady(groupID: groupID, forSend: forSend, in: db) != false else { return false }
        for id in creditAssignments {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT payload, EXISTS(SELECT 1 FROM ledger_outbox WHERE op_id = ledger_op.id) AS pending
                FROM ledger_op WHERE id = ?
                """, arguments: [id]) else { return false }
            let entry = try JSONDecoder().decode(LedgerEntry.self, from: row["payload"])
            guard entry.id == id, case .packageCreditMove(let move) = entry.fact, move.sourceGroupID == groupID else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            if forSend && (row["pending"] as Bool) { return false }
            if try PracticeBookingSync.isQuarantined(id, in: db) { return false }
        }
        for end in ends {
            guard let row = try Row.fetchOne(db, sql: """
                SELECT COALESCE(slot.group_id, origin.group_id) AS group_id,
                    EXISTS(SELECT 1 FROM client_group_outbox WHERE standing_id = slot.id) OR
                    EXISTS(SELECT 1 FROM personal_standing_slot_outbox WHERE standing_id = slot.id) OR
                    EXISTS(SELECT 1 FROM standing_slot_revision_outbox WHERE op_id = slot.id) AS pending
                FROM standing_slot slot
                LEFT JOIN client_group_schedule_handover handover ON handover.standing_id = slot.id
                LEFT JOIN client_group_revision origin ON origin.id = handover.revision_id
                WHERE slot.id = ?
                """, arguments: [end.standingID]) else { return false }
            guard try row.decode(UUID?.self, forColumn: "group_id") == groupID else {
                throw PracticeSyncImportError.unsupportedPayload
            }
            if forSend && (row["pending"] as Bool) { return false }
            if try PracticeBookingSync.isQuarantined(end.standingID, in: db) { return false }
        }
        for item in cancellations {
            let booking = try PracticeBookingSyncWire.booking(item.operation)
            for dependency in booking.predecessors.union(item.confirmations) {
                guard let row = try Row.fetchOne(db, sql: """
                    SELECT visit.appointment_id, visit.kind, EXISTS(SELECT 1 FROM appointment_outbox WHERE op_id = visit.id) AS pending
                    FROM appointment_op visit WHERE visit.id = ?
                    """, arguments: [dependency]) else { return false }
                guard try row.decode(UUID.self, forColumn: "appointment_id") == booking.appointmentID,
                      !item.confirmations.contains(dependency) || (row["kind"] as String) == BookingOperation.Kind.confirm.rawValue
                else { throw PracticeSyncImportError.unsupportedPayload }
                if forSend && (row["pending"] as Bool) { return false }
                if try PracticeBookingSync.isQuarantined(dependency, in: db) { return false }
            }
        }
        return true
    }

    func validateInstalled(groupID: UUID, revisionID: UUID, zone: TimeZone, in db: Database) throws {
        try validate(groupID: groupID, revisionID: revisionID, zone: zone)
        guard try dependenciesReady(groupID: groupID, forSend: false, in: db) else {
            throw PracticeSyncImportError.unsupportedPayload
        }
        for end in ends {
            guard try Bool.fetchOne(db, sql: """
                SELECT EXISTS(SELECT 1 FROM standing_slot_end WHERE id = ? AND standing_id = ? AND effective_date = ? AND revision_id IS NULL)
                  AND NOT EXISTS(SELECT 1 FROM standing_slot_end_outbox WHERE op_id = ?)
                """, arguments: [end.id, end.standingID, end.effectiveDate, end.id]) == true else {
                throw PracticeSyncImportError.unsupportedPayload
            }
        }
        for receipt in bookingReceipts {
            let booking = try PracticeBookingSyncWire.booking(receipt)
            guard try BookingRecords.operations(in: db, appointmentID: booking.appointmentID).contains(booking),
                  try Bool.fetchOne(db, sql: "SELECT NOT EXISTS(SELECT 1 FROM appointment_outbox WHERE op_id = ?)",
                                    arguments: [booking.id]) == true else {
                throw PracticeSyncImportError.unsupportedPayload
            }
        }
    }
}

/// These cutoffs and cancellations remain in history after a roster choice.
/// The group revision graph determines which ones affect the calendar.
struct GroupDisbandProjection {
    private(set) var suppressedEnds: Set<UUID> = []
    private(set) var suppressedBookings: Set<UUID> = []
    private(set) var heldBookings: [BookingOperation] = []

    private static func groupIDs(in db: Database) throws -> [UUID] {
        try UUID.fetchAll(db, sql: """
            SELECT DISTINCT group_id FROM client_group_revision WHERE disband_effects IS NOT NULL
            """)
    }

    static func creditObservations(groupID: UUID, in db: Database) throws -> Set<GroupDisbandCredit.Observation> {
        guard try Bool.fetchOne(db, sql: """
            SELECT EXISTS(SELECT 1 FROM client_group_revision WHERE group_id = ? AND disband_effects IS NOT NULL)
            """, arguments: [groupID]) == true else { return [] }
        return try GroupDisbandCredit.observationsByGroup(LedgerRecords.entries(in: db))[groupID, default: []]
    }

    static func reconcileRosters(in db: Database) throws {
        let groups = try groupIDs(in: db)
        guard !groups.isEmpty else { return }
        let sources = try GroupDisbandCredit.observationsByGroup(LedgerRecords.entries(in: db))
        for group in groups {
            let history = try GroupMetadataHistory(groupID: group, in: db)
            let review = history.disbandReview(for: sources[group, default: []])
            guard let source = review?.active ?? history.visibleStructureSource(for: history.heads),
                  let revision = history.revisions[source] else { throw PracticeSyncImportError.unsupportedPayload }
            let members = try Row.fetchAll(db, sql: "SELECT client_id, position FROM client_group_member WHERE group_id = ? ORDER BY position",
                                           arguments: [group]).map { row in
                try PracticeGroupSync.Revision.Member(clientID: row.decode(forColumn: "client_id"), position: row.decode(forColumn: "position"))
            }
            if members != revision.members { try PracticeGroupSync.replaceRoster(revision, authoredBy: source, in: db) }
        }
    }

    init(in db: Database) throws {
        let groups = try Self.groupIDs(in: db)
        guard !groups.isEmpty else { return }
        let sources = try GroupDisbandCredit.observationsByGroup(LedgerRecords.entries(in: db))
        for group in groups {
            let history = try GroupMetadataHistory(groupID: group, in: db)
            let projection = history.disbandProjection()
            let held = Set(history.disbandReview(for: sources[group, default: []])?.disbands ?? [])
            for (id, revision) in history.revisions where held.contains(id) || !projection.active.contains(id) {
                guard let disband = revision.disband else { continue }
                suppressedEnds.formUnion(disband.ends.map(\.id))
                suppressedBookings.formUnion(disband.bookingReceipts.map(\.id))
                if held.contains(id) || projection.held.contains(id) {
                    heldBookings.append(contentsOf: try disband.bookingReceipts.map(PracticeBookingSyncWire.booking))
                }
            }
        }
    }
}
