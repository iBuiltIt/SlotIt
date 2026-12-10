import SlotItDomain
import SlotItStore
import SwiftUI

struct AttendanceRosterEditor: View {
    let store: PracticeStore
    let appointment: Appointment
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var recording = false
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
        NavigationStack {
            Form {
                Section {
                    Text(appointment.displayName).font(.headline)
                    Text(appointment.time.start.formatted(date: .complete, time: .shortened))
                        .foregroundStyle(.secondary)
                }
                Section {
                    Toggle("Attendance recorded", isOn: $recording)
                }
                if recording {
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
                            Stepper("Guests: \(guests)", value: $guests, in: 0...20)
                        }
                        TextField("Find a client or guest", text: $search)
                        Button("Guest") { guests += 1 }
                        ForEach(shownCandidates) { person in
                            Button(person.name) { add(person) }
                        }
                    }
                }
            }
            .navigationTitle("Attendees")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save", action: save)
                        .disabled(saving || !loaded || (!recording && !hadAttendance))
                }
            }
            .task { load() }
            .alert("Couldn’t save attendance", isPresented: Binding(
                get: { error != nil }, set: { if !$0 { error = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(error ?? "")
            }
        }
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
            } else if let decision = try store.attendanceReview(appointmentID: appointment.id).decision {
                recording = true
                hadAttendance = true
                present = decision.kind == .attended ? [appointment.client.id] : []
            } else {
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
