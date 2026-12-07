import SlotItDomain
import SlotItStore
import SwiftUI

struct SkippedBlackoutMenu: View {
    let occurrences: [TrainerBlock.Occurrence]
    let select: (TrainerBlock.Occurrence) -> Void

    var body: some View {
        if !occurrences.isEmpty {
            Menu("Skipped Blackouts", systemImage: "arrow.uturn.backward.circle") {
                ForEach(occurrences, id: \.id) { occurrence in
                    Button { select(occurrence) } label: {
                        Text(label(for: occurrence))
                    }
                }
            }
            .help("Restore a skipped blackout")
        }
    }

    private func label(for occurrence: TrainerBlock.Occurrence) -> String {
        let name = occurrence.block.title ?? "Blackout"
        guard !occurrence.block.isAllDay else { return "\(name) · All day" }
        let time = occurrence.interval.lowerBound.formatted(
            Date.FormatStyle(date: .omitted, time: .shortened, timeZone: occurrence.block.zone)
        )
        return "\(name) · \(time)"
    }
}

extension View {
    func confirmSkippedBlackoutRestore(_ selection: Binding<TrainerBlock.Occurrence?>,
                                       restore: @escaping (TrainerBlock.Occurrence) -> Void) -> some View {
        confirmationDialog("Restore this blackout?", isPresented: Binding(
            get: { selection.wrappedValue != nil }, set: { if !$0 { selection.wrappedValue = nil } }
        ), titleVisibility: .visible, presenting: selection.wrappedValue) { occurrence in
            Button("Restore Blackout") { restore(occurrence) }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("The blackout returns to the calendar. Visits already booked stay in place for review.")
        }
    }
}

struct ScheduleConflictButton: View {
    let store: PracticeStore
    let reader: PracticeReader
    let revision: Int
    let isAvailable: () -> Bool
    let verify: () throws -> Void
    let didSave: () -> Void

    @State private var conflicts: [Conflict] = []
    @State private var showingReview = false
    @State private var selected: Conflict.ID?
    @State private var choice: UUID?
    @State private var error: String?

    private enum Change: Sendable {
        case weekly(PracticeWeeklyScheduleConflict)
        case blackout(BlackoutSyncConflict)
        case standing(StandingSeriesSyncConflict)
        case recurringAttendee(RecurringAttendeeEditConflict)
        case reminder(SessionAttentionConflict)
    }

    private struct Conflict: Identifiable, Sendable {
        enum ID: Hashable, Sendable {
            case weekly(PracticeWeeklyScheduleConflict.ID)
            case blackout(UUID)
            case standing(UUID)
            case recurringAttendee(UUID)
            case reminder(UUID)
        }

        struct Option: Identifiable, Sendable {
            let id: UUID
            let summary: String
        }

        let id: ID
        let title: String
        let options: [Option]
        let change: Change
    }

