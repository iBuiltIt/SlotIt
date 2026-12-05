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
    @State private var selected: UUID?
    @State private var loadID = UUID()
    @State private var choiceID = UUID()
    @State private var loading = true
    @State private var error: String?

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
                        Text("Choose who should receive these sessions.")
                    }
                    Section("Assignments") {
                        ForEach(conflict.options) { option in
                            Button {
                                selected = option.id
                            } label: {
                                Label {
                                    VStack(alignment: .leading) {
                                        Text(option.recipientName)
                                        Text(option.sessions == 1 ? "1 session" : "\(option.sessions) sessions")
                                            .foregroundStyle(.secondary)
                                        if !option.canKeep {
                                            Text("Unavailable because these sessions affect a saved payment.")
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                } icon: {
                                    Image(systemName: selected == option.id ? "largecircle.fill.circle" : "circle")
                                }
                            }
                            .buttonStyle(.plain)
                            .disabled(!option.canKeep)
                            .accessibilityAddTraits(selected == option.id ? .isSelected : [])
                        }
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
                        .disabled(loading || selected == nil || !isAvailable())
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
            let current = try await reader.read { store in
                try store.groupCreditAssignmentConflicts().first { $0.id == id }
            }
            guard !Task.isCancelled else { return }
            conflict = current
            loading = false
        } catch {
            guard !Task.isCancelled else { return }
            self.error = "Couldn’t check the saved assignments."
            loading = false
        }
    }

    private func save() {
        guard isAvailable(), let conflict, let selected else { return }
        do {
            try verify()
            try store.resolveGroupCreditAssignment(conflict, keeping: selected, id: choiceID)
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
        loading = true
        loadID = UUID()
        choiceID = UUID()
    }
}

private func dayLabel(_ date: String, in zone: TimeZone) -> String {
    (try? AppointmentTime(civilDate: date, minuteOfDay: 720, zone: zone, duration: 1))?.start
        .formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: zone)) ?? date
}

private func packageLabel(_ package: GroupPackage) -> String {
    let people = package.people == 1 ? "1 person" : "\(package.people) people"
    return "\(package.duration) min · \(people)"
}
