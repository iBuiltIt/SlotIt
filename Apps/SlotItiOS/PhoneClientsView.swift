import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneClientsView: View {
    let practice: PhonePractice
    let onProfileEdit: (PhoneProfileEditReceipt) -> Void
    let onOpenVisit: (UUID, Date) -> Void
    let dataRevision: Int

    @Environment(\.scenePhase) private var scenePhase
    @State private var list = ClientList.active
    @State private var search = ""
    @State private var profiles: [ClientProfile]?
    @State private var attention: Set<UUID> = []
    @State private var pricing: SessionPricing?
    @State private var loadFailed = false
    @State private var showingNewClient = false
    @State private var refresh = 0

    private enum ClientList: String, CaseIterable {
        case active = "Active"
        case archived = "Archived"
    }

    init(practice: PhonePractice, dataRevision: Int = 0, onProfileEdit: @escaping (PhoneProfileEditReceipt) -> Void = { _ in },
         onOpenVisit: @escaping (UUID, Date) -> Void) {
        self.practice = practice
        self.onProfileEdit = onProfileEdit
        self.onOpenVisit = onOpenVisit
        self.dataRevision = dataRevision
    }

    var body: some View {
        NavigationStack {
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
            .searchable(text: $search, prompt: "Search clients")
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
                }
            }
            .task(id: refresh) { await load() }
            .onChange(of: dataRevision) { refresh += 1 }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { refresh += 1 }
            }
            .refreshable { await load() }
        }
    }

    @ViewBuilder
    private func profileRows(_ profiles: [ClientProfile]) -> some View {
        let today = AppointmentTime.dayKey(practice.now, in: practice.calendar)
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        let details = phoneClientIdentityLabels(profiles)
        let listed = profiles.filter { profile in
            let client = profile.client
            return client.isArchived(on: today) == (list == .archived) &&
                (query.isEmpty || client.matchesName(query) || details[client.id]?.localizedStandardContains(query) == true)
        }
        if listed.isEmpty && !loadFailed {
            let title = query.isEmpty ? (list == .active ? "No active clients" : "No archived clients") : "No matching clients"
            ContentUnavailableView(title, systemImage: query.isEmpty ? "person.crop.circle" : "magnifyingglass")
        }
        ForEach(listed, id: \.client.id) { profile in
            let id = profile.client.id
            let needsAttention = attention.contains(id)
            NavigationLink {
                PhoneClientDetailView(practice: practice, initialProfile: profile, identity: details[id],
                                      pricing: pricing, needsAttention: needsAttention, onOpenVisit: onOpenVisit,
                                      didChange: update, didChangeAttention: { refresh += 1 })
            } label: {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(profile.client.name)
                        if let detail = details[id] {
                            Text(detail).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                    Spacer()
                    if needsAttention {
                        Image(systemName: "exclamationmark.circle.fill")
                            .foregroundStyle(.red)
                            .accessibilityHidden(true)
                    }
                }
            }
            .accessibilityValue(needsAttention ? "Needs Attention" : "")
            .accessibilityIdentifier("client-\(id.uuidString)")
        }
    }

    private func update(_ saved: ClientProfile, receipt: PhoneProfileEditReceipt?) {
        var current = profiles ?? []
        current.removeAll { $0.client.id == saved.client.id }
        current.append(saved)
        profiles = sorted(current)
        refresh += 1
        if let receipt { onProfileEdit(receipt) }
    }

    private func load() async {
        let request = refresh
        do {
            let (loaded, pricing) = try await practice.reader.read { store in
                (try store.clientProfiles(), try? store.sessionPricing().settings)
            }
            guard !Task.isCancelled, request == refresh else { return }
            self.profiles = sorted(loaded)
            self.pricing = pricing
            loadFailed = false
        } catch {
            guard !Task.isCancelled, request == refresh else { return }
            loadFailed = true
            return
        }
        if let ids = try? await practice.reader.read({ try $0.sessionAttentionSummary().clientIDs }),
           !Task.isCancelled, request == refresh {
            attention = ids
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
    let practice: PhonePractice
    let identity: String?
    let pricing: SessionPricing?
    let onOpenVisit: (UUID, Date) -> Void
    let didChange: (ClientProfile, PhoneProfileEditReceipt?) -> Void
    let didChangeAttention: () -> Void

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss
    @State private var profile: ClientProfile
    @State private var needsAttention: Bool
    @State private var balance: SessionBalance?
    @State private var showingEditor = false
    @State private var showingArchive = false
    @State private var loadFailed = false
    @State private var actionMessage: String?
    @State private var refresh = 0

    init(practice: PhonePractice, initialProfile: ClientProfile, identity: String?, pricing: SessionPricing?,
         needsAttention: Bool, onOpenVisit: @escaping (UUID, Date) -> Void,
         didChange: @escaping (ClientProfile, PhoneProfileEditReceipt?) -> Void, didChangeAttention: @escaping () -> Void) {
        self.practice = practice
        self.identity = identity
        self.pricing = pricing
        self.onOpenVisit = onOpenVisit
        self.didChange = didChange
        self.didChangeAttention = didChangeAttention
        _profile = State(initialValue: initialProfile)
        _needsAttention = State(initialValue: needsAttention)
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
                if let balance {
                    LabeledContent("Sessions left", value: phoneSessionCount(balance.remainingQuarterUnits))
                }
                NavigationLink {
                    PhoneClientHistoryView(practice: practice, client: profile.client, onOpenVisit: onOpenVisit) {
                        refresh += 1
                        didChangeAttention()
                    }
                } label: {
                    Label("History", systemImage: needsAttention ? "exclamationmark.circle.fill" : "clock")
                }
                .accessibilityValue(needsAttention ? "Needs Attention" : "")
                .accessibilityIdentifier("open-client-history")
            }
            profileSections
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
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if !archived && !profile.client.hasProfileConflict {
                    Button("Edit Profile") { showingEditor = true }
                }
            }
        }
        .sheet(isPresented: $showingEditor) {
            PhoneClientProfileEditor(practice: practice, profile: profile, pricing: pricing) { saved, receipt in
                profile = saved
                didChange(saved, receipt)
                refresh += 1
            }
        }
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
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh += 1 }
        }
        .refreshable { await load() }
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
        let files = details.references.filter { $0.target == .desktopFile }
        let links = details.references.filter { $0.target != .desktopFile }
        if let nickname = details.greetingName ?? profile.client.name.split(whereSeparator: \.isWhitespace).first.map(String.init) {
            Section("Profile") {
                LabeledContent("Nickname", value: nickname)
                if let birthday { LabeledContent("Birthday", value: birthday) }
                if let startDate { LabeledContent("Start date", value: startDate) }
            }
        }
        if details.phone != nil || details.email != nil || address != nil {
            Section("Contact") {
                if let phone = details.phone { LabeledContent("Phone", value: phone).textSelection(.enabled) }
                if let email = details.email { LabeledContent("Email", value: email).textSelection(.enabled) }
                if let address { LabeledContent("Address", value: address).textSelection(.enabled) }
            }
        }
        if details.soloSessionLength != nil || details.soloPricingPlanID != nil || details.noCharge == true {
            Section("Sessions") {
                if let length = details.soloSessionLength {
                    LabeledContent("Default session length", value: "\(length) minutes")
                }
                if let planID = details.soloPricingPlanID {
                    LabeledContent("Price plan", value: pricing?.plans.first { $0.id == planID }?.name ?? "Unavailable")
                }
                if details.noCharge == true { Text("No Charge") }
            }
        }
        if let notes = details.notes, !notes.isEmpty {
            Section("Notes") { Text(notes).textSelection(.enabled) }
        }
        if !files.isEmpty {
            Section("Files") {
                ForEach(files) { reference in
                    LabeledContent(reference.label, value: "On your Mac")
                }
            }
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
            let (latest, balance) = try await practice.reader.read {
                (try $0.clientProfile(id: id), try $0.sessionBalance(for: id))
            }
            guard !Task.isCancelled, request == refresh else { return }
            profile = latest
            self.balance = balance
            loadFailed = false
        } catch {
            guard !Task.isCancelled, request == refresh else { return }
            loadFailed = true
        }
        if let hasAttention = try? await practice.reader.read({ try $0.sessionAttentionSummary().clientIDs.contains(id) }),
           !Task.isCancelled, request == refresh {
            needsAttention = hasAttention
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
                labels[id] = detail.isEmpty ? reference : (matches.count == 1 ? detail : "\(reference) · \(detail)")
            }
        }
    }
    return labels
}
