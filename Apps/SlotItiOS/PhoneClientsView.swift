import SlotItDomain
import SlotItStore
import SwiftUI

enum PhoneClientDestination: Hashable {
    case profile(UUID)
    case detail(PhoneClientScreen)

    static func detail(_ content: PhoneClientScreen.Content) -> Self {
        .detail(PhoneClientScreen(content: content))
    }
}

struct PhoneClientScreen: Hashable {
    enum Content {
        case history(Client, PhoneClientHistoryView.ReadingPosition)
        case group(ClientGroup, client: Client, past: Bool)
        case purchases(PhonePurchaseOwner, allowsEdits: Bool)
        case purchase(UUID, GroupPackagePurchase, needsReview: Bool, owner: PhonePurchaseOwner, allowsEdits: Bool)
    }

    let id = UUID()
    let content: Content

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

struct PhoneClientsView: View {
    let practice: PhonePractice
    let onProfileEdit: (PhoneProfileEditReceipt) -> Void
    let onOpenVisit: (UUID, Date) -> Void
    let didChangeWorkspace: () -> Void
    let dataRevision: Int
    let history: PhoneScheduleHistory?
    let profilesOnly: Bool
    let personalPurchaseAccess: PhonePersonalPurchaseAccess?

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.phoneClientSyncNow) private var syncNow
    @Environment(\.phoneWorkspaceNavigation) private var navigation
    @State private var list = ClientList.active
    @State private var search = ""
    @State private var attentionOnly = false
    @State private var profiles: [ClientProfile]?
    @Environment(\.phoneAttentionClientIDs) private var attention
    @State private var pricing: SessionPricing?
    @State private var loadFailed = false
    @State private var showingNewClient = false
    @State private var standalonePath: [PhoneClientDestination] = []
    @State private var refresh = 0

    private enum ClientList: String, CaseIterable {
        case active = "Active"
        case archived = "Archived"
    }

    private var today: String {
        AppointmentTime.dayKey(practice.now, in: practice.calendar)
    }

    init(practice: PhonePractice, dataRevision: Int = 0,
         history: PhoneScheduleHistory? = nil, profilesOnly: Bool = false,
         personalPurchaseAccess: PhonePersonalPurchaseAccess? = nil,
         onProfileEdit: @escaping (PhoneProfileEditReceipt) -> Void = { _ in },
         didChangeWorkspace: @escaping () -> Void = {},
         onOpenVisit: @escaping (UUID, Date) -> Void) {
        self.practice = practice
        self.onProfileEdit = onProfileEdit
        self.onOpenVisit = onOpenVisit
        self.dataRevision = dataRevision
        self.didChangeWorkspace = didChangeWorkspace
        self.history = history
        self.profilesOnly = profilesOnly
        self.personalPurchaseAccess = personalPurchaseAccess
    }

