import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SlotItDomain
import SlotItStore

struct PurchaseDraft {
    let id = UUID()
    var date = Date.now
    var sessions = ""
    var amount = ""

    var sessionCount: Int? {
        guard let count = Int(sessions.trimmingCharacters(in: .whitespacesAndNewlines)), count > 0 else { return nil }
        return count
    }

    func amountInCents(locale: Locale) -> Int? {
        let text = amount.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = text.components(separatedBy: locale.decimalSeparator ?? ".")
        guard parts.count <= 2,
              parts.allSatisfy({ $0.allSatisfy { $0.isASCII && $0.isNumber } }),
              parts.contains(where: { !$0.isEmpty })
        else { return nil }
        let dollars = parts[0].isEmpty ? "0" : parts[0]
        let fraction = parts.count == 2 ? parts[1] : ""
        guard fraction.count <= 2 else { return nil }
        return Int(dollars + fraction.padding(toLength: 2, withPad: "0", startingAt: 0))
    }

    func purchase(timeZone: TimeZone, locale: Locale) throws -> SessionPurchase {
        guard let sessionCount, let amount = amountInCents(locale: locale) else { throw AttendanceError.invalidEntry }
        let date = try AppointmentTime(day: date, minuteOfDay: 720, zone: timeZone, duration: 1).civilDate
        return SessionPurchase(date: date, sessions: sessionCount, amount: amount)
    }
}

func sessionCountText(_ quarterUnits: Int) -> String {
    (Double(quarterUnits) / 4).formatted()
}

struct ClientProfileDraft {
    private let originalName: String?
    private let originalParts: [String]
    private var originalSavedDetails: ClientDetails?
    let clientID: UUID?
    let revisionID: UUID?
    var firstName: String
    var lastName: String
    var nickname: String
    var address: ClientAddress
    var details: ClientDetails
    var references: [ClientReferenceDraft]

    init(_ profile: ClientProfile? = nil, fileNames: [UUID: String] = [:]) {
        clientID = profile?.client.id
        revisionID = profile?.revisionID
        originalName = profile?.client.name
        details = profile?.details ?? ClientDetails()
        let parts = originalName?.split(maxSplits: 1, whereSeparator: \.isWhitespace).map(String.init) ?? []
        firstName = details.firstName ?? parts.first ?? ""
        lastName = details.lastName ?? parts.dropFirst().first?.profileTrimmed ?? ""
        originalParts = [firstName, lastName]
        nickname = details.nickname ?? firstName
        address = details.postalAddress ?? ClientAddress(line1: details.address ?? "")
        references = details.references.map { ClientReferenceDraft($0, fileName: fileNames[$0.id]) }
        // Use the same formatting for the baseline and the saved draft, including older profiles.
        originalSavedDetails = try? savedDetails()
    }

    var name: String {
        let parts = [firstName.profileTrimmed, lastName.profileTrimmed]
        if parts == originalParts, let originalName { return originalName }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    var canSave: Bool { !firstName.profileTrimmed.isEmpty }

    var hasChanges: Bool {
        name != (originalName ?? "") || (try? savedDetails()) != originalSavedDetails || !fileLocations.isEmpty
    }

    var fileLocations: [UUID: ClientFileLocation] {
        Dictionary(uniqueKeysWithValues: references.compactMap { reference in
            reference.location.map { (reference.id, $0) }
        })
    }

    func savedDetails() throws -> ClientDetails {
        var saved = details
        saved.firstName = firstName.profileTrimmed
        saved.lastName = lastName.profileTrimmed
        let customNickname = nickname.profileTrimmed
        saved.nickname = customNickname.isEmpty || customNickname == firstName.profileTrimmed ? nil : customNickname
        saved.postalAddress = ClientAddress(line1: address.line1.profileTrimmed, line2: address.line2.profileTrimmed,
                                            city: address.city.profileTrimmed, postalCode: address.postalCode.profileTrimmed)
        saved.address = nil
        saved.references = try references.map { try $0.savedReference() }
        return saved
    }
}

struct ClientReferenceDraft: Identifiable {
    let id: UUID
    var label: String
    let isFile: Bool
    let fileName: String?
    let location: ClientFileLocation?
    var webAddress: String

    init(_ reference: ClientReference, fileName: String?) {
        id = reference.id
        label = reference.label
        isFile = reference.target == .desktopFile
        self.fileName = fileName
        location = nil
        if case .web(let url) = reference.target {
            webAddress = url.absoluteString
        } else {
            webAddress = ""
        }
    }

