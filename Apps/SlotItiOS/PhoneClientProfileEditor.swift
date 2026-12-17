import SlotItDomain
import SlotItStore
import SwiftUI
import UniformTypeIdentifiers

struct PhoneProfileEditReceipt: Sendable {
    let title: String
    let before: ClientProfileSnapshot
    let after: ClientProfileSnapshot
}

struct PhoneClientProfileEditor: View {
    let practice: PhonePractice
    let pricing: SessionPricing?
    let didSave: (ClientProfile, PhoneProfileEditReceipt?) -> Void
    private let draftID: UUID

    @Environment(\.dismiss) private var dismiss
    @Environment(\.tracksPayments) private var tracksPayments
    @State private var draft: PhoneClientProfileDraft
    @State private var baseline: PhoneClientProfileDraft
    @State private var saveFailure: String?
    @State private var isStale = false
    @State private var isSaving = false
    @State private var confirmingDiscard = false
    @State private var confirmingReload = false
    @State private var showingSaveFailure = false
    @State private var draftWriteFailed = false
    @State private var addingFile = false
    @State private var fileFailed = false

    init(practice: PhonePractice, profile: ClientProfile?, pricing: SessionPricing?,
         didSave: @escaping (ClientProfile, PhoneProfileEditReceipt?) -> Void) {
        let initial = PhoneClientProfileDraft(profile)
        self.init(practice: practice, draftID: UUID(), recovery: PhoneClientProfileRecovery(draft: initial, baseline: initial),
                  pricing: pricing, didSave: didSave)
    }

