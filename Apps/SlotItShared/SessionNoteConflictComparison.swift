import SlotItDomain
import SlotItStore
import SwiftUI

enum SessionNoteEditTarget: Sendable {
    case booking(UUID)
    case proposal(StandingVisit)
}

struct SessionNoteComparisonAccess: Sendable {
    struct Edit: Sendable {
        let target: SessionNoteEditTarget
        let expectedRevisionID: UUID?
        let draftID: UUID?
        let text: String
    }

    struct Resolution: Sendable {
        let visitID: UUID
        let selectedHead: UUID?
        let expectedHeads: Set<UUID>
        let attemptID: UUID
        var customText: String? = nil
    }

    let allowsEdits: Bool
    let isAvailable: @MainActor @Sendable () -> Bool
    let load: @MainActor @Sendable (UUID) async throws -> SessionNoteConflictReviewState
    let resolve: @MainActor @Sendable (Resolution) throws -> Void
    let saveEdit: (@MainActor @Sendable (Edit) throws -> Void)?

    init(allowsEdits: Bool = false, isAvailable: @escaping @MainActor @Sendable () -> Bool,
         load: @escaping @MainActor @Sendable (UUID) async throws -> SessionNoteConflictReviewState,
         resolve: @escaping @MainActor @Sendable (Resolution) throws -> Void,
         saveEdit: (@MainActor @Sendable (Edit) throws -> Void)? = nil) {
        self.allowsEdits = allowsEdits
        self.isAvailable = isAvailable
        self.load = load
        self.resolve = resolve
        self.saveEdit = saveEdit
    }
}

private struct SessionNoteComparisonAccessKey: EnvironmentKey {
    static let defaultValue: SessionNoteComparisonAccess? = nil
}

private struct VerifiedSessionNoteEditingKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var sessionNoteComparisonAccess: SessionNoteComparisonAccess? {
        get { self[SessionNoteComparisonAccessKey.self] }
        set { self[SessionNoteComparisonAccessKey.self] = newValue }
    }

    var requiresVerifiedSessionNoteEditing: Bool {
        get { self[VerifiedSessionNoteEditingKey.self] }
        set { self[VerifiedSessionNoteEditingKey.self] = newValue }
    }
}

struct SessionNoteComparisonRequest: Identifiable {
    let id: UUID
    let access: SessionNoteComparisonAccess
}

struct SessionNoteConflictComparison: View {
    let request: SessionNoteComparisonRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var snapshot: SessionNoteConflictReviewState?
    @State private var loadFailed = false
    @State private var selection: SessionNoteComparisonAccess.Resolution?
    @State private var draft = ""
    @State private var saving = false
    @State private var statusMessage: String?
    @State private var reloadID = UUID()

    private var canShowNotes: Bool { scenePhase == .active && request.access.isAvailable() }

    private var canSave: Bool {
        guard canShowNotes, !saving, let selection else { return false }
        return selection.expectedHeads == heads(in: snapshot)
            && (selection.selectedHead != nil || SessionNote.content(draft) != nil)
    }

    private var pinsComparisonActions: Bool {
        #if os(iOS)
        dynamicTypeSize.isAccessibilitySize
        #else
        false
        #endif
    }