    init(location: ClientFileLocation? = nil) {
        id = UUID()
        label = location?.url.lastPathComponent ?? ""
        isFile = location != nil
        fileName = location?.url.lastPathComponent
        self.location = location
        webAddress = ""
    }

    func savedReference() throws -> ClientReference {
        let label = label.profileTrimmed
        if isFile {
            return ClientReference(id: id, label: label.isEmpty ? fileName ?? "File" : label, target: .desktopFile)
        }
        let address = webAddress.profileTrimmed
        guard let url = URL(string: address) else { throw ScheduleError.invalidReference }
        return ClientReference(id: id, label: label.isEmpty ? address : label, target: .web(url))
    }
}

private extension String {
    var profileTrimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}

enum ClientListKind: String, CaseIterable, Identifiable {
    case active = "Active"
    case archived = "Archived"

    var id: Self { self }
}

struct ClientsView: View {
    let practice: CalendarPractice
    let clientID: UUID?
    @Binding var list: ClientListKind
    @Binding var search: String
    let searchRequest: Int
    let selectClient: (UUID?) -> Void
    let profileDraft: (UUID) -> Binding<ClientProfileDraft?>
    let openLog: (UUID, ClientLogKind) -> Void
    @State private var addingClient = false
    @State private var highlightedClientID: UUID? = nil
    @State private var searchFocused = false
    @State private var searchFocusRequest = 0

    private var otherList: ClientListKind { list == .active ? .archived : .active }

    private var listedClients: [Client] {
        practice.clients.filter { practice.isArchived($0) == (list == .archived) }
    }

    private var matchingClients: [Client] {
        let query = search.profileTrimmed
        guard !query.isEmpty else { return listedClients }
        return listedClients.filter { $0.matchesName(query) }
    }

