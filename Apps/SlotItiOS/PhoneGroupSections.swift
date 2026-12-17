import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneGroupSections: View {
    let practice: PhonePractice
    let client: Client
    let dataRevision: Int
    let createGroup: () -> Void
    @Environment(\.scenePhase) private var scenePhase
    @State private var active: [ClientGroup] = []
    @State private var past: [ClientGroup] = []
    @State private var loaded = false
    @State private var failed = false
    @State private var refresh = 0

    var body: some View {
        Section("Groups") {
            if failed {
                Text("Couldn’t load groups.").foregroundStyle(.secondary)
                Button("Try Again") { refresh += 1 }
            } else if !loaded {
                ProgressView("Loading groups")
            }
            ForEach(active) { group in groupLink(group, past: false) }
            if loaded && canCreate {
                Button("Create Group…", systemImage: "person.2.badge.plus", action: createGroup)
                    .accessibilityIdentifier("create-group")
            }
        }
        .task(id: refresh) { await loadGroups() }
        .onChange(of: dataRevision) { refresh += 1 }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh += 1 }
        }
        if !past.isEmpty {
            Section("Past Groups") {
                ForEach(past) { group in groupLink(group, past: true) }
            }
        }
    }

    private var canCreate: Bool {
        client.isActive(on: AppointmentTime.dayKey(practice.now, in: practice.calendar))
    }

    private func groupLink(_ group: ClientGroup, past: Bool) -> some View {
        NavigationLink(value: PhoneClientDestination.detail(.group(group, client: client, past: past))) {
            Text(group.roster.name)
        }
        .accessibilityIdentifier("group-\(group.id.uuidString)")
    }

    private func loadGroups() async {
        let clientID = client.id
        let request = refresh
        do {
            let (current, disbanded) = try await practice.reader.read { store in
                let active = try store.clientGroups().filter { $0.members.contains { $0.id == clientID } }
                let past = try store.disbandedClientGroups().filter { $0.members.contains { $0.id == clientID } }
                return (active, past)
            }
            guard !Task.isCancelled, request == refresh else { return }
            active = current
            past = disbanded
            loaded = true
            failed = false
        } catch {
            guard !Task.isCancelled, request == refresh else { return }
            failed = true
        }
    }
}

struct PhoneGroupDetails: View {
    let practice: PhonePractice
    let client: Client
    let canChange: Bool
    let dataRevision: Int
    let onOpenClient: (UUID) -> Void
    let onOpenVisit: (UUID, Date) -> Void
    let onGroupEdit: (String, GroupEditReceipt) -> Void
    let didChange: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var snapshot: Snapshot
    @State private var refresh = 0
    @State private var loadFailed = false
    @State private var sheet: Sheet?
    @State private var purchaseConflict: PackagePurchaseConflictReview?
    @State private var disbanded = false

    private enum Sheet: String, Identifiable {
        case edit, ownership, disband, assign, metadata, overages
        var id: Self { self }
    }

    private struct Snapshot: Sendable {
        let group: ClientGroup
        let past: Bool
        var profiles: [ClientProfile] = []
        var finances: GroupFinances?
        var metadataReview: GroupMetadataReview?
        var unassigned: [GroupPackage: Int] { finances?.balances.filter { $0.value > 0 } ?? [:] }
    }

    init(practice: PhonePractice, initial: ClientGroup, client: Client, past: Bool, canChange: Bool, dataRevision: Int,
         onOpenClient: @escaping (UUID) -> Void, onOpenVisit: @escaping (UUID, Date) -> Void,
         onGroupEdit: @escaping (String, GroupEditReceipt) -> Void, didChange: @escaping () -> Void) {
        self.practice = practice
        self.client = client
        self.canChange = canChange
        self.dataRevision = dataRevision
        self.onOpenClient = onOpenClient
        self.onOpenVisit = onOpenVisit
        self.onGroupEdit = onGroupEdit
        self.didChange = didChange
        _snapshot = State(initialValue: Snapshot(group: initial, past: past))
    }

    private var group: ClientGroup { snapshot.group }
    private var past: Bool { snapshot.past }
    private var mayEdit: Bool { !past && canChange && !loadFailed && snapshot.metadataReview == nil }
    private var ownerCandidates: [Client] {
        let today = AppointmentTime.dayKey(practice.now, in: practice.calendar)
        return group.members.filter { $0.id != group.ownerID && $0.isActive(on: today) }
    }