    init(practice: PhonePractice, draftID: UUID, recovery: PhoneClientProfileRecovery, pricing: SessionPricing?,
         didSave: @escaping (ClientProfile, PhoneProfileEditReceipt?) -> Void) {
        self.practice = practice
        self.draftID = draftID
        self.pricing = pricing
        self.didSave = didSave
        _draft = State(initialValue: recovery.draft)
        _baseline = State(initialValue: recovery.baseline)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let saveFailure {
                    Section {
                        Label(saveFailure, systemImage: "exclamationmark.circle")
                            .foregroundStyle(.red)
                            .accessibilityIdentifier("profile-save-error")
                        if isStale {
                            Button("Open Latest Profile") { confirmingReload = true }
                        }
                    }
                }
                if draftWriteFailed {
                    Text("Couldn’t keep this draft for reopening. You can save the profile here.")
                        .foregroundStyle(.secondary)
                }
                Section("Name") {
                    TextField("First name", text: $draft.firstName)
                        .autocorrectionDisabled()
                    TextField("Last name", text: $draft.lastName)
                        .autocorrectionDisabled()
                    TextField("Nickname", text: text($draft.details.nickname),
                              prompt: Text(draft.firstName.isEmpty ? "Nickname" : draft.firstName))
                        .autocorrectionDisabled()
                        .accessibilityLabel("Nickname")
                        .accessibilityIdentifier("profile-nickname")
                }
                Section("Sessions") {
                    if tracksPayments {
                        sessionLengthPicker
                        pricePlanPicker
                        Toggle("No Charge", isOn: Binding(
                            get: { draft.details.noCharge == true },
                            set: { draft.details.noCharge = $0 ? true : nil }
                        ))
                    } else {
                        TextField("Default session length (minutes)", value: $draft.details.soloSessionLength, format: .number)
                            .keyboardType(.numberPad)
                    }
                }
                Section("Contact") {
                    TextField("Phone", text: text($draft.details.phone))
                        .textContentType(.telephoneNumber)
                        .keyboardType(.phonePad)
                    TextField("Email", text: text($draft.details.email))
                        .textContentType(.emailAddress)
                        .keyboardType(.emailAddress)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("Address") {
                    TextField("Line 1", text: $draft.address.line1).textContentType(.streetAddressLine1)
                    TextField("Line 2", text: $draft.address.line2).textContentType(.streetAddressLine2)
                    TextField("City", text: $draft.address.city).textContentType(.addressCity)
                    TextField("Postal code / ZIP", text: $draft.address.postalCode).textContentType(.postalCode)
                }
                Section("Dates") {
                    PhoneProfileDateField(title: "Birthday", value: $draft.details.birthday,
                                          calendar: birthdayCalendar, referenceDate: birthdayReference,
                                          latestDate: birthdayReference)
                    PhoneProfileDateField(title: "Start date", value: $draft.details.activeFrom,
                                          calendar: practice.calendar, referenceDate: practice.now)
                }
                Section("Notes") {
                    TextField("Notes", text: text($draft.details.notes), axis: .vertical)
                        .lineLimit(3...8)
                }
                fileSection
                Section("Web Links") {
                    ForEach($draft.webLinks) { $link in
                        VStack(alignment: .leading, spacing: 8) {
                            TextField("Name", text: $link.label)
                            TextField("Web address", text: $link.address, prompt: Text("https://"))
                                .textContentType(.URL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("Remove Link", role: .destructive) {
                                draft.webLinks.removeAll { $0.id == link.id }
                            }
                            .accessibilityLabel(link.label.isEmpty ? "Remove link" : "Remove \(link.label)")
                        }
                        .buttonStyle(.borderless)
                    }
                    Button("Add Web Link", systemImage: "link.badge.plus") {
                        draft.webLinks.append(.init())
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .navigationTitle(draft.profile == nil ? "New Client" : "Edit Profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", action: cancel)
                        .keyboardShortcut(.cancelAction)
                        .disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(isSaving || isStale || !draft.canSave || (draft.profile != nil && !hasChanges))
                        .accessibilityIdentifier("save-client-profile")
                }
            }
        }
        .onChange(of: draft) { keepDraft() }
        .fileImporter(isPresented: $addingFile, allowedContentTypes: [.data]) { result in
            do {
                draft.addFile(try PhoneClientFile(picking: result.get()))
            } catch {
                fileFailed = true
            }
        }
        .alert("Couldn’t link the file", isPresented: $fileFailed) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("Check that you can open it in Files, then try again.")
        }
        .task {
            guard let original = draft.profile else { return }
            if let latest = try? await practice.reader.read({ try $0.clientProfile(id: original.id) }),
               latest.revisionID != original.revisionID {
                isStale = true
                saveFailure = "This profile changed while you were editing it."
            }
        }
        .interactiveDismissDisabled(hasChanges || isSaving)
        .alert("Discard profile changes?", isPresented: $confirmingDiscard) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) { discardDraft() }
        } message: {
            Text("Your edits to this profile will be lost.")
        }
        .alert("Open the latest profile?", isPresented: $confirmingReload) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive, action: reload)
        } message: {
            Text("Your draft will be replaced with the saved profile.")
        }
        .alert("Couldn’t save the profile", isPresented: $showingSaveFailure) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveFailure ?? "")
        }
    }

    private var hasChanges: Bool { draft != baseline }

    private var fileSection: some View {
        Section {
            ForEach(draft.files) { file in
                VStack(alignment: .leading, spacing: 8) {
                    TextField("File label", text: Binding(
                        get: { file.label },
                        set: { draft.renameFile(file.id, to: $0) }
                    ))
                    .accessibilityLabel("File label")
                    .autocorrectionDisabled()
                    if file.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text("Enter a label for this file.").font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Remove Link", role: .destructive) { draft.removeFile(file.id) }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove link to \(file.label)")
                }
            }
            Button("Add File…", systemImage: "doc.badge.plus") { addingFile = true }
        } header: {
            Text("Files")
        } footer: {
            Text("Choose the file on each device. Labels sync across devices. Removing a link removes it everywhere and keeps the file.")
        }
    }

    private var birthdayCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }

    private var birthdayReference: Date {
        let today = AppointmentTime.dayKey(practice.now, in: practice.calendar)
        return (try? AppointmentTime(civilDate: today, minuteOfDay: 720, zone: .gmt, duration: 1).start) ?? practice.now
    }

    private var sessionLengthPicker: some View {
        let durations = pricing?.durations ?? []
        return Picker("Default session length", selection: $draft.details.soloSessionLength) {
            Text("None").tag(nil as Int?)
            if let saved = draft.details.soloSessionLength, !durations.contains(saved) {
                Text("\(saved) minutes").tag(Optional(saved))
            }
            ForEach(durations, id: \.self) { duration in
                Text("\(duration) minutes").tag(Optional(duration))
            }
        }
    }

    private var pricePlanPicker: some View {
        let plans = pricing?.plans ?? []
        let initialPlanID = draft.profile == nil ? pricing?.defaultPlanID : nil
        // Preview the default. The store assigns it when an unassigned new client is saved.
        let selection = Binding<UUID?> {
            draft.details.soloPricingPlanID ?? initialPlanID
        } set: { id in
            if id != initialPlanID || draft.details.soloPricingPlanID != nil {
                draft.details.soloPricingPlanID = id
            }
        }
        return Picker("Price plan", selection: selection) {
            if initialPlanID == nil {
                Text("No plan").tag(nil as UUID?)
            }
            if let saved = selection.wrappedValue, !plans.contains(where: { $0.id == saved }) {
                Text("Unavailable").tag(Optional(saved))
            }
            ForEach(plans) { plan in Text(plan.name).tag(Optional(plan.id)) }
        }
        .disabled(pricing == nil)
    }

    private func text(_ field: Binding<String?>) -> Binding<String> {
        Binding(get: { field.wrappedValue ?? "" }, set: { field.wrappedValue = $0.isEmpty ? nil : $0 })
    }

    private func cancel() {
        if hasChanges { confirmingDiscard = true }
        else { discardDraft() }
    }

    private func draftRecord() throws -> LocalPracticeDraft {
        let recovery = PhoneClientProfileRecovery(draft: draft, baseline: baseline)
        return LocalPracticeDraft(id: draftID, kind: .clientProfile, payload: try JSONEncoder().encode(recovery))
    }

    private func keepDraft() {
        do {
            if hasChanges { try practice.store.saveLocalDraft(draftRecord()) }
            else { try practice.store.discardLocalDraft(id: draftID) }
            draftWriteFailed = false
        } catch {
            draftWriteFailed = true
        }
    }

    private func discardDraft() {
        do {
            try practice.store.discardLocalDraft(id: draftID)
            dismiss()
        } catch {
            saveFailure = "Couldn’t discard the draft. Try again."
            showingSaveFailure = true
        }
    }

    private func save() {
        guard !isSaving, !isStale, draft.canSave, draft.profile == nil || hasChanges else { return }
        isSaving = true
        do {
            let details = try draft.savedDetails()
            try practice.store.saveLocalDraft(draftRecord())
            let saved: ClientProfile
            let receipt: PhoneProfileEditReceipt?
            if let profile = draft.profile {
                let edit = try practice.store.editClientProfile(clientID: profile.id,
                    expectedRevisionID: profile.revisionID, name: draft.name, details: details, fileLocations: draft.fileLocations,
                    completingDraft: draftID)
                saved = edit.after.profile
                receipt = edit.before == edit.after ? nil :
                    PhoneProfileEditReceipt(title: "Edit Profile", before: edit.before, after: edit.after)
            } else {
                saved = try practice.store.addClientProfile(name: draft.name, details: details,
                    fileLocations: draft.fileLocations, completingDraft: draftID)
                receipt = nil
            }
            baseline = draft
            didSave(saved, receipt)
            dismiss()
        } catch {
            isSaving = false
            isStale = (error as? ScheduleError) == .clientProfileChanged
            saveFailure = phoneProfileSaveMessage(error)
            showingSaveFailure = true
        }
    }

    private func reload() {
        guard let id = draft.profile?.id else { return }
        do {
            let latest = try practice.store.clientProfile(id: id)
            try practice.store.discardLocalDraft(id: draftID)
            let updated = PhoneClientProfileDraft(latest)
            draft = updated
            baseline = updated
            isStale = false
            saveFailure = nil
        } catch {
            saveFailure = "Couldn’t open the latest profile. Try again."
        }
    }
}

