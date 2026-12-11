import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SlotItDomain
import SlotItStore

func fixedPointHundredths(_ value: String, locale: Locale) -> Int? {
    fixedPointUnits(value, fractionDigits: 2, locale: locale)
}

func fixedPointUnits(_ value: String, fractionDigits: Int, locale: Locale, allowsExtraZeros: Bool = false) -> Int? {
    let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
    var parts = text.components(separatedBy: locale.decimalSeparator ?? ".")
    guard parts.count <= 2, parts.contains(where: { !$0.isEmpty }) else { return nil }
    for index in parts.indices {
        var digits = ""
        for scalar in parts[index].unicodeScalars {
            guard scalar.properties.numericType == .decimal,
                  let digit = Character(scalar).wholeNumberValue else { return nil }
            digits += String(digit)
        }
        parts[index] = digits
    }
    let whole = parts[0].isEmpty ? "0" : parts[0]
    let fraction = parts.count == 2 ? parts[1] : ""
    guard fraction.count <= fractionDigits ||
            (allowsExtraZeros && fraction.dropFirst(fractionDigits).allSatisfy { $0 == "0" }) else { return nil }
    return Int(whole + String(fraction.prefix(fractionDigits)).padding(toLength: fractionDigits, withPad: "0", startingAt: 0))
}

func sessionCountText(_ quarterUnits: Int) -> String {
    (Double(quarterUnits) / 4).formatted()
}

private func profileDate(_ day: String, in calendar: Calendar) -> Date? {
    try? AppointmentTime(civilDate: day, minuteOfDay: 720, zone: calendar.timeZone, duration: 1).start
}

