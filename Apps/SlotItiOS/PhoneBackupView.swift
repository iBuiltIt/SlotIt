import CoreTransferable
import SlotItStore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct PhoneSharedRestore {
    let binding: PracticeSyncBinding
    let canRestore: () -> Bool
    let verify: () throws -> Void
    let replace: (PracticeReplacementPreparation, Bool) async throws -> Void

    struct PendingWork: Equatable {
        let edits: Int
        let draft: LocalPracticeDraft?

        init(store: PracticeStore, binding: PracticeSyncBinding) throws {
            edits = try store.localPracticeSyncPendingCount(for: binding)
            draft = try store.localDraft()
        }
    }

    struct Preview {
        let filename: String
        let preparation: PracticeReplacementPreparation
        let pending: PendingWork
    }

    func preview(_ url: URL, in practice: PhonePractice) async throws -> Preview {
        try verify()
        let binding = self.binding
        let preparation = try await practice.reader.read { store in
            try PhoneBackupFile.read(at: url) { file in
                try store.preparePracticeReplacement(from: file, replacing: binding)
            }
        }
        try Task.checkCancellation()
        try verify()
        let pending = try PendingWork(store: practice.store, binding: binding)
        return Preview(filename: url.lastPathComponent, preparation: preparation, pending: pending)
    }

    func restore(_ review: Preview, in practice: PhonePractice, discardUnsent: Bool) async throws {
        try verify()
        guard canRestore(), binding == review.preparation.binding,
              try PendingWork(store: practice.store, binding: binding) == review.pending
        else { throw PracticeSyncError.headChanged }
        try await replace(review.preparation, discardUnsent)
    }
}

struct PhoneBackupView: View {
    enum Destination {
        case local(() -> Void)
        case shared(PhoneSharedRestore)
        case exportOnly
    }

    let practice: PhonePractice
    let destination: Destination

    @Environment(\.dismiss) private var dismiss
    @AccessibilityFocusState private var messageFocused: Bool
    @State private var export: PracticeBackupExport?
    @State private var exporting = false
    @State private var importing = false
    @State private var preview: PracticeRestorePreview?
    @State private var sharedPreview: PhoneSharedRestore.Preview?
    @State private var discardUnsent = false
    @State private var confirmingRestore = false
    @State private var verified: PracticeBackupSummary?
    @State private var lastVerified: Date?
    @State private var work: Work?
    @State private var operationTask: Task<Void, Never>?
    @State private var error: String?

    private enum Work {
        case preparing, verifying, reviewing, restoring

        var label: String {
            switch self {
            case .preparing: "Preparing backup…"
            case .verifying: "Verifying the saved copy…"
            case .reviewing: "Checking this backup…"
            case .restoring: "Restoring backup…"
            }
        }
    }

    private var reviewing: Bool { preview != nil || sharedPreview != nil }