private struct PhoneProfileDateField: View {
    let title: String
    @Binding var value: String?
    let calendar: Calendar
    let referenceDate: Date
    var latestDate: Date?

    var body: some View {
        VStack(alignment: .trailing, spacing: 12) {
            Toggle(title, isOn: Binding(
                get: { value != nil },
                set: { value = $0 ? AppointmentTime.dayKey(referenceDate, in: calendar) : nil }
            ))
            if let value {
                let selected = Binding<Date>(
                    get: { (try? AppointmentTime(civilDate: value, minuteOfDay: 720,
                                                  zone: calendar.timeZone, duration: 1).start) ?? referenceDate },
                    set: { self.value = AppointmentTime.dayKey($0, in: calendar) }
                )
                Group {
                    if let latestDate {
                        DatePicker(title, selection: selected, in: ...latestDate, displayedComponents: .date)
                    } else {
                        DatePicker(title, selection: selected, displayedComponents: .date)
                    }
                }
                .labelsHidden()
                .accessibilityLabel(title)
                .environment(\.calendar, calendar)
                .environment(\.timeZone, calendar.timeZone)
            }
        }
    }
}

struct PhoneClientProfileRecovery: Codable {
    let draft: PhoneClientProfileDraft
    let baseline: PhoneClientProfileDraft
}

struct PhoneClientProfileDraft: Codable, Equatable {
    struct SavedProfile: Codable, Equatable {
        let id: UUID
        let name: String
        let revisionID: UUID
    }

    struct WebLink: Codable, Equatable, Identifiable {
        let id: UUID
        var label: String
        var address: String