    private var titleScrollsWithVersions: Bool {
        guard pinsComparisonActions, canShowNotes, let snapshot, case .choices = snapshot.status else { return false }
        return true
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if pinsComparisonActions { pinnedComparisonActions }
                if dynamicTypeSize.isAccessibilitySize && !titleScrollsWithVersions {
                    comparisonTitle.padding([.horizontal, .top])
                }
                Group {
                    if !canShowNotes {
                        ContentUnavailableView("SlotIt data unavailable", systemImage: "lock")
                    } else if let snapshot {
                        VStack(spacing: 0) {
                            if let statusMessage {
                                Text(statusMessage)
                                    .foregroundStyle(.secondary)
                                    .padding()
                                    .accessibilityAddTraits(.updatesFrequently)
                            }
                            comparison(snapshot)
                        }
                    } else if loadFailed {
                        ContentUnavailableView("Couldn’t load note versions", systemImage: "note.text")
                    } else {
                        ProgressView("Checking note versions")
                    }
                }
            }
            .navigationTitle(dynamicTypeSize.isAccessibilitySize ? "" : "Compare Note Versions")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(pinsComparisonActions ? .hidden : .automatic, for: .navigationBar)
            #endif
            .toolbar {
                if !pinsComparisonActions {
                    ToolbarItem(placement: .cancellationAction) { doneButton }
                    ToolbarItem(placement: .confirmationAction) { saveButton }
                }
            }
        }
        .conflictSheetSize()
        .privacySensitive()
        .interactiveDismissDisabled(saving)
        .transaction { if !canShowNotes { $0.disablesAnimations = true } }
        .task(id: canShowNotes ? reloadID : nil) { await load() }
    }

    private var doneButton: some View {
        Button("Done") { dismiss() }
            .keyboardShortcut(.cancelAction)
            .disabled(saving)
    }

    private var saveButton: some View {
        Button("Save", action: save)
            .keyboardShortcut(.defaultAction)
            .accessibilityIdentifier("save-note-resolution")
            .disabled(!canSave)
    }

    private var comparisonTitle: some View {
        Text("Compare Note Versions")
            .font(.title2.bold())
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityAddTraits(.isHeader)
    }

    private var pinnedComparisonActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                doneButton.buttonStyle(.bordered).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                saveButton.buttonStyle(.borderedProminent).fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .trailing, spacing: 8) {
                doneButton.buttonStyle(.bordered)
                saveButton.buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }

    @ViewBuilder
    private func comparison(_ snapshot: SessionNoteConflictReviewState) -> some View {
        switch snapshot.status {
        case .choices(let versions):
            List {
                if pinsComparisonActions {
                    Section {
                        comparisonTitle
                            .listRowBackground(Color.clear)
                            .listRowSeparator(.hidden)
                    }
                }
                if let visible = snapshot.visibleNote, !versions.contains(where: { $0.revisionID == visible.revisionID }) {
                    Section("Currently Shown") { noteText(visible.text) }
                }
                Section("Competing Versions") {
                    ForEach(versions, id: \.revisionID) { version in
                        versionChoice(version, shown: snapshot.visibleNote, versions: versions)
                    }
                }
                Section {
                    Button("Write a Combined Note", action: { startCombinedNote(versions: versions) })
                        .disabled(saving || (selection != nil && selection?.selectedHead == nil))
                    if selection != nil && selection?.selectedHead == nil {
                        TextEditor(text: $draft)
                            .frame(minHeight: 120)
                            .accessibilityLabel("Combined note")
                            .onChange(of: draft) { _, _ in
                                if let selection {
                                    self.selection = .init(visitID: request.id, selectedHead: nil,
                                        expectedHeads: selection.expectedHeads, attemptID: UUID(), customText: draft)
                                }
                            }
                    }
                }
            }
        case .noConflict:
            ContentUnavailableView("No competing note versions", systemImage: "note.text")
        case .unavailable(let reason):
            ContentUnavailableView("Note versions unavailable", systemImage: "note.text", description: Text(message(for: reason)))
        }
    }

    private func startCombinedNote(versions: [SessionNote]) {
        guard canShowNotes, !saving else { return }
        selection = .init(visitID: request.id, selectedHead: nil, expectedHeads: Set(versions.map(\.revisionID)),
                          attemptID: UUID(), customText: draft)
        statusMessage = nil
    }

    private func versionChoice(_ version: SessionNote, shown: SessionNote?, versions: [SessionNote]) -> some View {
        let selected = version.revisionID == selection?.selectedHead
        return Button {
            guard canShowNotes, !saving, !selected else { return }
            selection = .init(visitID: request.id, selectedHead: version.revisionID,
                              expectedHeads: Set(versions.map(\.revisionID)), attemptID: UUID())
            statusMessage = nil
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(Color.accentColor)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 4) {
                    if version.revisionID == shown?.revisionID {
                        Text("Currently shown").font(.caption).foregroundStyle(.secondary)
                    }
                    noteText(version.text)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .disabled(saving)
    }

    @ViewBuilder
    private func noteText(_ text: String?) -> some View {
        if let text { Text(verbatim: text) }
        else { Text("Cleared note").foregroundStyle(.secondary) }
    }

    private func message(for reason: SessionNoteConflictReviewState.Unavailability) -> String {
        switch reason {
        case .missingBooking: "This booked visit is unavailable."
        case .missingPredecessors: "Earlier note versions are still missing."
        case .quarantined: "SlotIt found different records for the same note version."
        case .unsupportedHistory: "This build can’t compare the saved note history."
        }
    }

    private func heads(in review: SessionNoteConflictReviewState?) -> Set<UUID>? {
        guard let review, case .choices(let versions) = review.status else { return nil }
        return Set(versions.map(\.revisionID))
    }

    private func load() async {
        snapshot = nil
        loadFailed = false
        guard canShowNotes else { return }
        do {
            let result = try await request.access.load(request.id)
            try Task.checkCancellation()
            guard canShowNotes else { return }
            if let selection, selection.expectedHeads != heads(in: result) { self.selection = nil }
            snapshot = result
        } catch is CancellationError {
            return
        } catch {
            if canShowNotes { loadFailed = true }
        }
    }

    private func save() {
        guard canSave, let selection else { return }
        saving = true
        defer { saving = false }
        do {
            try request.access.resolve(selection)
            dismiss()
        } catch SessionNoteError.changed {
            self.selection = nil
            snapshot = nil
            statusMessage = "The note versions changed. Review the latest versions before saving."
            reloadID = UUID()
        } catch {
            if canShowNotes { statusMessage = "Couldn’t save the note version. Try again." }
        }
    }
}