    var body: some View {
        NavigationStack {
            List {
                if let preview {
                    PhoneBackupSummaryView(summary: preview.summary, restoring: true)
                    Section {
                        Text("Restore saves these records and pending edits on this iPhone.")
                            .foregroundStyle(.secondary)
                    }
                } else if let sharedPreview, case .shared(let access) = destination {
                    replacementReview(sharedPreview, access: access)
                } else {
                    actions
                    if let verified {
                        Section("Backup Verified") {
                            Label("Saved in Files", systemImage: "checkmark.circle")
                                .accessibilityFocused($messageFocused)
                                .accessibilityIdentifier("backup.export.verified")
                                .onAppear { messageFocused = true }
                        }
                        PhoneBackupSummaryView(summary: verified, restoring: false)
                    }
                }
                if let error {
                    Text(error).accessibilityIdentifier("backup.error")
                        .accessibilityFocused($messageFocused)
                        .onAppear { messageFocused = true }
                }
            }
            .disabled(work != nil || exporting || importing)
            .safeAreaInset(edge: .top) {
                if let work {
                    ProgressView(work.label)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 8)
                        .background(.regularMaterial)
                }
            }
            .navigationTitle(reviewing ? "Restore Preview" : "Backup & Restore")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(reviewing ? "Cancel" : "Done", role: .cancel) {
                        if reviewing {
                            preview = nil
                            sharedPreview = nil
                            discardUnsent = false
                            error = nil
                        } else {
                            dismiss()
                        }
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(work != nil)
                    .accessibilityIdentifier("backup.cancel")
                }
                if preview != nil {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Restore Backup", action: restore)
                            .disabled(work != nil)
                            .accessibilityIdentifier("backup.restore.confirm")
                    }
                }
            }
        }
        .fileExporter(isPresented: $exporting, item: export.map { PhoneBackupFile(data: $0.data) },
                      contentTypes: [.json], defaultFilename: sharedPreview == nil ? "SlotIt backup.json" : "SlotIt before restore.json",
                      onCompletion: finishExport) {
            export = nil
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json], allowsMultipleSelection: false,
                      onCompletion: finishImport, onCancellation: {})
        .task { lastVerified = try? practice.store.lastVerifiedBackup() }
        .confirmationDialog("Restore this backup on all devices?", isPresented: $confirmingRestore,
                            titleVisibility: .visible, presenting: sharedPreview) { review in
            Button("Restore on All Devices", role: .destructive) { restoreShared(review) }
            Button("Cancel", role: .cancel) {}
        } message: { review in
            Text("“\(review.filename)” will replace your current SlotIt data. Other devices will open this backup when they reconnect. \(pendingConsequence)")
        }
        .interactiveDismissDisabled(work != nil)
        .onDisappear {
            if work != .restoring { operationTask?.cancel() }
        }
    }

    private var actions: some View {
        Group {
            Section {
                Button("Back Up SlotIt Data", systemImage: "square.and.arrow.up", action: prepareExport)
                    .accessibilityIdentifier("backup.export")
            } footer: {
                if let lastVerified {
                    Text("Last verified backup \(lastVerified.formatted(date: .abbreviated, time: .shortened))")
                        .accessibilityIdentifier("backup.lastVerified")
                }
            }

            switch destination {
            case .local:
                chooseBackup(available: true, hint: "You can restore here when SlotIt has no saved records on this iPhone.")
            case .shared(let access):
                let available = access.canRestore()
                chooseBackup(available: available, hint: available
                    ? "Choose a backup of this workspace to review before replacing your data on all devices."
                    : "Connect to iCloud and finish syncing to restore a backup.")
            case .exportOnly:
                EmptyView()
            }
        }
    }

    private var pendingConsequence: String {
        discardUnsent
            ? "Each device will permanently discard unsent edits and drafts, including work kept from earlier restores."
            : "Each device will keep unsent edits and drafts separately in Preserved Work."
    }

    private func chooseBackup(available: Bool, hint: String) -> some View {
        Section {
            Button("Choose Backup to Restore", systemImage: "arrow.down.doc") {
                error = nil
                importing = true
            }
            .disabled(!available)
            .accessibilityIdentifier("backup.import")
        } footer: {
            Text(hint)
        }
    }

    @ViewBuilder
    private func replacementReview(_ review: PhoneSharedRestore.Preview, access: PhoneSharedRestore) -> some View {
        Section {
            LabeledContent("Selected backup", value: review.filename)
        }
        PhoneBackupSummaryView(summary: review.preparation.summary, restoring: true)
        Section("Current Data on This iPhone") {
            LabeledContent("Edits waiting to sync", value: review.pending.edits.formatted())
            LabeledContent("Unfinished drafts", value: review.pending.draft == nil ? "0" : "1")
            Button("Back Up Current Data", systemImage: "square.and.arrow.up", action: prepareExport)
                .accessibilityIdentifier("backup.current")
            if let verified {
                Label("Backup verified \(verified.date.formatted(date: .abbreviated, time: .shortened))", systemImage: "checkmark.circle")
                    .accessibilityIdentifier("backup.export.verified")
            }
        }
        Section("On All Devices") {
            Text("This backup replaces your current SlotIt data. Synced changes made after the backup won’t appear in the restored data.")
            Toggle("Discard unsent edits and drafts", isOn: $discardUnsent)
                .accessibilityIdentifier("backup.discard")
            Text(pendingConsequence).foregroundStyle(.secondary)
            Button("Restore on All Devices…", role: .destructive) { confirmingRestore = true }
                .accessibilityIdentifier("backup.shared.review")
            if !access.canRestore(), work == nil {
                Text("Close this preview and check your iCloud connection before restoring.")
            }
        }
        .disabled(!access.canRestore())
    }

    private func prepareExport() {
        perform(.preparing, failure: "Couldn’t prepare the backup. Try again.") {
            try verifyExportAccess()
            verified = nil
            let draft = try await practice.reader.read { try $0.prepareBackupExport() }
            try verifyExportAccess()
            export = draft
            exporting = true
        }
    }

    private func verifyExportAccess() throws {
        try Task.checkCancellation()
        if case .shared(let access) = destination { try access.verify() }
    }

    private func finishExport(_ result: Result<URL, any Error>) {
        guard let draft = export else { return }
        export = nil
        perform(.verifying, failure: "Couldn’t verify the saved copy. Choose another location in Files and try again.") {
            try verifyExportAccess()
            let url = try result.get()
            let receipt = try await practice.reader.read { _ in
                try PhoneBackupFile.read(at: url) { try draft.verifySavedCopy(at: $0) }
            }
            try verifyExportAccess()
            try practice.store.acknowledgeBackupExport(receipt)
            verified = draft.summary
            lastVerified = try? practice.store.lastVerifiedBackup()
        }
    }

    private func finishImport(_ result: Result<[URL], any Error>) {
        perform(.reviewing, failure: "Couldn’t open the backup. Check the file in Files and try again.") {
            guard let url = try result.get().first else { return }
            switch destination {
            case .local:
                let review = try await practice.reader.read { store in
                    try PhoneBackupFile.read(at: url) { try store.previewRestore(from: $0) }
                }
                try Task.checkCancellation()
                preview = review
            case .shared(let access):
                sharedPreview = try await access.preview(url, in: practice)
                verified = nil
                discardUnsent = false
            case .exportOnly:
                return
            }
        }
    }

    private func restore() {
        guard let preview, case .local(let onRestored) = destination else { return }
        perform(.restoring, failure: "Couldn’t restore the backup. Try again.") {
            try practice.store.restoreBackup(preview)
            self.preview = nil
            dismiss()
            onRestored()
        }
    }

    private func restoreShared(_ review: PhoneSharedRestore.Preview) {
        guard case .shared(let access) = destination else { return }
        perform(.restoring, failure: "Restore didn’t finish. Check Settings for an interrupted restore before trying again.") {
            try await access.restore(review, in: practice, discardUnsent: discardUnsent)
            dismiss()
        }
    }

    private func perform(_ operation: Work, failure: String, _ action: @escaping @MainActor () async throws -> Void) {
        guard work == nil else { return }
        work = operation
        error = nil
        operationTask = Task { @MainActor in
            defer { work = nil; operationTask = nil }
            do { try await action() }
            catch is CancellationError where Task.isCancelled { return }
            catch let reason as PracticeBackupError {
                self.error = reason.errorDescription ?? failure
                messageFocused = true
            } catch {
                switch error {
                case PracticeSyncError.wrongPractice:
                    self.error = "Choose a backup made from this SlotIt workspace."
                case PracticeSyncError.wrongAccount:
                    self.error = "Verify your Apple Account and open Backup & Restore again."
                case PracticeSyncError.headChanged:
                    self.error = "Your SlotIt data changed. Close the preview and choose the backup again."
                default:
                    self.error = failure
                }
                messageFocused = true
            }
        }
    }
}

private struct PhoneBackupFile: Transferable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .json) { $0.data }
    }

    nonisolated static func read<ResultValue>(at url: URL, _ read: (URL) throws -> ResultValue) throws -> ResultValue {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var coordinationError: NSError?
        var readResult: Result<ResultValue, any Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &coordinationError) { readableURL in
            readResult = Result { try read(readableURL) }
        }
        if let coordinationError { throw coordinationError }
        guard let readResult else { throw CocoaError(.fileReadUnknown) }
        return try readResult.get()
    }
}
