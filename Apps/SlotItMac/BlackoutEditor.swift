import SwiftUI
import SlotItDomain
import SlotItStore

enum BlackoutVisit: Identifiable {
    case booking(Appointment)
    case proposal(StandingVisit)

    var id: UUID {
        switch self {
        case .booking(let booking): booking.id
        case .proposal(let visit): visit.id
        }
    }

    var time: AppointmentTime? {
        switch self {
        case .booking(let booking): booking.time
        case .proposal(let visit): visit.time
        }
    }
}

struct BlackoutPresentation: Identifiable {
    let id = UUID()
    let day: Date
    var startMinute = 9 * 60
    var occurrence: TrainerBlock.Occurrence?
}

struct BlackoutEditor: View {
    let practice: CalendarPractice
    let presentation: BlackoutPresentation
    let didSave: (Date) -> Void
    let moveVisit: (BlackoutVisit) -> Void
    let cancelVisit: (BlackoutVisit) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var editing: Bool
    @State private var preview: BlackoutPreview?
    @State private var impact: BlackoutImpact?
    @State private var title: String
    @State private var day: Date
    @State private var endDate: Date
    @State private var startTime: String
    @State private var endTime: String
    @State private var allDay: Bool
    @State private var hasEnd: Bool
    @State private var recurrence: StandingRecurrence?
    @State private var removal: Removal?
    @State private var error: String?
    @State private var operationID = UUID()

    private enum Removal: String, Identifiable {
        case single = "Remove Blackout"
        case occurrence = "Skip This Blackout"
        case future = "End This and Future Repeats"

        var id: Self { self }
    }

    init(practice: CalendarPractice, presentation: BlackoutPresentation, didSave: @escaping (Date) -> Void,
         moveVisit: @escaping (BlackoutVisit) -> Void, cancelVisit: @escaping (BlackoutVisit) -> Void) {
        self.practice = practice
        self.presentation = presentation
        self.didSave = didSave
        self.moveVisit = moveVisit
        self.cancelVisit = cancelVisit
        let block = presentation.occurrence?.block
        let originalDay = block.flatMap { item in
            item.recurrence == nil ? item.interval.lowerBound : presentation.occurrence?.interval.lowerBound
        } ?? presentation.day
        _editing = State(initialValue: block == nil)
        _title = State(initialValue: block?.title ?? "")
        _day = State(initialValue: originalDay)
        _endDate = State(initialValue: block?.lastDate.flatMap { key in
            (try? AppointmentTime(civilDate: key, minuteOfDay: 720, zone: practice.store.timeZone, duration: 1))?.start
        } ?? originalDay)
        let start = block?.localMinutes.lowerBound ?? min(presentation.startMinute, 1439)
        _startTime = State(initialValue: Self.clock(start))
        _endTime = State(initialValue: Self.clock(block?.localMinutes.upperBound ?? min(start + 60, 1440)))
        _allDay = State(initialValue: block?.isAllDay ?? false)
        _hasEnd = State(initialValue: block?.lastDate != nil)
        _recurrence = State(initialValue: block?.recurrence)
    }

