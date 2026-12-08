import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneGroupEditor: View {
    let practice: PhonePractice
    let client: Client
    let group: ClientGroup?
    let onGroupEdit: (String, GroupEditReceipt) -> Void
    let didSave: (ClientGroup) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var options: Options?
    @State private var draft = Draft()
    @State private var initial = Draft()
    @State private var choosingMember = false
    @State private var confirmingDiscard = false
    @State private var confirmingReload = false
    @State private var saving = false
    @State private var loadAttempt = 0
    @State private var error: String?
    @State private var stale = false
    @State private var showingSaveError = false

    private struct Options: Sendable {
        let offer: PracticeStore.GroupSchedulingOptions
        let profiles: [ClientProfile]
        let handover: GroupScheduleHandover?
    }

    private struct Draft: Equatable {
        var name = ""
        var duration: Int?
        var additions: [UUID] = []
        var removal: UUID?
        var handover = false
    }

    private var hasChanges: Bool { draft != initial }
    private var members: [Client] { options?.offer.group?.members ?? [client] }
    private var memberCount: Int { members.count - (draft.removal == nil ? 0 : 1) + draft.additions.count }
    private var canSave: Bool {
        guard let options else { return false }
        return hasChanges && draft.duration != nil && memberCount >= (group == nil ? 2 : 1) &&
            memberCount <= (options.offer.pricing?.maximumPeople ?? Int.max) &&
            (1...1440).contains(draft.duration ?? 0) && !saving
    }

    var body: some View {
        NavigationStack {
            Form {
                if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                        if stale {
                            Button("Review Latest Group") { confirmingReload = true }
                        } else if options == nil {
                            Button("Try Again") { loadAttempt += 1 }
                        }
                    }
                }
                if let options {
                    rosterSection(options)
                    defaultsSection(options.offer.pricing)
                    if let handover = options.handover { scheduleSection(handover) }
                } else if error == nil {
                    ProgressView("Opening group editor")
                }
            }
            .navigationTitle(group == nil ? "Create Group" : "Edit Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancel)
                        .keyboardShortcut(.cancelAction)
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(group == nil ? "Create" : "Save", action: save)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!canSave || stale)
                        .accessibilityIdentifier("save-group")
                }
            }
        }
        .interactiveDismissDisabled(hasChanges || saving)
        .task(id: loadAttempt) { await load() }
        .sheet(isPresented: $choosingMember) {
            if let options {
                PhoneGroupMemberPicker(profiles: options.profiles, candidates: eligibleMembers(options.profiles)) { memberID in
                    draft.additions.append(memberID)
                    error = nil
                }
            }
        }
        .alert("Discard group changes?", isPresented: $confirmingDiscard) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) { dismiss() }
        } message: {
            Text("Your changes to this group will be lost.")
        }
        .alert("Review the latest group?", isPresented: $confirmingReload) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) {
                options = nil
                draft = Draft()
                initial = draft
                loadAttempt += 1
            }
        } message: {
            Text("The saved group will replace this draft.")
        }
        .alert("Couldn’t save the group", isPresented: $showingSaveError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func rosterSection(_ options: Options) -> some View {
        let owner = options.offer.group?.ownerID ?? (group == nil ? client.id : nil)
        let identities = phoneGroupIdentities(options.profiles)
        return Section {
            ForEach(members) { member in
                HStack {
                    PhoneGroupPersonLabel(client: member, detail: identities[member.id])
                    Spacer()
                    if owner == member.id {
                        Text("Owner").foregroundStyle(.secondary)
                    } else if members.count > 1 {
                        let removing = draft.removal == member.id
                        Button(removing ? "Keep" : "Remove", role: removing ? nil : .destructive) {
                            draft.removal = removing ? nil : member.id
                            error = nil
                        }
                        .buttonStyle(.borderless)
                        .disabled(draft.removal != nil && !removing)
                        .accessibilityLabel("\(removing ? "Keep" : "Remove") \(member.name)")
                    }
                }
            }
            ForEach(draft.additions, id: \.self) { id in
                if let member = options.profiles.first(where: { $0.client.id == id })?.client {
                    HStack {
                        PhoneGroupPersonLabel(client: member, detail: identities[id])
                        Spacer()
                        Button(role: .destructive) {
                            draft.additions.removeAll { $0 == id }
                            error = nil
                        } label: {
                            PhoneRowActionIcon(systemName: "minus.circle", tint: .red)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Remove \(member.name) from the draft")
                    }
                }
            }
            Button("Add Member", systemImage: "person.badge.plus") { choosingMember = true }
                .disabled(memberCount >= (options.offer.pricing?.maximumPeople ?? Int.max))
                .accessibilityIdentifier("add-group-member")
        } header: {
            Text("Members")
        } footer: {
            if draft.removal != nil {
                Text("Booked visits keep their rosters.")
            } else if memberCount >= (options.offer.pricing?.maximumPeople ?? Int.max) {
                Text("This group has reached the maximum people per session.")
            }
        }
    }

    private func defaultsSection(_ pricing: SessionPricing?) -> some View {
        Section {
            TextField("Group name (optional)", text: $draft.name)
            if let pricing {
                Picker("Default session length", selection: $draft.duration) {
                    if draft.duration == nil { Text("Choose a duration").tag(nil as Int?) }
                    ForEach(pricing.durations, id: \.self) { duration in
                        Text("\(duration) minutes").tag(Optional(duration))
                    }
                }
            } else {
                TextField("Default session length (minutes)", value: $draft.duration, format: .number)
                    .keyboardType(.numberPad)
            }
        } footer: {
            if pricing?.durations.isEmpty == true { Text("Add a session length in Pricing Settings to save the group.") }
        }
    }

    private func scheduleSection(_ handover: GroupScheduleHandover) -> some View {
        let format = phoneGroupDateFormat(practice.calendar)
        return Section {
            Toggle("Transfer personal repeats to the group", isOn: $draft.handover)
            if draft.handover {
                ForEach(handover.slots) { slot in
                    let repeatLabel = slot.recurrence.label(for: slot.firstTime.start, calendar: practice.calendar)
                    let timeLabel = slot.firstTime.start.formatted(format.hour().minute())
                    LabeledContent(repeatLabel, value: "\(timeLabel) · \(slot.firstTime.duration) min")
                }
            }
        } footer: {
            if draft.handover {
                let day = handover.effectiveDay.formatted(format.weekday(.abbreviated).month(.abbreviated).day().year())
                Text("Starting \(day), unbooked visits use the group roster. Booked visits stay personal.")
            }
        }
    }

    private func eligibleMembers(_ profiles: [ClientProfile]) -> [Client] {
        let today = AppointmentTime.dayKey(practice.now, in: practice.calendar)
        let existing = Set(members.map(\.id) + draft.additions)
        return profiles.map(\.client).filter { $0.isActive(on: today) && !existing.contains($0.id) }
    }

    private func load() async {
        let clientID = client.id
        let groupID = group?.id
        stale = false
        error = nil
        do {
            let data = try await practice.reader.read { store in
                let offer = try store.groupSchedulingOptions(clientID: clientID, groupID: groupID)
                guard offer.group?.id == groupID else { throw ClientGroupError.groupChanged }
                return Options(offer: offer, profiles: try store.clientProfiles(),
                               handover: groupID == nil ? try store.groupScheduleHandover(for: clientID) : nil)
            }
            guard !Task.isCancelled else { return }
            let offer = data.offer
            let next = Draft(name: offer.group?.defaults.name ?? "",
                             duration: offer.defaultDuration)
            options = data
            initial = next
            draft = next
        } catch {
            guard !Task.isCancelled else { return }
            self.error = phoneGroupError(error)
        }
    }

    private func cancel() {
        if hasChanges { confirmingDiscard = true }
        else { dismiss() }
    }

    private func save() {
        guard canSave, !stale, let options, let duration = draft.duration else { return }
        let group = options.offer.group
        let defaults = GroupDefaults(planID: group?.defaults.planID, duration: duration, name: draft.name)
        saving = true
        do {
            let saved: ClientGroup
            if let group {
                saved = try practice.store.updateGroupDefaults(groupID: group.id, expectedRevisionID: group.revisionID,
                    defaults: defaults, adding: draft.additions, removing: draft.removal) { receipt in
                        onGroupEdit("Edit Group", receipt)
                    }
            } else {
                saved = try practice.store.createClientGroup(memberIDs: [client.id] + draft.additions,
                    defaults: defaults, handingOver: draft.handover ? options.handover : nil)
            }
            didSave(saved)
            dismiss()
        } catch {
            saving = false
            stale = requiresLatestGroup(error)
            self.error = phoneGroupError(error)
            showingSaveError = true
        }
    }

    private func requiresLatestGroup(_ error: Error) -> Bool {
        switch error as? ClientGroupError {
        case .groupChanged, .scheduleHandoverChanged, .capacityExceeded, .selectDuration, .memberUnavailable: true
        default: false
        }
    }
}

struct PhoneGroupMemberPicker: View {
    let profiles: [ClientProfile]
    let candidates: [Client]
    let select: (UUID) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var search = ""

    var body: some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let identities = phoneGroupIdentities(profiles)
        let matches = candidates.filter { member in
            query.isEmpty || member.matchesName(query) || identities[member.id]?.localizedStandardContains(query) == true
        }
        NavigationStack {
            List {
                if matches.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "No available clients" : "No matching clients",
                                           systemImage: "person.crop.circle")
                }
                ForEach(matches) { member in
                    Button {
                        select(member.id)
                        dismiss()
                    } label: {
                        PhoneGroupPersonLabel(client: member, detail: identities[member.id])
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .accessibilityIdentifier("group-member-\(member.id.uuidString)")
                }
            }
            .navigationTitle("Add Member")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $search, prompt: "Search clients")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
    }
}