    var body: some View {
        HStack(spacing: 0) {
            clientList
            Divider()
            Group {
                if let client = listedClients.first(where: { $0.id == clientID }) {
                    ClientProfileView(practice: practice, client: client, archived: list == .archived,
                                      canEditUsingShortcut: matchingClients.contains { $0.id == client.id },
                                      draft: profileDraft(client.id), openLog: { openLog(client.id, $0) },
                                      didChangeArchive: { archived in
                                          if archived {
                                              selectClient(nil)
                                          } else {
                                              list = .active
                                          }
                                      })
                        .id(client.id)
                } else {
                    ContentUnavailableView("Select a client", systemImage: "person.crop.circle")
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .onAppear { focusSearch() }
        .onChange(of: searchRequest) { focusSearch() }
        .onChange(of: search) { highlightedClientID = nil }
        .onChange(of: list) { highlightedClientID = nil }
        .focusedSceneValue(\.clientListActions, ClientListActions(
            search: focusSearch, changeList: toggleList,
            otherList: otherList, addClient: list == .active ? { addingClient = true } : nil
        ))
        .sheet(isPresented: $addingClient) {
            AddClientView(practice: practice) { client in
                search = ""
                list = .active
                selectClient(client.id)
            }
        }
    }

    private func focusSearch() {
        highlightedClientID = nil
        searchFocusRequest += 1
    }

    private func toggleList() {
        list = otherList
        focusSearch()
    }

    private func highlightMatch(by offset: Int) {
        let matches = matchingClients
        guard !matches.isEmpty else { return }
        let current = matches.firstIndex { $0.id == highlightedClientID }
        let start = offset > 0 ? -1 : matches.count
        let next = min(max((current ?? start) + offset, 0), matches.count - 1)
        highlightedClientID = matches[next].id
    }

    private func selectMatch() {
        let matches = matchingClients
        guard let match = matches.first(where: { $0.id == highlightedClientID }) ?? matches.first else { return }
        highlightedClientID = nil
        selectClient(match.id)
    }

    private var clientList: some View {
        VStack(spacing: 0) {
            VStack(spacing: 8) {
                HStack {
                    Picker("Client list", selection: $list) {
                        ForEach(ClientListKind.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Button { addingClient = true } label: { Image(systemName: "plus") }
                        .accessibilityLabel("Add client")
                        .help("Add client (⌘N)")
                        .disabled(list == .archived)
                }
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    ClientSearchField(text: $search, focused: $searchFocused, focusRequest: searchFocusRequest,
                                      highlight: highlightMatch, select: selectMatch)
                        .fixedSize(horizontal: false, vertical: true)
                    if !search.isEmpty {
                        Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.secondary)
                            .accessibilityLabel("Clear search")
                            .help("Clear search")
                    }
                }
                .padding(6)
                .background(.background, in: RoundedRectangle(cornerRadius: 5))
            }
            .padding(8)
            Divider()
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(matchingClients) { client in
                            let hasDraft = profileDraft(client.id).wrappedValue != nil
                            Button {
                                highlightedClientID = nil
                                selectClient(client.id)
                            } label: {
                                HStack {
                                    Text(client.name)
                                        .lineLimit(1)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    if hasDraft {
                                        Image(systemName: "pencil")
                                            .foregroundStyle(.secondary)
                                            .help("Profile edit open")
                                            .accessibilityHidden(true)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .background(client.id == clientID ? Color.accentColor.opacity(0.16) : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .overlay {
                                if searchFocused && client.id == highlightedClientID {
                                    RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: 2)
                                }
                            }
                            .accessibilityAddTraits(client.id == clientID ? .isSelected : [])
                            .accessibilityValue(hasDraft ? "Profile edit open" : "")
                            .id(client.id)
                        }
                        if matchingClients.isEmpty {
                            Text(search.profileTrimmed.isEmpty ? (list == .archived ? "No archived clients" : "No active clients") : "No matching clients")
                                .foregroundStyle(.secondary)
                                .padding(8)
                        }
                    }
                    .padding(8)
                }
                .onAppear { if let clientID { scroll.scrollTo(clientID) } }
                .onChange(of: clientID) { _, id in if let id { scroll.scrollTo(id) } }
                .onChange(of: highlightedClientID) { _, id in if let id { scroll.scrollTo(id) } }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Clients")
        }
        .frame(width: 225)
        .background(.quaternary.opacity(0.35))
    }
}

private struct ClientSearchField: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let focusRequest: Int
    let highlight: (Int) -> Void
    let select: () -> Void

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.placeholderString = "Search clients"
        field.setAccessibilityLabel("Search clients")
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.font = .systemFont(ofSize: NSFont.systemFontSize)
        field.cell?.usesSingleLineMode = true
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.field = self
        if field.stringValue != text {
            field.stringValue = text
        }
        guard focusRequest != 0, coordinator.lastFocusRequest != focusRequest else { return }
        coordinator.lastFocusRequest = focusRequest
        let request = focusRequest
        DispatchQueue.main.async { [weak field, weak coordinator] in
            guard let field, coordinator?.lastFocusRequest == request,
                  let window = field.window, window.attachedSheet == nil,
                  window.makeFirstResponder(field) else { return }
            field.selectText(nil)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(field: self) }

    @MainActor
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var field: ClientSearchField
        var lastFocusRequest = 0

        init(field: ClientSearchField) {
            self.field = field
        }

        func controlTextDidBeginEditing(_ notification: Notification) {
            field.focused = true
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            field.focused = false
        }

        func controlTextDidChange(_ notification: Notification) {
            if let editor = notification.object as? NSTextField {
                field.text = editor.stringValue
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)): field.highlight(-1)
            case #selector(NSResponder.moveDown(_:)): field.highlight(1)
            case #selector(NSResponder.insertNewline(_:)): field.select()
            default: return false
            }
            return true
        }
    }
}

private struct ClientProfileView: View {
    let practice: CalendarPractice
    let client: Client
    let archived: Bool
    let canEditUsingShortcut: Bool
    @Binding var draft: ClientProfileDraft?
    let openLog: (ClientLogKind) -> Void
    let didChangeArchive: (Bool) -> Void
    @State private var profile: ClientProfile?
    @State private var loadFailed = false
    @State private var addingSessions = false
    @State private var confirmingArchive = false
    @State private var confirmingDiscard = false
    @State private var error: String?
    @State private var referenceError: String?

