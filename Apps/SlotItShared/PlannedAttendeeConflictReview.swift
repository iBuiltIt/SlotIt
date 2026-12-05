import SlotItDomain
import SlotItStore
import SwiftUI

struct PlannedAttendeeConflictReview: View {
    let store: PracticeStore
    let reader: PracticeReader
    let target: PlannedAttendeesTarget
    let onResolved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var snapshot: Snapshot?
    @State private var selected: UUID?
    @State private var selectedField: PlannedAttendeeFieldConflict.Field?
    @State private var resolutionID = UUID()
    @State private var attempt = 0
    @State private var checking = false
    @State private var loadFailed = false
    @State private var saving = false
    @State private var confirming = false
    @State private var message: String?
    @State private var error: String?

    private struct Snapshot: Equatable, Sendable {
        let roster: GroupRoster
        let time: AppointmentTime?
        let heads: [PlannedAttendeeRevision]
        let fields: [PlannedAttendeeFieldConflict]
        let activeRecurring: [PlannedDropIn]
        let allRecurring: [UUID: DropInPerson]
        let names: [UUID: String]
        let noCharge: Set<UUID>
        let usualPayer: String?
        let recurringUnavailable: Bool

        var isDisputed: Bool {
            if !fields.isEmpty { return true }
            guard let first = heads.first else { return false }
            return heads.dropFirst().contains {
                $0.away != first.away || $0.dropIns != first.dropIns || $0.removedRecurring != first.removedRecurring
            }
        }
    }

    private struct Row: Equatable, Identifiable {
        let id: String
        let name: String
        let effect: String
    }

    private var canAct: Bool { !saving && !checking && !loadFailed && snapshot?.recurringUnavailable == false }