    var body: some View {
        NavigationStack(path: clientPath) {
            List {
                Picker("Client list", selection: $list) {
                    ForEach(ClientList.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("client-list-filter")
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))

                if loadFailed {
                    Section {
                        Text("Couldn’t load clients.").foregroundStyle(.secondary)
                        Button("Try Again") { refresh += 1 }
                    }
                }
                if let profiles {
                    profileRows(profiles)
                } else if !loadFailed {
                    ProgressView("Loading clients")
                }
            }
            .navigationTitle("Clients")
            .phoneWorkspaceMenu()
            .searchable(text: $search, placement: .navigationBarDrawer(displayMode: .always), prompt: "Search clients")
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button("New Client", systemImage: "plus") { showingNewClient = true }
                        .accessibilityIdentifier("new-client")
                        .disabled(profiles == nil)
                }
            }
            .sheet(isPresented: $showingNewClient) {
                PhoneClientProfileEditor(practice: practice, profile: nil, pricing: pricing) { saved, receipt in
                    update(saved, receipt: receipt)
                    list = .active
                    search = ""
                    attentionOnly = false
                }
            }
            .refreshable {
                await syncNow?()
                await load()
            }
            .navigationDestination(for: PhoneClientDestination.self) { destination in
                switch destination {
                case .profile(let id):
                    if let profile = profiles?.first(where: { $0.client.id == id }) {
                        details(profile)
                            .id(id)
                    } else if profiles == nil && !loadFailed {
                        ProgressView("Loading client")
                            .phoneWorkspaceMenu()
                    } else {
                        ContentUnavailableView("Client unavailable", systemImage: "person.crop.circle")
                            .phoneWorkspaceMenu()
                    }
                case .detail(let destination):
                    detailScreen(destination.content)
                }
            }
        }
        .task(id: refresh) { await load() }
        .onChange(of: dataRevision) { refresh += 1 }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh += 1 }
        }
    }

    private var clientPath: Binding<[PhoneClientDestination]> {
        Binding(get: { navigation?.clients ?? standalonePath }, set: { path in
            if let navigation {
                navigation.setClientPath(path)
            } else {
                standalonePath = path
            }
        })
    }

    @ViewBuilder
    private func detailScreen(_ screen: PhoneClientScreen.Content) -> some View {
        switch screen {
        case .history(let client, let reading):
            PhoneClientHistoryView(practice: practice, client: client, canEditVisits: !profilesOnly,
                                   reading: reading, onBookingEdit: { history?.record($0, title: "Delete Visit") },
                                   onPurchaseEdit: { history?.record($0) }, didChangeAttention: changed)
        case .group(let group, let client, let past):
            PhoneGroupDetails(practice: practice, initial: group, client: client, past: past,
                              canChange: client.isActive(on: today), dataRevision: dataRevision,
                              onOpenClient: openRelated, onOpenVisit: onOpenVisit,
                              onGroupEdit: { history?.record($0, $1) }, didChange: changed)
        case .purchases(let owner, let allowsEdits):
            PhonePurchaseHistory(practice: practice, owner: owner, dataRevision: dataRevision,
                                 allowsEdits: allowsEdits, didChange: changed)
        case .purchase(let id, let receipt, let needsReview, let owner, let allowsEdits):
            PhonePurchaseDetails(practice: practice, purchaseID: id, initial: receipt,
                                 needsReview: needsReview, owner: owner, allowsEdits: allowsEdits,
                                 dataRevision: dataRevision, onEdit: { history?.record($0) }, didChange: changed)
        }
    }

    @ViewBuilder
    private func profileRows(_ profiles: [ClientProfile]) -> some View {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let listProfiles = profilesInList(profiles, archived: list == .archived)
        let identities = phoneClientIdentityLabels(listProfiles)
        let attentionCount = listProfiles.count { attention.contains($0.client.id) }
        let listed = listProfiles.filter { profile in
            (!attentionOnly || attention.contains(profile.client.id))
                && (query.isEmpty || profile.client.matchesName(query)
                    || identities[profile.client.id]?.localizedStandardContains(query) == true)
        }
        Toggle("Needs Attention (\(attentionCount))", isOn: $attentionOnly)
            .accessibilityIdentifier("client-attention-filter")

        if listed.isEmpty && !loadFailed {
            let title = if attentionOnly && attentionCount == 0 {
                "No clients need attention"
            } else if !query.isEmpty {
                "No matching clients"
            } else {
                list == .active ? "No active clients" : "No archived clients"
            }
            ContentUnavailableView(title, systemImage: query.isEmpty ? "person.crop.circle" : "magnifyingglass")
        }
        ForEach(listed, id: \.client.id) { profile in
            let id = profile.client.id
            let needsAttention = attention.contains(id)
            let hasBirthday = ClientBirthday.occurs(profile.details.birthday ?? "", on: today)
                && profile.client.isActive(on: today)
            NavigationLink(value: PhoneClientDestination.profile(id)) {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(profile.client.name)
                        if let detail = identities[id] {
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    Spacer()
                    if hasBirthday { BirthdaySymbol(phrase: "Birthday", announces: false) }
                    if needsAttention {
                        PhoneAttentionDot()
                    }
                }
            }
            .accessibilityValue([needsAttention ? "Needs Attention" : nil, hasBirthday ? "Birthday" : nil]
                .compactMap { $0 }.joined(separator: ", "))
            .accessibilityIdentifier("client-\(id.uuidString)")
        }
    }

    private func profilesInList(_ profiles: [ClientProfile], archived: Bool) -> [ClientProfile] {
        let date = today
        return profiles.filter { $0.client.isArchived(on: date) == archived }
    }

    private func details(_ profile: ClientProfile) -> some View {
        let id = profile.client.id
        let current = profiles?.first(where: { $0.client.id == id }) ?? profile
        let peers = profilesInList(profiles ?? [current], archived: current.client.isArchived(on: today))
        return PhoneClientDetailView(practice: practice, initialProfile: profile,
                                     identity: phoneClientIdentityLabels(peers)[id],
                                     pricing: pricing, history: history,
                                     dataRevision: dataRevision, profilesOnly: profilesOnly,
                                     personalPurchaseAccess: personalPurchaseAccess,
                                     openHistory: { client in
                                         let reading = PhoneClientHistoryView.ReadingPosition(needsAttention: attention.contains(client.id))
                                         clientPath.wrappedValue.append(.detail(.history(client, reading)))
                                     },
                                     didChange: update, didChangeRelatedData: changed)
    }

    private func openRelated(_ id: UUID) {
        navigation?.openClient(id)
    }

    private func changed() {
        refresh += 1
        didChangeWorkspace()
    }

    private func update(_ saved: ClientProfile, receipt: PhoneProfileEditReceipt?) {
        var current = profiles ?? []
        current.removeAll { $0.client.id == saved.client.id }
        current.append(saved)
        profiles = sorted(current)
        changed()
        if let receipt {
            history?.record(receipt)
            onProfileEdit(receipt)
        }
    }

    private func load() async {
        let start = PhoneVerificationLoadTiming.begin()
        let request = refresh
        do {
            let (loaded, pricing) = try await practice.reader.read { store in
                (try store.clientProfiles(), try? store.sessionPricing().settings)
            }
            guard !Task.isCancelled, request == refresh else { return }
            self.profiles = sorted(loaded)
            self.pricing = pricing
            loadFailed = false
            PhoneVerificationLoadTiming.record(.clients, since: start)
        } catch {
            guard !Task.isCancelled, request == refresh else { return }
            loadFailed = true
            return
        }
    }

    private func sorted(_ profiles: [ClientProfile]) -> [ClientProfile] {
        profiles.sorted { first, second in
            let order = first.client.name.localizedStandardCompare(second.client.name)
            if order == .orderedSame { return first.client.id.uuidString < second.client.id.uuidString }
            return order == .orderedAscending
        }
    }
}

