import AppKit
import SwiftUI
import SlotItStore
import UniformTypeIdentifiers

struct SharedPracticeRestore {
    let present: (() -> Void)?
    let startOver: (() -> Void)?
}

extension FocusedValues {
    @Entry var sharedPracticeRestore: SharedPracticeRestore?
    @Entry var connectPracticeToICloud: (() -> Void)?
}

@MainActor
struct PracticeBackupCommands: Commands {
    @Binding var practice: CalendarPractice?
    let draftGuard: ProfileDraftGuard
    let reloadWorkspace: () -> Void
    @FocusedValue(\.workspaceNavigation) private var workspace
    @FocusedValue(\.sharedPracticeRestore) private var sharedRestore
    @FocusedValue(\.connectPracticeToICloud) private var connectPracticeToICloud

    var body: some Commands {
        CommandGroup(after: .importExport) {
            if let connectPracticeToICloud {
                Button("Connect to iCloud…", action: connectPracticeToICloud)
            }
            Button("Back Up SlotIt Data…", action: backUp)
                .disabled(practice == nil || workspace == nil)
            Button("Restore Backup…", action: restore)
                .disabled(sharedRestore.map { $0.present == nil } ?? (practice == nil || workspace == nil))
            if let sharedRestore, practice != nil {
                Button("Start Over…") { sharedRestore.startOver?() }
                    .disabled(sharedRestore.startOver == nil)
            }
        }
    }

    private func backUp() {
        guard let store = practice?.store else { return }
        do {
            let panel = NSSavePanel()
            panel.title = "Back Up SlotIt Data"
            panel.nameFieldStringValue = "SlotIt backup.json"
            panel.allowedContentTypes = [.json]
            panel.canCreateDirectories = true
            var message = "Choose where to save a readable copy of your SlotIt data."
            if let date = try store.lastVerifiedBackup() {
                message += "\nLast verified backup: \(date.formatted())"
            }
            panel.message = message
            guard panel.runModal() == .OK, let url = panel.url else { return }
            let summary = try store.exportBackup(to: url)
            summaryAlert("Backup verified", summary: summary).runModal()
        } catch { showFailure("Couldn’t finish the backup", error: error) }
    }

    private func restore() {
        if let sharedRestore {
            sharedRestore.present?()
            return
        }
        guard let store = practice?.store else { return }
        let panel = NSOpenPanel()
        panel.title = "Restore Backup"
        panel.prompt = "Preview Backup"
        panel.allowedContentTypes = [.json]
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let preview = try store.previewRestore(from: url)
            let alert = summaryAlert("Restore this backup?", summary: preview.summary)
            alert.addButton(withTitle: "Restore")
            alert.addButton(withTitle: "Cancel").keyEquivalent = "\u{1b}"
            guard alert.runModal() == .alertFirstButtonReturn, draftGuard.canLeaveWorkspace() else { return }
            try store.restoreBackup(preview)
        } catch {
            showFailure("Couldn’t restore the backup", error: error)
            return
        }
        reloadWorkspace()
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
        alert.informativeText = (error as? PracticeBackupError)?.errorDescription ?? "Check that the file is available and try again."
        alert.runModal()
    }
}
