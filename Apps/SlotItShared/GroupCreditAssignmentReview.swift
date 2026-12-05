import SlotItDomain
import SlotItStore
import SwiftUI

struct GroupCreditAssignmentReviewButton: View {
    let store: PracticeStore
    let reader: PracticeReader
    let revision: Int
    let isAvailable: () -> Bool
    let verify: () throws -> Void
    let didSave: () -> Void

    @State private var conflicts: [GroupCreditAssignmentConflict] = []
    @State private var selected: GroupCreditAssignmentConflict?
    @State private var refresh = 0

    var body: some View {
        Group {
            if conflicts.count > 1 {
                Menu("Review Session Assignments…") {
                    ForEach(conflicts) { conflict in
                        Button("\(conflict.groupName) · \(packageLabel(conflict.package)) · \(dayLabel(conflict.purchaseDate, in: store.timeZone))") {
                            selected = conflict
                        }
                    }
                }
                .disabled(!isAvailable())
            } else if let conflict = conflicts.first {
                Button("Review Session Assignments…") { selected = conflict }
                    .disabled(!isAvailable())
            }
        }
        .task(id: [revision, refresh]) {
            let current = try? await reader.read { try $0.groupCreditAssignmentConflicts() }
            guard !Task.isCancelled else { return }
            conflicts = current ?? []
        }
        .sheet(item: $selected) { conflict in
            GroupCreditAssignmentReview(store: store, reader: reader, initial: conflict, isAvailable: isAvailable,
                                        verify: verify, didSave: {
                refresh += 1
                didSave()
            })
        }
    }
}

private struct GroupCreditAssignmentReview: View {
    let store: PracticeStore
    let reader: PracticeReader
    let initial: GroupCreditAssignmentConflict
    let isAvailable: () -> Bool
    let verify: () throws -> Void
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var conflict: GroupCreditAssignmentConflict?
    @State private var clientNames: [UUID: String] = [:]
    @State private var selected: UUID?
    @State private var selectedAssignments: Set<UUID> = []
    @State private var selectedPaymentVisit: UUID?
    @State private var selectedAssignmentPaymentVisit: UUID?
    @State private var loadID = UUID()
    @State private var choiceID = UUID()
    @State private var loading = true
    @State private var error: String?

    private var selectedOption: GroupCreditAssignmentConflict.Option? {
        conflict?.options.first { $0.id == selected }
    }

    private var selectedSessionCount: Int {
        conflict?.options.filter { selectedAssignments.contains($0.id) }.reduce(0) { $0 + $1.sessions } ?? 0
    }

    private var canSave: Bool {
        guard !loading, isAvailable(), let conflict else { return false }
        if conflict.allowsMultipleAssignments {
            return !selectedAssignments.isEmpty && selectedSessionCount <= conflict.availableSessions
        }
        guard let choice = selectedOption, choice.canKeep else { return false }
        if choice.mixedPaymentVisits.isEmpty { return true }
        guard choice.mixedPaymentVisits.contains(where: { $0.id == selectedPaymentVisit }) else { return false }
        let assignmentVisits = assignmentPaymentChoices(for: choice)
        return assignmentVisits.isEmpty || assignmentVisits.contains { $0.id == selectedAssignmentPaymentVisit }
    }

    private func assignmentPaymentChoices(for choice: GroupCreditAssignmentConflict.Option)
        -> [GroupCreditAssignmentConflict.AffectedVisit] {
        guard let directVisit = choice.directPaymentVisitID, selectedPaymentVisit == directVisit else { return [] }
        return choice.assignmentPaymentVisits
    }

    private func visitsNeedingPayment(for choice: GroupCreditAssignmentConflict.Option)
        -> [GroupCreditAssignmentConflict.AffectedVisit] {
        let candidates = choice.mixedPaymentVisits
        guard let directVisit = choice.directPaymentVisitID else {
            let mixedDue = selectedPaymentVisit == nil ? [] : candidates.filter { $0.id != selectedPaymentVisit }
            return choice.visitsNeedingPayment + mixedDue
        }
        let candidateIDs = Set(candidates.map(\.id))
        let fixedDue = choice.visitsNeedingPayment.filter { !candidateIDs.contains($0.id) }
        guard let otherPayment = selectedPaymentVisit, candidateIDs.contains(otherPayment) else { return fixedDue }
        if choice.assignmentPaymentVisits.isEmpty {
            return fixedDue + candidates.filter { $0.id != otherPayment }
        }
        if otherPayment != directVisit {
            return fixedDue + candidates.filter { $0.id == directVisit }
        }
        guard let groupPayment = selectedAssignmentPaymentVisit,
              choice.assignmentPaymentVisits.contains(where: { $0.id == groupPayment }) else { return fixedDue }
        return fixedDue + candidates.filter { $0.id != otherPayment && $0.id != groupPayment }
    }

