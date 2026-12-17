import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneStandingTimeEditor: View {
    enum Purpose: Sendable {
        case create(date: Date, clients: [Client], clientID: UUID? = nil, opening: AppointmentTime? = nil)
        case visit(PlannedAttendeesTarget, resolvingBlackout: Bool = false)

        var originalTime: AppointmentTime? {
            switch self {
            case .create(_, _, _, let opening): opening
            case .visit(.proposal(let visit), _): visit.time
            case .visit(.booking(let booking), _): booking.time
            }
        }

        var subject: PlannedAttendeesTarget? {
            if case .visit(let target, _) = self { return target }
            return nil
        }

        var resolvingBlackout: Bool {
            if case .visit(_, let resolving) = self { return resolving }
            return false
        }
    }

    private struct VisitSchedule: Sendable {
        let occurrence: StandingVisit?
        let isSingle: Bool
        let isLocked: Bool
    }

    private enum Scope: Hashable { case thisVisit, repeats }

    private enum Review {
        case revision(StandingRevisionPreview)
        case move(BookingMovePreview)
        case keep(StandingDeletionPreview)
    }

    let practice: PhonePractice
    let purpose: Purpose
    let writesEnabled: () -> Bool
    let allowsRepeatEdits: Bool
    private let opensMoveReview: Bool
    let onSave: (PhoneStandingChange) -> Void

    @Environment(\.dismiss) private var dismiss
    @AccessibilityFocusState private var errorFocused: Bool
    @FocusState private var durationFocused: Bool
    @State private var clientID: UUID?
    @State private var date: Date
    @State private var minute: Int
    @State private var duration: String
    @State private var recurrence: StandingRecurrence?
    @State private var visitSchedule: VisitSchedule?
    @State private var scope = Scope.thisVisit
    @State private var movesBookedVisits = false
    @State private var review: Review?
    @State private var error: String?
    @State private var operationID = UUID()
    @State private var submitting = false
    @State private var finished = false

    init(practice: PhonePractice, purpose: Purpose, writesEnabled: @escaping () -> Bool = { true },
         allowsRepeatEdits: Bool = true, reviewingMove: BookingMovePreview? = nil,
         onSave: @escaping (PhoneStandingChange) -> Void) {
        self.practice = practice
        self.purpose = purpose
        self.writesEnabled = writesEnabled
        self.allowsRepeatEdits = allowsRepeatEdits
        opensMoveReview = reviewingMove != nil
        self.onSave = onSave
        _review = State(initialValue: reviewingMove.map(Review.move))

        let time = purpose.originalTime
        _minute = State(initialValue: time?.minuteOfDay ?? 540)
        _duration = State(initialValue: String(time?.duration ?? 60))
        switch purpose {
        case .create(let date, _, let clientID, _):
            _date = State(initialValue: date)
            _clientID = State(initialValue: clientID)
            _recurrence = State(initialValue: .weekly)
        case .visit(.proposal(let visit), _):
            let day = try? AppointmentTime(civilDate: visit.civilDate, minuteOfDay: 720,
                                           zone: practice.store.timeZone, duration: 1).start
            _date = State(initialValue: day ?? visit.slot.firstTime.start)
            _visitSchedule = State(initialValue: VisitSchedule(occurrence: visit, isSingle: false, isLocked: false))
            if time == nil {
                _minute = State(initialValue: visit.slot.firstTime.minuteOfDay)
                _duration = State(initialValue: String(visit.slot.firstTime.duration))
            }
        case .visit(.booking(let booking), _):
            _date = State(initialValue: booking.time.start)
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                if !writesEnabled() {
                    Text("Edits are paused while SlotIt checks your data.")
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
                    case .keep(let preview):
                        PhoneStandingDeletionDetails(preview: preview)
                        Button("Keep Visit and End Repeats", role: .destructive) { perform(submit) }
                            .disabled(!writesEnabled() || !preview.canDelete || submitting || finished)
                            .accessibilityIdentifier("standing.keep.save")
                    }
                } else if hasEditableFields {
                    fields.disabled(!writesEnabled())
                } else if error == nil {
                    ProgressView("Opening visit…")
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
            .id(review != nil)
            .navigationTitle(navigationTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(review == nil || opensMoveReview ? "Cancel" : "Back", role: .cancel) {
                        if review == nil || opensMoveReview { dismiss() }
                        else { review = nil; error = nil }
                    }
                    .keyboardShortcut(.cancelAction)
                    .accessibilityIdentifier("standing.cancel")
                }
                if !isKeepingVisit {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(actionTitle) { perform(submit) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(!writesEnabled() || submitting || finished || (review == nil && !canSubmitFields))
                            .accessibilityIdentifier("standing.save")
                    }
                }
            }
        }
        .environment(\.calendar, practice.calendar)
        .environment(\.timeZone, practice.store.timeZone)
        .task {
            if !opensMoveReview { await loadVisitSchedule() }
        }
        .onChange(of: scope) { setScopeFields() }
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
        .onChange(of: clientID, initial: true) {
            if isCreating, let clientID {
                duration = String(practice.newVisitDuration(for: clientID))
            }
            error = nil
        }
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
            if seriesOccurrence != nil {
                Picker("Apply Changes To", selection: $scope) {
                    Text("This Visit").tag(Scope.thisVisit)
                    Text("This and Future Repeats").tag(Scope.repeats)
                }
                .pickerStyle(.navigationLink)
                .accessibilityIdentifier("standing.scope")
            }
            if (startsRepeating || keepsOneVisit), let time = purpose.originalTime {
                LabeledContent("Keep", value: PhoneStandingFormatting.dateTime(time))
            } else {
                timeFields.disabled(isMoveLocked)
            }
        }
        if isMoveLocked {
            Section { Text("Unlock this visit’s time in Calendar to move it.") }
        }
        if showsRepeatFields {
            Section {
                PhoneStandingRepeatFields(recurrence: $recurrence, date: recurrenceDate, calendar: practice.calendar,
                                          allowsNever: canStartRepeats || (scope == .repeats && canConvert))
            }
        }
        if scope == .repeats && !keepsOneVisit {
            Section {
                Toggle("Move booked visits", isOn: $movesBookedVisits)
                    .accessibilityIdentifier("standing.moveBooked")
            } footer: {
                Text(movesBookedVisits ? "Review each affected booking before saving." : "Booked visits keep their times.")
            }
        }
    }

    @ViewBuilder
    private var timeFields: some View {
        DatePicker(isCreating || scope == .repeats ? "First date" : "Date", selection: $date, displayedComponents: .date)
            .accessibilityIdentifier("standing.date")
        PhoneStandingClockField(title: "Start time", minute: $minute)
            .accessibilityIdentifier("standing.time")
        if scope == .repeats, !movesBookedVisits {
            LabeledContent("Duration", value: "\(seriesDuration) min")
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

    private var isCreating: Bool { purpose.subject == nil }
    private var hasEditableFields: Bool { isCreating || visitSchedule != nil }
    private var seriesOccurrence: StandingVisit? {
        allowsRepeatEdits && !purpose.resolvingBlackout && purpose.originalTime != nil ? visitSchedule?.occurrence : nil
    }
    private var canConvert: Bool {
        allowsRepeatEdits && !purpose.resolvingBlackout &&
            purpose.originalTime.map { $0.start > practice.now } == true
    }
    private var canStartRepeats: Bool { canConvert && visitSchedule?.isSingle == true }
    private var startsRepeating: Bool { canStartRepeats && recurrence != nil }
    private var keepsOneVisit: Bool { scope == .repeats && recurrence == nil }
    private var isMoveLocked: Bool {
        scope == .thisVisit && visitSchedule?.isLocked == true && !purpose.resolvingBlackout && !startsRepeating
    }
    private var showsRepeatFields: Bool { isCreating || scope == .repeats || canStartRepeats }
    private var recurrenceDate: Date { canStartRepeats ? (purpose.originalTime?.start ?? date) : date }
    private var seriesDuration: Int {
        seriesOccurrence?.time?.duration ?? seriesOccurrence?.slot.firstTime.duration ?? 60
    }

    private var participantName: String? {
        switch purpose.subject {
        case .proposal(let visit): visit.slot.displayName
        case .booking(let booking): booking.displayName
        case nil: nil
        }
    }

    private func loadVisitSchedule() async {
        guard case .booking(let booking) = purpose.subject, visitSchedule == nil else { return }
        let showsRepeats = allowsRepeatEdits && !purpose.resolvingBlackout
        do {
            let loaded = try await practice.reader.read { store in
                guard let state = try store.bookingStates().first(where: { $0.id == booking.id }),
                      state.canEdit, state.time == booking.time, state.group == booking.group,
                      state.clientID == booking.client.id, state.overlappingBookingIDs.isEmpty
                else { throw BookingError.appointmentChanged }
                let locked = state.phase == .confirmed
                guard showsRepeats else { return VisitSchedule(occurrence: nil, isSingle: false, isLocked: locked) }
                let occurrence = try store.firstContinuation(for: booking) ?? store.editableStandingOccurrence(for: booking)
                let repeating = try store.repeatingBookingIDs(for: [state])
                return VisitSchedule(occurrence: occurrence, isSingle: occurrence == nil && repeating.isEmpty, isLocked: locked)
            }
            if !Task.isCancelled { visitSchedule = loaded }
        } catch {
            if !Task.isCancelled { self.error = PhoneStandingFormatting.error(error) }
        }
    }

    private func setScopeFields() {
        if scope == .repeats, let visit = seriesOccurrence {
            date = visit.time?.start ?? ((try? AppointmentTime(civilDate: visit.civilDate, minuteOfDay: 720,
                zone: practice.store.timeZone, duration: 1))?.start ?? visit.slot.firstTime.start)
            minute = visit.time?.minuteOfDay ?? visit.slot.firstTime.minuteOfDay
            duration = String(seriesDuration)
            recurrence = visit.slot.recurrence
        } else {
            if let time = purpose.originalTime {
                date = time.start
                minute = time.minuteOfDay
                duration = String(time.duration)
            }
            recurrence = nil
        }
        durationFocused = false
        error = nil
    }

    private var activeClients: [Client] {
        guard case .create(_, let clients, _, _) = purpose else { return [] }
        let civilDate = AppointmentTime.dayKey(date, in: practice.calendar)
        return clients.filter { $0.isActive(on: civilDate) }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    private var canSubmitFields: Bool {
        guard hasEditableFields, !isMoveLocked else { return false }
        if case .create = purpose, !activeClients.contains(where: { $0.id == clientID }) { return false }
        if keepsOneVisit { return canConvert }
        return recurrence?.acceptsFirstDate(recurrenceDate, calendar: practice.calendar) != false
    }

    private var isKeepingVisit: Bool {
        if case .keep = review { return true }
        return false
    }

    private var navigationTitle: String {
        switch review {
        case .revision: ""
        case .move: "Review Move"
        case .keep: "Review Changes"
        case nil: isCreating ? "New Standing Appointment" : "Edit Visit"
        }
    }

    private var actionTitle: String {
        switch review {
        case .revision(let preview): return preview.movesBookedVisits ? "Save Changes" : "Save Schedule"
        case .move(let preview): return preview.otherVisits.isEmpty ? "Save Move" : "Move and Keep Both Visits"
        case .keep: return "Keep Visit and End Repeats"
        case nil:
            if scope == .repeats { return "Review Changes" }
            if startsRepeating { return "Start Repeating" }
            return "Save"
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

    private func changeRow(_ name: String, from oldTime: AppointmentTime?, to newTime: AppointmentTime) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(name).font(.headline)
            if let oldTime { Text("From \(PhoneStandingFormatting.dateTime(oldTime))").foregroundStyle(.secondary) }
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
        case .keep(let preview):
            guard preview.canDelete, let time = preview.keptTime else { throw BookingError.appointmentChanged }
            var receipt: PhoneStandingChange.Receipt?
            _ = try practice.store.saveStandingDeletion(preview, id: operationID) { receipt = .standing($0) }
            complete(PhoneStandingChange(title: "Keep One Visit", date: time.start,
                                         visitID: purpose.subject?.id, receipt: receipt))
        case nil:
            try submitFields()
        }
    }

    private func submitFields() throws {
        if keepsOneVisit, let target = purpose.subject, let occurrence = seriesOccurrence {
            review = .keep(try practice.store.previewKeepingOnly(target, from: occurrence))
            return
        }
        if startsRepeating, case .booking(let booking) = purpose.subject, let recurrence {
            var receipt: PhoneStandingChange.Receipt?
            try practice.store.startRepeating(booking, recurrence: recurrence) { receipt = .standing($0) }
            complete(PhoneStandingChange(title: "Start Repeating", date: booking.time.start, visitID: booking.id, receipt: receipt))
            return
        }
        let minutes: Int
        if scope == .repeats, !movesBookedVisits {
            minutes = seriesDuration
        } else {
            guard let value = PhoneStandingFormatting.duration(duration) else { throw ScheduleError.invalidDuration }
            minutes = value
        }
        let time = try AppointmentTime(day: date, minuteOfDay: minute, zone: practice.store.timeZone, duration: minutes)
        if scope == .repeats, let visit = seriesOccurrence {
            review = .revision(try practice.store.previewStandingRevision(from: visit, startingAt: time,
                recurrence: recurrence, movingBookedVisits: movesBookedVisits))
            return
        }
        switch purpose {
        case .create:
            guard let clientID, let recurrence else { throw ScheduleError.clientUnavailable }
            var receipt: PhoneStandingChange.Receipt?
            let saved = try practice.store.bookRepeatingAppointment(clientID: clientID, startingAt: time,
                                                                     recurrence: recurrence, id: operationID) { receipt = .standing($0) }
            complete(PhoneStandingChange(title: "Book Standing Appointment", date: saved.firstVisit.time.start,
                                         visitID: saved.firstVisit.id, receipt: receipt))
        case .visit(.proposal(let visit), _):
            try prepareMove(practice.store.previewStandingVisitMove(visit, to: time))
        case .visit(.booking(let booking), let resolvingBlackout):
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
        complete(try PhoneStandingChange.saveMove(preview, in: practice.store,
                                                  acceptingSameDayVisits: acceptingSameDayVisits))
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
            if isKeepingVisit, error as? BookingError == .appointmentChanged {
                review = nil
                self.error = "A visit changed. Review the schedule again before saving."
            } else {
                self.error = PhoneStandingFormatting.error(error)
            }
            errorFocused = true
        }
    }
}