    var body: some View {
        ScrollViewReader { scroll in
            profileContent(scroll: scroll)
        }
        .task { load() }
        .onChange(of: practice.clientProfileRevisions[client.id]) { load() }
        .focusedSceneValue(\.clientProfileActions, ClientProfileActions(edit: editCommand, save: saveCommand))
        .sheet(isPresented: $addingSessions) { AddSessionsView(practice: practice, client: client) }
        .alert("Archive \(client.name)?", isPresented: $confirmingArchive, presenting: profile) { profile in
            Button("Cancel", role: .cancel) {}
            Button("Archive") { changeArchive(true, profile: profile) }
        } message: { _ in
            Text(archiveMessage)
        }
        .sheet(isPresented: $confirmingDiscard) {
            discardWarning
        }
        .referenceOpenAlert($referenceError)
        .saveError($error)
    }

    private var discardWarning: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Discard profile changes?", systemImage: "exclamationmark.triangle")
                .font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text("Your changes to \(client.name)’s profile will be lost.")
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Spacer()
                Button("Keep Editing", role: .cancel) { confirmingDiscard = false }
                    .keyboardShortcut(.defaultAction)
                Button("Discard Changes", role: .destructive) {
                    confirmingDiscard = false
                    discardDraft()
                }
            }
        }
        .padding(22)
        .frame(width: 420)
        .onExitCommand { confirmingDiscard = false }
    }

    private func profileContent(scroll: ScrollViewProxy) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(client.name)
                    .font(.system(.title2, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                    .fixedSize(horizontal: false, vertical: true)
                ViewThatFits(in: .horizontal) {
                    HStack { profileActions }
                    VStack(alignment: .leading) { profileActions }
                }
                balance
                Divider()
                if let profile {
                    HStack {
                        Text("Profile").font(.headline).accessibilityAddTraits(.isHeader)
                        Spacer()
                        if archived {
                            Button("Restore") { changeArchive(false, profile: profile) }
                        } else if draft == nil {
                            Button("Edit Profile") { edit(profile) }
                                .help("Edit Profile (⌘E)")
                        }
                    }
                    if !archived, let fields = Binding($draft) {
                        ClientProfileFields(fields: fields, scroll: scroll)
                        HStack {
                            Spacer()
                            Button("Cancel", action: cancelEdit)
                                .keyboardShortcut(.cancelAction)
                                .help("Cancel edit (Esc)")
                            Button("Save Profile") { save(fields.wrappedValue) }
                                .buttonStyle(.borderedProminent)
                                .disabled(!fields.wrappedValue.canSave)
                        }
                        Divider()
                        Button("Archive…") { confirmingArchive = true }
                    } else {
                        profileDetails(profile.details)
                    }
                } else if loadFailed {
                    HStack {
                        Text("Couldn’t open the profile.")
                        Button("Try Again", action: load)
                    }
                } else {
                    ProgressView("Opening profile…")
                }
            }
            .padding(22)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var editCommand: (() -> Void)? {
        guard canEditUsingShortcut, !archived, draft == nil, let profile else { return nil }
        return { edit(profile) }
    }

    private var saveCommand: (() -> Void)? {
        guard !archived, let draft, draft.canSave else { return nil }
        return { save(draft) }
    }

    @ViewBuilder
    private var profileActions: some View {
        Button("Session Log") { openLog(.sessions) }
        Button("Purchase Log") { openLog(.purchases) }
        Button("Add Sessions…") { addingSessions = true }
    }

    @ViewBuilder
    private var balance: some View {
        if let balance = practice.sessionBalances[client.id] {
            HStack(spacing: 12) {
                stat("Bought", value: balance.purchased.formatted())
                stat("Used", value: sessionCountText(balance.usedQuarterUnits))
                stat("Remaining", value: sessionCountText(balance.remainingQuarterUnits))
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Sessions")
        } else {
            HStack {
                Text("Balance unavailable").foregroundStyle(.secondary)
                Button("Try Again") { practice.refreshBalance(for: client.id) }
            }
        }
    }

    private func stat(_ label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(value).font(.title2.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityValue(value)
    }

    private func profileDetails(_ details: ClientDetails) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                detail("Nickname", details.greetingName ?? client.name.split(whereSeparator: \.isWhitespace).first.map(String.init))
                detail("Address", formattedAddress(details))
                detail("Phone", details.phone)
                detail("Email", details.email)
                detail("Notes", details.notes)
            }
            referenceLinks("Files", references: details.references.filter { $0.target == .desktopFile })
            referenceLinks("URLs", references: details.references.filter { $0.target != .desktopFile })
        }
    }

    private func formattedAddress(_ details: ClientDetails) -> String? {
        guard let address = details.postalAddress else { return details.address }
        let lines = [address.line1, address.line2, [address.city, address.postalCode].filter { !$0.isEmpty }.joined(separator: "  ")]
            .filter { !$0.isEmpty }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private func detail(_ label: String, _ value: String?) -> some View {
        GridRow(alignment: .top) {
            Text(label).foregroundStyle(.secondary)
            Text(value ?? "—").textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func referenceLinks(_ title: String, references: [ClientReference]) -> some View {
        if !references.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                ForEach(references) { reference in
                    Button(reference.label) {
                        referenceError = practice.openReference(reference, clientID: client.id)
                    }
                        .buttonStyle(.link)
                }
            }
        }
    }

    private func edit(_ profile: ClientProfile) {
        let fileNames = profile.details.references.compactMap { reference -> (UUID, String)? in
            guard reference.target == .desktopFile,
                  let url = try? practice.store.clientFileLocation(clientID: client.id, referenceID: reference.id)
            else { return nil }
            return (reference.id, url.lastPathComponent)
        }
        draft = ClientProfileDraft(profile, fileNames: Dictionary(uniqueKeysWithValues: fileNames))
    }

    private func load() {
        profile = try? practice.store.clientProfile(id: client.id)
        loadFailed = profile == nil
    }

    private func save(_ draft: ClientProfileDraft) {
        do {
            profile = try practice.saveClientProfile(draft)
            self.draft = nil
        } catch {
            self.error = saveMessage(error)
        }
    }

    private func cancelEdit() {
        guard let draft else { return }
        if draft.hasChanges {
            confirmingDiscard = true
        } else {
            discardDraft()
        }
    }

    private func discardDraft() {
        draft = nil
        load()
    }

    private var archiveMessage: String {
        let consequence = "New standing proposals will stop. Booked visits and session history will still be available."
        return draft?.hasChanges == true ? consequence + " Unsaved profile edits will be discarded." : consequence
    }

    private func changeArchive(_ archived: Bool, profile: ClientProfile) {
        do {
            self.profile = try practice.setClientArchived(archived, profile: profile)
            draft = nil
            didChangeArchive(archived)
        } catch {
            self.error = saveMessage(error)
            load()
        }
    }
}