    var body: some View {
        NavigationStack {
            Form {
                if let error { Text(error).foregroundStyle(.secondary) }
                if loading {
                    ProgressView("Checking session assignments…")
                } else if let conflict {
                    Section(conflict.groupName) {
                        LabeledContent("Package", value: packageLabel(conflict.package))
                        LabeledContent("Purchase date", value: dayLabel(conflict.purchaseDate, in: store.timeZone))
                        if conflict.allowsMultipleAssignments {
                            Text("Choose which assignments to keep.")
                            LabeledContent("Sessions selected", value: "\(selectedSessionCount) of \(conflict.availableSessions)")
                        } else {
                            Text("Choose who should receive these sessions.")
                        }
                    }
                    Section("Assignments") {
                        ForEach(conflict.options) { option in
                            let multiple = conflict.allowsMultipleAssignments
                            let isSelected = multiple ? selectedAssignments.contains(option.id) : selected == option.id
                            Button {
                                if multiple {
                                    if isSelected { selectedAssignments.remove(option.id) }
                                    else { selectedAssignments.insert(option.id) }
                                } else {
                                    if selected != option.id {
                                        selectedPaymentVisit = nil
                                        selectedAssignmentPaymentVisit = nil
                                    }
                                    selected = option.id
                                }
                            } label: {
                                Label {
                                    VStack(alignment: .leading) {
                                        Text(option.recipientName)
                                        Text(option.sessions == 1 ? "1 session" : "\(option.sessions) sessions")
                                            .foregroundStyle(.secondary)
                                        if option.canKeep {
                                            let visits = option.visitsNeedingPayment.count
                                            let transfers = option.releasedTransferCount
                                            if visits > 0 {
                                                Text(paymentDueLabel(visits, whenSetAside: multiple))
                                                    .foregroundStyle(.secondary)
                                            }
                                            if transfers > 0 {
                                                Text(transferReleaseLabel(transfers, whenSetAside: multiple))
                                                    .foregroundStyle(.secondary)
                                            }
                                            if !option.mixedPaymentVisits.isEmpty {
                                                Text(option.directPaymentVisitID == nil ? "Choose which visit keeps the remaining session" :
                                                    "Choose which visit uses the session from the other purchase")
                                                    .foregroundStyle(.secondary)
                                            }
                                        } else {
                                            Text("Unavailable because these sessions affect a saved payment.")
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                } icon: {
                                    Image(systemName: multiple ? (isSelected ? "checkmark.square.fill" : "square") :
                                            (isSelected ? "largecircle.fill.circle" : "circle"))
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(!option.canKeep || (multiple && !isSelected &&
                                option.sessions > conflict.availableSessions - selectedSessionCount))
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    if conflict.allowsMultipleAssignments, !selectedAssignments.isEmpty {
                        let due = conflict.options.filter { !selectedAssignments.contains($0.id) }.flatMap(\.visitsNeedingPayment)
                        paymentDueSection(due)
                    } else if let choice = selectedOption {
                        if !choice.mixedPaymentVisits.isEmpty {
                            let hasSeparateVisit = choice.directPaymentVisitID != nil
                            Section(hasSeparateVisit ? "Use the Session from the Other Purchase" : "Keep Payment for This Visit") {
                                visitChoices(choice.mixedPaymentVisits, selected: selectedPaymentVisit) { id in
                                    if selectedPaymentVisit != id { selectedAssignmentPaymentVisit = nil }
                                    selectedPaymentVisit = id
                                }
                                if !hasSeparateVisit {
                                    Text("One session stays with the onward transfer. The other visit will need payment.")
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        let assignmentVisits = assignmentPaymentChoices(for: choice)
                        if !assignmentVisits.isEmpty {
                            Section("Use the Group Session") {
                                visitChoices(assignmentVisits, selected: selectedAssignmentPaymentVisit) {
                                    selectedAssignmentPaymentVisit = $0
                                }
                            }
                        }
                        paymentDueSection(visitsNeedingPayment(for: choice))
                    }
                } else if error == nil {
                    Text("These session assignments are up to date.")
                } else {
                    Button("Try Again") { reload() }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("Review Session Assignment")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(conflict == nil ? "Close" : "Skip for Now") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save Choice", action: save)
                        .disabled(!canSave)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 460, minHeight: 350)
        #endif
        .privacySensitive()
        .task(id: loadID) { await load() }
    }

    private func load() async {
        let id = initial.id
        do {
            let (current, names) = try await reader.read { store in
                let comparison = try store.groupCreditAssignmentConflicts().first { $0.id == id }
                let clientIDs = Set(comparison?.options.flatMap {
                    ($0.visitsNeedingPayment + $0.mixedPaymentVisits + $0.assignmentPaymentVisits).map(\.clientID)
                } ?? [])
                let names = clientIDs.reduce(into: [UUID: String]()) { names, clientID in
                    names[clientID] = try? store.clientProfileForDisplay(id: clientID).client.name
                }
                return (comparison, names)
            }
            guard !Task.isCancelled else { return }
            conflict = current
            clientNames = names
            loading = false
        } catch {
            guard !Task.isCancelled else { return }
            self.error = "Couldn’t check the saved assignments."
            loading = false
        }
    }

    private func save() {
        guard canSave, let conflict else { return }
        do {
            try verify()
            if conflict.allowsMultipleAssignments {
                try store.resolveGroupCreditAssignments(conflict, keeping: selectedAssignments, id: choiceID)
            } else if let selected {
                try store.resolveGroupCreditAssignment(conflict, keeping: selected, keepingPaymentFor: selectedPaymentVisit,
                                                       keepingAssignedPaymentFor: selectedAssignmentPaymentVisit, id: choiceID)
            }
            didSave()
            dismiss()
        } catch GroupPurchaseEditError.changed {
            reload("The assignments changed. Review the latest choices.")
        } catch GroupPurchaseEditError.sessionsInUse {
            reload("These sessions are in use. Review the latest assignments.")
        } catch {
            reload("Couldn’t save your choice. Try again.")
        }
    }

    private func reload(_ message: String? = nil) {
        error = message
        conflict = nil
        selected = nil
        selectedAssignments = []
        selectedPaymentVisit = nil
        selectedAssignmentPaymentVisit = nil
        loading = true
        loadID = UUID()
        choiceID = UUID()
    }

    private func visitChoices(_ visits: [GroupCreditAssignmentConflict.AffectedVisit], selected: UUID?,
                              choose: @escaping (UUID) -> Void) -> some View {
        ForEach(visits) { visit in
            let isSelected = selected == visit.id
            Button { choose(visit.id) } label: {
                Label {
                    visitDetails(visit)
                } icon: {
                    Image(systemName: isSelected ? "largecircle.fill.circle" : "circle")
                }
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    private func visitDetails(_ visit: GroupCreditAssignmentConflict.AffectedVisit) -> some View {
        LabeledContent(clientNames[visit.clientID] ?? "Visit", value: visitLabel(visit.actual ?? visit.scheduled))
    }

    private func paymentDueLabel(_ count: Int, whenSetAside: Bool) -> String {
        if whenSetAside {
            return count == 1 ? "1 visit will need payment if set aside" : "\(count) visits will need payment if set aside"
        }
        return count == 1 ? "1 visit will need payment" : "\(count) visits will need payment"
    }

    private func transferReleaseLabel(_ count: Int, whenSetAside: Bool) -> String {
        if whenSetAside {
            return count == 1 ? "1 onward transfer will lose its funding if set aside" :
                "\(count) onward transfers will lose their funding if set aside"
        }
        return count == 1 ? "1 onward transfer will lose its funding" : "\(count) onward transfers will lose their funding"
    }

    @ViewBuilder
    private func paymentDueSection(_ visits: [GroupCreditAssignmentConflict.AffectedVisit]) -> some View {
        if !visits.isEmpty {
            Section("Will Need Payment") {
                ForEach(visits) { visitDetails($0) }
                Text("Attendance stays in History. Original charges appear in Purchases.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}

private func visitLabel(_ time: AppointmentTime) -> String {
    time.start.formatted(Date.FormatStyle(timeZone: time.zone).month(.abbreviated).day().hour().minute())
}

private func dayLabel(_ date: String, in zone: TimeZone) -> String {
    (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1))?.start
        .formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: zone)) ?? date
}

private func packageLabel(_ package: GroupPackage) -> String {
    let people = package.people == 1 ? "1 person" : "\(package.people) people"
    return "\(package.duration) min · \(people)"
}
