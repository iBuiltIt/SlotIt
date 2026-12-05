import SlotItDomain
import SlotItStore
import SwiftUI

struct GroupMetadataConflictReview<Assignment: View>: View {
    let store: PracticeStore
    let revision: UUID
    let balanceRevision: Int
    let assignment: ([GroupPackage: Int]) -> Assignment
    let didSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var review: GroupMetadataReview
    @State private var selected: UUID?
    @State private var resolutionID = UUID()
    @State private var error: String?
    @State private var unassigned: [GroupPackage: Int]?
    @State private var hasDisputedAssignments = false
    @State private var assigning = false

    init(store: PracticeStore, review: GroupMetadataReview, revision: UUID, balanceRevision: Int,
         @ViewBuilder assignment: @escaping ([GroupPackage: Int]) -> Assignment, didSave: @escaping () -> Void) {
        self.store = store
        self.revision = revision
        self.balanceRevision = balanceRevision
        self.assignment = assignment
        self.didSave = didSave
        _review = State(initialValue: review)
    }

    private var pendingDisband: Bool {
        review.fields.first?.options.contains { isDisband($0.value) } == true
    }

    private var canSave: Bool {
        guard let selected, let option = review.fields.first?.options.first(where: { $0.id == selected }) else { return false }
        return option.disbandDetails?.hasStartedVisit != true &&
            (!isDisband(option.value) || (unassigned?.isEmpty == true && !hasDisputedAssignments))
    }