    var body: some View {
        List {
            if loadFailed {
                Section {
                    Text("Couldn’t refresh this group.").foregroundStyle(.secondary)
                    Button("Try Again") { refresh += 1 }
                }
            }
            Section("Group Details") {
                if past { Text("Disbanded group").foregroundStyle(.secondary) }
                LabeledContent("Owner", value: group.owner?.name ?? "Choose an owner")
                LabeledContent("Default session length", value: "\(group.defaults.duration) minutes")
                if (mayEdit || (past && group.ownerID == nil)) && !loadFailed && !ownerCandidates.isEmpty {
                    Button(group.ownerID == nil ? "Choose Owner" : "Transfer Ownership…") { sheet = .ownership }
                        .accessibilityIdentifier("transfer-group-ownership")
                }
            }
            Section("Members") {
                let identities = phoneGroupIdentities(snapshot.profiles)
                ForEach(group.members) { member in
                    Button { onOpenClient(member.id) } label: {
                        PhoneGroupPersonLabel(client: member, detail: identities[member.id])
                    }
                    .accessibilityHint("Opens the client’s profile")
                }
            }
            if !snapshot.unassigned.isEmpty {
                Section("Unassigned Sessions") {
                    ForEach(sortedPhoneGroupPackages(snapshot.unassigned), id: \.self) { package in
                        LabeledContent(phoneGroupPackageLabel(package), value: snapshot.unassigned[package, default: 0].formatted())
                    }
                    Button("Assign Existing Group Sessions…") { sheet = .assign }
                        .disabled(loadFailed)
                }
            }
            if let finances = snapshot.finances, !finances.purchases.isEmpty {
                Section("Purchases") {
                    NavigationLink("Group Purchase History", value: PhoneClientDestination.detail(
                        .purchases(.group(group), allowsEdits: true)
                    ))
                    .accessibilityIdentifier("group-purchase-history")
                    ForEach(finances.conflicts, id: \.purchaseID) { conflict in
                        Button {
                            purchaseConflict = conflict
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Review Purchase Conflict…")
                                if let receipt = conflict.options.compactMap(\.purchase).first {
                                    Text(phonePurchaseDateLabel(receipt.date, calendar: practice.calendar, locale: .current))
                                        .font(.subheadline).foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
            }
            if let finances = snapshot.finances, finances.openOverages > 0 || !finances.adjustments.isEmpty {
                Section("Overages") {
                    Button(finances.openOverages > 0 ? "Review Overage…" : "Overage History…") { sheet = .overages }
                        .accessibilityIdentifier("group-overages")
                        .disabled(loadFailed)
                }
            }
            if mayEdit {
                Section {
                    Button("Disband Group…", role: .destructive) { sheet = .disband }
                        .accessibilityIdentifier("review-disband-group")
                }
            }
        }
        .navigationTitle(group.roster.name)
        .phoneWorkspaceMenu()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if snapshot.metadataReview != nil {
                    Button("Review Group Conflict…") { sheet = .metadata }
                } else if mayEdit {
                    Button("Edit Group") { sheet = .edit }
                        .accessibilityIdentifier("edit-group")
                }
            }
        }
        .sheet(item: $sheet, onDismiss: finishSheet) { action in
            switch action {
            case .edit:
                PhoneGroupEditor(practice: practice, client: client, group: group, onGroupEdit: onGroupEdit) { saved in
                    apply(saved)
                }
            case .ownership:
                PhoneGroupOwnershipEditor(practice: practice, group: group, choices: ownerCandidates,
                                         profiles: snapshot.profiles, onGroupEdit: onGroupEdit, didSave: apply)
            case .disband:
                PhoneGroupDisbandReview(practice: practice, groupID: group.id, profiles: snapshot.profiles,
                                        onOpenVisit: { id, date in
                    sheet = nil
                    onOpenVisit(id, date)
                }, onAssign: didChange, didDisband: { disbanded = true })
            case .assign:
                PhoneGroupCreditAssignment(practice: practice, groupID: group.id, balances: snapshot.unassigned,
                                           profiles: snapshot.profiles, didSave: didChange)
            case .overages:
                PhoneGroupOverages(practice: practice, group: group, dataRevision: dataRevision,
                                   adjustments: snapshot.finances?.adjustments ?? [], didSave: didChange)
            case .metadata:
                if let review = snapshot.metadataReview {
                    GroupMetadataConflictReview(store: practice.store, review: review, revision: group.revisionID,
                                                balanceRevision: dataRevision) { balances in
                        PhoneGroupCreditAssignment(practice: practice, groupID: group.id, balances: balances,
                                                   profiles: snapshot.profiles, didSave: didChange)
                    } didSave: {
                        if let groups = try? practice.store.clientGroups(), !groups.contains(where: { $0.id == group.id }) {
                            disbanded = true
                        }
                        refresh += 1
                        didChange()
                    }
                }
            }
        }
        .sheet(isPresented: Binding(get: { purchaseConflict != nil }, set: { if !$0 { purchaseConflict = nil } })) {
            if let purchaseConflict {
                PackagePurchaseConflictSheet(store: practice.store, review: purchaseConflict, revision: refresh) {
                    refresh += 1
                    didChange()
                }
            }
        }
        .task(id: refresh) { await load() }
        .onChange(of: dataRevision) { refresh += 1 }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh += 1 }
        }
        .refreshable { await load() }
    }

