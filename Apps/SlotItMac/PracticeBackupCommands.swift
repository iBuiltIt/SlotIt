import AppKit
import SwiftUI
import SlotItStore
import UniformTypeIdentifiers

struct SharedPracticeRestore {
    let present: (() -> Void)?
    let startOver: (() -> Void)?
    let verifyBackupAccess: () throws -> Void
    let reviewingBackup: Bool
}

enum MacBackupFile {
    static func withAccess<Value>(to url: URL, _ work: () throws -> Value) rethrows -> Value {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        return try work()
    }

    @MainActor
    static func save(to url: URL, store: PracticeStore, reader: PracticeReader,
                     verifyAccess: () throws -> Void, progress: (String) -> Void) async throws -> PracticeBackupSummary {
        try verifyAccess()
        progress("Preparing backup…")
        let draft = try await reader.read { try $0.prepareBackupExport() }
        try Task.checkCancellation()
        try verifyAccess()
        progress("Saving and verifying the backup…")
        let receipt = try await reader.read { _ in
            try withAccess(to: url) {
                try Task.checkCancellation()
                try draft.data.write(to: url, options: .atomic)
                return try draft.verifySavedCopy(at: url)
            }
        }
        try Task.checkCancellation()
        try verifyAccess()
        try store.acknowledgeBackupExport(receipt)
        return draft.summary
    }
}

extension FocusedValues {
    @Entry var sharedPracticeRestore: SharedPracticeRestore?
    @Entry var connectPracticeToICloud: (() -> Void)?
}

@MainActor
struct PracticeBackupCommands: Commands {
    @Binding var practice: CalendarPractice?
    @Binding var progress: String?
    let draftGuard: ProfileDraftGuard
    let reloadWorkspace: () -> Void
    @FocusedValue(\.workspaceNavigation) private var workspace
    @FocusedValue(\.sharedPracticeRestore) private var sharedRestore
    @FocusedValue(\.connectPracticeToICloud) private var connectPracticeToICloud

    var body: some Commands {
        CommandGroup(after: .importExport) {
            if let connectPracticeToICloud {
                Button("Connect to iCloud…", action: connectPracticeToICloud).disabled(progress != nil)
            }
            Button("Back Up SlotIt Data…", action: backUp)
                .disabled(practice == nil || workspace == nil || busy)
            Button("Restore Backup…", action: restore)
                .disabled(busy || (sharedRestore.map { $0.present == nil } ?? (practice == nil || workspace == nil)))
            if let sharedRestore, practice != nil {
                Button("Start Over…") { sharedRestore.startOver?() }
                    .disabled(busy || sharedRestore.startOver == nil)
            }
        }
    }

    private var busy: Bool { progress != nil || sharedRestore?.reviewingBackup == true }

    private func backUp() {
        guard !busy, let current = practice else { return }
        let verifyAccess = sharedRestore?.verifyBackupAccess
        do {
            try verifyAccess?()
            let panel = NSSavePanel()
            panel.title = "Back Up SlotIt Data"
            panel.nameFieldStringValue = "SlotIt backup.json"
            panel.allowedContentTypes = [.json]
            panel.canCreateDirectories = true
            var message = "Choose where to save a readable copy of your SlotIt data."
            if let date = try current.store.lastVerifiedBackup() {
                message += "\nLast verified backup: \(date.formatted())"
            }
            panel.message = message
            guard panel.runModal() == .OK, let url = panel.url else { return }
            progress = "Preparing backup…"
            Task { @MainActor in
                do {
                    let summary = try await MacBackupFile.save(to: url, store: current.store, reader: current.reader) {
                        guard practice === current else { throw PracticeSyncError.headChanged }
                        try verifyAccess?()
                    } progress: { progress = $0 }
                    progress = nil
                    summaryAlert("Backup verified", summary: summary).runModal()
                } catch {
                    progress = nil
                    if practice === current { showFailure("Couldn’t finish the backup", error: error) }
                }
            }
        } catch { showFailure("Couldn’t finish the backup", error: error) }
    }

    private func restore() {
        guard !busy else { return }
        if let sharedRestore {
            sharedRestore.present?()
            return
        }
        guard let current = practice else { return }
        let panel = NSOpenPanel()
        panel.title = "Restore Backup"
        panel.prompt = "Preview Backup"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        progress = "Checking this backup…"
        Task { @MainActor in
            do {
                let preview = try await current.reader.read { store in
                    try MacBackupFile.withAccess(to: url) { try store.previewRestore(from: url) }
                }
                progress = nil
                guard !Task.isCancelled, practice === current else { return }
                let alert = summaryAlert("Restore this backup?", summary: preview.summary)
                alert.addButton(withTitle: "Restore")
                alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
                guard alert.runModal() == .alertFirstButtonReturn, draftGuard.canLeaveWorkspace(),
                      !Task.isCancelled, practice === current else { return }
                try current.store.restoreBackup(preview)
                reloadWorkspace()
            } catch {
                progress = nil
                if practice === current { showFailure("Couldn’t restore the backup", error: error) }
            }
        }
    }

    private func summaryAlert(_ title: String, summary: PracticeBackupSummary) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = title
        let payments = summary.payments.sorted { $0.key.code < $1.key.code }.map { currency, units in
            currency.amount(units).formatted(.currency(code: currency.code)) + " " + currency.code
        }
        var lines = [
            summary.date.formatted(date: .long, time: .shortened),
            "Clients: \(summary.clients)    Bookings: \(summary.bookings)",
            "Net payments: \(payments.isEmpty ? "0" : payments.joined(separator: ", "))",
            "Remaining session credit: \(summary.remainingSessions.formatted())",
            "Saved edits waiting to sync: \(summary.pending)",
            "Linked files: \(summary.linkedFiles.count)"
        ]
        if !summary.linkedFiles.isEmpty {
            lines.append("Back up these documents separately.")
            let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 360, height: 80))
            scroll.hasVerticalScroller = true
            let list = NSTextView(frame: scroll.contentView.bounds)
            list.isEditable = false
            list.isVerticallyResizable = true
            list.autoresizingMask = [.width]
            list.string = summary.linkedFiles.joined(separator: "\n")
            list.setAccessibilityLabel("Linked files")
            scroll.documentView = list
            alert.accessoryView = scroll
        }
        alert.informativeText = lines.joined(separator: "\n")
        return alert
    }

    private func showFailure(_ title: String, error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        switch error {
        case PracticeSyncError.wrongAccount:
            alert.informativeText = "Verify your Apple Account and try again."
        case PracticeSyncError.headChanged:
            alert.informativeText = "Your SlotIt workspace changed. Check the open workspace and try again."
        default:
            alert.informativeText = (error as? PracticeBackupError)?.errorDescription ?? "Check that the file is available and try again."
        }
        alert.runModal()
    }
}