    var body: some View {
        NavigationStack {
            Form {
                if let field = review.fields.first {
                    Section {
                        Text(prompt(field))
                            .font(.headline)
                            .fixedSize(horizontal: false, vertical: true)
                        ForEach(field.options) { option in
                            Button {
                                if selected != option.id { resolutionID = UUID() }
                                selected = option.id
                            } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Label(label(option.value), systemImage: selected == option.id ? "checkmark.circle.fill" : "circle")
                                    if let details = option.disbandDetails,
                                       field.options.filter({ isDisband($0.value) }).count > 1 || details.hasStartedVisit {
                                        disbandSummary(details)
                                    }
                                }
                                .fixedSize(horizontal: false, vertical: true)
                            }
                            .disabled(option.disbandDetails?.hasStartedVisit == true)
                            .accessibilityAddTraits(selected == option.id ? .isSelected : [])
                            if option.disbandDetails?.hasStartedVisit == true {
                                Text("This choice includes a visit that has already started.")
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    if pendingDisband && hasDisputedAssignments {
                        Text("Open Review Session Assignments in the sync controls before choosing Keep Disband.")
                            .foregroundStyle(.secondary)
                    }
                    if pendingDisband, let unassigned, !unassigned.isEmpty {
                        Section {
                            ForEach(unassigned.keys.sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }, id: \.self) { package in
                                LabeledContent(packageLabel(package), value: unassigned[package, default: 0].formatted())
                            }
                            Button("Assign Existing Group Sessions…") { assigning = true }
                        } header: {
                            Text("Unassigned Sessions")
                        } footer: {
                            Text("Assign all remaining sessions before choosing Keep Disband. Assignments save as you make them.")
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Review Group Conflict")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Skip for Now") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Choice", action: save).disabled(!canSave)
                }
            }
        }
        .conflictSheetSize()
        .task { reload() }
        .onChange(of: revision) { reload() }
        .onChange(of: balanceRevision) { reload() }
        .onChange(of: scenePhase) { _, phase in if phase == .active { reload() } }
        .sheet(isPresented: $assigning, onDismiss: reload) {
            if let unassigned, !unassigned.isEmpty { assignment(unassigned) }
        }
        .alert("Couldn’t settle the group conflict", isPresented: Binding(
            get: { error != nil }, set: { if !$0 { error = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private func isDisband(_ value: GroupMetadataReview.FieldReview.Option.Value) -> Bool {
        if case .groupDisposition(let members, _, _, _) = value { return members.isEmpty }
        return false
    }

    private func packageLabel(_ package: GroupPackage) -> String {
        package.people == 1 ? "\(package.duration) min · 1 person" : "\(package.duration) min · \(package.people) people"
    }

    private func dayLabel(_ date: String) -> String {
        let zone = store.timeZone
        return (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1))?.start
            .formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: zone)) ?? date
    }

    @ViewBuilder
    private func disbandSummary(_ details: GroupMetadataReview.FieldReview.Option.DisbandDetails) -> some View {
        if !details.cutoffs.isEmpty {
            let days = details.cutoffs.map { dayLabel($0.effectiveDate) }.formatted(.list(type: .and))
            Text("End repeats from \(days)").font(.subheadline)
        }
        if !details.cancellations.isEmpty {
            let times = details.cancellations.map { cancellation in
                cancellation.time.start.formatted(Date.FormatStyle(date: .abbreviated, time: .shortened,
                    timeZone: cancellation.time.zone))
            }.formatted(.list(type: .and))
            Text("Cancel \(times)").font(.subheadline)
        }
    }

    private func label(_ value: GroupMetadataReview.FieldReview.Option.Value) -> String {
        switch value {
        case .name(let name): return name ?? "Use the members’ names"
        case .duration(let minutes): return "\(minutes) minutes"
        case .members(let members):
            return clientNames(members).formatted(.list(type: .and))
        case .groupDisposition(let members, let ownerID, let cutoffs, let cancellations):
            if members.isEmpty {
                var effects: [String] = []
                if cutoffs > 0 { effects.append(cutoffs == 1 ? "end one repeat" : "end \(cutoffs) repeats") }
                if cancellations > 0 {
                    effects.append(cancellations == 1 ? "cancel one visit" : "cancel \(cancellations) visits")
                }
                return effects.isEmpty ? "Keep Disband" : "Keep Disband and \(effects.formatted(.list(type: .and)))"
            }
            let names = clientNames(members).formatted(.list(type: .and))
            guard let ownerID, let owner = clientNames([ownerID]).first else { return "Keep the group with \(names)" }
            return "Keep the group with \(names) and \(owner) as owner"
        }
    }

    private func clientNames(_ ids: [UUID]) -> [String] {
        let clients = (try? store.clientProfiles()) ?? []
        let names = Dictionary(uniqueKeysWithValues: clients.map { ($0.client.id, $0.client.name) })
        return ids.map { names[$0, default: "Unnamed client"] }
    }

    private func prompt(_ review: GroupMetadataReview.FieldReview) -> String {
        if review.options.contains(where: { isDisband($0.value) }) { return "Should SlotIt keep the group or disband it?" }
        let comparesOwnerAndMembers = review.options.contains { option in
            if case .groupDisposition = option.value { return true }
            return false
        }
        if comparesOwnerAndMembers { return "Which members and owner should SlotIt keep?" }
        return switch review.field {
        case .name: "Which group name should SlotIt keep?"
        case .duration: "Which default session length should SlotIt keep?"
        case .members: "Which members should SlotIt keep? The saved rosters together exceed the group’s capacity."
        }
    }

    private func save() {
        guard canSave, let selected, let field = review.fields.first else { return }
        do {
            try store.resolveGroupMetadata(review.groupID, choosing: selected, in: field, id: resolutionID)
            didSave()
            reload()
        } catch {
            if conflictReviewIsStale(error) || (error as? ClientGroupError) == .groupChanged {
                self.error = "The group changed again. Review the latest choices."
                reload()
            } else if (error as? ClientGroupError) == .groupDisbandNeedsReview {
                reload()
                self.error = "Review the group’s upcoming visits and unassigned sessions before disbanding."
            } else {
                self.error = conflictReviewError(error)
            }
        }
    }

    private func reload() {
        do {
            if let current = try store.reviewGroupMetadata(for: review.groupID) {
                if current != review {
                    selected = nil
                    resolutionID = UUID()
                    review = current
                }
                unassigned = pendingDisband ? try store.groupPackages(groupID: review.groupID).balances.filter { $0.value > 0 } : nil
                hasDisputedAssignments = pendingDisband ? try store.groupCreditAssignmentConflicts().contains {
                    $0.groupID == review.groupID
                } : false
            } else {
                dismiss()
            }
        } catch {
            unassigned = nil
            hasDisputedAssignments = false
            self.error = "Close this review and open it again to see the latest group changes."
        }
    }
}

struct GroupOwnerEligibilityReviewButton: View {
    let store: PracticeStore
    let reader: PracticeReader
    let revision: Int
    let isAvailable: () -> Bool
    let verify: () throws -> Void
    let didSave: () -> Void

    @State private var reviews: [GroupOwnerEligibilityConflict] = []
    @State private var selected: UUID?
    @State private var keepingTransfer: Bool?
    @State private var owners: [UUID: UUID] = [:]
    @State private var showingReview = false
    @State private var error: String?

    private var current: GroupOwnerEligibilityConflict? { reviews.first { $0.id == selected } }

    var body: some View {
        Group {
            if !reviews.isEmpty {
                Button("Review Group Ownership…") { showingReview = true }.disabled(!isAvailable())
            }
        }
        .task(id: revision) { await reload() }
        .sheet(isPresented: $showingReview, onDismiss: reset) {
            NavigationStack {
                Form {
                    if let current {
                        choices(current)
                    } else {
                        ForEach(reviews) { conflict in
                            Button(conflict.clientName) { selected = conflict.id }
                        }
                    }
                    if let error { Text(error).foregroundStyle(.secondary) }
                }
                .formStyle(.grouped)
                .navigationTitle("Review Group Ownership")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(current == nil ? "Done" : "Skip for Now") {
                            if current == nil { showingReview = false } else { reset() }
                        }.keyboardShortcut(.cancelAction)
                    }
                    if let current {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save Choice") { save(current) }.disabled(!canSave(current))
                        }
                    }
                }
            }
            .conflictSheetSize()
        }
    }

