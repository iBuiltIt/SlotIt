import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneStandingRepeatFields: View {
    @Binding var recurrence: StandingRecurrence?
    let date: Date
    let calendar: Calendar
    var allowsNever = false

    private enum Choice: Hashable {
        case preset(StandingRecurrence?)
        case custom
    }

    var body: some View {
        Picker("Repeats", selection: choice) {
            if allowsNever { Text("Never").tag(Choice.preset(nil)) }
            Text("Daily").tag(Choice.preset(.daily))
            Text("Weekdays").tag(Choice.preset(.weekdays))
            Text("Weekends").tag(Choice.preset(.weekends))
            Text("Weekly").tag(Choice.preset(.weekly))
            Text("Biweekly").tag(Choice.preset(.everyOtherWeek))
            Text("Monthly").tag(Choice.preset(.monthlyDate))
            Text("Every 3 Months").tag(Choice.preset(.everyThreeMonths))
            Text("Every 6 Months").tag(Choice.preset(.everySixMonths))
            Text("Yearly").tag(Choice.preset(.yearly))
            Text("Custom…").tag(Choice.custom)
        }
        .pickerStyle(.navigationLink)
        .accessibilityIdentifier("standing.repeat")

        if recurrence == .monthlyDate || recurrence == .monthlyWeekday {
            Picker("Repeat by", selection: $recurrence) {
                Text("Date of the Month").tag(Optional(StandingRecurrence.monthlyDate))
                Text("Weekday of the Month").tag(Optional(StandingRecurrence.monthlyWeekday))
            }
        } else if case .customWeekly(let rule)? = recurrence {
            customFields(rule)
        }

        if let recurrence {
            if recurrence.acceptsFirstDate(date, calendar: calendar) {
                Text(recurrence.label(for: date, calendar: calendar)).foregroundStyle(.secondary)
                if let skipped = skippedDateMessage(recurrence) { Text(skipped).foregroundStyle(.secondary) }
            } else {
                Text(firstDateMessage(recurrence)).foregroundStyle(.secondary)
            }
        }
    }

    private var choice: Binding<Choice> {
        Binding(get: {
            if case .customWeekly? = recurrence { return .custom }
            return .preset(recurrence == .monthlyWeekday ? .monthlyDate : recurrence)
        }, set: { choice in
            switch choice {
            case .preset(let preset):
                if preset != .monthlyDate || recurrence != .monthlyWeekday { recurrence = preset }
            case .custom:
                if case .customWeekly? = recurrence { return }
                setCustom(weeks: 1, weekdays: [calendar.component(.weekday, from: date)])
            }
        })
    }

    private func customFields(_ rule: CustomWeeklyRepeat) -> some View {
        let selected = Set(rule.weekdays)
        return Group {
            Stepper(value: Binding(get: { rule.weeks }, set: { setCustom(weeks: $0, weekdays: selected) }),
                    in: 1...CustomWeeklyRepeat.maximumWeeks) {
                Text(rule.weeks == 1 ? "Every week" : "Every \(rule.weeks) weeks")
            }
            ForEach(1...7, id: \.self) { weekday in
                Toggle(calendar.weekdaySymbols[weekday - 1], isOn: Binding(get: { selected.contains(weekday) }, set: { included in
                    var weekdays = selected
                    if included { weekdays.insert(weekday) }
                    else { weekdays.remove(weekday) }
                    setCustom(weeks: rule.weeks, weekdays: weekdays)
                }))
                .disabled(selected.count == 1 && selected.contains(weekday))
                .accessibilityIdentifier("standing.repeat.weekday.\(weekday)")
            }
        }
    }

    private func setCustom(weeks: Int, weekdays: Set<Int>) {
        if let repeatRule = CustomWeeklyRepeat(weeks: weeks, weekdays: weekdays) {
            recurrence = .customWeekly(repeatRule)
        }
    }

    private func firstDateMessage(_ recurrence: StandingRecurrence) -> String {
        switch recurrence {
        case .weekdays: "Choose a first date from Monday through Friday."
        case .weekends: "Choose a Saturday or Sunday for the first date."
        default: "Choose a first date on one of the selected days."
        }
    }

    private func skippedDateMessage(_ recurrence: StandingRecurrence) -> String? {
        let parts = calendar.dateComponents([.month, .day], from: date)
        guard let day = parts.day, day >= 29 else { return nil }
        switch recurrence {
        case .monthlyDate, .everyThreeMonths, .everySixMonths: return "Skips months without this date."
        case .monthlyWeekday: return "Skips months without a fifth occurrence of this weekday."
        case .yearly where parts.month == 2: return "Repeats in leap years."
        default: return nil
        }
    }
}