    var body: some View {
        Group {
            if let preview {
                review(preview)
            } else if editing {
                fields
            } else if let occurrence = presentation.occurrence {
                details(occurrence)
            }
        }
        .padding(22)
        .frame(width: 500)
        .task {
            if let block = presentation.occurrence?.block {
                perform { impact = try practice.store.blackoutImpact(for: block) }
            }
        }
        .confirmationDialog(removal?.rawValue ?? "", isPresented: Binding(
            get: { removal != nil }, set: { if !$0 { removal = nil } }
        ), titleVisibility: .visible, presenting: removal) { action in
            Button(action.rawValue, role: .destructive) {
                guard let occurrence = presentation.occurrence else { return }
                perform {
                    try practice.removeBlackout(occurrence, future: action == .future)
                    dismiss()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("Eligible visits can return to their usual time. Saved moves and cancellations stay in place.")
        }
        .saveError($error)
    }

    private var fields: some View {
        VStack(alignment: .leading, spacing: 16) {
            heading(presentation.occurrence == nil ? "Block Time" : "Edit Blackout")
            Form {
                TextField("Title", text: $title, prompt: Text("Optional"))
                DatePicker(recurrence == nil ? "Date" : "First date", selection: $day, displayedComponents: .date)
                Toggle("All Day", isOn: $allDay)
                if !allDay {
                    TextField("Start time", text: $startTime, prompt: Text("e.g. 1 pm")).monospacedDigit()
                    TextField("End time", text: $endTime, prompt: Text("e.g. 2 pm")).monospacedDigit()
                }
                Picker("Repeats", selection: $recurrence) {
                    Text("Never").tag(StandingRecurrence?.none)
                    Text("Every Week").tag(Optional(StandingRecurrence.weekly))
                    Text("Every 2 Weeks").tag(Optional(StandingRecurrence.everyOtherWeek))
                    Text("Monthly on This Date").tag(Optional(StandingRecurrence.monthlyDate))
                    Text("Monthly on This Weekday").tag(Optional(StandingRecurrence.monthlyWeekday))
                }
                if recurrence != nil || allDay {
                    Toggle(recurrence == nil ? "Multiple days" : "End on a date", isOn: $hasEnd)
                    if hasEnd { DatePicker("Last date", selection: $endDate, in: firstDay..., displayedComponents: .date) }
                }
            }
            if let recurrence {
                Text(recurrence.label(for: day, calendar: practice.calendar)).foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Review Blackout") { perform(prepareReview) }.keyboardShortcut(.defaultAction)
            }
        }
        .onChange(of: day) { if endDate < firstDay { endDate = firstDay } }
    }

    private func review(_ preview: BlackoutPreview) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            heading("Review Blackout")
            Text(preview.block.displayName).fontWeight(.medium)
            Text(scheduleLabel(for: preview.block, day: preview.block.interval.lowerBound)).foregroundStyle(.secondary)
            impactList(preview.impact, resolving: false)
            HStack {
                Button("Back") { self.preview = nil }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Save Blackout") {
                    perform {
                        let block = try practice.saveBlackout(preview)
                        didSave(block.interval.lowerBound)
                        dismiss()
                    }
                }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func details(_ occurrence: TrainerBlock.Occurrence) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            heading(occurrence.block.displayName)
            Text(scheduleLabel(for: occurrence.block, day: occurrence.interval.lowerBound)).foregroundStyle(.secondary)
            if let impact { impactList(impact, resolving: true) }
            HStack {
                if occurrence.block.recurrence == nil {
                    Button("Remove Blackout…", role: .destructive) { removal = .single }
                    Button("Edit Blackout…") { editing = true }
                } else {
                    Menu("Actions") {
                        Button("Edit This and Future Repeats…") { editing = true }
                        Button("Skip This Blackout…") { removal = .occurrence }
                        Button("End This and Future Repeats…") { removal = .future }
                    }
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
    }

    private func heading(_ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.headline).accessibilityAddTraits(.isHeader)
            PracticeTimeZoneLabel()
        }
    }

    @ViewBuilder
    private func impactList(_ impact: BlackoutImpact, resolving: Bool) -> some View {
        if impact.bookings.isEmpty && impact.proposals.isEmpty {
            Text("No visits need a new time.").foregroundStyle(.secondary)
        } else {
            let count = impact.bookings.count
            let repeats = impact.proposals.count
            let affected = count + repeats
            let rows = (impact.bookings.map(BlackoutVisit.booking) + impact.proposals.map(BlackoutVisit.proposal))
                .sorted { ($0.time?.start ?? .distantPast, $0.id.uuidString) < ($1.time?.start ?? .distantPast, $1.id.uuidString) }
            Text(affected == 1 ? "1 visit needs a new time." : "\(affected) visits need a new time.")
            if !impact.proposals.isEmpty {
                Text("Standing repeats shown for the next 90 days.").font(.caption).foregroundStyle(.secondary)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rows) { row in
                        switch row {
                        case .booking(let booking):
                            impactRow(booking.displayName, time: booking.time, kind: "Booked", visit: row, resolving: resolving)
                        case .proposal(let visit):
                            if let time = visit.time {
                                impactRow(visit.slot.displayName, time: time, kind: "Standing repeat", visit: row, resolving: resolving)
                            }
                        }
                    }
                }
                .padding(.trailing, 12)
            }
            .frame(height: CGFloat(min(6, count + repeats)) * 46)
            if !resolving && count > 0 {
                Text("Booked visits stay on the calendar until you move or cancel them.")
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func impactRow(_ name: String, time: AppointmentTime, kind: String,
                           visit: BlackoutVisit, resolving: Bool) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(name).fontWeight(.medium)
                Text("\(dayLabel(time.start)), \(time.start.formatted(format.hour().minute())) · \(kind)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if resolving {
                Menu("Actions") {
                    Button("Move Visit…") { moveVisit(visit); dismiss() }
                    switch visit {
                    case .booking: Button("Cancel Without Charge…") { cancelVisit(visit); dismiss() }
                    case .proposal: Button("Skip This Visit…") { cancelVisit(visit); dismiss() }
                    }
                }
                .menuStyle(.borderlessButton)
                .accessibilityLabel("Actions for \(name) on \(dayLabel(time.start))")
            }
        }
        .frame(minHeight: 38)
    }

