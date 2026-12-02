import CloudKit
import SwiftUI
import UniformTypeIdentifiers
import SlotItPoCDomain
import SlotItPoCSync

public struct HarnessView: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var choosingSnapshot = false
    @State private var confirmingCloudUpload = false
    @State private var confirmingSession: SyncSession?
    @State private var confirmingAbort = false
    @State private var abortReview: RestoreConfirmation?
    @State private var choosingSession: SyncSession?
    @State private var previewingRestore = false
    @Bindable var model: HarnessModel

    public init(model: HarnessModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(HarnessCopy.patternLine)
            Text(HarnessCopy.containerLine)
                .font(.caption)
            if model.restoreReadOnly && model.session.store.canAccessPractice {
                Text("Showing the previous practice. Editing is paused until restore finishes.")
            }
            Text(model.phaseText)
            Text(model.lastEvent)
                .font(.caption)
            Text("Balance \(model.balance)")
            if let lastError = model.lastError {
                Text(lastError)
            }
            List(model.rows) { row in
                let chosen = row.id == model.selected
                Button {
                    model.selected = row.id
                } label: {
                    Text(chosen ? "Selected — \(row.title)" : row.title)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .listRowBackground(chosen ? Color.accentColor.opacity(0.25) : Color.clear)
            }
            Text(model.conflictLines.isEmpty ? "Conflicts: none" : "Conflicts")
            ForEach(model.conflictLines, id: \.self) { line in
                Text(line)
            }
            Text(model.quarantineLines.isEmpty ? "Quarantine: none" : "Quarantine")
            ForEach(model.quarantineLines, id: \.self) { line in
                Text(line)
            }
            buttonRow.disabled(!model.session.store.canAccessPractice)
        }
        .padding()
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 640)
        #endif
        #if os(macOS)
        .fileImporter(isPresented: $choosingSnapshot, allowedContentTypes: [.json]) { result in
            if case .success(let url) = result, let origin = choosingSession {
                Task {
                    await model.previewRestore(url, from: origin)
                    previewingRestore = model.restorePreview != nil
                }
            }
            choosingSession = nil
        }
        .confirmationDialog("Restore this snapshot?", isPresented: $previewingRestore, titleVisibility: .visible) {
            Button("Export Current Practice") { model.exportSnapshot() }
            if model.previewConfirmation?.target.isStaging == true {
                Button("Resume Matching Restore") { model.restoreFromPreview(resume: true) }
            } else if model.previewConfirmation?.target.isCutover == true {
                Button("Replace Damaged Restore", role: .destructive) { model.restoreFromPreview(recovering: true) }
            } else if model.previewConfirmation != nil {
                Button("Replace Practice", role: .destructive) { model.restoreFromPreview() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            if let preview = model.restorePreview {
                Text("This snapshot contains \(preview.appointmentOps.count) appointment operations and \(preview.ledgerOps.count) ledger operations. Replacing the practice changes what every device sees. Export the current practice first if you want to keep a copy.")
            }
        }
        .confirmationDialog("Return to the previous practice?", isPresented: $confirmingAbort, presenting: abortReview) { review in
            Button("Abort Staging", role: .destructive) { model.abortRestore(review) }
            Button("Cancel", role: .cancel) {}
        }
        #endif
        .confirmationDialog("Allow uploads to iCloud again?", isPresented: $confirmingCloudUpload) {
            Button("Allow Uploads") {
                if confirmingSession === model.session { model.confirmCloudUpload() }
                confirmingSession = nil
            }
            Button("Cancel", role: .cancel) { confirmingSession = nil }
        } message: {
            Text("After iCloud erased data, SlotIt paused sync. Continuing allows this device to upload your practice when it can verify the cloud copy.")
        }
        .onAppear { model.startIfNeeded() }
        .onReceive(NotificationCenter.default.publisher(for: .CKAccountChanged)) { _ in model.accountChanged() }
        .onReceive(NotificationCenter.default.publisher(for: .NSUbiquityIdentityDidChange)) { _ in model.accountChanged() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.retryAccountIfNeeded() }
        }
    }

    private var buttonRow: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 150), spacing: 8, alignment: .leading)],
            alignment: .leading,
            spacing: 8
        ) {
            Group {
            Button("Create Stefan 15:00") { model.createStefan() }
            Button("Move to 12:00") { model.moveSelected(to: 12 * 60) }
            Button("Move to 16:00") { model.moveSelected(to: 16 * 60) }
            Button("Cancel") { model.cancelSelected() }
            Button("Attended") { model.markAttendance(.attended) }
            Button("No-show") { model.markAttendance(.noShow) }
            Button("Resolve appointment") { model.resolveScheduleToLatestMove() }
            Button("Resolve ledger to attended") { model.resolveLedgerToAttended() }
            }.disabled(model.restoreReadOnly)
            if model.session.needsUploadConfirmation {
                Button("Resume iCloud Uploads…") {
                    confirmingSession = model.session
                    confirmingCloudUpload = true
                }
            }
            Button("Export") { model.exportSnapshot() }
            Button("Discard unsent") { model.discardUnsent() }.disabled(model.restoreReadOnly)
            Button("Sign out") { model.signOut() }
            #if os(macOS)
            Button("Restore Snapshot…") {
                choosingSession = model.session
                choosingSnapshot = true
            }
            if model.restoreReadOnly {
                Button("Resume Restore") { model.resumeRestore() }
                Button("Abort Staging…") {
                    Task {
                        guard let review = await model.reviewAbort() else { return }
                        abortReview = review
                        confirmingAbort = true
                    }
                }
            }
            #endif
        }
    }
}
