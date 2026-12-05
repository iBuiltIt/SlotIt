#if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
import AppKit
import SlotItStore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct MacPracticeReplacementPreview: View {
    let store: PracticeStore?
    let binding: PracticeSyncBinding
    let verifyAccess: @MainActor () throws -> Void
    var onReplace: (@MainActor (PracticeReplacementPreparation, Bool) async throws -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var choosingFile = false
    @State private var file: URL?
    @State private var reviewed: PracticeReplacementPreparation?
    @State private var backupDate: Date?
    @State private var errorMessage: String?
    @State private var replacing = false
    @State private var replacementFailed = false
    @State private var discardUnsent = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Review Replacement Backup")
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)

            if let file, reviewed == nil {
                LabeledContent("Selected backup", value: file.lastPathComponent)
                    .accessibilityIdentifier("development.replacement-file")
            } else if file == nil {
                Text("Choose a backup made from your current SlotIt data.")
            }

            if let reviewed {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        backupSummary(reviewed.summary)
                        Divider().padding(.vertical, 4)
                        Text("This backup replaces your current SlotIt data on every device. Your other devices open the restored data when they reconnect.")
                        Toggle("Discard unsent changes and drafts from before this restore", isOn: $discardUnsent)
                            .disabled(replacing || replacementFailed)
                        if discardUnsent {
                            Text("Each device permanently discards its old unsent changes when it opens the restored data. This backup can’t contain changes that never left that device.")
                        } else {
                            Text("Each device keeps its old unsent changes separately from the restored data.")
                        }
                        Text("Linked documents stay on their devices. Relink any document you want to open after restoring.")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 220, maxHeight: 280)
                .accessibilityIdentifier("development.replacement-summary")
            }

            if let backupDate {
                Label("Current data backup verified \(backupDate.formatted(date: .abbreviated, time: .shortened)).", systemImage: "checkmark.circle")
                    .foregroundStyle(.secondary)
            }
            if let errorMessage {
                Label(errorMessage, systemImage: "exclamationmark.triangle")
                    .accessibilityIdentifier("development.replacement-error")
            }
            if replacing {
                ProgressView("Replacing your data…")
                    .accessibilityIdentifier("development.replacement-progress")
            }

            controls
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled(replacing)
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json]) { result in
            switch result {
            case .success(let url): readBackup(url)
            case .failure(let error):
                guard (error as? CocoaError)?.code != .userCancelled else { return }
                file = nil
                reviewed = nil
                replacementFailed = false
                errorMessage = "SlotIt couldn’t open the selected backup. Choose the file again."
            }
        }
    }

    @ViewBuilder
    private var controls: some View {
        HStack {
            Button(file == nil ? "Choose Backup…" : "Choose Another Backup…") { choosingFile = true }
            if let file, reviewed == nil {
                Button("Retry Verification") { readBackup(file) }
            }
            Spacer()
            Button(onReplace == nil ? "Done" : "Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            if let reviewed, let onReplace {
                Button(replacementFailed ? "Retry Restore" : "Restore on All Devices", role: .destructive) {
                    guard !replacing else { return }
                    replacing = true
                    errorMessage = nil
                    Task { await replace(reviewed, action: onReplace) }
                }
                .accessibilityIdentifier("development.replacement-confirm")
            }
        }
        .disabled(replacing)
        if reviewed != nil, store != nil {
            Button("Back Up Current Data…", action: exportCurrentPractice)
                .disabled(replacing)
        }
    }

    private func backupSummary(_ summary: PracticeBackupSummary) -> some View {
        let payments = summary.payments.sorted { $0.key.code < $1.key.code }.map { currency, amount in
            currency.amount(amount).formatted(.currency(code: currency.code)) + " " + currency.code
        }
        return VStack(alignment: .leading, spacing: 6) {
            Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                if let file {
                    GridRow(alignment: .firstTextBaseline) {
                        Text("Selected backup").accessibilityHidden(true)
                        Text(verbatim: file.lastPathComponent)
                            .multilineTextAlignment(.trailing)
                            .frame(maxWidth: .infinity, alignment: .trailing)
                            .accessibilityLabel("Selected backup")
                            .accessibilityValue(file.lastPathComponent)
                            .accessibilityIdentifier("development.replacement-file")
                    }
                }
                summaryRow("Backup date", value: summary.date.formatted(date: .long, time: .shortened))
                summaryRow("Clients", value: summary.clients.formatted())
                summaryRow("Bookings", value: summary.bookings.formatted())
                summaryRow("Net payments", value: payments.isEmpty ? "0" : payments.joined(separator: ", "))
                summaryRow("Remaining session credit", value: summary.remainingSessions.formatted())
                summaryRow("Edits awaiting sync", value: summary.pending.formatted())
                if summary.linkedFiles.isEmpty { summaryRow("Linked files", value: "0") }
            }
            if !summary.linkedFiles.isEmpty {
                DisclosureGroup("Linked files (\(summary.linkedFiles.count))") {
                    ForEach(Array(summary.linkedFiles.enumerated()), id: \.offset) { _, filename in
                        Text(verbatim: filename)
                    }
                }
            }
        }
    }

    private func summaryRow(_ title: String, value: String) -> some View {
        GridRow(alignment: .firstTextBaseline) {
            Text(title).accessibilityHidden(true)
            Text(value)
                .monospacedDigit()
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: .infinity, alignment: .trailing)
                .accessibilityLabel(title)
                .accessibilityValue(value)
        }
    }

    private func readBackup(_ url: URL) {
        file = url
        reviewed = nil
        errorMessage = nil
        replacementFailed = false
        do {
            try verifySelection()
            let preparation = try Self.readVerifiedBackup(url, store: store, binding: binding)
            try verifySelection()
            reviewed = preparation
        } catch {
            errorMessage = message(for: error, fallback: "SlotIt couldn’t read the backup. Check that the file is available and try again.")
        }
    }

    static func readVerifiedBackup(_ url: URL, store: PracticeStore?,
                                   binding: PracticeSyncBinding) throws -> PracticeReplacementPreparation {
        try withFileAccess(to: url) {
            if let store { return try store.preparePracticeReplacement(from: url, replacing: binding) }
            return try PracticeStore.previewPracticeReplacement(from: url, replacing: binding)
        }
    }

    private func exportCurrentPractice() {
        guard let store else { return }
        do {
            try verifySelection()
            let panel = NSSavePanel()
            panel.title = "Back Up Current Data"
            panel.prompt = "Save Backup"
            panel.nameFieldStringValue = "SlotIt pre-replacement backup.json"
            panel.allowedContentTypes = [.json]
            panel.canCreateDirectories = true
            guard panel.runModal() == .OK, let destination = panel.url else { return }
            try verifySelection()
            if destination.standardizedFileURL.resolvingSymlinksInPath() == file?.standardizedFileURL.resolvingSymlinksInPath() {
                errorMessage = "Choose a different file to keep the selected backup available."
                return
            }
            let summary = try Self.withFileAccess(to: destination) { try store.exportBackup(to: destination) }
            backupDate = summary.date
            errorMessage = nil
        } catch {
            errorMessage = message(for: error, fallback: "SlotIt couldn’t verify the backup of your current data. Choose a location and try again.")
        }
    }

    private func replace(_ preparation: PracticeReplacementPreparation,
                         action: @MainActor (PracticeReplacementPreparation, Bool) async throws -> Void) async {
        defer { replacing = false }
        do {
            try verifySelection()
            try await action(preparation, discardUnsent)
            dismiss()
        } catch {
            replacementFailed = true
            errorMessage = message(for: error, fallback: "Replacement didn’t finish. Retry to continue with this backup.")
        }
    }

    private func verifySelection() throws {
        try verifyAccess()
        guard DevelopmentSyncHost.deployment.matches(binding.account) else { throw PracticeSyncError.wrongAccount }
        if let store, try store.syncInitializationStore.initializationState(for: binding.account).acceptedBinding != binding {
            throw PracticeSyncError.headChanged
        }
    }

    private func message(for error: Error, fallback: String) -> String {
        switch error {
        case PracticeSyncError.wrongPractice: "Choose a backup made from your current SlotIt data."
        case PracticeSyncError.wrongAccount: "Verify your Apple Account and open the review again."
        case PracticeSyncError.headChanged: "Your SlotIt data changed. Close this review and try again."
        case is PracticeSyncImportError: "This version of SlotIt couldn’t prepare the saved records in this backup."
        case let backupError as PracticeBackupError: backupError.errorDescription ?? fallback
        default: fallback
        }
    }

    private static func withFileAccess<Value>(to url: URL, _ work: () throws -> Value) rethrows -> Value {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try work()
    }
}
#endif
