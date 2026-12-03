import SlotItDomain
import SlotItStore
import SwiftUI

struct PhonePurchaseTransferEditor: View {
    let practice: PhonePractice
    let client: Client
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var loaded: Snapshot?
    @State private var package: GroupPackage?
    @State private var recipientID: UUID?
    @State private var countText = ""
    @State private var submission: Submission?
    @State private var refresh = 0
    @State private var refreshing = false
    @State private var saving = false
    @State private var loadFailed = false
    @State private var status: String?

    private struct Snapshot: Sendable {
        let balances: [GroupPackage: Int]
        let profiles: [ClientProfile]
    }

    private struct Move: Equatable {
        let package: GroupPackage
        let recipient: UUID
        let quantity: Int
    }

    private struct Submission {
        let move: Move
        let id: UUID
    }

    private var available: Int { package.map { loaded?.balances[$0, default: 0] ?? 0 } ?? 0 }
    private var recipients: [Client] {
        let today = AppointmentTime.dayKey(practice.now, in: practice.calendar)
        return loaded?.profiles.map(\.client).filter { $0.id != client.id && $0.isActive(on: today) } ?? []
    }

    private var move: Move? {
        guard let package, let recipientID, recipients.contains(where: { $0.id == recipientID }),
              let quantity = phonePurchaseWholeNumber(countText), GroupPackagePurchase.sessionCounts.contains(quantity),
              quantity <= available else { return nil }
        return Move(package: package, recipient: recipientID, quantity: quantity)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let status {
                    Section {
                        Text(status).foregroundStyle(.secondary)
                        if loadFailed && !refreshing {
                            Button("Try Again") { queueRefresh() }
                        }
                    }
                }
                if let loaded {
                    if phonePurchaseAvailablePackages(loaded.balances).isEmpty {
                        ContentUnavailableView("No unused sessions to transfer", systemImage: "arrow.left.arrow.right")
                    } else {
                        transferFields(loaded)
                    }
                } else if !loadFailed {
                    ProgressView("Loading unused sessions")
                }
            }
            .navigationTitle("Transfer Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction).disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Transfer", action: save)
                        .disabled(move == nil || saving || refreshing || loadFailed)
                        .accessibilityIdentifier("confirm-transfer-sessions")
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .task(id: refresh) { await load() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { queueRefresh() }
        }
    }

    private func transferFields(_ loaded: Snapshot) -> some View {
        let identities = phoneGroupIdentities(loaded.profiles)
        return Section {
            Picker("Package", selection: $package) {
                if package == nil { Text("Choose a package").tag(nil as GroupPackage?) }
                ForEach(phonePurchaseAvailablePackages(loaded.balances), id: \.self) { option in
                    Text(phonePurchasePackageLabel(option)).tag(Optional(option))
                }
            }
            LabeledContent("Unused sessions", value: available.formatted(.number.locale(locale)))
            Picker("Transfer to", selection: $recipientID) {
                Text("Choose a client").tag(nil as UUID?)
                ForEach(recipients) { client in
                    PhoneGroupPersonLabel(client: client, detail: identities[client.id]).tag(Optional(client.id))
                }
            }
            .pickerStyle(.navigationLink)
            TextField("Sessions", text: $countText).keyboardType(.numberPad)
                .accessibilityIdentifier("transfer-session-count")
        } header: {
            Text("From \(client.name)")
        } footer: {
            if let move, let name = recipients.first(where: { $0.id == move.recipient })?.name {
                let count = move.quantity == 1 ? "1 session" : "\(move.quantity.formatted(.number.locale(locale))) sessions"
                Text("\(name) will receive \(count).")
            } else if let count = phonePurchaseWholeNumber(countText),
                      GroupPackagePurchase.sessionCounts.contains(count), count <= available {
                Text("Choose an active client for these sessions.")
            } else if !countText.isEmpty {
                Text("Enter a whole number up to the unused sessions shown.")
            }
        }
    }

    private func queueRefresh() {
        refreshing = true
        refresh += 1
    }

    private func load() async {
        let clientID = client.id
        let request = refresh
        refreshing = true
        do {
            let current = try await practice.reader.read { store in
                Snapshot(balances: try store.soloPackages(clientID: clientID).balances,
                         profiles: try store.clientProfiles())
            }
            guard !Task.isCancelled, request == refresh else { return }
            let changed = loaded?.balances != nil && loaded?.balances != current.balances
            loaded = current
            if let package, current.balances[package, default: 0] <= 0 { self.package = nil }
            if package == nil { package = phonePurchaseAvailablePackages(current.balances).first }
            let recipientUnavailable = recipientID.map { id in !recipients.contains(where: { $0.id == id }) } ?? false
            if recipientUnavailable { recipientID = nil }
            refreshing = false
            loadFailed = false
            if changed {
                status = "The available sessions changed. Review the updated balance before transferring."
            } else if recipientUnavailable {
                status = "The selected client is unavailable. Choose another active client."
            } else {
                status = nil
            }
        } catch {
            guard !Task.isCancelled, request == refresh else { return }
            refreshing = false
            loadFailed = true
            status = loaded == nil ? "Couldn’t load unused sessions." : "These balances may be out of date."
        }
    }

    private func save() {
        guard let move, !saving, !refreshing, !loadFailed else { return }
        saving = true
        let id = submission.flatMap { $0.move == move ? $0.id : nil } ?? UUID()
        submission = Submission(move: move, id: id)
        do {
            try practice.store.movePackageCredit(from: .personal(client.id), to: move.recipient, package: move.package,
                                                 sessions: move.quantity, expectedBalance: available, id: id)
            didSave()
            dismiss()
        } catch {
            saving = false
            if (error as? AttendanceError) == .outcomeChanged || (error as? AttendanceError) == .invalidEntry {
                status = "The clients or available sessions changed. Review the latest details."
                queueRefresh()
            } else {
                status = "Couldn’t transfer those sessions. Try again."
            }
        }
    }
}