struct PhoneGroupPersonLabel: View {
    let client: Client
    let detail: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(client.name)
            if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
        }
        .accessibilityElement(children: .combine)
    }
}

func phoneGroupIdentities(_ profiles: [ClientProfile]) -> [UUID: String] {
    let duplicates = Dictionary(grouping: profiles) {
        $0.client.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
    var labels: [UUID: String] = [:]
    for items in duplicates.values where items.count > 1 {
        let byDetail = Dictionary(grouping: items) { profile in
            let details = profile.details
            let digits = details.phone?.filter(\.isNumber) ?? ""
            let phone = digits.count < 4 ? nil : "Phone •••• \(digits.suffix(4))"
            return [details.nickname, phone, details.email, details.postalAddress?.city]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
        for (detail, items) in byDetail {
            for item in items {
                let id = item.client.id
                let reference = "ID \(id.uuidString.prefix(8))"
                labels[id] = detail.isEmpty ? reference : (items.count == 1 ? detail : "\(reference) · \(detail)")
            }
        }
    }
    return labels
}

func phoneGroupDateFormat(_ calendar: Calendar) -> Date.FormatStyle {
    Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone)
}

func phoneGroupError(_ error: Error) -> String {
    if let conflict = error as? PracticeRevisionConflict { return conflict.localizedDescription }
    return switch error as? ClientGroupError {
    case .selectMembers: "Choose another client to join the group."
    case .keepGroupMember: "Keep at least one existing member."
    case .memberUnavailable: "Choose a client who is active today."
    case .capacityExceeded: "This group exceeds the maximum people per session."
    case .selectDuration: "Choose an available session length."
    case .groupChanged: "This group changed. Review the latest group before saving."
    case .scheduleHandoverChanged: "The personal schedule or transfer date changed. Review it before saving."
    case .groupDisbandNeedsReview: "Review the affected bookings and assign any remaining group sessions."
    case .chooseGroupOwner: "Choose an active member to own the group."
    case .transferGroupOwnershipFirst: "Transfer ownership before removing the current owner."
    default: "Try again."
    }
}
