import SlotItStore
import SwiftUI

struct SessionNoteComparisonAccess: Sendable {
    let isAvailable: @MainActor @Sendable () -> Bool
    let load: @MainActor @Sendable (UUID) async throws -> SessionNoteConflictReviewState
}

private struct SessionNoteComparisonAccessKey: EnvironmentKey {
    static let defaultValue: SessionNoteComparisonAccess? = nil
}

extension EnvironmentValues {
    var sessionNoteComparisonAccess: SessionNoteComparisonAccess? {
        get { self[SessionNoteComparisonAccessKey.self] }
        set { self[SessionNoteComparisonAccessKey.self] = newValue }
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
    @State private var snapshot: SessionNoteConflictReviewState?
    @State private var loadFailed = false

    private var canShowNotes: Bool { scenePhase == .active && request.access.isAvailable() }

    var body: some View {
        NavigationStack {
            Group {
                if !canShowNotes {
                    ContentUnavailableView("Practice unavailable", systemImage: "lock")
                } else if let snapshot {
                    comparison(snapshot)
                } else if loadFailed {
                    ContentUnavailableView("Couldn’t load note versions", systemImage: "note.text")
                } else {
                    ProgressView("Checking note versions")
                }
            }
            .navigationTitle("Compare Note Versions")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        .conflictSheetSize()
        .privacySensitive()
        .transaction { if !canShowNotes { $0.disablesAnimations = true } }
        .task(id: canShowNotes) { await load() }
    }

    @ViewBuilder
    private func comparison(_ snapshot: SessionNoteConflictReviewState) -> some View {
        switch snapshot.status {
        case .choices(let versions):
            List {
                if let visible = snapshot.visibleNote, !versions.contains(where: { $0.revisionID == visible.revisionID }) {
                    Section("Currently Shown") { noteText(visible.text) }
                }
                Section("Competing Versions") {
                    ForEach(versions, id: \.revisionID) { version in
                        VStack(alignment: .leading, spacing: 4) {
                            if version.revisionID == snapshot.visibleNote?.revisionID {
                                Text("Currently shown").font(.caption).foregroundStyle(.secondary)
                            }
                            noteText(version.text)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
            }
        case .noConflict:
            ContentUnavailableView("No competing note versions", systemImage: "note.text")
        case .unavailable(let reason):
            ContentUnavailableView("Note versions unavailable", systemImage: "note.text", description: Text(message(for: reason)))
        }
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

    private func load() async {
        snapshot = nil
        loadFailed = false
        guard canShowNotes else { return }
        do {
            let result = try await request.access.load(request.id)
            try Task.checkCancellation()
            guard canShowNotes else { return }
            snapshot = result
        } catch is CancellationError {
            return
        } catch {
            if canShowNotes { loadFailed = true }
        }
    }
}
