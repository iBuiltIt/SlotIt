import SwiftUI
import SlotItDomain
import SlotItStore

struct ClientGroupSection: View {
    let practice: CalendarPractice
    let client: Client
    let group: ClientGroup?
    let archived: Bool
    let edits: InlineGroupEdits
    let openGroup: (UUID) -> Void

    @State private var error: String?
    @State private var metadataReview: GroupMetadataReview?
    @State private var showingMetadataReview = false

    private var key: UUID { group?.id ?? client.id }

    var body: some View {
        Group {
            if metadataReview == nil, edits.destinationID == key, let draft = edits.drafts[key] {
                InlineGroupEditor(practice: practice, draft: edits.binding(for: key, initial: draft),
                                  save: { edits.save(key, in: practice) }, cancel: { edits.close(key) })
            } else {
                savedGroup
            }
        }
        .task(id: group?.revisionID) { await refreshReview() }
        .onChange(of: practice.packageBalanceRevision) { Task { await refreshReview() } }
        .sheet(isPresented: $showingMetadataReview) {
            if let metadataReview, let group {
                MacGroupMetadataReview(practice: practice, group: group, review: metadataReview) {
                    Task { await refreshReview() }
                }
            }
        }
        .saveError($error)
    }

    private var savedGroup: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Group").font(.headline).accessibilityAddTraits(.isHeader)
                Spacer()
                if metadataReview != nil {
                    Button("Review Group Conflict…") { showingMetadataReview = true }
                } else if !archived {
                    if let group, edits.drafts[key]?.hasChanges != true {
                        DisbandGroupButton(practice: practice, group: group, label: "Disband") { edits.close(group.id) }
                    }
                    if edits.drafts[key] != nil {
                        Button("Resume Group Edit", action: openEditor)
                    } else if group != nil {
                        Button("Edit", action: openEditor).accessibilityLabel("Edit Group")
                    } else if practice.groupCandidates.contains(where: { $0.id == client.id }) {
                        Button("Create Group…", action: openEditor)
                    }
                }
            }
            if let group {
                Button(group.roster.name) { openGroup(group.id) }
                    .buttonStyle(.link).accessibilityHint("View group members")
                GroupOwnerRow(practice: practice, group: group, canTransfer: !archived && metadataReview == nil)
            }
        }
    }

    private func openEditor() {
        do {
            try edits.open(for: client, group: group, in: practice)
        } catch {
            self.error = "SlotIt couldn’t open the pricing settings. Try opening the group editor again."
        }
    }

    private func refreshReview() async {
        guard let id = group?.id else { metadataReview = nil; return }
        let result = try? await practice.reader.read { try $0.reviewGroupMetadata(for: id) }
        if !Task.isCancelled { metadataReview = result }
    }
}

struct MacGroupMetadataReview: View {
    let practice: CalendarPractice
    let group: ClientGroup
    let review: GroupMetadataReview
    let didSave: () -> Void

    var body: some View {
        GroupMetadataConflictReview(store: practice.store, review: review, revision: group.revisionID,
                                    balanceRevision: practice.packageBalanceRevision) { balances in
            PackageCreditEditor(practice: practice, source: .group(group.id), balances: balances) {}
        } didSave: {
            practice.refreshGroupAfterMetadataReview(group.id)
            didSave()
        }
    }
}

struct GroupOwnerRow: View {
    let practice: CalendarPractice
    let group: ClientGroup
    let canTransfer: Bool
    @State private var showsTransfer = false

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 4) {
                Text("Owner:").fontWeight(.semibold)
                Text(ownerName).lineLimit(1)
            }
            .layoutPriority(-1)
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Owner, \(ownerName)")
            if canChangeOwner {
                Button(ownerActionTitle) { showsTransfer = true }
                    .accessibilityLabel(group.ownerID == nil ? "Choose Owner" : "Transfer Group Ownership")
            }
            Text("·")
                .accessibilityHidden(true)
            Text("Default session length: \(group.defaults.duration) minutes")
                .layoutPriority(1)
                .accessibilityLabel("Default session length, \(group.defaults.duration) minutes")
        }
        .sheet(isPresented: $showsTransfer) { GroupOwnerTransfer(practice: practice, group: group) }
    }

    private var ownerName: String { group.owner?.name ?? "Choose an owner" }

    private var canChangeOwner: Bool {
        canTransfer && group.members.contains { $0.id != group.ownerID && !practice.isArchived($0) }
    }

    private var ownerActionTitle: String { group.ownerID == nil ? "Choose Owner" : "Transfer" }
}

