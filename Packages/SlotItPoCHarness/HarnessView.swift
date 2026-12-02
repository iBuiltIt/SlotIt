import CloudKit
import SwiftUI
import SlotItPoCDomain

public struct HarnessView: View {
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var model: HarnessModel

    public init(model: HarnessModel) {
        self.model = model
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(HarnessCopy.patternLine)
            Text(HarnessCopy.containerLine)
                .font(.caption)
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
            Button("Create Stefan 15:00") { model.createStefan() }
            Button("Move to 12:00") { model.moveSelected(to: 12 * 60) }
            Button("Move to 16:00") { model.moveSelected(to: 16 * 60) }
            Button("Cancel") { model.cancelSelected() }
            Button("Attended") { model.markAttendance(.attended) }
            Button("No-show") { model.markAttendance(.noShow) }
            Button("Resolve appointment") { model.resolveScheduleToLatestMove() }
            Button("Resolve ledger to attended") { model.resolveLedgerToAttended() }
            Button("Export") { model.exportSnapshot() }
            Button("Discard unsent") { model.discardUnsent() }
            Button("Sign out") { model.signOut() }
            Button("Start restore") { model.startRestoreOfCurrentPractice() }
        }
    }
}