        init(id: UUID = UUID(), label: String = "", address: String = "") {
            self.id = id
            self.label = label
            self.address = address
        }

        func reference(original: ClientReference?) throws -> ClientReference {
            let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: text), let host = url.host, !host.isEmpty,
                  url.scheme?.lowercased() == "https" || original?.target == .web(url)
            else { throw ScheduleError.invalidReference }
            return ClientReference(id: id, label: label.isEmpty ? text : label, target: .web(url))
        }
    }

    let profile: SavedProfile?
    private let originalFirstName: String
    private let originalLastName: String
    private let originalAddress: ClientAddress
    var firstName: String
    var lastName: String
    var details: ClientDetails
    var address: ClientAddress
    var webLinks: [WebLink]
    // Only the local recovery draft carries pending Files permissions.
    private var addedFiles: [UUID: PhoneClientFile]?

    init(_ profile: ClientProfile?) {
        self.profile = profile.map { SavedProfile(id: $0.client.id, name: $0.client.name, revisionID: $0.revisionID) }
        details = profile?.details ?? ClientDetails()
        let nameParts = profile?.client.name.split(maxSplits: 1, whereSeparator: \.isWhitespace) ?? []
        firstName = details.firstName ?? nameParts.first.map(String.init) ?? ""
        lastName = details.lastName ?? nameParts.dropFirst().first.map(String.init) ?? ""
        originalFirstName = firstName
        originalLastName = lastName
        address = details.postalAddress ?? ClientAddress(line1: details.address ?? "")
        originalAddress = address
        webLinks = details.references.compactMap { reference in
            guard case .web(let url) = reference.target else { return nil }
            return WebLink(id: reference.id, label: reference.label, address: url.absoluteString)
        }
    }

    var canSave: Bool {
        !firstName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            files.allSatisfy { !$0.label.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    var name: String {
        if firstName == originalFirstName, lastName == originalLastName, let profile { return profile.name }
        return [firstName, lastName].map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }.joined(separator: " ")
    }

    var files: [ClientReference] { details.references.filter { $0.target == .desktopFile } }
    var fileLocations: [UUID: ClientFileLocation] { addedFiles?.mapValues(\.location) ?? [:] }

    mutating func addFile(_ file: PhoneClientFile) {
        let reference = ClientReference(label: file.url.lastPathComponent, target: .desktopFile)
        details.references.append(reference)
        if addedFiles == nil { addedFiles = [:] }
        addedFiles?[reference.id] = file
    }

    mutating func renameFile(_ id: UUID, to label: String) {
        guard let index = details.references.firstIndex(where: { $0.id == id }) else { return }
        details.references[index] = ClientReference(id: id, label: label, target: .desktopFile)
    }

    mutating func removeFile(_ id: UUID) {
        details.references.removeAll { $0.id == id }
        addedFiles?[id] = nil
        if addedFiles?.isEmpty == true { addedFiles = nil }
    }

    func savedDetails() throws -> ClientDetails {
        var saved = details
        if profile == nil || firstName != originalFirstName || lastName != originalLastName {
            saved.firstName = firstName.trimmingCharacters(in: .whitespacesAndNewlines)
            saved.lastName = lastName.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if address != originalAddress {
            saved.address = nil
            saved.postalAddress = address
        }
        let oldReferences = Dictionary(uniqueKeysWithValues: details.references.map { ($0.id, $0) })
        var webReferences = Dictionary(uniqueKeysWithValues: try webLinks.map { link in
            (link.id, try link.reference(original: oldReferences[link.id]))
        })
        saved.references = details.references.compactMap { reference in
            reference.target == .desktopFile ? reference : webReferences.removeValue(forKey: reference.id)
        }
        saved.references.append(contentsOf: webLinks.compactMap { webReferences[$0.id] })
        return saved
    }
}

func phoneProfileSaveMessage(_ error: Error) -> String {
    if let conflict = error as? PracticeRevisionConflict { return conflict.localizedDescription }
    if (error as? LocalPracticeDraftError) == .changed {
        return "SlotIt has another unfinished edit. Reopen SlotIt to finish or discard that draft, then try again."
    }
    if (error as? ClientGroupError) == .transferGroupOwnershipFirst {
        return "Transfer the groups this client owns before archiving them."
    }
    return switch error as? ScheduleError {
    case .clientProfileChanged: "This profile changed while you were editing it."
    case .invalidReference: "Enter a full web address, such as https://example.com."
    case .invalidTime: "Check the client’s start date and birthday."
    case .missingClientName: "Enter a first name."
    default: "Try again."
    }
}