private struct GroupOwnerTransfer: View {
    let practice: CalendarPractice
    let group: ClientGroup
    @Environment(\.dismiss) private var dismiss
    @State private var selection: UUID?
    @State private var requestID = UUID()
    @State private var error: String?

    private var choices: [Client] {
        group.members.filter { $0.id != group.ownerID && practice.groupCandidates.contains($0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(group.ownerID == nil ? "Choose Group Owner" : "Transfer Group Ownership")
                .font(.headline).accessibilityAddTraits(.isHeader)
            Text(group.roster.name)
            Picker("Owner", selection: $selection) {
                Text("Choose a member").tag(nil as UUID?)
                ForEach(choices) { member in
                    let detail = practice.clientSidebarDetails[member.id]
                    Text(detail.map { "\(member.name) (\($0))" } ?? member.name).tag(Optional(member.id))
                }
            }
            Text("The owner pays for group visits that don’t have a payer yet.").foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(group.ownerID == nil ? "Set Owner" : "Transfer Ownership", action: save)
                    .keyboardShortcut(.defaultAction).disabled(selection == nil)
            }
        }
        .padding(22)
        .frame(width: 410)
        .task {
            guard group.ownerID == nil, let founder = try? practice.store.suggestedGroupOwnerID(for: group.id),
                  choices.contains(where: { $0.id == founder }) else { return }
            selection = founder
        }
        .saveError($error)
    }

    private func save() {
        guard let selection else { return }
        do {
            try practice.transferGroupOwnership(group, to: selection, id: requestID)
            dismiss()
        } catch {
            self.error = saveMessage(error)
        }
    }
}

struct DisbandGroupButton: View {
    let practice: CalendarPractice
    let group: ClientGroup
    var label = "Disband Group…"
    var onDisband: () -> Void = {}
    @State private var showingReview = false

    var body: some View {
        Button(label) { showingReview = true }
            .accessibilityLabel("Disband Group")
            .sheet(isPresented: $showingReview) {
                GroupDisbandReview(practice: practice, group: group, onDisband: onDisband)
            }
    }
}