private struct PhoneClientDetailView: View {
    @Environment(\.tracksPayments) private var tracksPayments
    let practice: PhonePractice
    let identity: String?
    let pricing: SessionPricing?
    let didChange: (ClientProfile, PhoneProfileEditReceipt?) -> Void
    let didChangeRelatedData: () -> Void
    let history: PhoneScheduleHistory?
    let dataRevision: Int
    let profilesOnly: Bool
    let personalPurchaseAccess: PhonePersonalPurchaseAccess?
    let openHistory: (Client) -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var profile: ClientProfile
    @State private var locations: [UUID: ClientFileLocation] = [:]
    @Environment(\.phoneAttentionClientIDs) private var attention
    private var needsAttention: Bool { attention.contains(profile.client.id) }
    @State private var sheet: ClientSheet?
    @State private var relatedRevision = 0
    @State private var showingArchive = false
    @State private var loadFailed = false
    @State private var actionMessage: String?
    @State private var refresh = 0

    private enum ClientSheet: Identifiable {
        case profile, profileConflict, group, purchase, transfer
        case connectedPurchase(PhonePersonalPurchaseAccess)

        var id: String {
            switch self {
            case .profile: "profile"
            case .profileConflict: "profile-conflict"
            case .group: "group"
            case .purchase: "purchase"
            case .transfer: "transfer"
            case .connectedPurchase: "connected-purchase"
            }
        }
    }

    init(practice: PhonePractice, initialProfile: ClientProfile, identity: String?, pricing: SessionPricing?,
         history: PhoneScheduleHistory?, dataRevision: Int,
         profilesOnly: Bool, personalPurchaseAccess: PhonePersonalPurchaseAccess?,
         openHistory: @escaping (Client) -> Void,
         didChange: @escaping (ClientProfile, PhoneProfileEditReceipt?) -> Void, didChangeRelatedData: @escaping () -> Void) {
        self.practice = practice
        self.identity = identity
        self.pricing = pricing
        self.didChange = didChange
        self.didChangeRelatedData = didChangeRelatedData
        self.history = history
        self.dataRevision = dataRevision
        self.profilesOnly = profilesOnly
        self.personalPurchaseAccess = personalPurchaseAccess
        self.openHistory = openHistory
        _profile = State(initialValue: initialProfile)
    }

