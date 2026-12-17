#if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
import SlotItStore
import SlotItSync
import SwiftUI
import UniformTypeIdentifiers

struct PreservedWorkView: View {
    let sync: DevelopmentSyncHost
    let store: PracticeStore
    let reader: PracticeReader
    let binding: PracticeSyncBinding
    let didDiscard: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var review: PracticePreservedWork?
    @State private var busy = false
    @State private var confirmingDiscard = false
    @State private var exporting = false
    @State private var message: String?

    private var available: Bool {
        guard sync.cachedBinding == binding, let access = sync.access else { return false }
        return sync.session.canPresentLocalReview(in: store, binding: binding, access: access)
    }

    var body: some View {
        NavigationStack {
            List {
                if let review, available, !review.entries.isEmpty {
                    Section {
                        LabeledContent("Visit moves", value: review.summary.moves.formatted())
                            .accessibilityIdentifier("preserved-work.moves")
                        LabeledContent("Attendance changes", value: review.summary.attendanceChanges.formatted())
                            .accessibilityIdentifier("preserved-work.attendance")
                        LabeledContent("Unfinished drafts", value: review.summary.drafts.formatted())
                            .accessibilityIdentifier("preserved-work.drafts")
                        if review.summary.otherChanges > 0 {
                            LabeledContent("Other edits", value: review.summary.otherChanges.formatted())
                                .accessibilityIdentifier("preserved-work.other")
                        }
                    } footer: {
                        Text("Check your calendar before entering this work again.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Section {
                        Button("Export as Text…", systemImage: "square.and.arrow.up") { exporting = true }
                        Button("Discard Preserved Work…", role: .destructive) { confirmingDiscard = true }
                    } footer: {
                        Text("Save the file securely. It may contain private client notes.")
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .disabled(busy || sync.session.isBusy)
                    if let message { Text(message) }
                    ForEach(Array(review.entries.enumerated()), id: \.offset) { _, entry in
                        VStack(alignment: .leading, spacing: 5) {
                            if review.entries.first?.generation != review.entries.last?.generation {
                                Text("Earlier copy \(entry.generation)").font(.caption).foregroundStyle(.secondary)
                            }
                            Text(entry.title).font(.headline)
                            Text(entry.details).foregroundStyle(.secondary)
                            if let text = entry.text {
                                Text(verbatim: text.isEmpty ? "Empty draft" : text)
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                        .textSelection(.enabled)
                        .padding(.vertical, 5)
                    }
                } else if busy {
                    ProgressView("Checking preserved work…")
                } else if let message {
                    Text(message)
                    Button("Try Again") { Task { await load() } }
                } else if review != nil && available {
                    Text("No preserved work on this device.")
                }
            }
            .navigationTitle("Preserved Work")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 480, idealWidth: 530, minHeight: 420, idealHeight: 560)
        #endif
        .task { await load() }
        .onChange(of: available) { if !available { dismiss() } }
        .confirmationDialog("Discard all the preserved work listed here?", isPresented: $confirmingDiscard,
                            titleVisibility: .visible, presenting: review) { selection in
            Button("Discard Preserved Work", role: .destructive) { Task { await discard(selection) } }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("This removes these edits and drafts from Preserved Work on this device. Your current calendar and new edits stay in place. You can’t undo this.")
        }
        .fileExporter(isPresented: $exporting, item: review.map { selection in
            PreservedTextFile {
                try await verify()
                let data = try await reader.read { try $0.exportPreservedWork(selection) }
                try checkAccess()
                return data
            }
        }, contentTypes: [.plainText], defaultFilename: "SlotIt preserved work.txt", onCompletion: { result in
            guard available else { return }
            switch result {
            case .success: message = "Saved the text file."
            case .failure: message = "Couldn’t save the text file. Check your Apple Account and try again."
            }
        }, onCancellation: {})
    }

    private func checkAccess() throws {
        try Task.checkCancellation()
        guard available, let access = sync.access else { throw PracticeSyncError.headChanged }
        try sync.session.verifyLocalAccess(access)
    }

    private func verify() async throws {
        guard available, let access = sync.access else { throw PracticeSyncError.headChanged }
        try await sync.session.verifyPreservedWorkAccess(in: store, binding: binding, access: access)
        try checkAccess()
    }

    private func load() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            try await verify()
            let current = try await reader.read { try $0.preservedWork(for: binding) }
            try checkAccess()
            review = current
            message = nil
        } catch {
            message = "Couldn’t verify preserved work. Check your Apple Account and internet connection."
        }
    }

    private func discard(_ selection: PracticePreservedWork) async {
        guard !busy, !exporting, selection == review else { return }
        busy = true
        defer { busy = false }
        do {
            try await verify()
            try store.discardPreservedWork(selection)
            dismiss()
            didDiscard()
        } catch {
            review = nil
            message = "Couldn’t discard preserved work. Check the list again."
        }
    }
}

private struct PreservedTextFile: Transferable {
    let read: @MainActor @Sendable () async throws -> Data
    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .plainText) { try await $0.read() }
    }
}
#endif