    var body: some View {
        Group {
            if !conflicts.isEmpty {
                Button("Review Calendar Changes…") { showingReview = true }
                    .disabled(!isAvailable())
            }
        }
        .task(id: revision) { await reload() }
        .sheet(isPresented: $showingReview, onDismiss: resetSelection) {
            NavigationStack {
                List {
                    if let conflict = conflicts.first(where: { $0.id == selected }) {
                        Section(conflict.title) {
                            ForEach(conflict.options) { option in
                                Button {
                                    choice = option.id
                                } label: {
                                    HStack {
                                        Text(option.summary)
                                        Spacer()
                                        if choice == option.id {
                                            Image(systemName: "checkmark")
                                                .accessibilityLabel("Selected")
                                        }
                                    }
                                }
                            }
                        }
                    } else {
                        ForEach(conflicts) { conflict in
                            Button(conflict.title) { selected = conflict.id }
                        }
                    }
                    if let error { Text(error).foregroundStyle(.secondary) }
                }
                .navigationTitle("Review Calendar Changes")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button(selected == nil ? "Done" : "Skip for Now") {
                            if selected == nil { showingReview = false } else { resetSelection() }
                        }
                    }
                    if let conflict = conflicts.first(where: { $0.id == selected }) {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Save Choice") {
                                if let choice { save(choice, in: conflict.change) }
                            }
                            .disabled(choice == nil || !isAvailable())
                        }
                    }
                }
            }
            #if os(macOS)
            .frame(minWidth: 460, minHeight: 290)
            #endif
        }
    }

    private func reload() async {
        do {
            let current = try await reader.read { store in
                try Self.load(from: store)
            }
            guard !Task.isCancelled else { return }
            conflicts = current
            if let selected, !current.contains(where: { $0.id == selected }) { resetSelection() }
            if current.isEmpty { showingReview = false }
        } catch {
            guard !Task.isCancelled else { return }
            self.error = "Couldn’t load the calendar choices."
        }
    }

    private func resetSelection() {
        selected = nil
        choice = nil
        error = nil
    }

    private func save(_ choice: UUID, in change: Change) {
        guard isAvailable() else { return }
        do {
            try verify()
            switch change {
            case .weekly(let review): _ = try store.resolveWeeklyScheduleConflict(review, keeping: choice)
            case .blackout(let review): _ = try store.resolveBlackoutSyncConflict(review, keeping: choice)
            case .standing(let review): _ = try store.resolveStandingSeriesSyncConflict(review, keeping: choice)
            case .recurringAttendee(let review): _ = try store.resolveRecurringAttendeeEdit(review, choosing: choice)
            case .reminder(let review): _ = try store.resolveSessionAttentionConflict(review, keeping: choice)
            }
            resetSelection()
            didSave()
            Task { await reload() }
        } catch {
            self.choice = nil
            self.error = "Couldn’t save this choice. Review the current calendar changes and try again."
            Task { await reload() }
        }
    }

    nonisolated static func hasReviews(in store: PracticeStore) throws -> Bool {
        try !load(from: store).isEmpty
    }

    private nonisolated static func load(from store: PracticeStore) throws -> [Conflict] {
        let weekly = try store.weeklyScheduleConflicts().map { review in
            let title: String
            switch review.id.subject {
            case .practiceHours(let weekday):
                title = "\(weekdayName(weekday)) practice hours"
            case .clientAvailability(let id, let weekday):
                let name = try store.clientProfile(id: id).client.name
                let field = review.id.field == .preferredWindow ? "preferred time" : "availability"
                title = "\(name), \(weekdayName(weekday)) \(field)"
            }
            let options = review.options.compactMap { option -> Conflict.Option? in
                guard let id = option.revisions.min(by: { $0.uuidString < $1.uuidString }) else { return nil }
                let summary = option.windows.isEmpty
                    ? (review.id.field == .practiceHours ? "No default hours" : "No preferred time")
                    : option.windows.map(window).joined(separator: ", ")
                return .init(id: id, summary: summary)
            }
            return Conflict(id: .weekly(review.id), title: title, options: options, change: .weekly(review))
        }
        let blackouts = try store.blackoutSyncConflicts().map { review in
            let options = review.options.map { option in
                var description = option.blocks.map { block in
                    let time = block.isAllDay ? "All day" : window(block.localMinutes)
                    var details = [block.displayName, dateLabel(block.civilDate, zone: block.zone), time]
                    if let recurrence = block.recurrence {
                        var calendar = Calendar(identifier: .gregorian)
                        calendar.timeZone = block.zone
                        details.append(recurrence.label(for: block.interval.lowerBound, calendar: calendar))
                    }
                    if let end = block.effectiveLastDate, end != block.civilDate {
                        details.append("Through \(dateLabel(end, zone: block.zone))")
                    }
                    return details.joined(separator: " · ")
                }
                switch option.occurrenceChange {
                case .skip(let date):
                    description.insert("Skip \(dateLabel(date, zone: review.original.zone))", at: 0)
                case .restore(let date):
                    description.insert("Restore \(dateLabel(date, zone: review.original.zone))", at: 0)
                case nil:
                    break
                }
                let removal = review.original.recurrence == nil ? "Remove this blackout" : "End this blackout"
                return Conflict.Option(id: option.id, summary: description.isEmpty ? removal : description.joined(separator: "\n"))
            }
            let date = dateLabel(review.original.civilDate, zone: review.original.zone)
            return Conflict(id: .blackout(review.id), title: "\(review.original.displayName), \(date)",
                            options: options, change: .blackout(review))
        }
        let standing = try store.standingSeriesSyncConflicts()
        let roots = standing.isEmpty ? [] : try store.standingSlots().filter { $0.id == $0.seriesID }
        let series = standing.map { review in
            let root = roots.first { $0.id == review.id }
            let name = root?.group?.roster.name ?? root?.client.name ?? "Repeating appointment"
            let firstHeld = dateLabel(review.firstHeldDate, zone: store.timeZone)
            let options = review.options.map { option in
                let summary: String
                switch option.intent {
                case .ends(let dates):
                    summary = "End repeat from \(dates.map { dateLabel($0, zone: store.timeZone) }.joined(separator: ", "))"
                case .revises(let firstDate, let start, let duration, let recurrence):
                    let day = dateLabel(firstDate, zone: store.timeZone)
                    let interval = window(start..<(start + duration))
                    var calendar = Calendar(identifier: .gregorian)
                    calendar.timeZone = store.timeZone
                    let first = try? AppointmentTime(civilDate: firstDate, minuteOfDay: start, zone: store.timeZone, duration: duration)
                    let repeatLabel = first.map { recurrence.label(for: $0.start, calendar: calendar) } ?? "Repeating appointment"
                    summary = "\(day) · \(interval) · \(repeatLabel)"
                case .deletes(let firstDate):
                    summary = "Remove repeat from \(dateLabel(firstDate, zone: store.timeZone))"
                case .toggles(let enabled):
                    summary = enabled ? "Reapply the schedule change" : "Undo the schedule change"
                }
                let visits = option.datedChanges.map { change in
                    let action: String
                    switch change.kind {
                    case .move: action = "Move booked visit"
                    case .cancel: action = "Cancel booked visit"
                    case .withdraw: action = "Withdraw booked visit"
                    case .create, .reinstate: action = "Restore booked visit"
                    default: action = "Change booked visit"
                    }
                    let date = dateLabel(change.time.civilDate, zone: change.time.zone)
                    return "\(action), \(date) at \(clock(change.time.minuteOfDay))"
                }
                return Conflict.Option(id: option.id, summary: ([summary] + visits).joined(separator: "\n"))
            }
            return Conflict(id: .standing(review.id), title: "\(name), \(firstHeld)", options: options, change: .standing(review))
        }
        let recurringAttendees = try store.recurringAttendeeEditConflicts().map { review in
            let name: String
            switch review.person {
            case .client(let id): name = try store.clientProfile(id: id).client.name
            case .guest: name = "Guest"
            }
            let distinctCutoffs = Set(review.alternatives.map(\.effectiveDate)).count > 1
            let options = review.alternatives.map { version in
                let ending: String
                switch version.ending {
                case .visits(let count): ending = count == 1 ? "1 visit" : "\(count) visits"
                case .through(let date): ending = "Through \(dateLabel(date, zone: store.timeZone))"
                }
                let payer = version.usesOwnSessions ? "Uses their prepaid sessions" : "Uses regular visit billing"
                var details = "\(ending) · \(payer)"
                if distinctCutoffs {
                    details = "Change from \(dateLabel(version.effectiveDate, zone: store.timeZone))\n\(details)"
                }
                if let honorsUndo = version.honorsUndo {
                    let action = honorsUndo ? (version.isRedo ? "Apply Redo" : "Apply Undo") : "Keep the reviewed edit"
                    return Conflict.Option(id: version.id, summary: "\(action)\n\(details)")
                }
                return Conflict.Option(id: version.id, summary: details)
            }
            let date = dateLabel(review.date, zone: store.timeZone)
            return Conflict(id: .recurringAttendee(review.id), title: "\(name), recurring drop-in from \(date)",
                            options: options, change: .recurringAttendee(review))
        }
        let reminders = try store.sessionAttentionConflicts().map { review in
            let options = review.options.map { option in
                let label = option.wakeDate.map { "Sleep Until \(dateLabel($0, zone: store.timeZone))" } ?? "Wake Now"
                return Conflict.Option(id: option.id, summary: label)
            }
            let subject = reminderLabel(review.kind)
            let title = review.civilDate.map { "\(subject), \(dateLabel($0, zone: store.timeZone))" } ?? subject
            return Conflict(id: .reminder(review.id), title: title, options: options, change: .reminder(review))
        }
        return weekly + blackouts + series + recurringAttendees + reminders
    }

    private nonisolated static func reminderLabel(_ kind: SessionAttention.Kind) -> String {
        switch kind {
        case .bookingConflict: "Booking conflict reminder"
        case .needsNewTime: "New time reminder"
        case .attendanceReview, .needsAttendance: "Attendance reminder"
        case .needsPayment: "Payment reminder"
        case .overage: "Extra attendee reminder"
        case .blackout: "Blackout reminder"
        }
    }

    private nonisolated static func weekdayName(_ weekday: Int) -> String {
        let names = Calendar.current.weekdaySymbols
        let index = weekday - 1
        return names.indices.contains(index) ? names[index] : "Weekly"
    }

    private nonisolated static func dateLabel(_ raw: String, zone: TimeZone) -> String {
        guard let time = try? AppointmentTime(civilDate: raw, minuteOfDay: 720, zone: zone, duration: 1) else { return raw }
        return time.start.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, timeZone: zone))
    }

    private nonisolated static func window(_ minutes: Range<Int>) -> String {
        "\(clock(minutes.lowerBound))–\(clock(minutes.upperBound))"
    }

    private nonisolated static func clock(_ minutes: Int) -> String {
        if minutes == 1440 { return "24:00" }
        return String(format: "%02d:%02d", minutes / 60, minutes % 60)
    }
}