private struct ClientProfileFields: View {
    private enum Field: Hashable {
        case firstName, lastName, nickname, phone, email, addressLine1, addressLine2, city, postalCode, notes
        case referenceName(UUID), webAddress(UUID)
    }

    @Binding var fields: ClientProfileDraft
    let scroll: ScrollViewProxy
    @State private var pickingFiles = false
    @State private var importError: String?
    @FocusState private var focusedField: Field?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Form {
                focus(.firstName, TextField("First name", text: $fields.firstName))
                focus(.lastName, TextField("Last name", text: $fields.lastName))
                focus(.nickname, TextField("Nickname", text: $fields.nickname))
                focus(.phone, TextField("Phone", text: text($fields.details.phone)))
                focus(.email, TextField("Email", text: text($fields.details.email)))

                Section("Address") {
                    focus(.addressLine1, TextField("Line 1", text: $fields.address.line1, axis: .vertical))
                    focus(.addressLine2, TextField("Line 2", text: $fields.address.line2))
                    focus(.city, TextField("City", text: $fields.address.city))
                    focus(.postalCode, TextField("Postal code / ZIP", text: $fields.address.postalCode))
                }

                LabeledContent("Notes") {
                    notesEditor
                }
            }
            referenceEditor("Files", isFile: true) { pickingFiles = true }
            referenceEditor("URLs", isFile: false) { fields.references.append(ClientReferenceDraft()) }
        }
        .task {
            await Task.yield()
            if !Task.isCancelled { focusedField = .firstName }
        }
        .onChange(of: focusedField) { _, field in
            if let field { scroll.scrollTo(field) }
        }
        .onChange(of: fields.firstName) { old, new in
            if fields.nickname.isEmpty || fields.nickname == old { fields.nickname = new }
        }
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.data], allowsMultipleSelection: true,
                      onCompletion: addFiles)
        .alert("Couldn’t add files", isPresented: Binding(
            get: { importError != nil }, set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
    }

    private func focus(_ field: Field, _ editor: some View) -> some View {
        editor.focused($focusedField, equals: field).id(field)
    }

    private var notesEditor: some View {
        let notes = text($fields.details.notes)
        // AppKit can report Shift-Tab as the backtab character.
        let backTab = KeyEquivalent("\u{19}")
        return Text(notes.wrappedValue + "\u{200B}")
            .font(.body)
            .lineLimit(3...)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(5)
            .hidden()
            .accessibilityHidden(true)
            .overlay {
                focus(.notes, TextEditor(text: notes))
                    .font(.body)
                    .scrollDisabled(true)
                    .accessibilityLabel("Notes")
                    .onKeyPress(keys: [.tab, backTab], phases: .down) { press in
                        guard press.modifiers.subtracting(.shift).isEmpty, let window = NSApp.keyWindow else {
                            return .ignored
                        }
                        if press.key == backTab || press.modifiers.contains(.shift) {
                            focusedField = .postalCode
                        } else {
                            window.selectNextKeyView(nil)
                        }
                        return .handled
                    }
            }
            .background(.background, in: RoundedRectangle(cornerRadius: 4))
            .overlay {
                RoundedRectangle(cornerRadius: 4)
                    .strokeBorder(.quaternary)
                    .allowsHitTesting(false)
            }
    }

    private func referenceEditor(_ title: String, isFile: Bool, add: @escaping () -> Void) -> some View {
        let item = isFile ? "file" : "URL"
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                Button(action: add) { Image(systemName: "plus") }
                    .accessibilityLabel("Add \(item)")
                    .help("Add \(item)")
            }
            ForEach($fields.references) { $reference in
                if reference.isFile == isFile {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 5) {
                            LabeledContent("Name") {
                                focus(.referenceName(reference.id), TextField("Name", text: $reference.label,
                                          prompt: Text(reference.fileName ?? reference.webAddress)))
                                    .accessibilityLabel("\(item) name")
                            }
                            if isFile {
                                LabeledContent("File", value: reference.fileName ?? "Not linked on this Mac")
                            } else {
                                LabeledContent("URL") {
                                    focus(.webAddress(reference.id),
                                          TextField("URL", text: $reference.webAddress, prompt: Text("https://")))
                                        .accessibilityLabel("URL")
                                }
                            }
                        }
                        Button(role: .destructive) {
                            let id = reference.id
                            fields.references.removeAll { $0.id == id }
                        } label: { Image(systemName: "minus.circle") }
                            .accessibilityLabel("Remove \(item)")
                            .help("Remove \(item)")
                    }
                }
            }
        }
    }

    private func addFiles(_ result: Result<[URL], Error>) {
        do {
            let references = try result.get().map { url in
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                    includingResourceValuesForKeys: nil, relativeTo: nil)
                return ClientReferenceDraft(location: ClientFileLocation(url: url, bookmark: bookmark))
            }
            fields.references.append(contentsOf: references)
        } catch {
            importError = "Choose the files again."
        }
    }

    private func text(_ value: Binding<String?>) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
    }
}

