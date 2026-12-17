#if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
import AppKit
import SlotItStore
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct MacPracticeReplacementPreview: View {
    let workspace: MacDevelopmentPracticeAdoption.Opened?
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
    @State private var progress: String?
    @State private var fileTask: Task<Void, Never>?

    private var busy: Bool { replacing || fileTask != nil }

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
                            .disabled(busy || replacementFailed)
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
            if let progress {
                ProgressView(progress)
            } else if replacing {
                ProgressView("Replacing your data…")
                    .accessibilityIdentifier("development.replacement-progress")
            }

            controls
        }
        .padding(20)
        .frame(width: 560)
        .interactiveDismissDisabled(busy)
        .onDisappear { fileTask?.cancel() }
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
        .disabled(busy)
        if reviewed != nil, workspace != nil {
            Button("Back Up Current Data…", action: exportCurrentPractice)
                .disabled(busy)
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
        guard !busy else { return }
        file = url
        reviewed = nil
        errorMessage = nil
        replacementFailed = false
        progress = "Checking this backup…"
        fileTask = Task {
            defer { fileTask = nil; progress = nil }
            do {
                try verifySelection()
                let preparation = try await Self.readVerifiedBackup(url, reader: workspace?.reader, binding: binding)
                try Task.checkCancellation()
                try verifySelection()
                reviewed = preparation
            } catch {
                if !Task.isCancelled {
                    errorMessage = message(for: error, fallback: "SlotIt couldn’t read the backup. Check the file and try again.")
                }
            }
        }
    }

    @concurrent
    private static func readVerifiedBackup(_ url: URL, reader: PracticeReader?,
                                           binding: PracticeSyncBinding) async throws -> PracticeReplacementPreparation {
        if let reader {
            return try await reader.read { store in
                try MacBackupFile.withAccess(to: url) { try store.preparePracticeReplacement(from: url, replacing: binding) }
            }
        }
        try Task.checkCancellation()
        return try MacBackupFile.withAccess(to: url) { try PracticeStore.previewPracticeReplacement(from: url, replacing: binding) }
    }

    private func exportCurrentPractice() {
        guard !busy, let workspace else { return }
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
            errorMessage = nil
            backupDate = nil
            fileTask = Task {
                defer { fileTask = nil; progress = nil }
                do {
                    let summary = try await MacBackupFile.save(to: destination, store: workspace.store,
                                                              reader: workspace.reader, verifyAccess: verifySelection) {
                        progress = $0
                    }
                    backupDate = summary.date
                } catch {
                    if !Task.isCancelled {
                        errorMessage = message(for: error, fallback: "SlotIt couldn’t verify the backup of your current data. Choose a location and try again.")
                    }
                }
            }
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
        if let store = workspace?.store, try store.syncInitializationStore.initializationState(for: binding.account).acceptedBinding != binding {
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
}
#endif
