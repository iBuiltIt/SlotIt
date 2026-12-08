import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneBlackoutEditor: View {
    let practice: PhonePractice
    let occurrence: TrainerBlock.Occurrence?
    let onSave: (Date) -> Void
    let onVisitChange: (PhoneStandingChange) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var editing: Bool
    @State private var title: String
    @State private var date: Date
    @State private var lastDate: Date
    @State private var start: Int
    @State private var end: Int
    @State private var midnight: Bool
    @State private var allDay: Bool
    @State private var hasEnd: Bool
    @State private var recurrence: StandingRecurrence?
    @State private var operationID = UUID()
    @State private var review: BlackoutPreview?
    @State private var current: CurrentBlackout?
    @State private var error: String?
    @State private var reload = 0
    @State private var working = false
    @State private var finished = false
    @State private var removal: Removal?
    @State private var visitAction: VisitAction?

    private struct CurrentBlackout: Sendable {
        let impact: BlackoutImpact
        let bookingRevisions: [UUID: Set<UUID>]
    }

    private enum Removal: String, Identifiable {
        case single = "Remove Blackout"
        case occurrence = "Skip This Blackout"
        case future = "End This and Future Repeats"
        var id: Self { self }
    }

    private enum ImpactedVisit: Identifiable {
        case booking(Appointment)
        case proposal(StandingVisit)

        var id: UUID {
            switch self {
            case .booking(let booking): booking.id
            case .proposal(let visit): visit.id
            }
        }

        var name: String {
            switch self {
            case .booking(let booking): booking.displayName
            case .proposal(let visit): visit.slot.displayName
            }
        }

        var time: AppointmentTime? {
            switch self {
            case .booking(let booking): booking.time
            case .proposal(let visit): visit.time
            }
        }

        var status: String {
            switch self {
            case .booking: "Booked"
            case .proposal: "Standing appointment"
            }
        }
    }

    private enum VisitAction: Identifiable {
        case move(ImpactedVisit)
        case cancelBooking(Appointment, Set<UUID>)
        case skip(StandingVisit)

        var id: String {
            switch self {
            case .move(let visit): "move-\(visit.id)"
            case .cancelBooking(let booking, _): "cancel-\(booking.id)"
            case .skip(let visit): "skip-\(visit.id)"
            }
        }
    }

    init(practice: PhonePractice, date: Date, startMinute: Int? = nil, occurrence: TrainerBlock.Occurrence? = nil,
         onSave: @escaping (Date) -> Void, onVisitChange: @escaping (PhoneStandingChange) -> Void) {
        self.practice = practice
        self.occurrence = occurrence
        self.onSave = onSave
        self.onVisitChange = onVisitChange
        let block = occurrence?.block
        let firstDate = block?.recurrence == nil ? block?.interval.lowerBound : occurrence?.interval.lowerBound
        let day = practice.calendar.startOfDay(for: firstDate ?? date)
        let last = block?.lastDate.flatMap {
            try? AppointmentTime(civilDate: $0, minuteOfDay: 720, zone: practice.store.timeZone, duration: 1).start
        } ?? day
        let lower = block?.localMinutes.lowerBound ?? min(1439, max(0, startMinute ?? 540))
        let upper = block?.localMinutes.upperBound ?? min(1440, lower + 60)

        _editing = State(initialValue: occurrence == nil)
        _title = State(initialValue: block?.title ?? "")
        _date = State(initialValue: day)
        _lastDate = State(initialValue: last)
        _start = State(initialValue: lower)
        _end = State(initialValue: upper % 1440)
        _midnight = State(initialValue: upper == 1440)
        _allDay = State(initialValue: block?.isAllDay ?? false)
        _hasEnd = State(initialValue: block?.lastDate != nil)
        _recurrence = State(initialValue: block?.recurrence)
    }

    var body: some View {
        NavigationStack {
            Form {
                if let review {
                    summary(review.block, day: review.block.interval.lowerBound)
                    impactRows(review.impact, resolving: false)
                } else if editing {
                    fields
                } else if let occurrence {
                    summary(occurrence.block, day: occurrence.interval.lowerBound)
                    if let current { impactRows(current.impact, resolving: true) }
                    else if error == nil { ProgressView("Checking affected visits…") }
                    actions(occurrence)
                }
                if let error {
                    Section {
                        Text(error).accessibilityIdentifier("blackout.error")
                        if !editing { Button("Try Again") { reload += 1 } }
                    }
                }
            }
            .navigationTitle(screenTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(backTitle, role: .cancel) { goBack() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("blackout.cancel")
                }
                if editing {
                    ToolbarItem(placement: .confirmationAction) {
                        Button(review == nil ? "Review" : "Save") { perform(submit) }
                            .keyboardShortcut(.defaultAction)
                            .disabled(working || finished || recurrence?.acceptsFirstDate(date, calendar: practice.calendar) == false)
                            .accessibilityIdentifier("blackout.save")
                    }
                }
            }
            .task(id: reload) { await loadImpact() }
            .sheet(item: $visitAction) { action in
                switch action {
                case .move(.booking(let booking)):
                    PhoneStandingTimeEditor(practice: practice, purpose: .visit(.booking(booking), resolvingBlackout: true), onSave: visitChanged)
                case .move(.proposal(let visit)):
                    PhoneStandingTimeEditor(practice: practice, purpose: .visit(.proposal(visit), resolvingBlackout: true), onSave: visitChanged)
                case .cancelBooking(let booking, let heads):
                    PhoneBlackoutCancellationReview(practice: practice, booking: booking, revisionIDs: heads, onSave: visitChanged)
                case .skip(let visit):
                    PhoneStandingSkipReview(practice: practice, action: .skip(visit), onSave: visitChanged)
                }
            }
            .confirmationDialog(removal?.rawValue ?? "", isPresented: Binding(get: { removal != nil }, set: {
                if !$0 { removal = nil }
            }), titleVisibility: .visible, presenting: removal) { choice in
                Button(choice.rawValue, role: .destructive) { perform { try remove(choice) } }
                Button("Keep Blackout", role: .cancel) {}
            } message: { _ in
                Text("Visits still covered by another blackout stay paused. Other eligible visits resume at their booked or usual times.")
            }
        }
        .environment(\.calendar, practice.calendar)
        .environment(\.timeZone, practice.store.timeZone)
        .onChange(of: date) {
            if lastDate < practice.calendar.startOfDay(for: date) { lastDate = date }
            error = nil
        }
    }

    private var screenTitle: String {
        if review != nil { return "Review Blackout" }
        if occurrence == nil { return "Block Time" }
        return editing ? "Edit Blackout" : "Blackout"
    }

    private var backTitle: String {
        if review != nil || editing && occurrence != nil { return "Back" }
        return editing ? "Cancel" : "Done"
    }

    private var fields: some View {
        Group {
            Section {
                TextField("Title", text: $title, prompt: Text("Optional"))
                    .accessibilityIdentifier("blackout.title")
                DatePicker(recurrence == nil ? "Date" : "First date", selection: $date, displayedComponents: .date)
                    .accessibilityIdentifier("blackout.date")
                Toggle("All Day", isOn: $allDay).accessibilityIdentifier("blackout.allDay")
                if !allDay {
                    PhoneStandingClockField(title: "Start time", minute: $start).accessibilityIdentifier("blackout.start")
                    Toggle("End at midnight", isOn: $midnight).accessibilityIdentifier("blackout.midnight")
                    if !midnight {
                        PhoneStandingClockField(title: "End time", minute: $end).accessibilityIdentifier("blackout.end")
                    }
                }
            }
            Section {
                PhoneStandingRepeatFields(recurrence: $recurrence, date: date, calendar: practice.calendar, allowsNever: true)
                if allDay || recurrence != nil {
                    Toggle(recurrence == nil ? "Multiple days" : "End on a date", isOn: $hasEnd)
                    if hasEnd {
                        DatePicker("Last date", selection: $lastDate, in: practice.calendar.startOfDay(for: date)...,
                                   displayedComponents: .date)
                            .accessibilityIdentifier("blackout.lastDate")
                    }
                }
            }
        }
    }

    private func summary(_ block: TrainerBlock, day: Date) -> some View {
        Section {
            Text(block.title ?? "Blocked time").font(.headline)
            LabeledContent("Date", value: dateLabel(day))
            if block.isAllDay { Text("All day") }
            else { LabeledContent("Time", value: timeRange(block)) }
            if let recurrence = block.recurrence {
                Text(recurrence.label(for: block.interval.lowerBound, calendar: practice.calendar))
            }
            if let last = block.effectiveLastDate,
               let end = try? AppointmentTime(civilDate: last, minuteOfDay: 720, zone: practice.store.timeZone, duration: 1) {
                LabeledContent("Through", value: dateLabel(end.start))
            }
        }
    }

    @ViewBuilder
    private func actions(_ occurrence: TrainerBlock.Occurrence) -> some View {
        Section("Actions") {
            if occurrence.block.recurrence == nil {
                Button("Edit Blackout") { editing = true; error = nil }
                Button("Remove Blackout", role: .destructive) { removal = .single }
            } else {
                Button("Edit This and Future Repeats") { editing = true; error = nil }
                Button("Skip This Blackout", role: .destructive) { removal = .occurrence }
                Button("End This and Future Repeats", role: .destructive) { removal = .future }
            }
        }
        .disabled(current == nil || working || finished)
    }

    private func impactRows(_ impact: BlackoutImpact, resolving: Bool) -> some View {
        let rows = (impact.bookings.map(ImpactedVisit.booking) + impact.proposals.map(ImpactedVisit.proposal)).sorted {
            ($0.time?.start ?? .distantPast, $0.id.uuidString) < ($1.time?.start ?? .distantPast, $1.id.uuidString)
        }
        return Section {
            if rows.isEmpty { Text("No visits overlap this blackout.").foregroundStyle(.secondary) }
            ForEach(rows) { row in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.name).font(.headline)
                        if let time = row.time { Text(PhoneStandingFormatting.dateTime(time)) }
                        Text(row.status).font(.subheadline).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if resolving { visitMenu(row) }
                }
            }
        } header: {
            Text(resolving ? "Paused Visits" : "Visits This Blackout Will Pause")
        } footer: {
            if !resolving && !rows.isEmpty {
                Text("Paused visits stay on your calendar. Let anyone expecting a visit know you’ll be away.")
            }
            if !impact.proposals.isEmpty { Text("Shows standing appointments in the next 90 days.") }
        }
    }

    private func visitMenu(_ row: ImpactedVisit) -> some View {
        Menu {
            Button("Edit Visit…") { visitAction = .move(row) }
            switch row {
            case .booking(let booking):
                if let heads = current?.bookingRevisions[booking.id] {
                    Button("Cancel Without Charge…", role: .destructive) { visitAction = .cancelBooking(booking, heads) }
                }
            case .proposal(let visit):
                Button("Skip This Visit…") { visitAction = .skip(visit) }
            }
        } label: {
            Label("Actions for \(row.name)", systemImage: "ellipsis.circle").labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
        }
        .accessibilityIdentifier("blackout.visit.\(row.id)")
    }

    private func loadImpact() async {
        guard let occurrence else { return }
        error = nil
        let block = occurrence.block
        do {
            let result = try await practice.reader.read { store in
                guard try store.trainerBlocks().contains(block) else { throw BlackoutError.changed }
                let impact = try store.blackoutImpact(for: block)
                let affected = Set(impact.bookings.map(\.id))
                let revisions = try store.bookingStates().filter { affected.contains($0.id) }
                return CurrentBlackout(impact: impact, bookingRevisions: Dictionary(uniqueKeysWithValues: revisions.map {
                    ($0.id, $0.headIDs.union($0.confirmationIDs))
                }))
            }
            if !Task.isCancelled { current = result }
        } catch {
            if !Task.isCancelled {
                current = nil
                self.error = error is BlackoutError ? PhoneStandingFormatting.error(error) : "Couldn’t check affected visits. Try again."
            }
        }
    }

    private func submit() throws {
        if let review {
            let block = try practice.store.saveBlackout(review)
            finish(block.interval.lowerBound)
        } else {
            let upper = midnight || end == 0 ? 1440 : end
            guard allDay || start < upper else {
                error = "Choose an end time after the start time."
                return
            }
            let last = hasEnd && (allDay || recurrence != nil) ? AppointmentTime.dayKey(lastDate, in: practice.calendar) : nil
            let block = try TrainerBlock(id: operationID, civilDate: AppointmentTime.dayKey(date, in: practice.calendar),
                localMinutes: allDay ? 0..<1440 : start..<upper, zone: practice.store.timeZone,
                title: title, lastDate: last, recurrence: recurrence)
            review = try practice.store.previewBlackout(block, replacing: occurrence)
        }
    }

    private func remove(_ choice: Removal) throws {
        guard let occurrence else { return }
        try practice.store.removeBlackout(occurrence, future: choice == .future)
        finish(occurrence.interval.lowerBound)
    }

    private func dateLabel(_ date: Date) -> String {
        var format = Date.FormatStyle(date: .abbreviated, time: .omitted)
        format.timeZone = practice.store.timeZone
        return date.formatted(format)
    }

    private func timeRange(_ block: TrainerBlock) -> String {
        var format = Date.FormatStyle(date: .omitted, time: .shortened)
        format.timeZone = block.zone
        let start = block.interval.lowerBound.formatted(format)
        let end = block.interval.upperBound.formatted(format)
        return block.localMinutes.upperBound == 1440 ? "\(start) to midnight" : "\(start) – \(end)"
    }

    private func goBack() {
        if review != nil { review = nil; error = nil }
        else if editing && occurrence != nil { editing = false; error = nil }
        else { dismiss() }
    }

    private func visitChanged(_ change: PhoneStandingChange) {
        reload += 1
        onVisitChange(change)
    }

    private func finish(_ date: Date) {
        finished = true
        onSave(date)
        dismiss()
    }

    private func perform(_ work: () throws -> Void) {
        guard !working, !finished else { return }
        working = true
        defer { working = false }
        do { error = nil; try work() }
        catch BlackoutError.changed {
            operationID = UUID()
            review = nil
            error = "The blackout or affected visits changed. Review the calendar again."
        } catch BlackoutError.startsBeforeSelectedDate {
            error = "Choose the selected date or a later first date."
        } catch {
            self.error = PhoneStandingFormatting.error(error)
        }
    }
}

