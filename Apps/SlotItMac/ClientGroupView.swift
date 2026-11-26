import SwiftUI
import SlotItDomain
import SlotItStore

struct ClientGroupSection: View {
    let practice: CalendarPractice
    let client: Client
    let archived: Bool
    let edits: InlineGroupEdits

    @State private var standingDraft: BookingDraft?
    @State private var pricing: SessionPricing?
    @State private var error: String?

    private var group: ClientGroup? { practice.group(for: client.id) }
    private var key: UUID { edits.key(for: client, in: practice) }

    var body: some View {
        Group {
            if edits.destinationID == key, let draft = edits.drafts[key] {
                InlineGroupEditor(practice: practice, draft: edits.binding(for: key, initial: draft),
                                  save: { edits.save(key, in: practice) }, cancel: { edits.close(key) })
            } else {
                savedGroup
            }
        }
        .task(id: group?.revisionID) {
            if group != nil { pricing = try? practice.store.sessionPricing().settings }
        }
        .sheet(item: $standingDraft) { draft in
            BookingEditor(practice: practice, draft: draft) { _ in }
        }
        .saveError($error)
    }

    private var savedGroup: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Group").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if !archived {
                    if edits.drafts[key] != nil {
                        Button("Resume Group Edit", action: openEditor)
                    } else if group != nil {
                        Button("Edit Group…", action: openEditor)
                    } else if practice.groupCandidates.contains(where: { $0.id == client.id }) {
                        Button("Create Group…", action: openEditor)
                    }
                }
            }
            if let group {
                groupDetails(group)
            }
        }
    }

    private func groupDetails(_ group: ClientGroup) -> some View {
        let slots = practice.standingSlots.filter { $0.group?.id == group.id }
        return VStack(alignment: .leading, spacing: 8) {
            let details = practice.clientSidebarDetails
            let names = group.members.map { member in
                details[member.id].map { "\(member.name) (\($0))" } ?? member.name
            }
            LabeledContent("Members", value: names.joined(separator: ", "))
            LabeledContent("Pricing plan", value: pricing?.plans.first { $0.id == group.defaults.planID }?.name ?? "Unavailable")
            LabeledContent("Default session length", value: "\(group.defaults.duration) minutes")
            GroupPackagesView(practice: practice, group: group, memberID: client.id, archived: archived)
            HStack {
                Text("Weekly Appointments").font(.subheadline.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                if !archived {
                    Button("Add Weekly Appointment…") {
                        openWeeklyAppointment(for: group)
                    }
                }
            }
            if slots.isEmpty {
                Text("No weekly appointments").foregroundStyle(.secondary)
            }
            ForEach(slots) { slot in
                let start = slot.firstTime.start
                let format = Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
                let firstDate = max(slot.firstTime.civilDate, slot.groupStartsOn ?? slot.firstTime.civilDate)
                let groupStart = try? AppointmentTime(civilDate: firstDate, minuteOfDay: 720,
                                                      zone: practice.store.timeZone, duration: 1)
                HStack {
                    Text(start.formatted(format.weekday(.wide).hour().minute()))
                    Spacer()
                    Text("\(slot.firstTime.duration) min · From \((groupStart?.start ?? start).formatted(format.month().day().year()))")
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func openWeeklyAppointment(for group: ClientGroup) {
        do {
            let balances = try practice.store.groupPackages(groupID: group.id).balances
            let minutes = GroupPackage.preferredWeeklyDuration(defaultMinutes: group.defaults.duration,
                                                               headcount: group.members.count, balances: balances)
            standingDraft = BookingDraft(day: .now, clockTime: .now, duration: String(minutes),
                                         isStanding: true, standingGroup: group)
        } catch {
            self.error = "SlotIt couldn’t load the package balances. Try opening the appointment again."
        }
    }

    private func openEditor() {
        do {
            try edits.open(for: client, in: practice)
        } catch {
            self.error = "SlotIt couldn’t open the pricing settings. Try opening the group editor again."
        }
    }
}

struct InlineGroupDraft {
    let client: Client
    let group: ClientGroup?
    let pricing: SessionPricing
    let scheduleHandover: GroupScheduleHandover?
    private let originalPlanID: UUID?
    private let originalDuration: Int?
    var planID: UUID?
    var duration: Int?
    var additions: [UUID] = []
    var removedMemberID: UUID?
    var useWeeklySchedule = false
    var message: String?

    init(client: Client, group: ClientGroup?, pricing: SessionPricing, scheduleHandover: GroupScheduleHandover?) {
        self.client = client
        self.group = group
        self.pricing = pricing
        self.scheduleHandover = scheduleHandover
        let storedPlan = group?.defaults.planID ?? pricing.plans.first?.id
        let storedDuration = group?.defaults.duration ?? pricing.durations.first
        originalPlanID = pricing.plans.first { $0.id == storedPlan }?.id
        originalDuration = pricing.durations.first { $0 == storedDuration }
        planID = originalPlanID
        duration = originalDuration
    }

    var title: String { group?.roster.name ?? "a new group for \(client.name)" }
    var members: [Client] { group?.members ?? [client] }
    var memberCount: Int { members.filter { $0.id != removedMemberID }.count + additions.count }
    var hasChanges: Bool {
        useWeeklySchedule || removedMemberID != nil || !additions.isEmpty ||
            planID != originalPlanID || duration != originalDuration
    }
    var canSave: Bool {
        hasChanges && memberCount >= (group == nil ? 2 : 1) && memberCount <= pricing.maximumPeople &&
            planID != nil && duration != nil && (scheduleHandover == nil || useWeeklySchedule)
    }
}

@Observable @MainActor
final class InlineGroupEdits {
    private(set) var drafts: [UUID: InlineGroupDraft] = [:]
    private(set) var destinationID: UUID?

    var destination: InlineGroupDraft? { destinationID.flatMap { drafts[$0] } }

    func key(for client: Client, in practice: CalendarPractice) -> UUID {
        practice.group(for: client.id)?.id ?? client.id
    }

    func open(for client: Client, in practice: CalendarPractice) throws {
        let group = practice.group(for: client.id)
        let id = group?.id ?? client.id
        if drafts[id] == nil {
            let pricing = try practice.store.sessionPricing().settings
            let handover = group == nil ? try practice.store.groupScheduleHandover(for: client.id) : nil
            drafts[id] = InlineGroupDraft(client: client, group: group, pricing: pricing, scheduleHandover: handover)
        }
        destinationID = id
    }

    func activate(_ id: UUID) {
        if drafts[id] != nil { destinationID = id }
    }

    func add(_ clientID: UUID, to id: UUID, in practice: CalendarPractice) {
        guard var draft = drafts[id], let client = practice.clients.first(where: { $0.id == clientID }) else { return }
        let message: String?
        if draft.members.contains(where: { $0.id == clientID }) || draft.additions.contains(clientID) {
            message = "\(client.name) is already on the member list."
        } else if let group = practice.group(for: clientID) {
            message = "\(client.name) already belongs to \(group.roster.name)."
        } else if !client.isActive(on: AppointmentTime.dayKey(.now, in: practice.calendar)) {
            message = "\(client.name) must be active to join a group."
        } else if practice.standingSlots.contains(where: { $0.group == nil && $0.client.id == clientID }) {
            message = "Start Create Group from \(client.name)’s card to use their weekly schedule."
        } else if draft.memberCount >= draft.pricing.maximumPeople {
            message = "This group has reached the maximum people per session in Settings."
        } else {
            draft.additions.append(clientID)
            message = nil
        }
        draft.message = message
        drafts[id] = draft
    }

    func binding(for id: UUID, initial: InlineGroupDraft) -> Binding<InlineGroupDraft> {
        Binding(get: { self.drafts[id] ?? initial }, set: { if self.drafts[id] != nil { self.drafts[id] = $0 } })
    }

    func save(_ id: UUID, in practice: CalendarPractice) {
        guard let draft = drafts[id], draft.canSave, let planID = draft.planID, let duration = draft.duration else { return }
        let defaults = GroupDefaults(planID: planID, duration: duration)
        do {
            if let group = draft.group {
                try practice.saveGroup(group, defaults: defaults, adding: draft.additions, removing: draft.removedMemberID)
            } else {
                try practice.createGroup(memberIDs: [draft.client.id] + draft.additions, defaults: defaults,
                                         handingOver: draft.useWeeklySchedule ? draft.scheduleHandover : nil)
            }
            close(id)
        } catch {
            drafts[id]?.message = saveMessage(error)
        }
    }

    func close(_ id: UUID) {
        drafts.removeValue(forKey: id)
        if destinationID == id { destinationID = nil }
    }

    func discardAll() {
        drafts.removeAll()
        destinationID = nil
    }
}

struct InlineGroupEditor: View {
    let practice: CalendarPractice
    @Binding var draft: InlineGroupDraft
    let save: () -> Void
    let cancel: () -> Void
    @Environment(\.groupMemberDropHighlighted) private var targetingMembers

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(draft.group == nil ? "Create Group" : "Edit Group")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            if let group = draft.group {
                Text(group.roster.name).foregroundStyle(.secondary)
            }
            VStack(alignment: .leading, spacing: 8) {
                let details = practice.clientSidebarDetails
                Text("Members").font(.subheadline.weight(.semibold))
                ForEach(draft.members) { member in
                    let pendingRemoval = member.id == draft.removedMemberID
                    HStack {
                        memberLabel(member, detail: details[member.id])
                        Spacer()
                        if draft.members.count > 1 {
                            Button(pendingRemoval ? "Keep" : "Remove") {
                                draft.removedMemberID = pendingRemoval ? nil : member.id
                                draft.message = nil
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("\(pendingRemoval ? "Keep" : "Remove") \(member.name)")
                            .disabled(draft.removedMemberID != nil && !pendingRemoval)
                        }
                    }
                    if pendingRemoval {
                        Text("Leaves the group when you save.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(draft.additions, id: \.self) { id in
                    if let member = practice.clients.first(where: { $0.id == id }) {
                        HStack {
                            memberLabel(member, detail: details[id])
                            Spacer()
                            Button {
                                draft.additions.removeAll { $0 == id }
                                draft.message = nil
                            } label: {
                                Image(systemName: "minus.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Remove \(member.name) from draft")
                        }
                    }
                }
                Text("Drag clients here or highlight a search result and press ⌘Return.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(targetingMembers ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.06),
                        in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.secondary.opacity(0.35), style: StrokeStyle(dash: [4, 3])) }
            .groupMemberDropTarget()

            if draft.removedMemberID != nil {
                Text("Booked visits keep their rosters. The weekly schedule and unused prepaid sessions stay with the group.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let handover = draft.scheduleHandover {
                let format = Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
                Toggle("Use this weekly schedule", isOn: $draft.useWeeklySchedule)
                    .toggleStyle(.checkbox)
                ForEach(handover.slots) { slot in
                    Text("\(slot.firstTime.start.formatted(format.weekday(.wide).hour().minute())) · \(slot.firstTime.duration) min")
                }
                Text("Starting \(handover.effectiveDay.formatted(format.month(.abbreviated).day())), unbooked visits use the group roster. Booked visits stay solo.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            Picker("Pricing plan", selection: $draft.planID) {
                if draft.planID == nil { Text("Choose a plan").tag(nil as UUID?) }
                ForEach(draft.pricing.plans) { Text($0.name).tag(Optional($0.id)) }
            }
            Picker("Default session length", selection: $draft.duration) {
                if draft.duration == nil { Text("Choose a duration").tag(nil as Int?) }
                ForEach(draft.pricing.durations, id: \.self) { Text("\($0) minutes").tag(Optional($0)) }
            }
            if let message = draft.message {
                Text(message).foregroundStyle(.secondary)
            } else if draft.pricing.plans.isEmpty || draft.pricing.durations.isEmpty {
                Text("Set up pricing plans and session lengths in SlotIt Settings.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancel)
                Button(draft.group == nil ? "Create Group" : "Save Group", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.canSave)
            }
        }
    }

    private func memberLabel(_ member: Client, detail: String?) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(member.name)
            if let detail {
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

enum GroupMemberDragSpace {
    static let name = "Clients workspace"
}

struct GroupMemberDropFrame: PreferenceKey {
    static let defaultValue: CGRect? = nil

    static func reduce(value: inout CGRect?, nextValue: () -> CGRect?) {
        value = nextValue() ?? value
    }
}

extension EnvironmentValues {
    @Entry var groupMemberDropHighlighted = false
}

extension View {
    func groupMemberDropTarget() -> some View {
        background {
            GeometryReader { geometry in
                Color.clear.preference(key: GroupMemberDropFrame.self,
                                       value: geometry.frame(in: .named(GroupMemberDragSpace.name)))
            }
        }
    }
}