    var body: some View {
        NavigationStack {
            List {
                if let message { Text(message).foregroundStyle(.secondary) }
                if loadFailed { Button("Try Again") { reload() } }
                if let snapshot {
                    choices(snapshot)
                } else if !loadFailed {
                    ProgressView("Checking attendee plans")
                }
            }
            .navigationTitle("Review Attendee Plans")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(snapshot?.isDisputed == true ? "Skip for Now" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selectedField == nil ? "Use Selected Plan" : "Save Choice") { confirming = true }
                        .disabled(selected == nil || !canAct)
                        .accessibilityIdentifier("use-attendee-conflict-choice")
                }
            }
        }
        .conflictSheetSize()
        .task(id: attempt) { await load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload(message: message) }
        }
        .alert(selectedField == nil ? "Use the selected attendee plan?" : "Keep this attendee change?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button(selectedField == nil ? "Save Plan" : "Save Choice", action: save)
        } message: {
            Text("This sets the planned roster and payer choices. Saved attendance and charges stay as recorded.")
        }
        .alert("Couldn’t resolve the plan", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    @ViewBuilder
    private func choices(_ snapshot: Snapshot) -> some View {
        if snapshot.isDisputed {
            Section {
                Text(snapshot.roster.name).font(.headline)
                if let time = snapshot.time { Text(conflictTimeLabel(time, locale: locale)).foregroundStyle(.secondary) }
            }
            if snapshot.recurringUnavailable {
                Section {
                    Label("Couldn’t check the recurring attendees for this visit.", systemImage: "exclamationmark.triangle")
                    Button("Try Again") { reload() }
                }
            }
            let guests = guestLabels(snapshot)
            if snapshot.fields.isEmpty {
                versionChoices(snapshot, guests: guests)
            } else {
                fieldChoices(snapshot, guests: guests)
            }
            Text("Attendance is reviewed separately after the visit.").foregroundStyle(.secondary)
        } else {
            ContentUnavailableView("No attendee plan conflict to review", systemImage: "person.2")
        }
    }

    private func versionChoices(_ snapshot: Snapshot, guests: [UUID: String]) -> some View {
        ForEach(Array(snapshot.heads.enumerated()), id: \.element.id) { index, head in
            Section {
                Button {
                    if selected != head.id { resolutionID = UUID() }
                    selected = head.id
                    selectedField = nil
                } label: {
                    Label(selected == head.id ? "Selected" : "Choose This Plan",
                          systemImage: selected == head.id ? "checkmark.circle.fill" : "circle")
                }
                .accessibilityAddTraits(selected == head.id ? .isSelected : [])
                .accessibilityHint("Selects attendee plan \(index + 1)")
                .disabled(!canAct)
                ForEach(rows(head, snapshot: snapshot, guests: guests)) { row in
                    LabeledContent(row.name, value: row.effect)
                }
            } header: {
                Text("Plan \(index + 1)")
            }
        }
    }

    private func fieldChoices(_ snapshot: Snapshot, guests: [UUID: String]) -> some View {
        ForEach(snapshot.fields) { field in
            Section(title(field.id, snapshot: snapshot, guests: guests)) {
                ForEach(field.options) { option in
                    let active = selectedField == field.id && selected == option.id
                    Button {
                        if !active { resolutionID = UUID() }
                        selected = option.id
                        selectedField = field.id
                    } label: {
                        Label(label(option.value, field: field.id, snapshot: snapshot, guests: guests),
                              systemImage: active ? "checkmark.circle.fill" : "circle")
                    }
                    .accessibilityAddTraits(active ? .isSelected : [])
                    .disabled(!canAct)
                }
            }
        }
    }

    private func title(_ field: PlannedAttendeeFieldConflict.Field, snapshot: Snapshot, guests: [UUID: String]) -> String {
        switch field {
        case .away(.client(let id)): snapshot.names[id] ?? "Client availability"
        case .away(.guest(let id)): guests[id] ?? "Guest availability"
        case .dropIn(let id): guests[id].map { "\($0) drop-in" } ?? "Drop-in"
        case .removedRecurring(let id): snapshot.allRecurring[id].map { name(for: $0, id: id, snapshot: snapshot, guests: guests) }
            ?? "Recurring drop-in"
        }
    }

    private func label(_ value: PlannedAttendeeFieldConflict.Value, field: PlannedAttendeeFieldConflict.Field,
                       snapshot: Snapshot, guests: [UUID: String]) -> String {
        switch (field, value) {
        case (.away, .flag(let away)): return away ? "Away" : "Expected"
        case (.removedRecurring, .flag(let removed)): return removed ? "Remove from this visit" : "Expect at this visit"
        case (.dropIn, .dropIn(let attendee?)):
            let name = name(for: attendee.person, id: attendee.id, snapshot: snapshot, guests: guests)
            let payer = attendee.usesOwnSessions ? "Uses own sessions" : snapshot.usualPayer.map { "\($0) usually pays" } ?? "Usual payer"
            return "\(name) · \(payer)"
        default: return "Remove this drop-in"
        }
    }

    private func rows(_ head: PlannedAttendeeRevision, snapshot: Snapshot, guests: [UUID: String]) -> [Row] {
        let regulars = snapshot.roster.members.map { member -> Row in
            let name = snapshot.names[member.id] ?? member.name
            let effect: String
            if head.away.contains(.client(member.id)) { effect = "Away" }
            else if snapshot.noCharge.contains(member.id) { effect = "Expected · No Charge" }
            else { effect = "Expected" }
            return Row(id: "member-\(member.id.uuidString)", name: name, effect: effect)
        }
        let scheduled = snapshot.activeRecurring.filter { !head.removedRecurring.contains($0.id) }
        let active = PlannedDropIn.attendees(oneTime: head.dropIns, recurring: scheduled, roster: snapshot.roster)
        let oneTime = Set(head.dropIns.map(\.id))
        let additions = active.map { attendee -> Row in
            let name = name(for: attendee.person, id: attendee.id, snapshot: snapshot, guests: guests)
            let kind = oneTime.contains(attendee.id) ? "This visit" : "Recurring"
            let payer: String
            if head.away.contains(attendee.attendeeID) { payer = "Away" }
            else if case .client(let id) = attendee.person, snapshot.noCharge.contains(id) { payer = "No Charge" }
            else { payer = attendee.usesOwnSessions ? "Uses own sessions" : snapshot.usualPayer.map { "\($0) usually pays" } ?? "Usual payer" }
            return Row(id: "drop-in-\(attendee.id.uuidString)", name: name, effect: "\(kind) · \(payer)")
        }
        let exclusions = head.removedRecurring.sorted { $0.uuidString < $1.uuidString }.map { id -> Row in
            let name = snapshot.allRecurring[id].map { name(for: $0, id: id, snapshot: snapshot, guests: guests) }
                ?? "Recurring plan \(id.uuidString.prefix(8))"
            return Row(id: "excluded-\(id.uuidString)", name: name, effect: "Removed from this visit")
        }
        let shown = Set(snapshot.roster.members.map { PlannedAttendeeID.client($0.id) } + active.map(\.attendeeID))
        let otherAbsences = head.away.subtracting(shown).map { id -> Row in
            switch id {
            case .client(let id):
                return Row(id: "away-client-\(id.uuidString)", name: snapshot.names[id] ?? "Unavailable client",
                           effect: "Saved absence")
            case .guest(let id):
                return Row(id: "away-guest-\(id.uuidString)", name: guests[id] ?? "Guest", effect: "Saved absence")
            }
        }.sorted { ($0.name, $0.id) < ($1.name, $1.id) }
        return regulars + additions + exclusions + otherAbsences
    }

    private func name(for person: DropInPerson, id: UUID, snapshot: Snapshot, guests: [UUID: String]) -> String {
        switch person {
        case .client(let client): snapshot.names[client] ?? "Unavailable client"
        case .guest: guests[id] ?? "Guest"
        }
    }

    private func guestLabels(_ snapshot: Snapshot) -> [UUID: String] {
        let recurring = snapshot.allRecurring.filter { $0.value == .guest }.keys
        let oneTime = snapshot.heads.flatMap(\.dropIns).filter { $0.person == .guest }.map(\.id)
        let away = snapshot.heads.flatMap(\.away).compactMap { id -> UUID? in
            if case .guest(let guest) = id { return guest }
            return nil
        }
        let ids = Set(Array(recurring) + oneTime + away).sorted { $0.uuidString < $1.uuidString }
        return Dictionary(uniqueKeysWithValues: ids.enumerated().map { index, id in
            (id, ids.count == 1 ? "Guest" : "Guest \(index + 1)")
        })
    }

    private func reload(message: String? = nil) {
        self.message = message
        checking = true
        attempt += 1
    }

    private func load() async {
        let target = target
        let count = attempt
        do {
            let loaded = try await reader.read { try Self.read(target, store: $0) }
            guard !Task.isCancelled, count == attempt else { return }
            if loaded != snapshot {
                selected = nil
                selectedField = nil
                confirming = false
            }
            snapshot = loaded
            checking = false
            loadFailed = false
        } catch {
            guard !Task.isCancelled, count == attempt else { return }
            message = "Couldn’t check the latest attendee plans."
            loadFailed = true
            checking = false
        }
    }

    private func save() {
        guard canAct, let snapshot, snapshot.isDisputed, let selected else { return }
        saving = true
        defer { saving = false }
        do {
            guard try Self.read(target, store: store) == snapshot else { throw PracticeRevisionConflict.headsChanged }
            if let field = snapshot.fields.first(where: { $0.id == selectedField }) {
                try store.resolvePlannedAttendeeField(field, for: target.id, keeping: selected, id: resolutionID)
            } else {
                try store.resolvePlannedAttendees(target.id, choosing: selected, observedHeads: Set(snapshot.heads.map(\.id)),
                                                   id: resolutionID)
            }
            self.selected = nil
            self.selectedField = nil
            onResolved()
            reload(message: "Attendee plan saved on this device.")
        } catch {
            if conflictReviewIsStale(error) {
                reload(message: "The visit or attendee plans changed. Review them again before saving.")
            } else {
                self.error = conflictReviewError(error)
            }
        }
    }

    private nonisolated static func read(_ target: PlannedAttendeesTarget, store: PracticeStore) throws -> Snapshot {
        let heads = try store.plannedAttendeeHeads(for: target.id)
        let fields = try store.plannedAttendeeFieldConflicts(for: target.id)
        let roster: GroupRoster
        let time: AppointmentTime?
        let series: UUID?
        let groupID: UUID?
        let host: Client
        switch target {
        case .booking(let appointment):
            let state = try store.bookingStates().first { $0.id == target.id }
            roster = state?.group ?? appointment.group ?? .solo(appointment.client)
            groupID = state?.group?.id ?? appointment.group?.id
            host = appointment.client
            time = state?.time ?? appointment.time
            series = try store.standingBookingStarts(for: [appointment.id])[appointment.id]?.slot.seriesID
        case .proposal(let visit):
            roster = visit.slot.group?.roster ?? .solo(visit.slot.client)
            groupID = visit.slot.group?.id
            host = visit.slot.client
            time = visit.time
            series = visit.slot.seriesID
        }
        let profiles = try store.clientProfiles()
        let recurring: [ScheduledDropInPlan]?
        if let series {
            recurring = try? store.scheduledDropInPlans(for: series).filter { $0.schedule.groupID == roster.id }
        } else {
            recurring = []
        }
        let all = recurring ?? []
        let active = all.compactMap { plan -> PlannedDropIn? in
            guard let occurrence = plan.visits.first(where: { $0.id == target.id }) else { return nil }
            return PlannedDropIn(id: plan.id, person: plan.schedule.person,
                                 usesOwnSessions: plan.usesOwnSessions(on: occurrence.occurrenceDate))
        }
        let visibleRecurring = Set(heads.flatMap(\.removedRecurring) + active.map(\.id))
        let showRecurring = all.filter { visibleRecurring.contains($0.id) }
        let recordedRecurringClients = showRecurring.compactMap { plan -> UUID? in
            if case .client(let id) = plan.schedule.person { return id }
            return nil
        }
        let alternativeAttendees = fields.flatMap(\.options).compactMap { option -> PlannedAttendeeID? in
            if case .dropIn(let attendee) = option.value { return attendee?.attendeeID }
            return nil
        }
        let planned = heads.flatMap(\.dropIns).map(\.attendeeID) + heads.flatMap(\.away) + alternativeAttendees
        let relevantClients = Set(roster.members.map(\.id) + planned.compactMap { attendee -> UUID? in
            if case .client(let id) = attendee { return id }
            return nil
        } + recordedRecurringClients)
        let clients = profiles.map(\.client)
        let similar = Dictionary(grouping: clients) { $0.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }
        let names = Dictionary(uniqueKeysWithValues: similar.values.flatMap { clients in
            clients.filter { relevantClients.contains($0.id) }.map {
                ($0.id, clients.count > 1 ? "\($0.name) (\($0.id.uuidString.prefix(8)))" : $0.name)
            }
        })
        let noCharge = Set(profiles.filter { relevantClients.contains($0.client.id) && $0.details.noCharge == true }.map { $0.client.id })
        let payer: String?
        if let groupID {
            let groups = ((try? store.clientGroups()) ?? []) + ((try? store.disbandedClientGroups()) ?? [])
            payer = groups.first { $0.id == groupID }?.owner?.name
        } else {
            payer = names[host.id] ?? host.name
        }
        return Snapshot(roster: roster, time: time, heads: heads, fields: fields, activeRecurring: active,
                        allRecurring: Dictionary(uniqueKeysWithValues: showRecurring.map { ($0.id, $0.schedule.person) }),
                        names: names, noCharge: noCharge, usualPayer: payer, recurringUnavailable: recurring == nil)
    }
}