struct PhoneStandingClockField: View {
    let title: String
    @Binding var minute: Int

    private static let clockCalendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar
    }()

    var body: some View {
        DatePicker(title, selection: Binding(get: {
            Date(timeIntervalSince1970: TimeInterval(minute * 60))
        }, set: { date in
            let parts = Self.clockCalendar.dateComponents([.hour, .minute], from: date)
            minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        }), displayedComponents: .hourAndMinute)
        .environment(\.calendar, Self.clockCalendar)
        .environment(\.timeZone, .gmt)
    }
}

struct PhoneStandingChange {
    enum Receipt {
        case standing(StandingEditReceipt)
        case booking(BookingEditReceipt)
    }

    let title: String
    let date: Date
    let visitID: UUID?
    let receipt: Receipt?

    static func saveMove(_ preview: BookingMovePreview, in store: PracticeStore,
                         acceptingSameDayVisits: Bool = false) throws -> Self {
        guard let booking = preview.changes.first?.appointment else { throw BookingError.appointmentChanged }
        var receipt: Receipt?
        _ = try store.saveBookingMove(preview, acceptingSameDayVisits: acceptingSameDayVisits) { receipt = .booking($0) }
        return Self(title: "Move Visit", date: booking.time.start, visitID: booking.id, receipt: receipt)
    }
}

enum PhoneStandingFormatting {
    static func occurrence(_ visit: StandingVisit) -> String {
        if let time = visit.time { return dateTime(time) }
        let zone = visit.slot.firstTime.zone
        guard let date = try? AppointmentTime(civilDate: visit.civilDate, minuteOfDay: 720, zone: zone, duration: 1)
        else { return visit.civilDate }
        return date.start.formatted(Date.FormatStyle(date: .complete, time: .omitted, timeZone: zone))
    }

    static func dateTime(_ time: AppointmentTime) -> String {
        var format = Date.FormatStyle(date: .abbreviated, time: .shortened)
        format.timeZone = time.zone
        return time.start.formatted(format)
    }

    static func duration(_ text: String) -> Int? {
        let input = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let digits = input.compactMap(\.wholeNumberValue)
        guard digits.count == input.count, digits.allSatisfy({ (0...9).contains($0) }),
              let duration = Int(digits.map(String.init).joined()), (1...1440).contains(duration) else { return nil }
        return duration
    }

    static func error(_ error: any Error) -> String {
        switch error {
        case ScheduleError.overlap(let client), ScheduleError.standingOverlap(let client):
            "This overlaps a visit for \(client). Choose a different time."
        case ScheduleError.outsideClientAvailability:
            "A client is unavailable then. Choose a different time."
        case ScheduleError.trainerBlocked:
            "This time is blocked. Choose a different time."
        case ScheduleError.clientUnavailable, ScheduleError.clientInactive:
            "A client is unavailable on that date. Choose another date."
        case ScheduleError.invalidDuration:
            "Enter a duration from 1 to 1,440 minutes."
        case ScheduleError.invalidTime:
            "Check the date and time. This time might be unavailable on the selected date."
        case BookingError.confirmedVisitLocked:
            "A visit has a locked time. Unlock it before moving it."
        case BookingError.visitHasRecordedOutcome:
            "A visit has recorded attendance. Review it before changing the visit."
        case BookingError.repeatConversionAlreadyStarted:
            "You can change whether a visit repeats before it starts."
        case BookingError.standingRevisionDate:
            "Choose a new first date after the earlier repeats."
        case BookingError.standingRevisionUnchanged:
            "Change the date, time, or repeat pattern before saving."
        case BookingError.unresolvedConflict:
            "A visit has competing edits. Review those edits before continuing."
        case BookingError.appointmentChanged, ScheduleError.appointmentUnavailable, ScheduleError.standingVisitUnavailable,
             BlackoutError.changed:
            "The schedule changed. Close this review and open it again."
        default:
            "Couldn’t save the schedule. Try again."
        }
    }
}