private func profileDateFormat(in calendar: Calendar) -> Date.FormatStyle {
    Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).month(.abbreviated).day().year()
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
        originalSavedDetails = try? formattedDetails()
    }

    var name: String {
        let parts = [firstName.profileTrimmed, lastName.profileTrimmed]
        if parts == originalParts, let originalName { return originalName }
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    var canSave: Bool { !firstName.profileTrimmed.isEmpty }

    var hasChanges: Bool {
        name != (originalName ?? "") || (try? formattedDetails()) != originalSavedDetails || !fileLocations.isEmpty
    }

    var fileLocations: [UUID: ClientFileLocation] {
        Dictionary(uniqueKeysWithValues: references.compactMap { reference in
            reference.location.map { (reference.id, $0) }
        })
    }

    func savedDetails() throws -> ClientDetails {
        let saved = try formattedDetails()
        // A local relink alone must preserve the stored representation of older profiles.
        if !fileLocations.isEmpty, name == originalName, saved == originalSavedDetails { return details }
        return saved
    }

    private func formattedDetails() throws -> ClientDetails {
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
    private let originalFileName: String?
    var location: ClientFileLocation?
    var fileName: String? { location?.url.lastPathComponent ?? originalFileName }
    var webAddress: String

    init(_ reference: ClientReference, fileName: String?) {
        id = reference.id
        label = reference.label
        isFile = reference.target == .desktopFile
        originalFileName = fileName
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
        originalFileName = nil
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

struct NewClientDraft: Identifiable {
    let id = UUID()
    var profile = ClientProfileDraft()

    var label: String { profile.name.isEmpty ? "New Client" : profile.name }
}

struct ClientsView: View {
    let practice: CalendarPractice
    let clientID: UUID?
    let newClientID: UUID?
    let newClientDrafts: [NewClientDraft]
    let newClientProfile: Binding<ClientProfileDraft>?
    let createClient: () -> Void
    let selectNewClient: (UUID) -> Void
    let saveNewClient: (UUID) throws -> Void
    let cancelNewClient: (UUID) -> Void
    @Binding var list: ClientListKind
    @Binding var search: String
    @Binding var attentionOnly: Bool
    let searchRequest: Int
    let groupEdits: InlineGroupEdits
    let selectClient: (UUID?) -> Void
    let profileDraft: (UUID) -> Binding<ClientProfileDraft?>
    let openPurchaseHistory: (UUID) -> Void
    let openSessions: (UUID) -> Void
    let openGroup: (UUID) -> Void
    let openPastGroup: (UUID) -> Void
    @Environment(\.pricingSettingsRevision) private var pricingSettingsRevision
    @State private var pricing: SessionPricing?
    @State private var highlightedClientID: UUID? = nil
    @State private var searchFocused = false
    @State private var searchFocusRequest = 0
    @State private var groupDropFrame: CGRect?
    @State private var workspaceSize = CGSize.zero
    @GestureState private var memberDrag: MemberDrag?

    private struct MemberDrag {
        let client: Client
        let point: CGPoint
    }

    private var otherList: ClientListKind { list == .active ? .archived : .active }

    private var birthdayClientIDs: Set<UUID> {
        Set(practice.birthdayPeople(on: .now, included: []).map(\.clientID))
    }

    private var listedClients: [Client] {
        practice.clients.filter { practice.isArchived($0) == (list == .archived) }
    }

    private var listedClientDetails: [UUID: String] {
        practice.clientSidebarDetails(for: listedClients)
    }

    private var matchingClients: [Client] {
        let query = search.profileTrimmed
        return listedClients.filter {
            (!attentionOnly || practice.attentionClientIDs.contains($0.id))
                && (query.isEmpty || $0.matchesName(query))
        }
    }

    private var attentionCount: Int {
        listedClients.count { practice.attentionClientIDs.contains($0.id) }
    }

    private var emptyListMessage: String {
        if attentionOnly && attentionCount == 0 { return "No clients need attention" }
        if !search.profileTrimmed.isEmpty { return "No matching clients" }
        return list == .archived ? "No archived clients" : "No active clients"
    }

    var body: some View {
        HStack(spacing: 0) {
            clientList
            Divider()
            profilePane
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .coordinateSpace(name: GroupMemberDragSpace.name)
        .onGeometryChange(for: CGSize.self, of: { $0.size }) { workspaceSize = $0 }
        .onPreferenceChange(GroupMemberDropFrame.self) { groupDropFrame = $0 }
        .environment(\.groupMemberDropHighlighted, targetsGroup(memberDrag?.point))
        .overlay(alignment: .topLeading) {
            if let memberDrag {
                Label(memberDrag.client.name, systemImage: "person")
                    .font(.callout.weight(.medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 5))
                    .overlay {
                        RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor.opacity(0.65))
                    }
                    .fixedSize()
                    .offset(x: memberDrag.point.x + 12, y: memberDrag.point.y + 12)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .onAppear { if newClientID == nil { focusSearch() } }
        .task(id: pricingSettingsRevision) { pricing = try? practice.store.sessionPricing().settings }
        .onChange(of: searchRequest) { focusSearch() }
        .onChange(of: search) { highlightedClientID = nil }
        .onChange(of: list) { highlightedClientID = nil }
        .onChange(of: attentionOnly) { highlightedClientID = nil }
        .focusedSceneValue(\.clientListActions, listActions)

    }

    private var listActions: ClientListActions {
        let addClient: (() -> Void)? = list == .active ? createClient : nil
        let add: (() -> Void)? = groupEdits.destinationID != nil && keyboardCandidate != nil ? { addHighlightedClient() } : nil
        let title = groupEdits.destination.map { "Add to \($0.title)" } ?? "Add to Group"
        return ClientListActions(search: focusSearch, changeList: toggleList, otherList: otherList,
                                 addClient: addClient, addToGroup: add, groupActionTitle: title)
    }

    private var profilePane: some View {
        VStack(spacing: 0) {
            let viewedClient = listedClients.first { $0.id == clientID }
            if let destinationID = groupEdits.destinationID, let destination = groupEdits.destination,
               !showsDestinationInline(for: viewedClient, id: destinationID) {
                destinationBanner(destination, id: destinationID, viewedClient: viewedClient)
            }
            if let id = newClientID, let newClientProfile {
                NewClientCard(draft: newClientProfile, pricing: pricing, calendar: practice.calendar,
                              saveDraft: { try saveNewClient(id) }, cancel: { cancelNewClient(id) })
                    .id(id)
            } else if let client = viewedClient {
                ClientProfileView(practice: practice, client: client, archived: list == .archived,
                                  identity: listedClientDetails[client.id], pricing: pricing, groupEdits: groupEdits,
                                  canEditUsingShortcut: matchingClients.contains { $0.id == client.id },
                                  draft: profileDraft(client.id), openPurchaseHistory: { openPurchaseHistory(client.id) },
                                  openSessions: openSessions, openGroup: openGroup,
                                  openPastGroup: openPastGroup,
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

    private var keyboardCandidate: UUID? {
        let candidate = highlightedClientID ?? clientID
        return matchingClients.first { $0.id == candidate }?.id
    }

    private func addHighlightedClient() {
        guard let id = groupEdits.destinationID, let candidate = keyboardCandidate else { return }
        groupEdits.add(candidate, to: id, in: practice)
    }

    private func showsDestinationInline(for client: Client?, id: UUID) -> Bool {
        guard let client else { return false }
        return client.id == id || practice.groups(for: client.id).contains { $0.id == id }
    }

    private func destinationBanner(_ draft: InlineGroupDraft, id: UUID, viewedClient: Client?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("Adding to \(draft.title)", systemImage: "person.2")
                    .font(.callout.weight(.semibold))
                    .lineLimit(2)
                Spacer()
                Button("Review Group") {
                    if let client = practice.clients.first(where: { $0.id == draft.client.id }) {
                        list = practice.isArchived(client) ? .archived : .active
                    }
                    selectClient(draft.client.id)
                }
            }
            if let viewedClient, !draft.members.contains(where: { $0.id == viewedClient.id }),
               !draft.additions.contains(viewedClient.id) {
                Button("Add \(viewedClient.name) to Group") { groupEdits.add(viewedClient.id, to: id, in: practice) }
            }
            if let message = draft.message {
                Text(message).font(.callout).foregroundStyle(.secondary)
            } else if !draft.additions.isEmpty {
                Text("\(draft.additions.count) to add when you save").font(.callout).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(targetsGroup(memberDrag?.point) ? Color.accentColor.opacity(0.16) : Color.accentColor.opacity(0.07))
        .groupMemberDropTarget()
    }

    private func targetsGroup(_ point: CGPoint?) -> Bool {
        guard let point, let groupDropFrame else { return false }
        return CGRect(origin: .zero, size: workspaceSize).contains(point) && groupDropFrame.contains(point)
    }

    private func dragMember(_ client: Client) -> some Gesture {
        DragGesture(minimumDistance: 6, coordinateSpace: .named(GroupMemberDragSpace.name))
            .updating($memberDrag) { drag, state, _ in
                guard groupEdits.destinationID != nil else { return }
                state = MemberDrag(client: client, point: drag.location)
            }
            .onEnded { drag in
                guard let id = groupEdits.destinationID, targetsGroup(drag.location) else { return }
                groupEdits.add(client.id, to: id, in: practice)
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
                    Button(action: createClient) { Image(systemName: "plus") }
                        .accessibilityLabel("Create client")
                        .help("Create client (⌘N)")
                        .disabled(list == .archived)
                }
                let add: (() -> Void)? = groupEdits.destinationID == nil ? nil : { addHighlightedClient() }
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)
                    ClientSearchField(text: $search, focused: $searchFocused, focusRequest: searchFocusRequest,
                                      highlight: highlightMatch, select: selectMatch,
                                      addToGroup: add)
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
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                .overlay {
                    if searchFocused {
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(Color(nsColor: .keyboardFocusIndicatorColor), lineWidth: 2)
                            .allowsHitTesting(false)
                    }
                }
                Toggle("Needs Attention (\(attentionCount))", isOn: $attentionOnly)
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("client-attention-filter")
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(8)
            Divider()
            ScrollViewReader { scroll in
                let details = listedClientDetails
                ScrollView {
                    LazyVStack(spacing: 3) {
                        if !attentionOnly && !newClientDrafts.isEmpty {
                            newClientRows
                        }
                        ForEach(matchingClients) { client in
                            let hasDraft = profileDraft(client.id).wrappedValue != nil
                            let needsAttention = practice.attentionClientIDs.contains(client.id)
                            let hasBirthday = birthdayClientIDs.contains(client.id)
                            Button {
                                highlightedClientID = nil
                                selectClient(client.id)
                            } label: {
                                HStack {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(client.name).lineLimit(1)
                                        if let detail = details[client.id] {
                                            Text(detail).font(.caption).foregroundStyle(.secondary)
                                                .lineLimit(2)
                                        }
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    if hasBirthday { BirthdaySymbol(phrase: "Birthday", announces: false) }
                                    if needsAttention { AttentionDot() }
                                    if client.hasProfileConflict {
                                        Image(systemName: "exclamationmark.triangle")
                                            .foregroundStyle(.orange)
                                            .accessibilityHidden(true)
                                    }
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
                            .simultaneousGesture(dragMember(client), including: groupEdits.destinationID == nil ? .none : .all)
                            .background(client.id == clientID ? Color.accentColor.opacity(0.16) : .clear,
                                        in: RoundedRectangle(cornerRadius: 5))
                            .overlay {
                                if searchFocused && client.id == highlightedClientID {
                                    RoundedRectangle(cornerRadius: 5).strokeBorder(Color.accentColor, lineWidth: 2)
                                }
                            }
                            .accessibilityAddTraits(client.id == clientID ? .isSelected : [])
                            .accessibilityValue([needsAttention ? "Needs Attention" : nil, hasBirthday ? "Birthday" : nil,
                                                 hasDraft ? "Profile edit open" : nil,
                                                 client.hasProfileConflict ? "Profile conflict" : nil]
                                .compactMap { $0 }.joined(separator: ", "))
                            .accessibilityActions {
                                if let destinationID = groupEdits.destinationID, let destination = groupEdits.destination {
                                    Button("Add to \(destination.title)") {
                                        groupEdits.add(client.id, to: destinationID, in: practice)
                                    }
                                }
                            }
                            .id(client.id)
                        }
                        if matchingClients.isEmpty {
                            Text(emptyListMessage)
                                .foregroundStyle(.secondary)
                                .padding(8)
                        }
                    }
                    .padding(8)
                }
                .onAppear { if let clientID { scroll.scrollTo(clientID) } }
                .onChange(of: clientID) { _, id in if let id { scroll.scrollTo(id) } }
                .onChange(of: newClientID) { _, id in if let id { scroll.scrollTo(id) } }
                .onChange(of: highlightedClientID) { _, id in if let id { scroll.scrollTo(id) } }
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel("Clients")
        }
        .frame(width: 225)
        .background(.quaternary.opacity(0.35))
    }

    private var newClientRows: some View {
        Group {
            Text("New Client Drafts")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .accessibilityAddTraits(.isHeader)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
            ForEach(newClientDrafts) { draft in
                Button {
                    highlightedClientID = nil
                    selectNewClient(draft.id)
                } label: {
                    Label(draft.label, systemImage: "person.badge.plus")
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .background(newClientID == draft.id ? Color.accentColor.opacity(0.16) : .clear,
                            in: RoundedRectangle(cornerRadius: 5))
                .accessibilityAddTraits(newClientID == draft.id ? .isSelected : [])
                .accessibilityValue("New client draft")
                .id(draft.id)
            }
            Divider().padding(.vertical, 4)
        }
    }

}

private struct ClientSearchField: NSViewRepresentable {
    @Binding var text: String
    @Binding var focused: Bool
    let focusRequest: Int
    let highlight: (Int) -> Void
    let select: () -> Void
    let addToGroup: (() -> Void)?

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        field.cell = SearchFieldCell(textCell: "")
        field.placeholderString = "Search clients"
        field.setAccessibilityLabel("Search clients")
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = false
        field.drawsBackground = false
        field.isAutomaticTextCompletionEnabled = false
        // The surrounding SwiftUI search box draws the focus ring at its own bounds.
        field.focusRingType = .none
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
            coordinator?.field.focused = true
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(field: self) }

    private final class SearchFieldCell: NSTextFieldCell {
        // Keep the prediction setting local to search. The window's default editor is shared.
        private lazy var searchEditor: NSTextView = {
            let editor = NSTextView.fieldEditor()
            editor.inlinePredictionType = .no
            return editor
        }()

        override func fieldEditor(for controlView: NSView) -> NSTextView? { searchEditor }
    }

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

        func control(_ control: NSControl, textView: NSTextView, completions: [String],
                     forPartialWordRange range: NSRange, indexOfSelectedItem: UnsafeMutablePointer<Int>) -> [String] {
            []
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard !textView.hasMarkedText() else { return false }
            if let action = field.addToGroup, let event = NSApp.currentEvent,
               event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
               let key = event.charactersIgnoringModifiers, key == "\r" || key == "\u{3}" {
                action()
                return true
            }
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
    let identity: String?
    let pricing: SessionPricing?
    let groupEdits: InlineGroupEdits
    let canEditUsingShortcut: Bool
    @Binding var draft: ClientProfileDraft?
    let openPurchaseHistory: () -> Void
    let openSessions: (UUID) -> Void
    let openGroup: (UUID) -> Void
    let openPastGroup: (UUID) -> Void
    let didChangeArchive: (Bool) -> Void
    @State private var profile: ClientProfile?
    @State private var loadFailed = false
    @State private var confirmingArchive = false
    @State private var confirmingDiscard = false
    @State private var reviewingConflict = false
    @State private var error: String?
    @State private var referenceError: String?

    private var groups: [ClientGroup] { practice.groups(for: client.id) }
    private var isSolo: Bool { groups.isEmpty }
    private var hasConflict: Bool { client.hasProfileConflict || profile?.client.hasProfileConflict == true }

    var body: some View {
        ScrollViewReader { scroll in
            profileContent(scroll: scroll)
        }
        .task { load() }
        .onChange(of: practice.clientProfileRevisions[client.id]) { load() }
        .onChange(of: client.hasProfileConflict) { load() }
        .onChange(of: pricing?.defaultPlanID) {
            if profile?.details.soloPricingPlanID == nil { load() }
        }
        .focusedSceneValue(\.clientProfileActions, ClientProfileActions(edit: editCommand, save: saveCommand))
        .alert("Archive \(client.name)?", isPresented: $confirmingArchive, presenting: profile) { profile in
            Button("Cancel", role: .cancel) {}
            Button("Archive") { changeArchive(true, profile: profile) }
        } message: { _ in
            Text(archiveMessage)
        }
        .sheet(isPresented: $confirmingDiscard) {
            discardWarning
        }
        .sheet(isPresented: $reviewingConflict) {
            ClientProfileConflictReview(store: practice.store, reader: practice.reader, clientID: client.id) {
                refreshProfileAfterReview()
            }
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
                if let identity {
                    Text(identity).font(.callout).foregroundStyle(.secondary)
                }
                if hasConflict {
                    HStack {
                        Label("Profile conflict", systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.orange)
                        Spacer()
                        Button("Review Profile Conflict…") { reviewingConflict = true }
                            .accessibilityIdentifier("open-profile-conflict")
                    }
                }
                GroupPackagesView(practice: practice, group: nil, memberID: client.id, archived: archived,
                                  openPurchaseHistory: openPurchaseHistory,
                                  openSessionLog: { openSessions(client.id) })
                Divider()
                if draft == nil || groupEdits.destinationID == client.id || groups.contains(where: { $0.id == groupEdits.destinationID }) {
                    ForEach(groups) { group in
                        groupSection(group)
                        Divider()
                    }
                    if !archived || isSolo {
                        if isSolo { groupSection(nil) }
                        else { creationSection }
                    }
                    let pastGroups = practice.disbandedGroups.filter { $0.members.contains(where: { $0.id == client.id }) }
                    if !pastGroups.isEmpty {
                        Menu("Past Groups") {
                            ForEach(pastGroups) { group in Button(group.roster.name) { openPastGroup(group.id) } }
                        }
                    }
                    Divider()
                }
                if let profile {
                    HStack {
                        Text("Profile").font(.headline).accessibilityAddTraits(.isHeader)
                        Spacer()
                        if archived && !hasConflict {
                            Button("Restore") { changeArchive(false, profile: profile) }
                        } else if draft == nil && !hasConflict {
                            Button("Edit Profile") { edit(profile) }
                                .help("Edit Profile (⌘E)")
                        }
                    }
                    if !archived, let fields = draft {
                        // Native picker menus can finish their callbacks after the draft is closed.
                        ClientProfileFields(fields: Binding(
                            get: { draft ?? fields },
                            set: { if draft != nil { draft = $0 } }
                        ), scroll: scroll, calendar: practice.calendar, pricing: pricing)
                        HStack {
                            Spacer()
                            Button("Cancel", action: cancelEdit)
                                .keyboardShortcut(.cancelAction)
                                .help("Cancel edit (Esc)")
                            Button("Save Profile") { if let draft { save(draft) } }
                                .buttonStyle(.borderedProminent)
                                .disabled(!fields.canSave || hasConflict)
                        }
                        Divider()
                        Button("Archive…") { confirmingArchive = true }.disabled(hasConflict)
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
        guard canEditUsingShortcut, !archived, !hasConflict, draft == nil, let profile else { return nil }
        return { edit(profile) }
    }

    private var saveCommand: (() -> Void)? {
        guard !archived, !hasConflict, let draft, draft.canSave else { return nil }
        return { save(draft) }
    }

    private func groupSection(_ group: ClientGroup?) -> some View {
        ClientGroupSection(practice: practice, client: client, group: group, archived: archived,
                           edits: groupEdits, openGroup: openGroup)
    }

    @ViewBuilder
    private var creationSection: some View {
        if groupEdits.destinationID == client.id, groupEdits.drafts[client.id] != nil {
            groupSection(nil)
        } else if practice.groupCandidates.contains(where: { $0.id == client.id }) {
            Button(groupEdits.drafts[client.id] == nil ? "Create Group…" : "Resume New Group") {
                do { try groupEdits.open(for: client, group: nil, in: practice) }
                catch { self.error = saveMessage(error) }
            }
        }
    }

    private func profileDetails(_ details: ClientDetails) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 12) {
                detail("Nickname", details.greetingName ?? client.name.split(whereSeparator: \.isWhitespace).first.map(String.init))
                detail("Default session length", details.soloSessionLength.map { "\($0) minutes" })
                if practice.tracksPayments {
                    detail("Price plan", pricePlanName(for: details))
                    if details.noCharge == true { detail("Billing", "No Charge") }
                }
                detail("Phone", details.phone)
                detail("Email", details.email)
                detail("Address", formattedAddress(details))
                detail("Birthday", dateText(details.birthday, in: CalendarView.clock))
                detail("Start date", dateText(details.activeFrom, in: practice.calendar))
                detail("Notes", details.notes)
            }
            referenceLinks("Files", references: details.references.filter { $0.target == .desktopFile })
            referenceLinks("URLs", references: details.references.filter { $0.target != .desktopFile })
        }
    }

    private func dateText(_ day: String?, in calendar: Calendar) -> String? {
        day.flatMap { profileDate($0, in: calendar) }?.formatted(profileDateFormat(in: calendar))
    }

    private func pricePlanName(for details: ClientDetails) -> String {
        guard let id = details.soloPricingPlanID else { return "No plan" }
        return pricing?.plans.first { $0.id == id }?.name ?? "Unavailable"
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
        profile = try? practice.store.clientProfileForDisplay(id: client.id)
        loadFailed = profile == nil
    }

    private func refreshProfileAfterReview() {
        do {
            try practice.refreshProfileAfterReview(client.id)
            load()
            if let profile, practice.isArchived(profile.client) != archived {
                reviewingConflict = false
                didChangeArchive(practice.isArchived(profile.client))
            }
        } catch {
            self.error = "The choice was saved. Reopen the client list to refresh the profile."
        }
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
    @Environment(\.tracksPayments) private var tracksPayments
    private enum Field: Hashable {
        case firstName, lastName, nickname, phone, email, addressLine1, addressLine2, city, postalCode, birthday, startDate, notes
        case pricingPlan, sessionLength, noCharge
        case addFile, addURL, referenceName(UUID), webAddress(UUID), relinkFile(UUID), removeReference(UUID)
    }

    @Binding var fields: ClientProfileDraft
    let scroll: ScrollViewProxy
    let calendar: Calendar
    let pricing: SessionPricing?
    @State private var pickingFiles = false
    @State private var relinkingID: UUID?
    @State private var importError: String?
    @State private var pickingDate: Field?
    @FocusState private var focusedField: Field?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Form {
                focus(.firstName, TextField("First name", text: $fields.firstName))
                focus(.lastName, TextField("Last name", text: $fields.lastName))
                focus(.nickname, TextField("Nickname", text: $fields.nickname))
                if tracksPayments {
                    sessionLengthEditor
                    pricePlanEditor
                    focus(.noCharge, Toggle("No Charge", isOn: Binding(
                        get: { fields.details.noCharge == true },
                        set: { fields.details.noCharge = $0 ? true : nil }
                    )).toggleStyle(.checkbox))
                } else {
                    focus(.sessionLength, TextField("Default session length (minutes)",
                        value: $fields.details.soloSessionLength, format: .number))
                }
                focus(.phone, TextField("Phone", text: text($fields.details.phone)))
                focus(.email, TextField("Email", text: text($fields.details.email)))

                Section("Address") {
                    focus(.addressLine1, TextField("Line 1", text: $fields.address.line1, axis: .vertical))
                    focus(.addressLine2, TextField("Line 2", text: $fields.address.line2))
                    focus(.city, TextField("City", text: $fields.address.city))
                    focus(.postalCode, TextField("Postal code / ZIP", text: $fields.address.postalCode))
                }

                birthdayEditor
                dateEditor(.startDate, title: "Start date", value: $fields.details.activeFrom, calendar: calendar)
                LabeledContent("Notes") {
                    notesEditor
                }
            }
            referenceEditor("Files", isFile: true) {
                relinkingID = nil
                pickingFiles = true
            }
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
        .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.data], allowsMultipleSelection: relinkingID == nil,
                      onCompletion: chooseFiles)
        .alert("Couldn’t link the file", isPresented: Binding(
            get: { importError != nil }, set: { if !$0 { importError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(importError ?? "")
        }
    }

    private var pricePlanEditor: some View {
        let plans = pricing?.plans ?? []
        let initialPlanID = fields.clientID == nil ? pricing?.defaultPlanID : nil
        // A new draft previews the default. The store assigns it when the client is saved.
        let selection = Binding<UUID?> {
            fields.details.soloPricingPlanID ?? initialPlanID
        } set: { id in
            if id != initialPlanID || fields.details.soloPricingPlanID != nil {
                fields.details.soloPricingPlanID = id
            }
        }
        return focus(.pricingPlan, Picker("Price plan", selection: selection) {
            if let id = selection.wrappedValue {
                if !plans.contains(where: { $0.id == id }) { Text("Unavailable").tag(Optional(id)) }
            } else {
                Text(plans.isEmpty ? "No pricing plans" : "Choose a plan").tag(nil as UUID?)
            }
            ForEach(plans) { Text($0.name).tag(Optional($0.id)) }
        })
        .disabled(plans.isEmpty)
    }

    private var sessionLengthEditor: some View {
        let durations = pricing?.durations ?? []
        return Group {
            focus(.sessionLength, Picker("Default session length", selection: $fields.details.soloSessionLength) {
                Text("None").tag(nil as Int?)
                if let saved = fields.details.soloSessionLength, !durations.contains(saved) {
                    Text("\(saved) minutes (unavailable in pricing)").tag(Optional(saved))
                }
                ForEach(durations, id: \.self) { Text("\($0) minutes").tag(Optional($0)) }
            })
            if durations.isEmpty {
                Text("Add session lengths in SlotIt Settings.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func focus(_ field: Field, _ editor: some View, scrollPadding: CGFloat = 0) -> some View {
        editor.focused($focusedField, equals: field)
            .padding(.vertical, scrollPadding)
            .id(field)
    }

    private var birthdayEditor: some View {
        var localCalendar = CalendarView.clock
        localCalendar.timeZone = .current
        let calendar = CalendarView.clock
        let today = profileDate(AppointmentTime.dayKey(.now, in: localCalendar), in: calendar) ?? .now
        return dateEditor(.birthday, title: "Birthday", value: $fields.details.birthday, calendar: calendar, latest: today)
    }

    private func dateEditor(_ field: Field, title: String, value: Binding<String?>, calendar: Calendar,
                            latest: Date? = nil) -> some View {
        let savedDate = value.wrappedValue.flatMap { profileDate($0, in: calendar) }
        let dateText = savedDate?.formatted(profileDateFormat(in: calendar))
        return LabeledContent(title) {
            HStack(spacing: 8) {
                focus(field, Button(dateText ?? "Choose Date…") {
                    pickingDate = field
                }
                .accessibilityLabel(dateText.map { "\(title), \($0)" } ?? "Choose \(title.lowercased())")
                .background {
                    if pickingDate == field {
                        ProfileDatePicker(title: title, calendar: calendar, latest: latest,
                                          initialDate: savedDate ?? latest ?? calendar.startOfDay(for: .now),
                                          selectDate: { value.wrappedValue = AppointmentTime.dayKey($0, in: calendar) },
                                          dismiss: { if pickingDate == field { pickingDate = nil } })
                            .accessibilityHidden(true)
                    }
                })
                if value.wrappedValue != nil {
                    Button("Clear") {
                        value.wrappedValue = nil
                    }
                    .accessibilityLabel("Clear \(title.lowercased())")
                }
            }
            .accessibilityElement(children: .contain)
        }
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
                            focusedField = .startDate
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
                focus(isFile ? .addFile : .addURL, Button(action: add) { Image(systemName: "plus") }, scrollPadding: 4)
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
                        if isFile {
                            focus(.relinkFile(reference.id), Button("Relink…") {
                                relinkingID = reference.id
                                pickingFiles = true
                            }, scrollPadding: 4)
                            .accessibilityLabel("Relink \(reference.label)")
                        }
                        focus(.removeReference(reference.id), Button(role: .destructive) {
                            let id = reference.id
                            fields.references.removeAll { $0.id == id }
                        } label: { Image(systemName: "minus.circle") }, scrollPadding: 4)
                        .accessibilityLabel("Remove \(item)")
                        .help("Remove \(item)")
                    }
                }
            }
        }
    }

    private func chooseFiles(_ result: Result<[URL], Error>) {
        do {
            let locations = try result.get().map { url in
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let bookmark = try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess],
                                                    includingResourceValuesForKeys: nil, relativeTo: nil)
                return ClientFileLocation(url: url, bookmark: bookmark)
            }
            if let relinkingID {
                guard let location = locations.first,
                      let index = fields.references.firstIndex(where: { $0.id == relinkingID }) else { return }
                fields.references[index].location = location
            } else {
                fields.references.append(contentsOf: locations.map { ClientReferenceDraft(location: $0) })
            }
        } catch CocoaError.userCancelled {
            return
        } catch {
            importError = "Choose the file again."
        }
    }

    private func text(_ value: Binding<String?>) -> Binding<String> {
        Binding(get: { value.wrappedValue ?? "" }, set: { value.wrappedValue = $0.isEmpty ? nil : $0 })
    }
}

private struct ProfileDatePicker: NSViewRepresentable {
    let title: String
    let calendar: Calendar
    let latest: Date?
    let initialDate: Date
    let selectDate: (Date) -> Void
    let dismiss: () -> Void

    func makeNSView(context: Context) -> Anchor {
        let anchor = Anchor()
        anchor.showPicker = { [weak coordinator = context.coordinator] in coordinator?.openPicker(at: $0) }
        return anchor
    }

    func updateNSView(_ anchor: Anchor, context: Context) {
        context.coordinator.control = self
    }

    static func dismantleNSView(_ anchor: Anchor, coordinator: Coordinator) {
        anchor.showPicker = nil
        coordinator.closePicker()
    }

    func makeCoordinator() -> Coordinator { Coordinator(control: self) }

    final class Anchor: NSView {
        var showPicker: ((NSView) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            // The background view gets its final bounds after it joins the window.
            DispatchQueue.main.async { [weak self] in
                guard let self, window != nil else { return }
                showPicker?(self)
            }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSWindowDelegate {
        var control: ProfileDatePicker
        private var panel: CalendarPanel?

        init(control: ProfileDatePicker) {
            self.control = control
        }

        func openPicker(at view: NSView) {
            guard panel == nil, let window = view.window, let screen = window.screen else { return }
            let picker = CalendarPicker()
            picker.datePickerStyle = .clockAndCalendar
            picker.datePickerElements = .yearMonthDay
            picker.calendar = control.calendar
            picker.timeZone = control.calendar.timeZone
            picker.maxDate = control.latest
            picker.dateValue = min(control.initialDate, control.latest ?? control.initialDate)
            picker.focusRingType = .none
            picker.target = self
            picker.action = #selector(chooseDate(_:))
            picker.setAccessibilityLabel(control.title)
            picker.setAccessibilityHelp("Use the arrow keys to move, Page Up or Page Down to change years, Space to choose, or Escape to close.")
            picker.sizeToFit()

            let anchor = window.convertToScreen(view.convert(view.bounds, to: nil))
            let available = screen.visibleFrame
            let size = picker.frame.size
            let x = min(max(anchor.midX - size.width / 2, available.minX), available.maxX - size.width)
            let below = anchor.minY - size.height - 4
            let y = below >= available.minY ? below : min(anchor.maxY + 4, available.maxY - size.height)
            let frame = NSRect(origin: NSPoint(x: x, y: y), size: size)
            let panel = CalendarPanel(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
            panel.title = control.title
            panel.isReleasedWhenClosed = false
            panel.isMovable = false
            panel.hasShadow = true
            panel.contentView = picker
            panel.delegate = self
            panel.dismiss = { [weak self] in self?.dismissPicker() }
            self.panel = panel
            window.addChildWindow(panel, ordered: .above)
            panel.makeKeyAndOrderFront(nil)
            panel.makeFirstResponder(picker)
        }

        @objc func chooseDate(_ picker: NSDatePicker) {
            let date = picker.dateValue
            dismissPicker()
            control.selectDate(date)
        }

        func windowDidResignKey(_ notification: Notification) {
            dismissPicker()
        }

        private func dismissPicker() {
            closePicker()
            control.dismiss()
        }

        func closePicker() {
            guard let panel else { return }
            self.panel = nil
            panel.delegate = nil
            panel.parent?.removeChildWindow(panel)
            panel.close()
        }
    }

    private final class CalendarPicker: NSDatePicker {
        override func keyDown(with event: NSEvent) {
            let years: Int
            switch event.specialKey {
            case .pageUp: years = -1
            case .pageDown: years = 1
            default:
                super.keyDown(with: event)
                return
            }
            if let date = calendar?.date(byAdding: .year, value: years, to: dateValue) {
                dateValue = min(date, maxDate ?? date)
            }
        }
    }

    private final class CalendarPanel: NSPanel {
        var dismiss: (() -> Void)?

        override var canBecomeKey: Bool { true }

        override func cancelOperation(_ sender: Any?) {
            dismiss?()
        }
    }
}

private struct NewClientCard: View {
    @Binding var draft: ClientProfileDraft
    let pricing: SessionPricing?
    let calendar: Calendar
    let saveDraft: () throws -> Void
    let cancel: () -> Void
    @State private var error: String?
    @State private var confirmingDiscard = false

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        Text("New Client")
                            .font(.title2.weight(.semibold))
                            .accessibilityAddTraits(.isHeader)
                        ClientProfileFields(fields: $draft, scroll: scroll, calendar: calendar, pricing: pricing)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(22)
                }
            }
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel, action: cancelEditing)
                    .keyboardShortcut(.cancelAction)
                Button("Save Client", action: save)
                    .buttonStyle(.borderedProminent)
                    .disabled(!draft.canSave)
            }
            .padding(.horizontal, 22)
            .padding(.vertical, 12)
        }
        .focusedSceneValue(\.clientProfileActions, ClientProfileActions(
            edit: nil, save: draft.canSave ? { save() } : nil
        ))
        .sheet(isPresented: $confirmingDiscard) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Discard this new client?")
                    .font(.headline)
                    .accessibilityAddTraits(.isHeader)
                Text("The details you entered will be lost.")
                HStack {
                    Spacer()
                    Button("Keep Editing", role: .cancel) { confirmingDiscard = false }
                        .keyboardShortcut(.defaultAction)
                    Button("Discard Draft", role: .destructive) {
                        confirmingDiscard = false
                        cancel()
                    }
                }
            }
            .padding(22)
            .frame(width: 390)
            .onExitCommand { confirmingDiscard = false }
        }
        .saveError($error)
    }

    private func cancelEditing() {
        if draft.hasChanges {
            confirmingDiscard = true
        } else {
            cancel()
        }
    }

    private func save() {
        do {
            try saveDraft()
        } catch {
            self.error = saveMessage(error)
        }
    }
}

struct PersonalPurchaseHistoryView: View {
    let practice: CalendarPractice
    let clientID: UUID
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var rows: [PurchaseHistoryRow]?
    @State private var refundConflictIDs: Set<UUID> = []
    @State private var loadFailed = false
    @State private var selection: SessionLogEntry.ID?
    @State private var selectedReceipt: PurchaseHistoryRow?
    @State private var deletion = PurchaseDeletion()

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Purchases").font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
                if let client = practice.clients.first(where: { $0.id == clientID }) {
                    Text(client.name).foregroundStyle(.secondary)
                }
            }
            .padding(22)
            Divider()
            if let rows {
                if rows.isEmpty {
                    ContentUnavailableView("No purchases recorded",
                                           systemImage: "list.bullet")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    purchaseTable(rows)
                }
            } else if loadFailed {
                ContentUnavailableView {
                    Label("Couldn’t open Purchases", systemImage: "list.bullet")
                } actions: {
                    Button("Try Again", action: load)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .task { load() }
        .onChange(of: practice.packageBalanceRevision) { load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { load() }
        }
        .modifier(PurchaseDeletionAlerts(practice: practice, deletion: $deletion) { selection = nil })
        .sheet(item: $selectedReceipt) { row in
            if let purchase = row.receipt, case .transaction(let id) = row.id {
                PurchaseReceiptView(practice: practice, purchaseID: id, purchase: purchase, date: dateLabel(row.date),
                                    buyerName: practice.clients.first { $0.id == clientID }?.name ?? "")
            } else if let id = row.legacyReceiptID {
                RefundConflictReview(store: practice.store, reader: practice.reader, purchaseID: id) {
                    load()
                    practice.refreshPackageBalances()
                }
            }
        }
    }

    private func purchaseTable(_ rows: [PurchaseHistoryRow]) -> some View {
        Table(rows, selection: $selection) {
            TableColumn("Activity") { row in
                let conflictID = refundConflictID(row)
                HStack(spacing: 5) {
                    if row.receipt != nil || conflictID != nil {
                        Button {
                            openReceipt(row)
                        } label: {
                            Image(systemName: conflictID == nil ? "chevron.right" : "exclamationmark.triangle")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(conflictID == nil ? Color.primary : Color.orange)
                                .frame(width: 16, height: 18)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("\(receiptAction(row)) for \(dateLabel(row.date))")
                        .help(receiptAction(row))
                    } else {
                        Spacer().frame(width: 16)
                    }
                    let activity = conflictID == nil ? row.activity : "Purchase · Refunds need review"
                    Text(activity).help(activity)
                }
            }
            .width(min: 150, ideal: 240)
            TableColumn("Sessions") { row in
                if let original = row.originalTransferSessions, let kept = row.sessions {
                    Text("\(kept) of \(original)")
                        .accessibilityLabel("\(kept) of \(original) sessions transferred")
                } else {
                    Text(row.sessions.map { $0 == 1 ? "1 session" : "\($0.formatted(.number.locale(locale))) sessions" } ?? "—")
                }
            }
            .width(76)
            TableColumn("Duration") { row in
                Text(row.package.map { "\($0.duration) min" } ?? "—")
            }
            .width(57)
            TableColumn("People") { row in
                Text(row.people ?? "—")
            }
            .width(79)
            TableColumn("Amount") { row in
                if let amount = row.amount {
                    let label = currencyAmount(amount.minorUnits, in: amount.currency, locale: locale)
                    Text(label).help(label).monospacedDigit()
                } else {
                    Text("—").accessibilityLabel("No amount recorded")
                }
            }
            .width(88)
            TableColumn("Date") { row in
                Text(dateLabel(row.date))
            }
            .width(94)
        }
        .lineLimit(1)
        .tableStyle(.inset(alternatesRowBackgrounds: true))
        .onDeleteCommand { requestSelectedDeletion(in: rows) }
        .onKeyPress(keys: [.delete, .deleteForward], phases: .down) { _ in
            requestSelectedDeletion(in: rows) ? .handled : .ignored
        }
        .contextMenu(forSelectionType: SessionLogEntry.ID.self) { ids in
            if let row = receiptRow(for: ids, in: rows) {
                Button(receiptAction(row)) { openReceipt(row) }
            }
        } primaryAction: { ids in
            if let row = receiptRow(for: ids, in: rows) { openReceipt(row) }
        }
    }

    private func receiptRow(for ids: Set<SessionLogEntry.ID>, in rows: [PurchaseHistoryRow]) -> PurchaseHistoryRow? {
        guard ids.count == 1, let id = ids.first else { return nil }
        return rows.first { $0.id == id && ($0.receipt != nil || refundConflictID($0) != nil) }
    }

    private func refundConflictID(_ row: PurchaseHistoryRow) -> UUID? {
        guard let id = row.legacyReceiptID, refundConflictIDs.contains(id), !loadFailed else { return nil }
        return id
    }

    private func receiptAction(_ row: PurchaseHistoryRow) -> String {
        refundConflictID(row) == nil ? "Show Purchase Details" : "Review Refund Conflict"
    }

    private func openReceipt(_ row: PurchaseHistoryRow) {
        if row.receipt != nil {
            selectedReceipt = row
        } else if let id = refundConflictID(row), (try? practice.store.refundState(purchaseID: id).needsResolution) == true {
            selectedReceipt = row
        } else {
            load()
        }
    }

    @discardableResult
    private func requestSelectedDeletion(in rows: [PurchaseHistoryRow]) -> Bool {
        guard let selection, let row = receiptRow(for: [selection], in: rows),
              case .transaction(let id) = row.id, let purchase = row.receipt else { return false }
        deletion.prepare(id: id, showing: purchase, date: dateLabel(row.date), in: practice)
        return true
    }

    private func load() {
        let log = try? practice.store.sessionLog(for: clientID, includingCharges: true)
        rows = log?.compactMap { PurchaseHistoryRow(entry: $0, clientID: clientID) }
        refundConflictIDs = log.map { refundConflictReceiptIDs(in: $0, store: practice.store) } ?? []
        loadFailed = rows == nil
    }

    private func dateLabel(_ date: String) -> String {
        let zone = practice.store.timeZone
        let time = try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1)
        return time?.start.formatted(Date.FormatStyle(locale: locale, calendar: practice.calendar, timeZone: zone)
            .year().month(.abbreviated).day()) ?? date
    }
}

private struct PurchaseHistoryRow: Identifiable {
    let id: SessionLogEntry.ID
    let date: String
    let activity: String
    private(set) var sessions: Int?
    private(set) var originalTransferSessions: Int?
    private(set) var package: GroupPackage?
    private(set) var amount: (minorUnits: Int, currency: BillingCurrency)?
    private(set) var receipt: GroupPackagePurchase?
    private(set) var legacyReceiptID: UUID?
    private var previousHeadcount: Int?

    var people: String? {
        guard let headcount = package?.people else { return nil }
        if let previousHeadcount { return "\(previousHeadcount) to \(headcount)" }
        return headcount == 1 ? "1 person" : "\(headcount) people"
    }

    init?(entry: SessionLogEntry, clientID: UUID) {
        id = entry.id
        date = entry.date
        switch entry.activity {
        case .purchase(let purchase):
            activity = "Purchase"
            sessions = purchase.sessions
            amount = (purchase.amount, .canadianDollar)
            if case .transaction(let id) = entry.id { legacyReceiptID = id }
        case .packagePurchase(let purchase), .packagePurchaseNeedsReview(let purchase):
            if case .packagePurchaseNeedsReview = entry.activity {
                activity = "Purchase needs review"
            } else {
                activity = "Purchase"
            }
            sessions = purchase.sessions
            package = purchase.package
            amount = (purchase.charge, purchase.currency)
            receipt = purchase
        case .sessionUpgrade(let upgrade):
            activity = "Session Upgrade"
            sessions = upgrade.quote.sessions
            package = upgrade.quote.package
            previousHeadcount = upgrade.base.people
            amount = (upgrade.quote.charge, upgrade.quote.currency)
        case .refund(let refund):
            activity = "Refund"
            sessions = refund.sessions
            amount = (refund.amount, .canadianDollar)
        case .packageCreditMove(let move, let applied):
            let direction: String
            if move.sourceGroupID != nil {
                direction = "Assigned from \(move.sourceName)"
            } else if move.recipientID == clientID {
                direction = "Transfer from \(move.sourceName)"
            } else {
                direction = "Transfer to \(move.recipientName)"
            }
            if let retained = entry.retainedTransferSessions {
                activity = "Partially released · \(direction)"
                sessions = retained
                originalTransferSessions = move.sessions
            } else {
                activity = entry.transferWasReleased ? "Released · \(direction)" : applied ? direction : "Needs review · \(direction)"
                sessions = move.sessions
            }
            package = move.package
        case .sessionCharge(let visit, let chargePackage, let payment, let needsReview):
            let status = if needsReview { "Charge needs review" }
                else if payment == .needsPayment { "Needs Payment" }
                else { "Session used" }
            activity = "\(status) · \(visit)"
            sessions = payment.purchaseID == nil ? nil : 1
            package = chargePackage
        case .releasedAssignmentCharge(let visit, let chargePackage, _):
            activity = "Released session charge · \(visit)"
            sessions = 1
            package = chargePackage
        case .visit, .groupVisit, .groupOverageAdjustment:
            return nil
        }
    }
}

private struct PurchaseReceiptView: View {
    let practice: CalendarPractice
    let purchaseID: UUID
    let purchase: GroupPackagePurchase
    let date: String
    let buyerName: String
    @Environment(\.dismiss) private var dismiss
    @State private var edit: GroupPurchaseEditRequest?
    @State private var purchaseConflict: PackagePurchaseConflictReview?
    @State private var showingReview = false
    @State private var current: GroupPurchaseVersion?
    @State private var error: String?
    @State private var deletion = PurchaseDeletion()

    var body: some View {
        Group {
            if let edit {
                GroupPurchaseEditor(practice: practice, edit: edit)
            } else if let current, current.purchase == nil {
                ContentUnavailableView {
                    Label("This purchase was removed", systemImage: "receipt")
                } actions: {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                .frame(minWidth: 400, minHeight: 200)
            } else {
                receipt(current?.purchase ?? purchase)
                    .modifier(PurchaseDeletionAlerts(practice: practice, deletion: $deletion) { dismiss() })
            }
        }
        .task(id: practice.packageBalanceRevision) { reload() }
        .saveError($error)
        .sheet(isPresented: $showingReview, onDismiss: reload) {
            if let purchaseConflict {
                PackagePurchaseConflictSheet(store: practice.store, review: purchaseConflict, revision: practice.packageBalanceRevision) {
                    practice.refreshAfterPurchaseConflict(purchaseID)
                    if let current = try? practice.store.packagePurchaseVersion(id: purchaseID) { self.current = current }
                }
            }
        }
    }

    private func receipt(_ purchase: GroupPackagePurchase) -> some View {
        let zone = practice.store.timeZone
        let shownDate = (try? AppointmentTime(civilDate: purchase.date, minuteOfDay: 720, zone: zone, duration: 1))?.start
            .formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: zone)) ?? date
        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Purchase Details").font(.headline).accessibilityAddTraits(.isHeader)
                Text(shownDate).foregroundStyle(.secondary)
            }
            PackageDetailRow(label: "Pricing plan", value: purchase.planName)
            Divider()
            PackagePurchaseAmounts(purchase: purchase, showsSessionCount: true)
            Divider()
            HStack {
                Spacer()
                if purchaseConflict != nil {
                    Button("Review Purchase Conflict…") { showingReview = true }
                } else {
                    Button("Delete Purchase…", role: .destructive) {
                        deletion.prepare(id: purchaseID, showing: purchase, date: shownDate, in: practice)
                    }
                    Button("Edit Purchase…") {
                        do {
                            if let conflict = try practice.store.reviewPackagePurchaseConflict(id: purchaseID) {
                                purchaseConflict = conflict
                                showingReview = true
                            } else {
                                edit = try GroupPurchaseEditRequest(id: purchaseID, buyerName: buyerName, practice: practice)
                            }
                        } catch {
                            self.error = "SlotIt couldn’t open this purchase. Try again."
                        }
                    }
                }
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
            }
        }
        .padding(20)
        .frame(width: 400)
    }

    private func reload() {
        guard !showingReview else { return }
        do {
            current = try practice.store.packagePurchaseVersion(id: purchaseID)
            purchaseConflict = try practice.store.reviewPackagePurchaseConflict(id: purchaseID)
        } catch {
            self.error = "SlotIt couldn’t open this purchase. Try again."
        }
    }
}

private struct PurchaseDeletion {
    struct Confirmation {
        let id: UUID
        let version: GroupPurchaseVersion
        let purchase: GroupPackagePurchase
        let date: String
    }

    var confirmation: Confirmation?
    var error: String?

    @MainActor mutating func prepare(id: UUID, showing purchase: GroupPackagePurchase, date: String, in practice: CalendarPractice) {
        do {
            let version = try practice.store.packagePurchaseVersion(id: id)
            guard version.purchase == purchase, try practice.store.reviewPackagePurchaseConflict(id: id) == nil else {
                throw GroupPurchaseEditError.changed
            }
            confirmation = Confirmation(id: id, version: version, purchase: purchase, date: date)
        } catch {
            self.error = Self.message(for: error)
        }
    }

    static func message(for error: Error) -> String {
        switch error as? GroupPurchaseEditError {
        case .changed: "This purchase has changed. Open it again from Purchases."
        case .sessionsInUse: "Sessions from this purchase have already been used or transferred."
        case nil: "Try deleting the purchase again."
        }
    }
}

private struct PurchaseDeletionAlerts: ViewModifier {
    let practice: CalendarPractice
    @Binding var deletion: PurchaseDeletion
    let onDelete: () -> Void
    @Environment(\.locale) private var locale

    func body(content: Content) -> some View {
        content
            .alert("Delete Purchase?", isPresented: Binding(
                get: { deletion.confirmation != nil },
                set: { if !$0 { deletion.confirmation = nil } }
            ), presenting: deletion.confirmation) { confirmation in
                Button("Cancel", role: .cancel) {}
                Button("Delete Purchase", role: .destructive) { delete(confirmation) }
            } message: { confirmation in
                let purchase = confirmation.purchase
                let amount = currencyAmount(purchase.charge, in: purchase.currency, locale: locale)
                let count = purchase.sessions.formatted(.number.locale(locale))
                let sessions = purchase.sessions == 1 ? "1 session" : "\(count) sessions"
                Text("This will remove the \(amount) purchase from \(confirmation.date) and \(sessions) from the balance.")
            }
            .alert("Couldn’t delete purchase", isPresented: Binding(
                get: { deletion.error != nil },
                set: { if !$0 { deletion.error = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(deletion.error ?? "")
            }
    }

    private func delete(_ confirmation: PurchaseDeletion.Confirmation) {
        do {
            try practice.revisePackagePurchase(id: confirmation.id, to: nil, ifCurrent: confirmation.version)
            onDelete()
        } catch {
            deletion.error = PurchaseDeletion.message(for: error)
        }
    }
}
