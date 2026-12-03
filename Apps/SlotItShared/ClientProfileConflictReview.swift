import SlotItDomain
import SlotItStore
import SwiftUI

struct ClientProfileConflictReview: View {
    let store: PracticeStore
    let reader: PracticeReader
    let clientID: UUID
    let onResolved: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    #if DEBUG && SLOTIT_DEVELOPMENT_SYNC
    @Environment(DevelopmentSyncHost.self) private var developmentSync: DevelopmentSyncHost?
    #endif
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif
    @State private var snapshot: Snapshot?
    @State private var selection: UUID?
    @State private var resolutionID = UUID()
    @State private var request = 0
    @State private var saving = false
    @State private var refreshing = false
    @State private var loadFailed = false
    @State private var confirming = false
    @State private var message: String?
    @State private var errorMessage: String?

    private struct Snapshot: Equatable, Sendable {
        let alternatives: [ClientProfile]
        let planLabels: [UUID: String]
    }

    private struct Field: Identifiable {
        struct ID: Hashable {
            let revisionID: UUID
            let label: String
        }

        let id: ID
        let value: String
        var label: String { id.label }
    }

    private var canAct: Bool { !saving && !refreshing && !loadFailed }

    private var acceptedSyncRevision: Int? {
        #if DEBUG && SLOTIT_DEVELOPMENT_SYNC
        developmentSync?.revision
        #else
        nil
        #endif
    }

    private var pinsActions: Bool {
        #if os(iOS)
        dynamicTypeSize.isAccessibilitySize
        #else
        false
        #endif
    }

