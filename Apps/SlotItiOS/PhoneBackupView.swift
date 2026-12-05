import CoreTransferable
import SlotItStore
import SwiftUI
import UniformTypeIdentifiers

struct PhoneBackupView: View {
    let practice: PhonePractice
    var allowsLocalRestore = true
    let onRestored: () -> Void

    @Environment(\.dismiss) private var dismiss
    @AccessibilityFocusState private var messageFocused: Bool
    @State private var export: PracticeBackupExport?
    @State private var exporting = false
    @State private var importing = false
    @State private var preview: PracticeRestorePreview?
    @State private var verified: PracticeBackupSummary?
    @State private var lastVerified: Date?
    @State private var work: Work?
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

    var body: some View {
        NavigationStack {
            List {
                if let preview {
                    PhoneBackupSummaryView(summary: preview.summary, restoring: true)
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
                if let work { ProgressView(work.label) }
                if let error {
                    Text(error).accessibilityIdentifier("backup.error")
                        .accessibilityFocused($messageFocused)
                        .onAppear { messageFocused = true }
                }
            }
            .navigationTitle(preview == nil ? "Backup & Restore" : "Restore Preview")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(preview == nil ? "Done" : "Cancel", role: .cancel) {
                        if preview != nil {
                            preview = nil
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
                            .disabled(work != nil || !allowsLocalRestore)
                            .accessibilityIdentifier("backup.restore.confirm")
                    }
                }
            }
        }
        .fileExporter(isPresented: $exporting, item: export.map { PhoneBackupFile(data: $0.data) },
                      contentTypes: [.json], defaultFilename: "SlotIt backup.json", onCompletion: finishExport) {
            export = nil
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.json], allowsMultipleSelection: false,
                      onCompletion: finishImport, onCancellation: {})
        .task { lastVerified = try? practice.store.lastVerifiedBackup() }
        .onChange(of: allowsLocalRestore) {
            if !allowsLocalRestore {
                importing = false
                preview = nil
            }
        }
        .interactiveDismissDisabled(work != nil)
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

            if allowsLocalRestore {
                Section {
                    Button("Choose Backup to Restore", systemImage: "arrow.down.doc") {
                        error = nil
                        importing = true
                    }
                    .accessibilityIdentifier("backup.import")
                } footer: {
                    Text("You can restore here when SlotIt has no saved records on this iPhone.")
                }
            }
        }
        .disabled(work != nil || exporting || importing)
    }

    private func prepareExport() {
        perform(.preparing, failure: "Couldn’t prepare the backup. Try again.") {
            verified = nil
            export = try practice.store.prepareBackupExport()
            exporting = true
        }
    }

    private func finishExport(_ result: Result<URL, any Error>) {
        guard let draft = export else { return }
        export = nil
        perform(.verifying, failure: "Couldn’t verify the saved copy. Choose another location in Files and try again.") {
            try PhoneBackupFile.read(at: result.get()) { copy in
                try practice.store.acknowledgeBackupExport(draft, from: copy)
            }
            verified = draft.summary
            lastVerified = try? practice.store.lastVerifiedBackup()
        }
    }

    private func finishImport(_ result: Result<[URL], any Error>) {
        guard allowsLocalRestore else { return }
        perform(.reviewing, failure: "Couldn’t open the backup. Check the file in Files and try again.") {
            guard let url = try result.get().first else { return }
            preview = try PhoneBackupFile.read(at: url) { file in try practice.store.previewRestore(from: file) }
        }
    }

    private func restore() {
        guard let preview, allowsLocalRestore else { return }
        perform(.restoring, failure: "Couldn’t restore the backup. Try again.") {
            try practice.store.restoreBackup(preview)
            self.preview = nil
            dismiss()
            onRestored()
        }
    }

    private func perform(_ operation: Work, failure: String, _ action: @escaping @MainActor () throws -> Void) {
        guard work == nil else { return }
        work = operation
        error = nil
        Task { @MainActor in
            await Task.yield()
            defer { work = nil }
            do { try action() }
            catch let reason as PracticeBackupError {
                self.error = reason.errorDescription ?? failure
                messageFocused = true
            } catch {
                self.error = failure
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

    static func read<ResultValue>(at url: URL, _ read: (URL) throws -> ResultValue) throws -> ResultValue {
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
