import SlotItDomain
import SlotItStore
import SwiftUI

struct ClientProfileConflictReview: View {
    let store: PracticeStore
    let reader: PracticeReader
    let clientID: UUID
    let didSaveChoice: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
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
        let review: ClientProfileConflictReviewSnapshot
        let planLabels: [UUID: String]

        var fieldReview: ClientProfileFieldReview? { review.fieldReviews.first }
        var alternatives: [ClientProfile] { review.wholeProfileAlternatives }
        var hasConflict: Bool { fieldReview != nil || alternatives.count > 1 }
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
        #if (DEBUG && SLOTIT_DEVELOPMENT_SYNC) || SLOTIT_CUSTOMER_SYNC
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
                        ToolbarItem(placement: .cancellationAction) { closeButton }
                        ToolbarItem(placement: .confirmationAction) { saveButton }
                    }
                }
        }
        .conflictSheetSize()
        .task(id: request) { await load() }
        .onChange(of: acceptedSyncRevision) { reload() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { reload() }
        }
        .interactiveDismissDisabled(saving)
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
            if loadFailed {
                Text("Couldn’t check the latest profile changes.").foregroundStyle(.secondary)
                Button("Try Again", action: reload)
            }
            if let snapshot {
                if let review = snapshot.fieldReview {
                    fieldOptions(review, snapshot: snapshot)
                } else {
                    profileOptions(snapshot)
                }
            } else if !loadFailed {
                ProgressView("Checking profile changes")
            }
        }
        .id(snapshot?.fieldReview?.field)
    }

    private var closeButton: some View {
        Button(snapshot?.hasConflict == false ? "Done" : "Skip for Now") { dismiss() }
            .keyboardShortcut(.cancelAction)
            .disabled(saving)
            .accessibilityIdentifier("close-profile-conflict")
    }

    @ViewBuilder
    private var saveButton: some View {
        if let snapshot, snapshot.hasConflict {
            Button(snapshot.fieldReview != nil ? "Save Choice" : "Use Selected Version") {
                if snapshot.fieldReview != nil { save() }
                else { confirming = true }
            }
            .disabled(selection == nil || !canAct)
            .accessibilityIdentifier("save-profile-resolution")
        }
    }

    #if os(iOS)
    private var pinnedActions: some View {
        ViewThatFits(in: .horizontal) {
            HStack {
                closeButton.buttonStyle(.bordered).fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                saveButton.buttonStyle(.borderedProminent).fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .trailing, spacing: 8) {
                closeButton.buttonStyle(.bordered)
                saveButton.buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
        .background(.bar)
    }
    #endif

    private func fieldOptions(_ review: ClientProfileFieldReview, snapshot: Snapshot) -> some View {
        let repeatedValues = Set(Dictionary(grouping: review.options, by: \.value).filter { $0.value.count > 1 }.keys)
        return Section {
            Text(fieldQuestion(review.field))
                .font(.headline)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
            if let reference = reviewedReference(review, profile: snapshot.review.profile) {
                Text(reference).foregroundStyle(.secondary)
            }
            ForEach(review.options, id: \.revisionID) { option in
                let selected = selection == option.revisionID
                Button {
                    select(option.revisionID)
                } label: {
                    Label {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(optionText(option, field: review.field, plans: snapshot.planLabels))
                            if review.field == .name && repeatedValues.contains(option.value) {
                                LabeledContent("First name", value: displayedNamePart(option.firstName))
                                LabeledContent("Last name", value: displayedNamePart(option.lastName))
                            }
                        }
                        .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                    }
                }
                .accessibilityAddTraits(selected ? .isSelected : [])
                .disabled(!canAct)
            }
        } header: {
            Text(snapshot.review.profile.client.name)
        }
    }

    private func fieldQuestion(_ field: ClientProfileConflictField) -> String {
        switch field {
        case .name: "Which name should SlotIt keep?"
        case .firstName: "Which first name should SlotIt keep?"
        case .lastName: "Which last name should SlotIt keep?"
        case .phone: "Which phone number should SlotIt keep?"
        case .email: "Which email address should SlotIt keep?"
        case .nickname: "Which nickname should SlotIt keep?"
        case .birthday: "Which birthday should SlotIt keep?"
        case .notes: "Which notes should SlotIt keep?"
        case .pricePlan: "Which price plan should SlotIt keep?"
        case .sessionLength: "Which default session length should SlotIt keep?"
        case .noCharge: "Which billing setting should SlotIt keep?"
        case .addressLine1: "Which first address line should SlotIt keep?"
        case .addressLine2: "Which second address line should SlotIt keep?"
        case .city: "Which city should SlotIt keep?"
        case .postalCode: "Which postal code should SlotIt keep?"
        case .activeFrom: "Which start date should SlotIt keep?"
        case .inactiveFrom: "Which inactive date should SlotIt keep?"
        case .archivePeriods: "Which archive history should SlotIt keep?"
        case .eligibility: "Which active dates should SlotIt keep?"
        case .reference: "Should SlotIt keep this reference?"
        case .referenceLabel: "Which reference label should SlotIt keep?"
        case .referenceTarget: "Which reference address should SlotIt keep?"
        case .unknownDetails: "Which details should SlotIt keep?"
        }
    }

    private func reviewedReference(_ review: ClientProfileFieldReview, profile: ClientProfile) -> String? {
        let id: UUID
        switch review.field {
        case .reference(let reference), .referenceLabel(let reference), .referenceTarget(let reference): id = reference
        default: return nil
        }
        return profile.details.references.first { $0.id == id }?.label ?? review.options.compactMap(\.referenceLabel).first
    }

    private func optionText(_ option: ClientProfileFieldReview.Option, field: ClientProfileConflictField,
                            plans: [UUID: String]) -> String {
        let value = option.value.flatMap { $0.isEmpty ? nil : $0 }
        switch field {
        case .phone: return value ?? "No phone number"
        case .birthday: return value.map { civilDate($0, zone: .gmt) } ?? "No birthday"
        case .activeFrom: return value.map { civilDate($0, zone: store.timeZone) } ?? "No start date"
        case .inactiveFrom: return value.map { civilDate($0, zone: store.timeZone) } ?? "No inactive date"
        case .eligibility:
            let start = option.activeFrom.map { "Starts \(civilDate($0, zone: store.timeZone))" } ?? "No start date"
            let end = option.inactiveFrom.map { "Inactive from \(civilDate($0, zone: store.timeZone))" } ?? "No inactive date"
            return "\(start)\n\(end)"
        case .archivePeriods:
            guard let periods = option.archivePeriods, !periods.isEmpty else { return "No archive history" }
            return archiveText(periods)
        case .pricePlan:
            guard let value, let id = UUID(uuidString: value) else { return "Use the practice’s default plan" }
            return plans[id] ?? "Unavailable price plan (\(value.prefix(8)))"
        case .reference: return value ?? "Remove this reference"
        case .sessionLength: return value ?? "No default session length"
        default: return value ?? "None"
        }
    }

    private func displayedNamePart(_ value: String?) -> String {
        value.flatMap { $0.isEmpty ? nil : $0 } ?? "—"
    }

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
                            select(profile.revisionID)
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
        let archive = details.archivePeriods.map(archiveText)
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

    private func archiveText(_ periods: [ClientArchivePeriod]) -> String {
        periods.map { period in
            let start = civilDate(period.archivedFrom, zone: store.timeZone)
            return period.restoredFrom.map { "\(start) to \(civilDate($0, zone: store.timeZone))" } ?? "From \(start)"
        }.joined(separator: "\n")
    }

    private func select(_ revisionID: UUID) {
        if selection != revisionID { resolutionID = UUID() }
        selection = revisionID
    }

    private func reload() {
        refreshing = true
        request += 1
    }

    private func load() async {
        let id = clientID
        let attempt = request
        do {
            let result = try await reader.read { store in
                let review = try store.clientProfileReview(for: id)
                let shouldReadPlans = !review.wholeProfileAlternatives.isEmpty || review.fieldReviews.contains { $0.field == .pricePlan }
                let plans = shouldReadPlans ? (try? store.sessionPricing().settings.plans) ?? [] : []
                return Snapshot(review: review, planLabels: Dictionary(uniqueKeysWithValues: plans.map { ($0.id, $0.name) }))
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
            loadFailed = true
            refreshing = false
        }
    }

    private func save() {
        guard canAct, let snapshot, let selection else { return }
        saving = true
        defer { saving = false }
        do {
            if let review = snapshot.fieldReview {
                try store.resolveClientProfileField(clientID, choosing: selection, in: review, id: resolutionID)
                message = "Choice saved on this device."
            } else {
                guard snapshot.alternatives.count > 1,
                      !indistinguishable(snapshot.alternatives.map { fields($0, plans: snapshot.planLabels) })
                else { return }
                try store.resolveClientProfile(clientID, choosing: selection,
                                              observedHeads: snapshot.review.observedHeads, id: resolutionID)
                message = "Profile saved on this device."
            }
            self.selection = nil
            didSaveChoice()
            reload()
        } catch {
            if conflictReviewIsStale(error) {
                self.selection = nil
                message = "The profile changed. Review the latest choices before saving."
                reload()
            } else if (error as? ClientGroupError) == .transferGroupOwnershipFirst {
                errorMessage = "Transfer this client’s groups before keeping an inactive profile."
            } else {
                errorMessage = conflictReviewError(error)
            }
        }
    }
}