    private var firstDay: Date { practice.calendar.startOfDay(for: day) }

    private var format: Date.FormatStyle {
        Date.FormatStyle(calendar: practice.calendar, timeZone: practice.store.timeZone)
    }

    private func dayLabel(_ date: Date) -> String {
        date.formatted(format.weekday(.abbreviated).month(.abbreviated).day().year())
    }

    private func scheduleLabel(for block: TrainerBlock, day: Date) -> String {
        let time = block.isAllDay ? "All day" : "\(Self.clock(block.localMinutes.lowerBound))–\(Self.clock(block.localMinutes.upperBound))"
        var parts = [dayLabel(block.recurrence == nil ? block.interval.lowerBound : day), time]
        if let recurrence = block.recurrence {
            parts.append(recurrence.label(for: block.interval.lowerBound, calendar: practice.calendar))
        }
        if let last = block.effectiveLastDate, let end = try? AppointmentTime(civilDate: last, minuteOfDay: 720,
                                                                     zone: practice.store.timeZone, duration: 1) {
            parts.append("Through \(dayLabel(end.start))")
        }
        return parts.joined(separator: " · ")
    }

    private static func clock(_ minute: Int) -> String {
        minute == 1440 ? "24:00" : String(format: "%02d:%02d", minute / 60, minute % 60)
    }

    private func prepareReview() throws {
        let minutes: Range<Int>
        if allDay {
            minutes = 0..<1440
        } else {
            guard let start = AppointmentTime.parseClockMinute(startTime),
                  var end = endTime.trimmingCharacters(in: .whitespaces) == "24:00" ? 1440 : AppointmentTime.parseClockMinute(endTime)
            else {
                error = "Enter a start and end time like 9 am or 16:30."
                return
            }
            if end == 0 && start > 0 { end = 1440 }
            guard end > start else {
                error = "Choose an end time after the start time."
                return
            }
            minutes = start..<end
            startTime = Self.clock(start)
            endTime = Self.clock(end)
        }
        let last = hasEnd && (allDay || recurrence != nil) ? AppointmentTime.dayKey(endDate, in: practice.calendar) : nil
        let block = try TrainerBlock(id: operationID, civilDate: AppointmentTime.dayKey(day, in: practice.calendar),
                                     localMinutes: minutes, zone: practice.store.timeZone,
                                     title: title, lastDate: last, recurrence: recurrence)
        preview = try practice.store.previewBlackout(block, replacing: presentation.occurrence)
    }

    private func perform(_ action: () throws -> Void) {
        do { try action() }
        catch {
            if error as? BlackoutError == .changed {
                operationID = UUID()
                preview = nil
            }
            self.error = saveMessage(error)
        }
    }
}

struct BlackoutCancellationSheet: View {
    let appointment: Appointment
    let save: () throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Cancel Without Charge?").font(.headline).accessibilityAddTraits(.isHeader)
            let format = Date.FormatStyle(timeZone: appointment.time.zone)
                .weekday(.wide).month(.abbreviated).day().hour().minute()
            Text("Cancel \(appointment.displayName)’s visit on \(appointment.time.start.formatted(format)). Their session balance stays the same.")
            HStack {
                Spacer()
                Button("Keep Visit", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Cancel Without Charge", role: .destructive) {
                    do { try save(); dismiss() }
                    catch { self.error = saveMessage(error) }
                }
            }
        }
        .padding(22)
        .frame(width: 400)
        .saveError($error)
    }
}
