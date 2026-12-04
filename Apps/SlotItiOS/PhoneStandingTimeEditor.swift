import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneStandingTimeEditor: View {
    enum Purpose {
        case create(date: Date, clients: [Client], clientID: UUID? = nil, opening: AppointmentTime? = nil)
        case revise(StandingVisit)
        case moveProposal(StandingVisit)
        case moveBooking(Appointment, resolvingBlackout: Bool = false)

        var originalTime: AppointmentTime? {
            switch self {
            case .create(_, _, _, let opening): opening
            case .revise(let visit), .moveProposal(let visit): visit.time
            case .moveBooking(let booking, _): booking.time
            }
        }

        var title: String {
            switch self {
            case .create: "New Standing Appointment"
            case .revise: "This and Future Repeats"
            case .moveProposal, .moveBooking: "Move Visit"
            }
        }
    }

    private enum Review {
        case revision(StandingRevisionPreview)
        case move(BookingMovePreview)
    }

    let practice: PhonePractice
    let purpose: Purpose
    let writesEnabled: () -> Bool
    let onSave: (PhoneStandingChange) -> Void

    @Environment(\.dismiss) private var dismiss
    @AccessibilityFocusState private var errorFocused: Bool
    @FocusState private var durationFocused: Bool
    @State private var clientID: UUID?
    @State private var date: Date
    @State private var minute: Int
    @State private var duration: String
    @State private var recurrence: StandingRecurrence?
    @State private var movesBookedVisits = false
    @State private var review: Review?
    @State private var error: String?
    @State private var operationID = UUID()
    @State private var submitting = false
    @State private var finished = false

    init(practice: PhonePractice, purpose: Purpose, writesEnabled: @escaping () -> Bool = { true },
         onSave: @escaping (PhoneStandingChange) -> Void) {
        self.practice = practice
        self.purpose = purpose
        self.writesEnabled = writesEnabled
        self.onSave = onSave

        let time = purpose.originalTime
        _minute = State(initialValue: time?.minuteOfDay ?? 540)
        _duration = State(initialValue: String(time?.duration ?? 60))
        switch purpose {
        case .create(let date, _, let clientID, _):
            _date = State(initialValue: date)
            _clientID = State(initialValue: clientID)
            _recurrence = State(initialValue: .weekly)
        case .revise(let visit), .moveProposal(let visit):
            let day = try? AppointmentTime(civilDate: visit.civilDate, minuteOfDay: 720,
                                           zone: practice.store.timeZone, duration: 1).start
            _date = State(initialValue: day ?? visit.slot.firstTime.start)
            _recurrence = State(initialValue: visit.slot.recurrence)
            if time == nil {
                _minute = State(initialValue: visit.slot.firstTime.minuteOfDay)
                _duration = State(initialValue: String(visit.slot.firstTime.duration))
            }
        case .moveBooking(let booking, _):
            _date = State(initialValue: booking.time.start)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if !writesEnabled() {
                    Text("Edits are paused while SlotIt checks this practice.")
                        .accessibilityIdentifier("standing.writes-paused")
                }
                if let review {
                    switch review {
                    case .revision(let preview):
                        Text("Review Repeating Schedule")
                            .font(.title2.bold())
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .accessibilityAddTraits(.isHeader)
                            .accessibilityIdentifier("standing.review.title")
                            .listRowBackground(Color.clear)
                        revisionReview(preview)
                    case .move(let preview): moveReview(preview)
                    }
                } else {
                    fields.disabled(!writesEnabled())
                }
                if let error {
                    Section {
                        Text(error)
                            .accessibilityIdentifier("standing.error")
                            .accessibilityFocused($errorFocused)
                            .onAppear { errorFocused = true }
                    }
                }
            }
            .id(isReviewingRepeats)
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(review == nil ? "Cancel" : "Back", role: .cancel) {
                        if review == nil { dismiss() }
                        else { review = nil; error = nil }
                    }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("standing.cancel")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionTitle) { perform(submit) }
                        .keyboardShortcut(.defaultAction)
                        .disabled(!writesEnabled() || submitting || finished || (review == nil && !canSubmitFields))
                        .accessibilityIdentifier("standing.save")
                }
            }
        }
        .environment(\.calendar, practice.calendar)
        .environment(\.timeZone, practice.store.timeZone)
        .onChange(of: date) {
            if case .create = purpose, let clientID, !activeClients.contains(where: { $0.id == clientID }) {
                self.clientID = nil
            }
            error = nil
        }
        .onChange(of: minute) { error = nil }
        .onChange(of: duration) { error = nil }
        .onChange(of: recurrence) { error = nil }
        .onChange(of: movesBookedVisits) { error = nil }
        .onChange(of: clientID) { error = nil }
        .onChange(of: writesEnabled()) {
            if !writesEnabled() { durationFocused = false }
        }
    }

    @ViewBuilder
    private var fields: some View {
        Section {
            if case .create = purpose {
                Picker("Client", selection: $clientID) {
                    Text("Choose a client").tag(nil as UUID?)
                    ForEach(activeClients) { client in Text(client.name).tag(Optional(client.id)) }
                }
                .pickerStyle(.navigationLink)
                .accessibilityIdentifier("standing.client")
            } else if let participantName {
                LabeledContent("Visit", value: participantName)
            }
            DatePicker(repeats ? "First date" : "Date", selection: $date, displayedComponents: .date)
                .accessibilityIdentifier("standing.date")
            PhoneStandingClockField(title: "Start time", minute: $minute)
                .accessibilityIdentifier("standing.time")
            if case .revise = purpose, !movesBookedVisits {
                LabeledContent("Duration", value: "\(originalDuration) min")
            } else {
                HStack {
                    Text("Duration")
                    Spacer()
                    TextField("Duration in minutes", text: $duration)
                        .multilineTextAlignment(.trailing)
                        .keyboardType(.numberPad)
                        .focused($durationFocused)
                        .accessibilityIdentifier("standing.duration")
                    Text("min").foregroundStyle(.secondary).accessibilityHidden(true)
                }
            }
        }
        if repeats {
            Section {
                PhoneStandingRepeatFields(recurrence: $recurrence, date: date, calendar: practice.calendar)
            }
        }
        if case .revise = purpose {
            Section {
                Toggle("Move booked visits", isOn: $movesBookedVisits)
                    .accessibilityIdentifier("standing.moveBooked")
            } footer: {
                Text(movesBookedVisits ? "Review each affected booking before saving." : "Booked visits keep their times.")
            }
        }
    }

    private var repeats: Bool {
        switch purpose {
        case .create, .revise: true
        case .moveProposal, .moveBooking: false
        }
    }

    private var participantName: String? {
        switch purpose {
        case .create: nil
        case .revise(let visit), .moveProposal(let visit): visit.slot.displayName
        case .moveBooking(let booking, _): booking.displayName
        }
    }

    private var originalDuration: Int {
        switch purpose {
        case .revise(let visit), .moveProposal(let visit): visit.time?.duration ?? visit.slot.firstTime.duration
        case .create, .moveBooking: purpose.originalTime?.duration ?? 60
        }
    }

    private var activeClients: [Client] {
        guard case .create(_, let clients, _, _) = purpose else { return [] }
        let civilDate = AppointmentTime.dayKey(date, in: practice.calendar)
        return clients.filter { $0.isActive(on: civilDate) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var canSubmitFields: Bool {
        if case .create = purpose, !activeClients.contains(where: { $0.id == clientID }) { return false }
        return !repeats || recurrence?.acceptsFirstDate(date, calendar: practice.calendar) == true
    }

    private var isReviewingRepeats: Bool {
        if case .revision = review { return true }
        return false
    }

    private var navigationTitle: String {
        switch review {
        case .revision: ""
        case .move: "Review Move"
        case nil: purpose.title
        }
    }

    private var actionTitle: String {
        switch review {
        case .revision(let preview): return preview.movesBookedVisits ? "Save Changes" : "Save Schedule"
        case .move(let preview): return preview.otherVisits.isEmpty ? "Save Move" : "Move and Keep Both Visits"
        case nil:
            switch purpose {
            case .create: return "Save"
            case .revise: return "Review Changes"
            case .moveProposal, .moveBooking: return "Move Visit"
            }
        }
    }

    @ViewBuilder
    private func revisionReview(_ preview: StandingRevisionPreview) -> some View {
        Section {
            Text(preview.name).font(.headline)
            if let previous = preview.previousTime {
                LabeledContent("Previous repeat", value: PhoneStandingFormatting.dateTime(previous))
            }
            LabeledContent("Current repeats", value: preview.selected.slot.recurrence.label(
                for: preview.selected.slot.firstTime.start, calendar: practice.calendar))
            LabeledContent("New repeats", value: preview.recurrence.label(for: preview.firstTime.start, calendar: practice.calendar))
            LabeledContent("New schedule starts", value: PhoneStandingFormatting.dateTime(preview.firstTime))
            if !preview.movesBookedVisits { Text("Booked visits keep their dates and times.") }
            if !preview.movesBookedVisits && preview.firstWeekAlreadyHandled {
                Text("The first repeat already has a saved or skipped visit.").foregroundStyle(.secondary)
            }
        }

        if !preview.savedVisits.isEmpty {
            Section("Saved Visits") {
                ForEach(preview.savedVisits) { visit in
                    LabeledContent(visit.name, value: visit.times.map(PhoneStandingFormatting.dateTime).joined(separator: "\n"))
                }
            }
        }
        if preview.movesBookedVisits {
            let moves = preview.bookedChanges.filter { $0.originalTime != $0.appointment.time }
            Section("Booked Visits to Move") {
                if moves.isEmpty { Text("No booked visits will move.").foregroundStyle(.secondary) }
                ForEach(moves) { change in
                    changeRow(change.appointment.displayName, from: change.originalTime, to: change.appointment.time)
                    if change.wasLocked { Text("This visit’s time will unlock.").foregroundStyle(.secondary) }
                }
            }
        }
    }

    @ViewBuilder
    private func moveReview(_ preview: BookingMovePreview) -> some View {
        Section("Visits to Move") {
            ForEach(preview.changes, id: \.appointment.id) { change in
                changeRow(change.appointment.displayName, from: change.originalTime, to: change.appointment.time)
            }
            if preview.resolvesBlackout { Text("Moving this visit clears its time lock.").foregroundStyle(.secondary) }
        }
        if !preview.otherVisits.isEmpty {
            Section("Other Visits on This Date") {
                ForEach(preview.otherVisits) { visit in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(visit.name).font(.headline)
                        Text(PhoneStandingFormatting.dateTime(visit.time))
                        Text(visit.isBooked ? "Booked" : "Standing appointment").foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                }
            }
        }
    }

    private func changeRow(_ name: String, from oldTime: AppointmentTime, to newTime: AppointmentTime) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).font(.headline)
            Text("From \(PhoneStandingFormatting.dateTime(oldTime))").foregroundStyle(.secondary)
            Text("To \(PhoneStandingFormatting.dateTime(newTime))")
        }
        .accessibilityElement(children: .combine)
    }

    private func submit() throws {
        switch review {
        case .revision(let preview):
            var receipt: PhoneStandingChange.Receipt?
            let saved = try practice.store.saveStandingRevision(preview, id: operationID) { receipt = .standing($0) }
            let date = preview.firstTime.start
            let visitID = saved.first(where: { $0.id == operationID })?.visit(on: date)?.id
            complete(PhoneStandingChange(title: "Change Repeating Schedule", date: date, visitID: visitID, receipt: receipt))
        case .move(let preview):
            try saveMove(preview, acceptingSameDayVisits: true)
        case nil:
            try submitFields()
        }
    }

    private func submitFields() throws {
        let minutes: Int
        if case .revise = purpose, !movesBookedVisits {
            minutes = originalDuration
        } else {
            guard let value = PhoneStandingFormatting.duration(duration) else { throw ScheduleError.invalidDuration }
            minutes = value
        }
        let time = try AppointmentTime(day: date, minuteOfDay: minute, zone: practice.store.timeZone, duration: minutes)
        switch purpose {
        case .create:
            guard let clientID, let recurrence else { throw ScheduleError.clientUnavailable }
            var receipt: PhoneStandingChange.Receipt?
            let saved = try practice.store.bookRepeatingAppointment(clientID: clientID, startingAt: time,
                                                                     recurrence: recurrence, id: operationID) { receipt = .standing($0) }
            complete(PhoneStandingChange(title: "Book Standing Appointment", date: saved.firstVisit.time.start,
                                         visitID: saved.firstVisit.id, receipt: receipt))
        case .revise(let visit):
            review = .revision(try practice.store.previewStandingRevision(from: visit, startingAt: time,
                recurrence: recurrence, movingBookedVisits: movesBookedVisits))
        case .moveProposal(let visit):
            try prepareMove(practice.store.previewStandingVisitMove(visit, to: time))
        case .moveBooking(let booking, let resolvingBlackout):
            let preview = try practice.store.previewBookingMove(appointmentID: booking.id, to: time, resolvingBlackout: resolvingBlackout)
            guard preview.changes.first?.originalTime == booking.time else { throw BookingError.appointmentChanged }
            try prepareMove(preview)
        }
    }

    private func prepareMove(_ preview: BookingMovePreview) throws {
        if preview.needsReview || preview.resolvesBlackout { review = .move(preview) }
        else { try saveMove(preview, acceptingSameDayVisits: false) }
    }

    private func saveMove(_ preview: BookingMovePreview, acceptingSameDayVisits: Bool) throws {
        guard let booking = preview.changes.first?.appointment else { throw BookingError.appointmentChanged }
        var receipt: PhoneStandingChange.Receipt?
        _ = try practice.store.saveBookingMove(preview, acceptingSameDayVisits: acceptingSameDayVisits) { receipt = .booking($0) }
        complete(PhoneStandingChange(title: "Move Visit", date: booking.time.start, visitID: booking.id, receipt: receipt))
    }

    private func complete(_ change: PhoneStandingChange) {
        finished = true
        onSave(change)
        dismiss()
    }

    private func perform(_ action: () throws -> Void) {
        guard writesEnabled(), !submitting, !finished else { return }
        submitting = true
        defer { submitting = false }
        do { error = nil; try action() }
        catch {
            self.error = PhoneStandingFormatting.error(error)
            errorFocused = true
        }
    }
}