struct AddClientView: View {
    let practice: CalendarPractice
    let didAdd: (Client) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ClientProfileDraft()
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Client").font(.headline).accessibilityAddTraits(.isHeader)
            ScrollViewReader { scroll in
                ScrollView {
                    ClientProfileFields(fields: $draft, scroll: scroll)
                        .padding(.trailing, 4)
                }
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save Profile", action: save)
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!draft.canSave)
            }
        }
        .padding(22)
        .frame(width: 475, height: 440)
        .saveError($error)
    }

    private func save() {
        do {
            let client = try practice.addClient(draft)
            dismiss()
            didAdd(client)
        } catch {
            self.error = saveMessage(error)
        }
    }
}

private struct AddSessionsView: View {
    let practice: CalendarPractice
    let client: Client
    @Environment(\.locale) private var locale
    @Environment(\.dismiss) private var dismiss
    @State private var draft = PurchaseDraft()
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Add Sessions").font(.headline)
                .accessibilityAddTraits(.isHeader)
            Text(client.name).foregroundStyle(.secondary)
            Form {
                DatePicker("Purchase date", selection: $draft.date, displayedComponents: .date)
                TextField("Session count", text: $draft.sessions)
                TextField("Charge (\(PracticeBilling.currency))", text: $draft.amount)
            }
            if !draft.sessions.isEmpty && draft.sessionCount == nil {
                Text("Enter a whole number of sessions.").foregroundStyle(.secondary)
            } else if !draft.amount.isEmpty && draft.amountInCents(locale: locale) == nil {
                Text("Enter a CAD amount with up to two decimal places.").foregroundStyle(.secondary)
            } else {
                Text("Charge is the total paid, including tax.").foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Record Purchase", action: recordPurchase)
                    .keyboardShortcut(.defaultAction)
                    .disabled(draft.sessionCount == nil || draft.amountInCents(locale: locale) == nil)
            }
        }
        .padding(22)
        .frame(width: 410)
        .saveError($error)
    }

    private func recordPurchase() {
        do {
            let purchase = try draft.purchase(timeZone: practice.store.timeZone, locale: locale)
            try practice.recordPurchase(purchase, clientID: client.id, id: draft.id)
            dismiss()
        } catch AttendanceError.invalidEntry {
            error = "Check the purchase date, session count, and charge."
        } catch {
            self.error = saveMessage(error)
        }
    }
}

