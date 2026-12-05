import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneGroupDisbandReview: View {
    let practice: PhonePractice
    let groupID: UUID
    let profiles: [ClientProfile]
    let onOpenVisit: (UUID, Date) -> Void
    let onAssign: () -> Void
    let didDisband: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var preview: GroupDisbandPreview?
    @State private var assigning = false
    @State private var saving = false
    @State private var error: String?
    @State private var previewChanged = false
    @State private var requestID = UUID()
    @State private var refresh = 0

    var body: some View {
        NavigationStack {
            List {
                if let preview {
                    if previewChanged {
                        Text("The group schedule or balance changed. Review the updated list.").foregroundStyle(.secondary)
                    }
                    Section {
                        Text(preview.group.roster.name).font(.headline)
                        Text("Future group bookings will be cancelled and repeats will end. Earlier visits and personal balances stay with each person.")
                    }
                    if preview.hasDisputedAssignments {
                        Text("Open Review Session Assignments in the sync controls before disbanding.")
                            .foregroundStyle(.secondary)
                    }
                    if !preview.unassigned.isEmpty {
                        remainingCredit(preview.unassigned)
                    }
                    if !preview.visits.isEmpty {
                        Section("Booked Visits") {
                            ForEach(preview.visits) { visit in visitRow(visit) }
                        }
                    }
                    if !preview.repeats.isEmpty {
                        Section("Repeating Schedules") {
                            ForEach(preview.repeats) { repeatToEnd in
                                VStack(alignment: .leading, spacing: 4) {
                                    let slot = repeatToEnd.slot
                                    Text(slot.recurrence.label(for: slot.firstTime.start, calendar: practice.calendar))
                                    Text("End from \(repeatDate(repeatToEnd))").foregroundStyle(.secondary)
                                }
                                .accessibilityElement(children: .combine)
                            }
                        }
                    }
                    if preview.visits.isEmpty && preview.repeats.isEmpty {
                        Text("No future group appointments.").foregroundStyle(.secondary)
                    }
                } else if error == nil {
                    ProgressView("Reviewing group appointments")
                }
                if let error {
                    Section {
                        Text(error).foregroundStyle(.red)
                        if preview == nil {
                            Button("Try Again") { refresh += 1 }
                        }
                    }
                }
            }
            .navigationTitle("Disband Group")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Disband", role: .destructive, action: save)
                        .disabled(preview?.canDisband != true || saving)
                        .accessibilityIdentifier("confirm-disband-group")
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .task(id: refresh) { await load() }
        .sheet(isPresented: $assigning, onDismiss: { refresh += 1 }) {
            if let preview {
                PhoneGroupCreditAssignment(practice: practice, groupID: groupID, balances: preview.unassigned,
                                           profiles: profiles, didSave: onAssign)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { refresh += 1 }
        }
    }

    private func remainingCredit(_ balances: [GroupPackage: Int]) -> some View {
        Section {
            ForEach(sortedPhoneGroupPackages(balances), id: \.self) { package in
                LabeledContent(phoneGroupPackageLabel(package), value: balances[package, default: 0].formatted())
            }
            Button("Assign Existing Group Sessions…") { assigning = true }
        } header: {
            Text("Unassigned Sessions")
        } footer: {
            Text("Assign these sessions before disbanding. Each assignment saves when you confirm it.")
        }
    }

    private func visitRow(_ visit: GroupDisbandPreview.Visit) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(visit.times.map { formatted($0.start) }.joined(separator: " or "))
            if visit.needsReview {
                if let first = visit.times.first {
                    Button("Review in Calendar") { onOpenVisit(visit.id, first.start) }
                        .buttonStyle(.borderless)
                        .accessibilityHint("Review before disbanding")
                }
            } else {
                Text(visit.isLocked ? "Cancel locked visit" : "Cancel visit").foregroundStyle(.secondary)
            }
        }
    }

    private func formatted(_ date: Date) -> String {
        date.formatted(phoneGroupDateFormat(practice.calendar)
            .weekday(.abbreviated).month(.abbreviated).day().year().hour().minute())
    }

    private func repeatDate(_ item: GroupDisbandPreview.Repeat) -> String {
        let first = item.slot.firstTime
        guard let time = try? AppointmentTime(civilDate: item.firstRemovedDate, minuteOfDay: first.minuteOfDay,
                                             zone: first.zone, duration: first.duration)
        else { return item.firstRemovedDate }
        return formatted(time.start)
    }

    private func load() async {
        let groupID = groupID
        let operation = refresh
        do {
            let latest = try await practice.reader.read { try $0.previewGroupDisband(groupID: groupID) }
            guard !Task.isCancelled, operation == refresh else { return }
            preview = latest
            error = nil
        } catch {
            guard !Task.isCancelled, operation == refresh else { return }
            preview = nil
            self.error = phoneGroupError(error)
        }
    }

    private func save() {
        guard let preview, preview.canDisband, !saving else { return }
        saving = true
        do {
            try practice.store.disbandGroup(preview, id: requestID)
            didDisband()
            dismiss()
        } catch BookingError.appointmentChanged {
            saving = false
            self.preview = nil
            previewChanged = true
            refresh += 1
        } catch {
            saving = false
            self.error = phoneGroupError(error)
        }
    }
}