private struct GroupDisbandReview: View {
    let practice: CalendarPractice
    let group: ClientGroup
    let onDisband: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var preview: GroupDisbandPreview?
    @State private var assigning = false
    @State private var requestID = UUID()
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Disband Group").font(.headline).accessibilityAddTraits(.isHeader)
            Text(group.roster.name)
            Text("End group repeats and cancel future bookings. Past visits and personal balances stay with each person.")
                .foregroundStyle(.secondary)
            if let preview {
                if preview.hasDisputedAssignments {
                    Text("Open Review Session Assignments in the sync controls before disbanding.")
                        .foregroundStyle(.secondary)
                }
                if !preview.unassigned.isEmpty {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Assign remaining group sessions first.").fontWeight(.semibold)
                        ForEach(preview.unassigned.keys.sorted(by: packageOrder), id: \.self) { package in
                            let count = preview.unassigned[package, default: 0]
                            Text("\(count.formatted()) × \(package.label)")
                        }
                        Button("Assign Existing Group Sessions…") { assigning = true }
                        Text("Assignments save as you make them.").foregroundStyle(.secondary)
                    }
                }
                if preview.visits.isEmpty && preview.repeats.isEmpty {
                    Text("No future group appointments.").foregroundStyle(.secondary)
                } else {
                    appointmentReview(preview)
                }
            }
            if let message { Text(message).foregroundStyle(.secondary) }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                if preview == nil {
                    Button("Try Again") { load() }
                }
                Button("Disband Group", role: .destructive, action: save)
                    .disabled(preview?.canDisband != true)
            }
        }
        .padding(22)
        .frame(width: 495)
        .task { load() }
        .sheet(isPresented: $assigning, onDismiss: { load() }) {
            if let preview {
                PackageCreditEditor(practice: practice, source: .group(group.id), balances: preview.unassigned) {}
            }
        }
    }

    private func appointmentReview(_ preview: GroupDisbandPreview) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !preview.visits.isEmpty {
                    Text("Booked Visits").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                    ForEach(preview.visits) { visit in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(visit.times.map { timeLabel($0.start) }.joined(separator: " or "))
                            if visit.needsReview {
                                Text("Review this visit in Calendar before disbanding.").foregroundStyle(.secondary)
                            } else {
                                Text(visit.isLocked ? "Cancel locked visit" : "Cancel visit").foregroundStyle(.secondary)
                            }
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                if !preview.repeats.isEmpty {
                    Text("Repeating Schedules").fontWeight(.semibold).accessibilityAddTraits(.isHeader)
                    ForEach(preview.repeats) { item in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(item.slot.recurrence.label(for: item.slot.firstTime.start, calendar: practice.calendar))
                            Text("End from \(repeatLabel(item))").foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: min(CGFloat(preview.visits.count * 54 + preview.repeats.count * 50 + 50), 245))
    }

    private func timeLabel(_ date: Date) -> String {
        date.formatted(Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
            .weekday(.abbreviated).month(.abbreviated).day().year().hour().minute())
    }

    private func repeatLabel(_ item: GroupDisbandPreview.Repeat) -> String {
        guard let time = try? AppointmentTime(civilDate: item.firstRemovedDate, minuteOfDay: item.slot.firstTime.minuteOfDay,
                                             zone: practice.store.timeZone, duration: item.slot.firstTime.duration) else {
            return item.firstRemovedDate
        }
        return timeLabel(time.start)
    }

    private func packageOrder(_ lhs: GroupPackage, _ rhs: GroupPackage) -> Bool {
        (lhs.duration, lhs.people) < (rhs.duration, rhs.people)
    }

    private func load(message: String? = nil) {
        do {
            preview = try practice.store.previewGroupDisband(groupID: group.id)
            self.message = message
        } catch {
            preview = nil
            self.message = saveMessage(error)
        }
    }

    private func save() {
        guard let preview else { return }
        do {
            try practice.disbandGroup(preview, id: requestID)
            onDisband()
            dismiss()
        } catch BookingError.appointmentChanged {
            load(message: "The group schedule or balance changed. Review the latest details before disbanding.")
        } catch {
            message = saveMessage(error)
        }
    }
}

struct InlineGroupDraft {
    let client: Client
    let group: ClientGroup?
    let pricing: SessionPricing?
    let scheduleHandover: GroupScheduleHandover?
    private let originalDuration: Int?
    var duration: Int?
    var name: String
    var additions: [UUID] = []
    var removedMemberID: UUID?
    var useWeeklySchedule = false
    var message: String?

    init(client: Client, offer: PracticeStore.GroupSchedulingOptions, scheduleHandover: GroupScheduleHandover?) {
        self.client = client
        group = offer.group
        pricing = offer.pricing
        self.scheduleHandover = scheduleHandover
        originalDuration = offer.defaultDuration
        duration = originalDuration
        name = offer.group?.defaults.name ?? ""
    }

    var title: String { group?.roster.name ?? "a new group for \(client.name)" }
    var members: [Client] { group?.members ?? [client] }
    var memberCount: Int { members.filter { $0.id != removedMemberID }.count + additions.count }
    var hasRoom: Bool { memberCount < (pricing?.maximumPeople ?? Int.max) }
    var hasChanges: Bool {
        useWeeklySchedule || removedMemberID != nil || !additions.isEmpty ||
            duration != originalDuration || name != (group?.defaults.name ?? "")
    }
    var canSave: Bool {
        hasChanges && memberCount >= (group == nil ? 2 : 1) &&
            memberCount <= (pricing?.maximumPeople ?? Int.max) && (1...1440).contains(duration ?? 0)
    }
}

@Observable @MainActor
final class InlineGroupEdits {
    private(set) var drafts: [UUID: InlineGroupDraft] = [:]
    private(set) var destinationID: UUID?

    var destination: InlineGroupDraft? { destinationID.flatMap { drafts[$0] } }

    func open(for client: Client, group: ClientGroup?, in practice: CalendarPractice) throws {
        let id = group?.id ?? client.id
        if drafts[id] == nil {
            let offer = try practice.store.groupSchedulingOptions(clientID: client.id, groupID: group?.id)
            guard offer.group?.id == group?.id else { throw ClientGroupError.groupChanged }
            let handover = group == nil ? try practice.store.groupScheduleHandover(for: client.id) : nil
            drafts[id] = InlineGroupDraft(client: client, offer: offer, scheduleHandover: handover)
        }
        destinationID = id
    }

    func activate(_ id: UUID) {
        if drafts[id] != nil { destinationID = id }
    }

    func add(_ clientID: UUID, to id: UUID, in practice: CalendarPractice) {
        guard var draft = drafts[id], let client = practice.clients.first(where: { $0.id == clientID }) else { return }
        let now = Date.now
        let message: String?
        if draft.members.contains(where: { $0.id == clientID }) || draft.additions.contains(clientID) {
            message = "\(client.name) is already on the member list."
        } else if !client.isActive(on: AppointmentTime.dayKey(now, in: practice.calendar)) {
            message = "\(client.name) must be active to join a group."
        } else if !draft.hasRoom {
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
        guard let draft = drafts[id], draft.canSave, let duration = draft.duration else { return }
        let defaults = GroupDefaults(planID: draft.group?.defaults.planID, duration: duration, name: draft.name)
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
                let additions = draft.additions.compactMap { id in practice.clients.first { $0.id == id } }
                let details = if draft.group == nil {
                    practice.clientSidebarDetails(for: draft.members + additions, identifiedClientID: draft.client.id)
                } else {
                    practice.clientSidebarDetails
                }
                Text("Members").font(.subheadline.weight(.semibold))
                ForEach(draft.members) { member in
                    let pendingRemoval = member.id == draft.removedMemberID
                    HStack {
                        memberLabel(member, detail: details[member.id])
                        Spacer()
                        if member.id == draft.group?.ownerID {
                            Text("Owner").foregroundStyle(.secondary)
                        } else if draft.members.count > 1 {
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
                ForEach(additions) { member in
                    HStack {
                        memberLabel(member, detail: details[member.id])
                        Spacer()
                        Button {
                            draft.additions.removeAll { $0 == member.id }
                            draft.message = nil
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(member.name) from draft")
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
                Text("Booked visits keep their rosters. Each member keeps their prepaid sessions.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            if let handover = draft.scheduleHandover {
                let format = Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
                Toggle("Transfer personal repeats to the group", isOn: $draft.useWeeklySchedule)
                    .toggleStyle(.checkbox)
                if draft.useWeeklySchedule {
                    ForEach(handover.slots) { slot in
                        let pattern = slot.recurrence.label(for: slot.firstTime.start, calendar: practice.calendar)
                        let time = slot.firstTime.start.formatted(format.hour().minute())
                        Text("\(pattern) · \(time) · \(slot.firstTime.duration) min")
                    }
                    Text("Starting \(handover.effectiveDay.formatted(format.month(.abbreviated).day())), unbooked visits use the group roster. Booked visits stay personal.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }

            TextField("Group name (optional)", text: $draft.name)
            if let pricing = draft.pricing {
                Picker("Default session length", selection: $draft.duration) {
                    if draft.duration == nil { Text("Choose a duration").tag(nil as Int?) }
                    ForEach(pricing.durations, id: \.self) { Text("\($0) minutes").tag(Optional($0)) }
                }
            } else {
                TextField("Default session length (minutes)", value: $draft.duration, format: .number)
            }
            if let message = draft.message {
                Text(message).foregroundStyle(.secondary)
            } else if draft.pricing?.durations.isEmpty == true {
                Text("Add session lengths in SlotIt Settings.").foregroundStyle(.secondary)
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