    var body: some View {
        List {
            if loadFailed {
                Section {
                    Text("Couldn’t refresh this profile.").foregroundStyle(.secondary)
                    Button("Try Again") { refresh += 1 }
                }
            }
            Section {
                if let identity {
                    Text(identity).foregroundStyle(.secondary)
                }
                if profile.client.hasProfileConflict {
                    Button("Review Profile Conflict", systemImage: "exclamationmark.triangle") { sheet = .profileConflict }
                        .accessibilityIdentifier("review-profile-conflict")
                }
                Button {
                    openHistory(profile.client)
                } label: {
                    HStack {
                        Label("History", systemImage: "clock")
                        if needsAttention { PhoneAttentionDot() }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .foregroundStyle(.primary)
                }
                .accessibilityValue(needsAttention ? "Needs Attention" : "")
                .accessibilityIdentifier("open-client-history")
            }
            profileSections
            if !profilesOnly, !profile.client.hasProfileConflict {
                PhoneGroupSections(practice: practice, client: profile.client, dataRevision: relatedRevision,
                                   createGroup: { sheet = .group })
                PhonePurchaseSection(practice: practice, client: profile.client, dataRevision: relatedRevision,
                                     buy: { sheet = .purchase }, mode: .local(transfer: { sheet = .transfer }))
            } else if let access = personalPurchaseAccess, !profile.client.hasProfileConflict {
                PhonePurchaseSection(practice: practice, client: profile.client, dataRevision: dataRevision + relatedRevision,
                    buy: {
                        guard access.isAvailable() else { return }
                        sheet = .connectedPurchase(access)
                    }, mode: .connected(canBuy: access.isAvailable()))
            }
            Section {
                if archived {
                    Button("Restore Client") { changeArchive(false) }
                } else {
                    Button("Archive Client…", role: .destructive) { showingArchive = true }
                }
            }
            .disabled(profile.client.hasProfileConflict)
        }
        .navigationTitle(profile.client.name)
        .phoneWorkspaceMenu()
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if !archived && !profile.client.hasProfileConflict {
                    Button("Edit Profile") { sheet = .profile }
                }
            }
        }
        .sheet(item: $sheet) { selection in clientEditor(selection) }
        .alert("Archive \(profile.client.name)?", isPresented: $showingArchive) {
            Button("Cancel", role: .cancel) {}
            Button("Archive Client", role: .destructive) { changeArchive(true) }
        } message: {
            Text("New standing visits will stop. Booked visits and session history will stay available.")
        }
        .alert("Couldn’t change this client’s status", isPresented: Binding(
            get: { actionMessage != nil }, set: { if !$0 { actionMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(actionMessage ?? "")
        }
        .task(id: refresh) { await load() }
        .onChange(of: dataRevision) {
            refresh += 1
            relatedRevision += 1
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh += 1 }
        }
        .refreshable { await load() }
    }

    @ViewBuilder
    private func clientEditor(_ selection: ClientSheet) -> some View {
        switch selection {
        case .profile:
            PhoneClientProfileEditor(practice: practice, profile: profile, pricing: pricing) { saved, receipt in
                profile = saved
                didChange(saved, receipt)
                refresh += 1
            }
        case .profileConflict:
            ClientProfileConflictReview(store: practice.store, reader: practice.reader, clientID: profile.client.id) {
                history?.invalidate(profiles: [profile.client.id])
                refresh += 1
                didChangeRelatedData()
            }
        case .group:
            PhoneGroupEditor(practice: practice, client: profile.client, group: nil, onGroupEdit: { history?.record($0, $1) }) { _ in
                relatedDataChanged()
            }
        case .purchase:
            PhonePurchaseEditor(practice: practice, account: .personal(profile.client.id),
                                onEdit: { history?.record($0) }, didSave: relatedDataChanged)
        case .connectedPurchase(let access):
            PhonePurchaseEditor(practice: practice, account: .personal(profile.client.id),
                connectedAccess: access, onEdit: { _ in }, didSave: relatedDataChanged)
        case .transfer:
            PhonePurchaseTransferEditor(practice: practice, client: profile.client, didSave: relatedDataChanged)
        }
    }

    private func relatedDataChanged() {
        relatedRevision += 1
        didChangeRelatedData()
    }

    private var archived: Bool {
        profile.client.isArchived(on: AppointmentTime.dayKey(practice.now, in: practice.calendar))
    }

    @ViewBuilder
    private var profileSections: some View {
        let details = profile.details
        let address = formattedAddress(details)
        let birthday = dateText(details.birthday, zone: .gmt)
        let startDate = dateText(details.activeFrom, zone: practice.calendar.timeZone)
        let length = details.soloSessionLength.map { "\($0) minutes" } ?? "—"
        let plan = details.soloPricingPlanID.map { id in
            pricing?.plans.first { $0.id == id }?.name ?? "Unavailable"
        } ?? "No plan"
        let files = details.references.filter { $0.target == .desktopFile }
        let links = details.references.filter { $0.target != .desktopFile }
        if let nickname = details.greetingName ?? profile.client.name.split(whereSeparator: \.isWhitespace).first.map(String.init) {
            Section("Profile") {
                LabeledContent("Nickname", value: nickname)
            }
        }
        Section("Sessions") {
            LabeledContent("Default session length", value: length)
            if tracksPayments {
                LabeledContent("Price plan", value: plan)
                if details.noCharge == true { LabeledContent("Billing", value: "No Charge") }
            }
        }
        if details.phone != nil || details.email != nil || address != nil {
            Section("Contact") {
                if let phone = details.phone { LabeledContent("Phone", value: phone).textSelection(.enabled) }
                if let email = details.email { LabeledContent("Email", value: email).textSelection(.enabled) }
                if let address { LabeledContent("Address", value: address).textSelection(.enabled) }
            }
        }
        if birthday != nil || startDate != nil {
            Section("Dates") {
                if let birthday { LabeledContent("Birthday", value: birthday) }
                if let startDate { LabeledContent("Start date", value: startDate) }
            }
        }
        if let notes = details.notes, !notes.isEmpty {
            Section("Notes") { Text(notes).textSelection(.enabled) }
        }
        if !files.isEmpty {
            PhoneClientFiles(practice: practice, profile: profile, files: files, locations: locations) { saved, receipt in
                didChange(saved, receipt)
                refresh += 1
            }
            .disabled(loadFailed || profile.client.hasProfileConflict)
        }
        if !links.isEmpty {
            Section("Web Links") {
                ForEach(links) { reference in
                    if case .web(let url) = reference.target {
                        if url.scheme?.lowercased() == "https" {
                            Link(reference.label, destination: url)
                        } else {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(reference.label)
                                Text(url.absoluteString)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
        }
    }

    private func dateText(_ civilDate: String?, zone: TimeZone) -> String? {
        guard let civilDate,
              let time = try? AppointmentTime(civilDate: civilDate, minuteOfDay: 720, zone: zone, duration: 1)
        else { return nil }
        var calendar = practice.calendar
        calendar.timeZone = zone
        return time.start.formatted(Date.FormatStyle(calendar: calendar, timeZone: zone).month().day().year())
    }

    private func formattedAddress(_ details: ClientDetails) -> String? {
        guard let address = details.postalAddress else { return details.address }
        let city = [address.city, address.postalCode].filter { !$0.isEmpty }.joined(separator: "  ")
        let lines = [address.line1, address.line2, city].filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func load() async {
        let id = profile.client.id
        let request = refresh
        do {
            let (latest, grants) = try await practice.reader.read { store in
                let latest = try store.clientProfileForDisplay(id: id)
                var grants: [UUID: ClientFileLocation] = [:]
                for file in latest.details.references where file.target == .desktopFile {
                    grants[file.id] = try store.clientFileLocator(clientID: id, referenceID: file.id)
                }
                return (latest, grants)
            }
            guard !Task.isCancelled, request == refresh else { return }
            profile = latest
            locations = grants
            loadFailed = false
        } catch {
            guard !Task.isCancelled, request == refresh else { return }
            loadFailed = true
        }
    }

    private func changeArchive(_ archive: Bool) {
        do {
            let edit = try practice.store.editClientArchive(archive, clientID: profile.client.id,
                                                             expectedRevisionID: profile.revisionID)
            let receipt = edit.before == edit.after ? nil :
                PhoneProfileEditReceipt(title: archive ? "Archive Client" : "Restore Client", before: edit.before, after: edit.after)
            didChange(edit.after.profile, receipt)
            dismiss()
        } catch {
            actionMessage = phoneProfileSaveMessage(error)
            refresh += 1
        }
    }
}

func phoneSessionCount(_ quarterUnits: Int) -> String {
    (Double(quarterUnits) / 4).formatted()
}

private func phoneClientIdentityLabels(_ profiles: [ClientProfile]) -> [UUID: String] {
    let sameNames = Dictionary(grouping: profiles) {
        $0.client.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
    }
    var labels: [UUID: String] = [:]
    for duplicates in sameNames.values where duplicates.count > 1 {
        let sameDetails = Dictionary(grouping: duplicates) { profile in
            let details = profile.details
            let phone = details.phone?.filter(\.isNumber) ?? ""
            let lastDigits = phone.count >= 4 ? "Phone •••• \(phone.suffix(4))" : nil
            return [details.nickname, lastDigits, details.email, details.postalAddress?.city]
                .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }.joined(separator: " · ")
        }
        for (detail, matches) in sameDetails {
            for profile in matches {
                let id = profile.client.id
                let reference = "ID \(id.uuidString.prefix(8))"
                if matches.count > 1 {
                    labels[id] = detail.isEmpty ? reference : "\(reference) · \(detail)"
                } else if !detail.isEmpty {
                    labels[id] = detail
                }
            }
        }
    }
    return labels
}