struct PhoneGroupCreditAssignment: View {
    let practice: PhonePractice
    let groupID: UUID
    let profiles: [ClientProfile]
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var balances: [GroupPackage: Int]
    @State private var package: GroupPackage?
    @State private var recipientID: UUID?
    @State private var quantityText: String
    @State private var requestID = UUID()
    @State private var saving = false
    @State private var error: String?

    init(practice: PhonePractice, groupID: UUID, balances: [GroupPackage: Int],
         profiles: [ClientProfile], didSave: @escaping () -> Void) {
        self.practice = practice
        self.groupID = groupID
        self.profiles = profiles
        self.didSave = didSave
        let first = sortedPhoneGroupPackages(balances).first
        _balances = State(initialValue: balances)
        _package = State(initialValue: first)
        let quantity = first.map { min(balances[$0, default: 0], GroupPackagePurchase.sessionCounts.upperBound) }
        _quantityText = State(initialValue: quantity.map(String.init) ?? "")
    }

    private var available: Int { package.map { balances[$0, default: 0] } ?? 0 }
    private var recipients: [Client] {
        let today = AppointmentTime.dayKey(practice.now, in: practice.calendar)
        return profiles.map(\.client).filter { $0.isActive(on: today) }
    }

    private var quantity: Int? {
        guard let count = Int(quantityText.trimmingCharacters(in: .whitespacesAndNewlines)),
              GroupPackagePurchase.sessionCounts.contains(count), count <= available else { return nil }
        return count
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Package", selection: $package) {
                        if package == nil { Text("Choose a package").tag(nil as GroupPackage?) }
                        ForEach(sortedPhoneGroupPackages(balances), id: \.self) { option in
                            Text(phoneGroupPackageLabel(option)).tag(Optional(option))
                        }
                    }
                    LabeledContent("Unused sessions", value: available.formatted())
                    let identities = phoneGroupIdentities(profiles)
                    Picker("Assign to", selection: $recipientID) {
                        Text("Choose a client").tag(nil as UUID?)
                        ForEach(recipients) { client in
                            let text = identities[client.id].map { "\(client.name) (\($0))" } ?? client.name
                            Text(text).tag(Optional(client.id))
                        }
                    }
                    TextField("Sessions", text: $quantityText).keyboardType(.numberPad)
                } footer: {
                    if let quantity, let recipient = recipients.first(where: { $0.id == recipientID }) {
                        let units = quantity == 1 ? "session" : "sessions"
                        Text("\(recipient.name) will receive \(quantity.formatted()) \(units).")
                    }
                }
                if let error { Text(error).foregroundStyle(.red) }
            }
            .navigationTitle("Assign Group Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Assign", action: save)
                        .disabled(recipientID == nil || quantity == nil || saving)
                        .accessibilityIdentifier("assign-legacy-group-sessions")
                }
            }
        }
        .interactiveDismissDisabled(saving)
        .onChange(of: package) { _, _ in
            quantityText = available > 0 ? String(min(available, GroupPackagePurchase.sessionCounts.upperBound)) : ""
            requestID = UUID()
        }
        .onChange(of: recipientID) { _, _ in requestID = UUID() }
        .onChange(of: quantityText) { _, _ in requestID = UUID() }
    }

    private func save() {
        guard let package, let recipientID, let quantity, !saving else { return }
        saving = true
        do {
            try practice.store.movePackageCredit(from: .group(groupID), to: recipientID, package: package,
                                                 sessions: quantity, expectedBalance: available, id: requestID)
            didSave()
            dismiss()
        } catch {
            saving = false
            do {
                balances = try practice.store.groupPackages(groupID: groupID).balances
                if available <= 0 { self.package = sortedPhoneGroupPackages(balances).first }
                self.error = "Couldn’t assign those sessions. Review the current balance and try again."
            } catch {
                self.error = "Couldn’t load the current balance. Try again."
            }
        }
    }
}

func sortedPhoneGroupPackages(_ balances: [GroupPackage: Int]) -> [GroupPackage] {
    balances.filter { $0.value > 0 }.keys.sorted { ($0.duration, $0.people) < ($1.duration, $1.people) }
}

func phoneGroupPackageLabel(_ package: GroupPackage) -> String {
    let people = package.people == 1 ? "1 person" : "\(package.people) people"
    return "\(package.duration) min · \(people)"
}
