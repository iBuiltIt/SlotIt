import SlotItDomain
import SlotItStore
import SwiftUI

struct AttendanceRosterEditor: View {
    let store: PracticeStore
    let appointment: Appointment
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var recording = true
    @State private var hadAttendance = false
    @State private var scheduled: [Client] = []
    @State private var added: [Client] = []
    @State private var present: Set<UUID> = []
    @State private var guests = 0
    @State private var candidates: [Client] = []
    @State private var search = ""
    @State private var error: String?
    @State private var saving = false
    @State private var loaded = false

    var body: some View {
        #if os(macOS)
        macBody
        #else
        phoneBody
        #endif
    }

    #if os(macOS)
    private var macBody: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Attendees").font(.headline).accessibilityAddTraits(.isHeader)
                Text(appointment.displayName).font(.title3.weight(.semibold)).lineLimit(1)
                Text(visitWhen).foregroundStyle(.secondary)
            }
            if hadAttendance {
                Toggle("Attendance recorded", isOn: $recording)
                    .toggleStyle(.checkbox)
            }
            scheduledBox
            otherBox
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save", action: save)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(saving || !loaded || (!recording && !hadAttendance))
            }
        }
        .padding(22)
        .frame(width: 460)
        .task { load() }
        .alert("Couldn’t save attendance", isPresented: showingError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(error ?? "")
        }
    }

    private var scheduledBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 0) {
                HStack {
                    Text("Name")
                    Spacer()
                    Text("Attending").frame(width: 76)
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .padding(.bottom, 5)
                Divider()
                ForEach(scheduled) { person in
                    attendanceRow(person.name, id: person.id)
                }
            }
        } label: {
            Text("Scheduled Attendees").accessibilityAddTraits(.isHeader)
        }
    }

    private var otherBox: some View {
        GroupBox {
            VStack(alignment: .leading, spacing: 8) {
                if added.isEmpty && guests == 0 {
                    Text("No one else is marked present.").font(.callout).foregroundStyle(.secondary)
                }
                ForEach(added) { person in
                    attendanceRow(person.name, id: person.id)
                }
                if guests > 0 {
                    HStack {
                        Text(guests == 1 ? "Guest" : "\(guests) guests")
                        Spacer()
                        Stepper("Guests", value: $guests, in: 0...20)
                            .labelsHidden()
                    }
                    .frame(height: 28)
                }
                Divider()
                TextField("Find a client or guest", text: $search)
                Button {
                    guests += 1
                    search = ""
                } label: {
                    Label("Guest", systemImage: "person.badge.plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 4)
                        .frame(height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        if shownCandidates.isEmpty && !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text("No matching clients").font(.caption).foregroundStyle(.secondary).padding(4)
                        }
                        ForEach(shownCandidates) { person in
                            Button { add(person) } label: {
                                Text(person.name)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.horizontal, 4)
                                    .frame(height: 24)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
                .frame(height: 96)
            }
        } label: {
            Text("Other Attendees").accessibilityAddTraits(.isHeader)
        }
    }

    private func attendanceRow(_ name: String, id: UUID) -> some View {
        HStack {
            Text(name).lineLimit(1)
            Spacer()
            Toggle("Attending: \(name)", isOn: binding(id))
                .labelsHidden()
                .toggleStyle(.checkbox)
                .frame(width: 76)
        }
        .frame(height: 28)
    }

    #endif

    #if os(iOS)
    private var phoneBody: some View {
        NavigationStack {
            Form {
                Section {
                    Text(appointment.displayName).font(.headline)
                    Text(visitWhen).foregroundStyle(.secondary)
                }
                if hadAttendance {
                    Toggle("Attendance recorded", isOn: $recording)
                }
                Section("Scheduled Attendees") {
                    ForEach(scheduled) { person in
                        Toggle(person.name, isOn: binding(person.id))
                    }
                }
                Section("Other Attendees") {
                    ForEach(added) { person in
                        Toggle(person.name, isOn: binding(person.id))
                    }
                    if guests > 0 {
                        Stepper(guests == 1 ? "1 guest" : "\(guests) guests", value: $guests, in: 0...20)
                    }
                    TextField("Find a client or guest", text: $search)
                    Button("Guest", systemImage: "person.badge.plus") { guests += 1 }
                    ForEach(shownCandidates) { person in
                        Button(person.name) { add(person) }
                    }
                }
            }
            .navigationTitle("Attendees")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(saving || !loaded || (!recording && !hadAttendance))
                }
            }
            .task { load() }
            .alert("Couldn’t save attendance", isPresented: showingError) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
    }
    #endif

    private var visitWhen: String {
        appointment.time.start.formatted(date: .complete, time: .shortened)
    }

    private var showingError: Binding<Bool> {
        Binding(get: { error != nil }, set: { if !$0 { error = nil } })
    }

    private var shownCandidates: [Client] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return candidates.filter { person in
            added.contains { $0.id == person.id } == false &&
                (query.isEmpty || person.name.localizedStandardContains(query))
        }
    }

    private func binding(_ id: UUID) -> Binding<Bool> {
        Binding(get: { present.contains(id) }, set: { on in
            if on { present.insert(id) } else { present.remove(id) }
        })
    }

    private func add(_ person: Client) {
        present.insert(person.id)
        if added.contains(where: { $0.id == person.id }) == false { added.append(person) }
    }

    private func load() {
        do {
            let profiles = try store.clientProfiles()
            let names = Dictionary(uniqueKeysWithValues: profiles.map { ($0.client.id, $0.client) })
            let roster = appointment.group?.members.map(\.id) ?? [appointment.client.id]
            scheduled = roster.compactMap { names[$0] }
            candidates = profiles.map(\.client).filter { roster.contains($0.id) == false }.sorted { $0.name < $1.name }
            if let decision = try store.groupAttendanceReviews()[appointment.id]?.decision {
                recording = true
                hadAttendance = true
                present = decision.attendeeIDs
                guests = decision.guestCount ?? 0
                for id in decision.attendeeIDs where scheduled.contains(where: { $0.id == id }) == false {
                    if let person = names[id] { added.append(person) }
                }
            } else if appointment.group == nil,
                      let decision = try store.attendanceReview(appointmentID: appointment.id).decision {
                recording = true
                hadAttendance = true
                present = decision.kind == .attended ? [appointment.client.id] : []
            } else {
                recording = true
                present = Set(roster)
            }
            loaded = true
        } catch {
            self.error = "SlotIt couldn’t open this visit’s attendees."
        }
    }

    private func save() {
        saving = true
        do {
            try store.saveAttendanceRoster(for: appointment, present: recording ? present : [], guests: recording ? guests : 0,
                                           recording: recording)
            didSave()
            dismiss()
        } catch {
            saving = false
            self.error = "The visit changed. Check it and try again."
        }
    }
}