enum ClientLogKind: Hashable {
    case sessions
    case purchases

    var title: String {
        switch self {
        case .sessions: "Session Log"
        case .purchases: "Purchase Log"
        }
    }
}

struct ClientLogIdentity: Hashable {
    let clientID: UUID
    let kind: ClientLogKind
}

struct ClientLogView: View {
    let practice: CalendarPractice
    let clientID: UUID
    let kind: ClientLogKind
    @State private var entries: [SessionLogEntry]?
    @State private var loadFailed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text(kind.title).font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if let client = practice.clients.first(where: { $0.id == clientID }) {
                    Text(client.name).foregroundStyle(.secondary)
                }
            }
            .padding(22)
            Divider()
            if let entries {
                if entries.isEmpty {
                    ContentUnavailableView(kind == .purchases ? "No purchases recorded" : "No sessions recorded",
                                           systemImage: "list.bullet")
                } else {
                    List(entries, rowContent: row).listStyle(.inset)
                }
            } else if loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t open the log", systemImage: "list.bullet")
                } actions: {
                    Button("Try Again", action: load)
                }
            } else {
                ProgressView("Opening log…").frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task { load() }
    }

    private func load() {
        let log = try? practice.store.sessionLog(for: clientID)
        entries = kind == .sessions ? log : log?.filter {
            if case .purchase = $0.activity { return true }
            return false
        }
        loadFailed = entries == nil
    }

    private func row(_ entry: SessionLogEntry) -> some View {
        let info = activity(entry.activity)
        return HStack(alignment: .top, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text(info.title).font(.body.weight(.medium))
                Text(info.detail).foregroundStyle(.secondary)
            }
            Spacer()
            Text(dateLabel(entry.date)).foregroundStyle(.secondary)
        }
        .padding(.vertical, 5)
        .accessibilityElement(children: .combine)
    }

    private func activity(_ activity: SessionLogEntry.Activity) -> (title: String, detail: String) {
        switch activity {
        case .purchase(let purchase):
            let verb = kind == .purchases ? "bought" : "added"
            return ("Purchase", "\(sessionLabel(purchase.sessions * 4)) \(verb) · \(amountLabel(purchase.amount))")
        case .refund(let refund):
            return ("Refund", "\(sessionLabel(refund.sessions * 4)) returned · \(amountLabel(refund.amount))")
        case .visit(let decision):
            let time = decision.actual ?? decision.scheduled
            let start = time.start.formatted(Date.FormatStyle(calendar: practice.calendar, timeZone: time.zone).hour().minute())
            let title = switch decision.kind {
            case .attended: "Attended"
            case .noShow: "No Show"
            case .onTimeCancellation: "Cancelled in time"
            case .lateCancellation: "Late cancellation"
            case .professionalCancellation: "Cancelled by trainer"
            }
            return (title, "\(start) · \(time.duration) min · \(sessionLabel(decision.quarterUnits)) used")
        }
    }

    private func sessionLabel(_ quarterUnits: Int) -> String {
        let number = sessionCountText(quarterUnits)
        return quarterUnits == 4 ? "\(number) session" : "\(number) sessions"
    }

    private func amountLabel(_ cents: Int) -> String {
        (Decimal(cents) / 100).formatted(.currency(code: PracticeBilling.currency))
    }

    private func dateLabel(_ date: String) -> String {
        let zone = practice.store.timeZone
        let time = try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)
        return time?.start.formatted(Date.FormatStyle(calendar: practice.calendar, timeZone: zone).year().month(.abbreviated).day()) ?? date
    }
}