    var body: some View {
        NavigationStack {
            reviewLayout
                .toolbar {
                    if !pinsActions {
                        ToolbarItem(placement: .cancellationAction) { doneButton }
                        ToolbarItem(placement: .confirmationAction) { useVersionButton }
                    }
                }
        }
        .conflictSheetSize()
        .task(id: request) { await load() }
        .onChange(of: acceptedSyncRevision) { reload(clearMessage: false) }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload(clearMessage: false) }
        }
        .alert("Use the selected profile?", isPresented: $confirming) {
            Button("Cancel", role: .cancel) {}
            Button("Save Profile", action: save)
                .disabled(!canAct)
        } message: {
            Text("The selected version will be used for this client’s profile.")
        }
        .alert("Couldn’t resolve the profile", isPresented: Binding(
            get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private var reviewLayout: some View {
        #if os(iOS)
        VStack(spacing: 0) {
            if pinsActions { pinnedActions }
            profileList
        }
        .navigationTitle(pinsActions ? "" : "Review Profile Conflict")
        .toolbar(pinsActions ? .hidden : .automatic, for: .navigationBar)
        #else
        profileList.navigationTitle("Review Profile Conflict")
        #endif
    }

    private var profileList: some View {
        List {
            #if os(iOS)
            if pinsActions {
                Text("Review Profile Conflict")
                    .font(.title2.bold())
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                    .listRowBackground(Color.clear)
                    .listRowSeparator(.hidden)
            }
            #endif
            if let message { Text(message).foregroundStyle(.secondary) }
            if loadFailed { Button("Try Again") { reload(clearMessage: true) } }
            if let snapshot {
                profileOptions(snapshot)
            } else if !loadFailed {
                ProgressView("Checking profile versions")
            }
        }
    }

    private var doneButton: some View {
        Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
    }

    private var useVersionButton: some View {
        Button("Use Selected Version") { confirming = true }
            .disabled(selection == nil || !canAct)
            .accessibilityIdentifier("save-profile-resolution")
    }

    #if os(iOS)
    private var pinnedActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                doneButton.buttonStyle(.bordered).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                useVersionButton.buttonStyle(.borderedProminent).fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .trailing, spacing: 8) {
                doneButton.buttonStyle(.bordered)
                useVersionButton.buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
    #endif

    @ViewBuilder
    private func profileOptions(_ snapshot: Snapshot) -> some View {
        let alternatives = snapshot.alternatives
        if alternatives.count < 2 {
            ContentUnavailableView("No profile conflict to review", systemImage: "person.crop.circle.badge.checkmark")
        } else {
            let compare = alternatives.map { fields($0, plans: snapshot.planLabels) }
            let shared = compare.first.map { first in
                Set(first.filter { field in compare.allSatisfy { $0.first(where: { $0.label == field.label })?.value == field.value } }
                    .map(\.label))
            } ?? []
            let unreadable = indistinguishable(compare)
            if unreadable {
                Section {
                    Label("Update SlotIt to compare profile fields that differ between these versions.",
                          systemImage: "exclamationmark.circle")
                }
            }
            ForEach(Array(alternatives.enumerated()), id: \.element.revisionID) { index, profile in
                Section {
                    if !unreadable {
                        Button {
                            if selection != profile.revisionID { resolutionID = UUID() }
                            selection = profile.revisionID
                        } label: {
                            Label(selection == profile.revisionID ? "Selected" : "Choose This Version",
                                  systemImage: selection == profile.revisionID ? "checkmark.circle.fill" : "circle")
                        }
                        .accessibilityAddTraits(selection == profile.revisionID ? .isSelected : [])
                        .accessibilityHint("Selects version \(index + 1)")
                        .disabled(!canAct)
                    }
                    ForEach(compare[index].filter { !shared.contains($0.label) }) { field in
                        VStack(alignment: .leading, spacing: 3) {
                            Text(field.label).font(.caption).foregroundStyle(.secondary)
                            Text(field.value).textSelection(.enabled)
                        }
                    }
                } header: {
                    Text("Version \(index + 1) · \(profile.client.name)")
                }
            }
        }
    }

    private func indistinguishable(_ summaries: [[Field]]) -> Bool {
        let displayed = summaries.map { fields in Dictionary(uniqueKeysWithValues: fields.map { ($0.label, $0.value) }) }
        return displayed.indices.contains { index in displayed.dropFirst(index + 1).contains(displayed[index]) }
    }

    private func fields(_ profile: ClientProfile, plans: [UUID: String]) -> [Field] {
        let details = profile.details
        let address: String?
        if let postal = details.postalAddress {
            address = [postal.line1, postal.line2, postal.city, postal.postalCode].filter { !$0.isEmpty }.joined(separator: "\n")
        } else {
            address = details.address
        }
        let plansLabel = details.soloPricingPlanID.map {
            plans[$0] ?? "Unavailable price plan (\($0.uuidString.prefix(8)))"
        }
        let archive: String? = details.archivePeriods?.map { period -> String in
            let start = civilDate(period.archivedFrom, zone: store.timeZone)
            return period.restoredFrom.map { "\(start) to \(civilDate($0, zone: store.timeZone))" } ?? "From \(start)"
        }.joined(separator: "\n")
        let references: String = details.references.map { reference -> String in
            switch reference.target {
            case .desktopFile: "\(reference.label) · On the Mac where it was linked"
            case .web(let url): "\(reference.label) · \(url.absoluteString)"
            }
        }.joined(separator: "\n")
        let fields: [(String, String?)] = [
            ("Name", profile.client.name), ("First name", details.firstName), ("Last name", details.lastName),
            ("Nickname", details.nickname), ("Address", address), ("Phone", details.phone), ("Email", details.email),
            ("Birthday", details.birthday.map { civilDate($0, zone: .gmt) }),
            ("Start date", details.activeFrom.map { civilDate($0, zone: store.timeZone) }),
            ("Inactive from", details.inactiveFrom.map { civilDate($0, zone: store.timeZone) }),
            ("Archive history", archive), ("Price plan", plansLabel),
            ("Default session length", details.soloSessionLength.map { "\($0) minutes" }),
            ("Billing", details.noCharge == true ? "No Charge" : "Usual charges"),
            ("Notes", details.notes), ("File and web references", references)
        ]
        return fields.map { label, value in
            Field(id: .init(revisionID: profile.revisionID, label: label),
                  value: value.flatMap { $0.isEmpty ? nil : $0 } ?? "—")
        }
    }

    private func civilDate(_ key: String, zone: TimeZone) -> String {
        let format = Date.FormatStyle(locale: locale, timeZone: zone).year().month(.abbreviated).day()
        return (try? AppointmentTime(civilDate: key, minuteOfDay: 720, zone: zone, duration: 1).start.formatted(format)) ?? key
    }

    private func reload(clearMessage: Bool) {
        if clearMessage { message = nil }
        refreshing = true
        request += 1
    }

    private func load() async {
        let id = clientID
        let attempt = request
        do {
            let result = try await reader.read { store in
                let disputed = try store.clients().first(where: { $0.id == id })?.hasProfileConflict == true
                let alternatives = disputed ? try store.clientProfileHeads(for: id) : []
                let plans = (try? store.sessionPricing().settings.plans) ?? []
                return Snapshot(alternatives: alternatives, planLabels: Dictionary(uniqueKeysWithValues: plans.map { ($0.id, $0.name) }))
            }
            guard !Task.isCancelled, attempt == request else { return }
            if snapshot != result {
                selection = nil
                confirming = false
            }
            snapshot = result
            loadFailed = false
            refreshing = false
        } catch {
            guard !Task.isCancelled, attempt == request else { return }
            message = "Couldn’t check the latest profile versions."
            loadFailed = true
            refreshing = false
        }
    }

    private func save() {
        guard canAct, let snapshot, snapshot.alternatives.count > 1, let selection,
              !indistinguishable(snapshot.alternatives.map { fields($0, plans: snapshot.planLabels) })
        else { return }
        saving = true
        defer { saving = false }
        do {
            try store.resolveClientProfile(clientID, choosing: selection,
                                          observedHeads: Set(snapshot.alternatives.map(\.revisionID)), id: resolutionID)
            message = "Profile saved on this device."
            self.selection = nil
            onResolved()
            reload(clearMessage: false)
        } catch {
            if conflictReviewIsStale(error) {
                message = "The profile changed. Review the latest versions before saving."
                reload(clearMessage: false)
            } else if (error as? ClientGroupError) == .transferGroupOwnershipFirst {
                errorMessage = "Transfer this client’s groups before keeping an inactive profile."
            } else {
                errorMessage = conflictReviewError(error)
            }
        }
    }
}