    @ViewBuilder
    private func choices(_ conflict: GroupOwnerEligibilityConflict) -> some View {
        let foundingOwner = conflict.affectedGroups.contains(where: \.isFoundingOwner)
        let keepLabel = foundingOwner ? "Keep as Owner" : "Keep Ownership Transfer"
        Section {
            let day = (try? AppointmentTime(civilDate: conflict.archiveDate, minuteOfDay: 720, zone: store.timeZone, duration: 1))?
                .start.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: store.timeZone)) ?? conflict.archiveDate
            if foundingOwner {
                Text("\(conflict.clientName) was archived from \(day). They are also the saved owner of the groups in this review.")
            } else {
                Text("\(conflict.clientName) was archived from \(day) while a device transferred group ownership to them.")
            }
            Button {
                keepingTransfer = true
            } label: {
                Label(keepLabel, systemImage: keepingTransfer == true ? "checkmark.circle.fill" : "circle")
            }
            .accessibilityAddTraits(keepingTransfer == true ? .isSelected : [])
            if keepingTransfer == true {
                Text("Reverse this archive from \(day).").foregroundStyle(.secondary)
            }
            Button {
                keepingTransfer = false
            } label: {
                Label("Keep Client Archived", systemImage: keepingTransfer == false ? "checkmark.circle.fill" : "circle")
            }
            .accessibilityAddTraits(keepingTransfer == false ? .isSelected : [])
        }
        if keepingTransfer == false {
            ForEach(conflict.affectedGroups) { group in
                Section(group.name) {
                    if group.eligibleOwners.isEmpty {
                        Text("Choose \(keepLabel) to make an owner eligible for this group.")
                    } else {
                        ForEach(group.eligibleOwners) { owner in
                            Button {
                                owners[group.id] = owner.id
                            } label: {
                                Label(owner.name, systemImage: owners[group.id] == owner.id ? "checkmark.circle.fill" : "circle")
                            }
                            .accessibilityAddTraits(owners[group.id] == owner.id ? .isSelected : [])
                        }
                    }
                }
            }
        }
    }

    private func canSave(_ conflict: GroupOwnerEligibilityConflict) -> Bool {
        guard isAvailable(), let keepingTransfer else { return false }
        return keepingTransfer || conflict.affectedGroups.allSatisfy { group in
            group.eligibleOwners.contains { $0.id == owners[group.id] }
        }
    }

    private func save(_ conflict: GroupOwnerEligibilityConflict) {
        guard canSave(conflict), let keepingTransfer else { return }
        do {
            try verify()
            try store.resolveGroupOwnerEligibilityConflict(conflict, choice: keepingTransfer ? .keepTransfer : .keepArchive(owners: owners))
            reset()
            didSave()
            Task { await reload() }
        } catch {
            self.error = "Couldn’t save this choice. Review the current ownership changes and try again."
            Task { await reload() }
        }
    }

    private func reload() async {
        do {
            let latest = try await reader.read { try $0.groupOwnerEligibilityConflicts() }
            guard !Task.isCancelled else { return }
            let previous = current
            reviews = latest
            if let previous, previous != current { reset() }
            if latest.isEmpty { showingReview = false }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = "Couldn’t load the ownership choices."
        }
    }

    private func reset() {
        selected = nil
        keepingTransfer = nil
        owners = [:]
        error = nil
    }
}