    private func apply(_ saved: ClientGroup) {
        snapshot = Snapshot(group: saved, past: past, profiles: snapshot.profiles, finances: snapshot.finances)
        didChange()
    }

    private func finishSheet() {
        if disbanded {
            dismiss()
            didChange()
        } else {
            refresh += 1
        }
    }

    private func load() async {
        let groupID = group.id
        let request = refresh
        do {
            let read = try await practice.reader.read { store in
                let active = try store.clientGroups().first { $0.id == groupID }
                let closed = try active == nil ? store.disbandedClientGroups().first { $0.id == groupID } : nil
                guard let group = active ?? closed else {
                    throw ClientGroupError.groupChanged
                }
                return Snapshot(group: group, past: closed != nil, profiles: try store.clientProfiles(),
                                finances: try store.groupFinances(groupID: groupID),
                                metadataReview: try store.reviewGroupMetadata(for: groupID))
            }
            guard !Task.isCancelled, request == refresh else { return }
            snapshot = read
            loadFailed = false
        } catch {
            guard !Task.isCancelled, request == refresh else { return }
            loadFailed = true
        }
    }
}

private struct PhoneGroupOwnershipEditor: View {
    let practice: PhonePractice
    let group: ClientGroup
    let choices: [Client]
    let profiles: [ClientProfile]
    let onGroupEdit: (String, GroupEditReceipt) -> Void
    let didSave: (ClientGroup) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var selection: UUID?
    @State private var requestID = UUID()
    @State private var saving = false
    @State private var stale = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    let identities = phoneGroupIdentities(profiles)
                    Picker("Owner", selection: $selection) {
                        Text("Choose a member").tag(nil as UUID?)
                        ForEach(choices) { member in
                            let text = identities[member.id].map { "\(member.name) (\($0))" } ?? member.name
                            Text(text).tag(Optional(member.id))
                        }
                    }
                } header: {
                    Text(group.roster.name)
                } footer: {
                    Text("The owner pays for group visits that don’t have a payer yet.")
                }
                if let error {
                    Text(error).foregroundStyle(.red)
                }
            }
            .navigationTitle(group.ownerID == nil ? "Choose Group Owner" : "Transfer Ownership")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(group.ownerID == nil ? "Set Owner" : "Transfer", action: save)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(selection == nil || saving || stale)
                        .accessibilityIdentifier("save-group-owner")
                }
            }
        }
        .task {
            guard group.ownerID == nil else { return }
            let groupID = group.id
            if let candidate = try? await practice.reader.read({ try $0.suggestedGroupOwnerID(for: groupID) }),
               !Task.isCancelled, selection == nil, choices.contains(where: { $0.id == candidate }) {
                selection = candidate
            }
        }
        .onChange(of: selection) { _, _ in
            requestID = UUID()
            if !stale { error = nil }
        }
        .interactiveDismissDisabled(saving)
    }

    private func save() {
        guard let selection, !saving, !stale else { return }
        saving = true
        do {
            let saved = try practice.store.transferGroupOwnership(groupID: group.id,
                expectedRevisionID: group.revisionID, to: selection, id: requestID) { receipt in
                    onGroupEdit("Transfer Group Ownership", receipt)
                }
            didSave(saved)
            dismiss()
        } catch {
            saving = false
            stale = (error as? ClientGroupError) == .groupChanged
            self.error = stale ? "This group changed. Close this sheet and review the group again." : phoneGroupError(error)
        }
    }
}