private struct PhoneBlackoutCancellationReview: View {
    let practice: PhonePractice
    let booking: Appointment
    let revisionIDs: Set<UUID>
    let onSave: (PhoneStandingChange) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var error: String?
    @State private var saving = false
    @State private var saved = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("Cancel Without Charge?")
                        .font(.title2.bold())
                        .accessibilityAddTraits(.isHeader)
                    Text(booking.displayName).font(.headline)
                    Text(PhoneStandingFormatting.dateTime(booking.time))
                } footer: {
                    Text("Cancelling this visit keeps the session balance the same.")
                }
                if let error { Text(error).accessibilityIdentifier("blackout.cancellation.error") }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Keep Visit", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cancel Visit", role: .destructive) { save() }
                        .disabled(saving || saved)
                        .accessibilityIdentifier("blackout.cancellation.save")
                }
            }
        }
    }

    private func save() {
        guard !saving, !saved else { return }
        saving = true
        defer { saving = false }
        do {
            var receipt: PhoneStandingChange.Receipt?
            try practice.store.cancelUnrecordedBooking(booking, expectedRevisionIDs: revisionIDs, reason: "Time blocked",
                                                      requiringBlackout: true) { receipt = .booking($0) }
            saved = true
            onSave(PhoneStandingChange(title: "Cancel Visit", date: booking.time.start, visitID: nil, receipt: receipt))
            dismiss()
        } catch {
            self.error = PhoneStandingFormatting.error(error)
        }
    }
}
