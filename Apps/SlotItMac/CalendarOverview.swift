import SwiftUI
import SlotItDomain

enum CalendarDisplayMode: String, CaseIterable {
    case day = "Day"
    case week = "Week"
    case month = "Month"
    case year = "Year"

    var pageUnit: Calendar.Component {
        switch self {
        case .day: .day
        case .week: .weekOfYear
        case .month: .month
        case .year: .year
        }
    }
}

struct CalendarWeek {
    let calendar: Calendar
    let dates: [Date]

    init?(containing date: Date, calendar: Calendar) {
        var sundayFirst = calendar
        sundayFirst.firstWeekday = 1
        self.calendar = sundayFirst
        guard let start = sundayFirst.dateInterval(of: .weekOfYear, for: date)?.start else { return nil }
        dates = (0..<7).compactMap { sundayFirst.date(byAdding: .day, value: $0, to: start) }
    }

    var title: String {
        guard let start = dates.first, let end = dates.last else { return "" }
        let formatter = DateIntervalFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.dateTemplate = "MMMdyyyy"
        return formatter.string(from: start, to: end)
    }
}

struct CalendarMonth {
    let calendar: Calendar
    let start: Date
    let weeks: [[Date?]]

    init?(containing date: Date, calendar: Calendar) {
        var sundayFirst = calendar
        sundayFirst.firstWeekday = 1
        guard let interval = sundayFirst.dateInterval(of: .month, for: date),
              let range = sundayFirst.range(of: .day, in: .month, for: date) else { return nil }
        self.calendar = sundayFirst
        start = interval.start
        let leadingDays = sundayFirst.component(.weekday, from: start) - 1
        let weekCount = (leadingDays + range.count + 6) / 7
        weeks = (0..<weekCount).map { week in
            (0..<7).map { weekday in
                let offset = week * 7 + weekday - leadingDays
                guard (0..<range.count).contains(offset) else { return nil }
                return sundayFirst.date(byAdding: .day, value: offset, to: interval.start)
            }
        }
    }

    var title: String {
        start.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).month(.wide).year())
    }
}

enum CalendarAppointmentStyle {
    static let repeatColor = NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0.74, green: 0.60, blue: 0.99, alpha: 1)
        }
        return NSColor(srgbRed: 0.46, green: 0.27, blue: 0.78, alpha: 1)
    }

    static func color(repeating: Bool) -> NSColor {
        repeating ? repeatColor : .systemBlue
    }
}

struct CalendarCurrentTimeMarker: View {
    static let tint = Color(red: 0.78, green: 0.13, blue: 0.20)
    static let height: CGFloat = 18

    let time: String
    var labelWidth: CGFloat? = nil

    var body: some View {
        HStack(spacing: 5) {
            Text(time)
                .font(.caption2.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .padding(.horizontal, 2)
                .background(.background, in: .rect(cornerRadius: 3))
                .frame(width: labelWidth.map { $0 - 8 }, alignment: .trailing)
            HStack(spacing: 2) {
                Circle().fill(Self.tint).frame(width: 6, height: 6)
                GeometryReader { geometry in
                    Path { path in
                        path.move(to: CGPoint(x: 0.5, y: 1))
                        path.addLine(to: CGPoint(x: geometry.size.width, y: 1))
                    }
                    .stroke(Self.tint.opacity(0.48), style: StrokeStyle(lineWidth: 1, lineCap: .round, dash: [1, 3]))
                }
                .frame(height: 2)
                .clipped()
            }
        }
        .frame(height: Self.height)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Current time, \(time)")
    }
}

struct CalendarDateNumber: View {
    let number: String
    let isToday: Bool
    let diameter: CGFloat

    var body: some View {
        Text(number)
            .foregroundStyle(isToday ? Color.white : .primary)
            .frame(width: diameter, height: diameter)
            .background {
                if isToday { Circle().fill(CalendarCurrentTimeMarker.tint) }
            }
    }
}

struct CalendarRepeatIcon: View {
    var body: some View {
        Image(systemName: "repeat")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(Color(nsColor: CalendarAppointmentStyle.repeatColor))
            .fixedSize()
            .accessibilityHidden(true)
    }
}

extension CalendarPractice {
    func appointments(on day: Date) -> [Appointment] {
        guard let interval = calendar.dateInterval(of: .day, for: day) else { return [] }
        return appointments.filter { $0.time.start < interval.end && interval.start < $0.time.end }
    }

    func blackouts(on day: Date) -> [TrainerBlock.Occurrence] {
        trainerBlocks.compactMap { $0.occurrence(on: day) }
    }

    func birthdayPeople(on date: Date, included clientIDs: Set<UUID>) -> [ClientBirthday] {
        let day = AppointmentTime.dayKey(date, in: calendar)
        let candidates = clients.map { ClientBirthday.Candidate(client: $0, birthday: clientBirthdays[$0.id]) }
        return ClientBirthday.matching(on: day, candidates: candidates, included: clientIDs)
    }

    func birthdaySessionIDs(primary: [UUID], visitID: UUID) -> [UUID] {
        ClientBirthday.sessionIDs(primary, dropIns: dayAttendeePlans?.dropIns[visitID] ?? [])
    }

    func birthdayPlacement(on date: Date, now: Date, visits: [ClientBirthday.Visit], included clientIDs: Set<UUID>) -> ClientBirthday.Placement {
        guard calendar.isDate(date, inSameDayAs: now) else { return .none }
        return .place(birthdayPeople(on: date, included: clientIDs), on: visits)
    }
}



enum WeekVisitRemoval {
    case booking(Appointment)
    case proposal(StandingVisit)
}

private struct CalendarOverviewAppointment: Identifiable {
    let id: UUID
    let name: String
    let time: AppointmentTime?
    let client: Client
    let group: GroupRoster?
    let isRepeating: Bool
    let isPaused: Bool
    let removal: WeekVisitRemoval

    init(_ appointment: Appointment, isRepeating: Bool, isPaused: Bool) {
        id = appointment.id
        name = appointment.displayName
        time = appointment.time
        client = appointment.client
        group = appointment.group
        self.isRepeating = isRepeating
        self.isPaused = isPaused
        removal = .booking(appointment)
    }

    init(_ visit: StandingVisit, isPaused: Bool) {
        id = visit.id
        name = visit.slot.displayName
        time = visit.time
        client = visit.slot.client
        group = visit.slot.group?.roster
        isRepeating = true
        self.isPaused = isPaused
        removal = .proposal(visit)
    }

    var participantIDs: [UUID] {
        group?.members.map(\.id) ?? [client.id]
    }
}

private struct CalendarOverviewFilter {
    let clientIDs: Set<UUID>

    var isActive: Bool { !clientIDs.isEmpty }

    func matches(_ appointment: CalendarOverviewAppointment) -> Bool {
        ClientViewFilter.includes(appointment.participantIDs, selected: clientIDs)
    }
}

private struct CalendarOverviewDay: Identifiable {
    let date: Date
    let appointments: [CalendarOverviewAppointment]
    let blackouts: [TrainerBlock.Occurrence]

    var id: Date { date }

    var weekEntries: [CalendarWeekEntry] {
        let timed = blackouts.filter { !$0.block.isAllDay }
        return (appointments.map(CalendarWeekEntry.appointment) + timed.map(CalendarWeekEntry.blackout)).sorted {
            if $0.start != $1.start { return $0.start < $1.start }
            // Keep the existing appointment order when times match.
            return $0.id.uuid.uuidString < $1.id.uuid.uuidString
        }
    }

    @MainActor
    init(date: Date, practice: CalendarPractice, filter: CalendarOverviewFilter) {
        self.date = date
        let booked = practice.appointments(on: date).map {
            CalendarOverviewAppointment($0, isRepeating: practice.repeatingBookingIDs.contains($0.id),
                                        isPaused: practice.isPausedByBlackout($0))
        }
        let projected = practice.standingVisits(on: date).map { visit in
            let paused = visit.time.map { time in practice.trainerBlocks.contains { $0.overlaps(time) } } ?? false
            return CalendarOverviewAppointment(visit, isPaused: paused)
        }
        appointments = (booked + projected).filter(filter.matches).sorted {
            let left = $0.time?.start ?? .distantFuture
            let right = $1.time?.start ?? .distantFuture
            return left != right ? left < right : $0.id.uuidString < $1.id.uuidString
        }
        blackouts = practice.blackouts(on: date)
    }
}

@MainActor
private func overviewBirthdays(on day: CalendarOverviewDay, now: Date, practice: CalendarPractice,
                               included clientIDs: Set<UUID>) -> ClientBirthday.Placement {
    var visits: [ClientBirthday.Visit] = []
    visits.reserveCapacity(day.appointments.count)
    for appointment in day.appointments {
        visits.append(ClientBirthday.Visit(id: appointment.id, participantIDs: practice.birthdaySessionIDs(
            primary: appointment.participantIDs, visitID: appointment.id)))
    }
    return practice.birthdayPlacement(on: day.date, now: now, visits: visits, included: clientIDs)
}

private enum CalendarWeekEntry: Identifiable {
    enum ID: Hashable {
        case appointment(UUID)
        case blackout(UUID)

        var uuid: UUID {
            switch self {
            case .appointment(let id), .blackout(let id): id
            }
        }
    }

    case appointment(CalendarOverviewAppointment)
    case blackout(TrainerBlock.Occurrence)

    var id: ID {
        switch self {
        case .appointment(let appointment): .appointment(appointment.id)
        case .blackout(let occurrence): .blackout(occurrence.id)
        }
    }

    var start: Date {
        switch self {
        case .appointment(let appointment): appointment.time?.start ?? .distantFuture
        case .blackout(let occurrence): occurrence.interval.lowerBound
        }
    }

    var height: CGFloat {
        switch self {
        case .appointment: CalendarOverviewAppointmentRow.Style.week.height
        case .blackout: CalendarWeekBlackoutRow.height
        }
    }
}

private func calendarOverviewClock(_ calendar: Calendar) -> Date.VerbatimFormatStyle {
    Date.VerbatimFormatStyle(
        format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
        locale: .current, timeZone: calendar.timeZone, calendar: calendar
    )
}

private struct CalendarOverviewAppointmentRow: View {
    enum Style {
        case week, month, monthStacked

        var height: CGFloat {
            switch self {
            case .week: 24
            case .month: 14
            case .monthStacked: 26
            }
        }
    }

    let appointment: CalendarOverviewAppointment
    let calendar: Calendar
    let style: Style
    let selectDay: () -> Void
    let openVisit: () -> Void
    var removeVisit: (() -> Void)? = nil
    var birthday: String? = nil

    var body: some View {
        let time = appointment.time?.start.formatted(calendarOverviewClock(calendar))
        let details = time.map { "\($0), \(appointment.name)" } ?? "\(appointment.name), Needs a new time"
        let label = [details, birthday, appointment.isRepeating ? "Repeating appointment" : nil,
                     appointment.isPaused ? "Paused by blackout" : nil].compactMap { $0 }.joined(separator: ", ")
        let tint = appointment.isPaused ? NSColor.secondaryLabelColor :
            CalendarAppointmentStyle.color(repeating: appointment.isRepeating)
        Group {
            if style == .monthStacked {
                ViewThatFits(in: .horizontal) {
                    inlineRow(time: time).fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 0) {
                        HStack(spacing: 4) {
                            timeLabel(time)
                            visitIcon
                            if let birthday { BirthdaySymbol(phrase: birthday).accessibilityHidden(true) }
                        }
                        Text(appointment.name)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }
            } else {
                inlineRow(time: time)
            }
        }
        .font(style == .week ? .caption : .caption2)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: style.height)
        .background(Color(nsColor: tint).opacity(0.14), in: .rect(cornerRadius: 5))
        .clipped()
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).onEnded { openVisit() }
            .exclusively(before: TapGesture().onEnded { selectDay() }))
        .focusable()
        .onKeyPress(.return) {
            openVisit()
            return .handled
        }
        .help(label)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(label)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction { openVisit() }
        .accessibilityAction(named: Text("Show in Day view")) { openVisit() }
        .accessibilityActions {
            if let removeVisit { Button("Remove This Visit…", action: removeVisit) }
        }
        .contextMenu {
            if let removeVisit { Button("Remove This Visit…", role: .destructive, action: removeVisit) }
        }
    }

    private func inlineRow(time: String?) -> some View {
        HStack(spacing: 4) {
            timeLabel(time)
            visitIcon
            if let birthday { BirthdaySymbol(phrase: birthday).accessibilityHidden(true) }
            Text(appointment.name).lineLimit(1)
        }
    }

    @ViewBuilder
    private var visitIcon: some View {
        if appointment.isPaused {
            Image(systemName: "pause.circle").foregroundStyle(.secondary).accessibilityHidden(true)
        } else if appointment.isRepeating {
            CalendarRepeatIcon()
        }
    }

    @ViewBuilder
    private func timeLabel(_ time: String?) -> some View {
        if let time {
            Text(time).monospacedDigit().foregroundStyle(.secondary).fixedSize()
        } else {
            Image(systemName: "exclamationmark.circle").foregroundStyle(.secondary)
        }
    }
}

enum CalendarBlackoutStyle {
    private static let tint = Color(red: 0.36, green: 0.43, blue: 0.53)
    static let band = tint.opacity(0.22)
    static let label = tint.opacity(0.24)
}

private struct CalendarWeekBlackoutRow: View {
    nonisolated static let height: CGFloat = 38

    let occurrence: TrainerBlock.Occurrence
    let calendar: Calendar

    var body: some View {
        let clock = calendarOverviewClock(calendar)
        let start = occurrence.interval.lowerBound.formatted(clock)
        let end = occurrence.interval.upperBound.formatted(clock)
        let description = "\(occurrence.block.displayName), \(start) to \(end)"
        VStack(alignment: .leading, spacing: 1) {
            Text("\(start)–\(end)")
                .monospacedDigit()
                .minimumScaleFactor(0.8)
            Label(occurrence.block.title ?? "Blocked", systemImage: "lock.fill")
                .font(.caption.weight(.semibold))
                .padding(.horizontal, 3)
                .padding(.vertical, 1)
                .background(CalendarBlackoutStyle.label, in: .rect(cornerRadius: 3))
        }
        .font(.caption)
        .lineLimit(1)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: Self.height)
        .background(CalendarBlackoutStyle.band, in: .rect(cornerRadius: 5))
        .help(description)
        .accessibilityRepresentation { Text(description) }
    }
}

private struct CalendarBlackoutIndicator: View {
    let blackouts: [TrainerBlock.Occurrence]

    var body: some View {
        if !blackouts.isEmpty {
            let titles = blackouts.map(\.block.displayName).joined(separator: ", ")
            Image(systemName: "calendar.badge.minus")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .help(titles)
                .accessibilityLabel("Blackout, \(titles)")
        }
    }
}

struct WeekCalendarView: View {
    let week: CalendarWeek
    let practice: CalendarPractice
    @Binding var selection: Date
    let clientIDs: Set<UUID>
    let openDay: (Date) -> Void
    let openVisit: (UUID, Date) -> Void
    let removeVisit: (WeekVisitRemoval) -> Void

    private let headingHeight: CGFloat = 54
    private let rowSpacing: CGFloat = 3
    private let rowInset: CGFloat = 5

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: week.calendar, timeZone: week.calendar.timeZone)
    }

    var body: some View {
        let filter = CalendarOverviewFilter(clientIDs: clientIDs)
        let days = week.dates.map { CalendarOverviewDay(date: $0, practice: practice, filter: filter) }
        let entriesByDay = Dictionary(uniqueKeysWithValues: days.map { ($0.id, $0.weekEntries) })
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in
                TimelineView(.everyMinute) { context in
                    let today = week.calendar.startOfDay(for: context.date)
                    let rowsHeight = days.map { day in
                        let entries = entriesByDay[day.id, default: []]
                        let hasMarker = day.date == today
                        let hasBirthday = !overviewBirthdays(on: day, now: context.date, practice: practice,
                                                             included: clientIDs).unscheduled.isEmpty
                        let rowCount = entries.count + (hasMarker ? 1 : 0) + (hasBirthday ? 1 : 0)
                        return entries.reduce(hasMarker ? CalendarCurrentTimeMarker.height : 0) { $0 + $1.height }
                            + (hasBirthday ? CalendarWeekBirthdayRow.height : 0)
                            + CGFloat(max(0, rowCount - 1)) * rowSpacing
                    }.max() ?? 0
                    let columnHeight = max(geometry.size.height - headingHeight - 1, rowsHeight + 2 * rowInset)
                    ScrollView {
                        LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                            Section {
                                columns(for: days) { day in
                                    entries(entriesByDay[day.id, default: []], for: day, height: columnHeight,
                                            now: day.date == today ? context.date : nil, clock: context.date)
                                }
                            } header: {
                                VStack(spacing: 0) {
                                    columns(for: days) { day in
                                        heading(for: day, isToday: day.date == today,
                                                birthdays: overviewBirthdays(on: day, now: context.date, practice: practice,
                                                                             included: clientIDs))
                                    }
                                    Rectangle().fill(.quaternary).frame(height: 1)
                                }
                                .background(.background)
                            }
                        }
                    }
                    .scrollBounceBehavior(.basedOnSize)
                    .scrollIndicators(.visible, axes: .vertical)
                    .accessibilityLabel("Week schedule")
                    .id(week.dates.first)
                }
                .background(.background)
                .clipShape(.rect(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.quaternary)
                        .allowsHitTesting(false)
                }
            }
            if filter.isActive, days.allSatisfy({ $0.appointments.isEmpty }) {
                Text("No matching appointments this week.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func columns<Content: View>(for days: [CalendarOverviewDay],
                                        @ViewBuilder content: @escaping (CalendarOverviewDay) -> Content) -> some View {
        HStack(spacing: 0) {
            ForEach(days) { day in
                content(day)
                    .frame(minWidth: 0, maxWidth: .infinity)
                    .contentShape(Rectangle())
                    .gesture(TapGesture(count: 2).onEnded { openDay(day.date) }
                        .exclusively(before: TapGesture().onEnded { selection = day.date }))
                    .overlay(alignment: .leading) {
                        if day.id != days.first?.id {
                            Rectangle().fill(.quaternary).frame(width: 1).allowsHitTesting(false)
                        }
                    }
            }
        }
    }

    private func heading(for day: CalendarOverviewDay, isToday: Bool, birthdays: ClientBirthday.Placement) -> some View {
        let isSelected = week.calendar.isDate(selection, inSameDayAs: day.date)
        let birthday = birthdays.isEmpty ? nil : ClientBirthday.phrase(for: birthdays.people)
        return HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text(day.date.formatted(dateFormat.weekday(.abbreviated)))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                CalendarDateNumber(number: day.date.formatted(dateFormat.day()), isToday: isToday, diameter: 25)
                    .font(.title2.weight(.semibold).monospacedDigit())
            }
            .accessibilityHidden(true)
            Spacer(minLength: 0)
            if let birthday { BirthdaySymbol(phrase: birthday) }
            CalendarBlackoutIndicator(blackouts: day.blackouts)
        }
        .frame(height: headingHeight)
        .padding(.horizontal, 8)
        .background(isSelected ? Color.accentColor.opacity(0.14) : Color.secondary.opacity(0.06))
        .focusable()
        .onKeyPress(.return) {
            openDay(day.date)
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(day.date.formatted(dateFormat.weekday(.wide).month(.wide).day().year()))
        .accessibilityValue(isToday ? "Today" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: Text("Open in Day view")) { openDay(day.date) }
    }

    private func entries(_ entries: [CalendarWeekEntry], for day: CalendarOverviewDay, height: CGFloat,
                         now: Date?, clock: Date) -> some View {
        let birthdays = overviewBirthdays(on: day, now: clock, practice: practice, included: clientIDs)
        let nextEntry = now.flatMap { clock in entries.first { $0.start > clock }?.id }
        return VStack(alignment: .leading, spacing: rowSpacing) {
            if !birthdays.unscheduled.isEmpty {
                CalendarWeekBirthdayRow(phrase: ClientBirthday.phrase(for: birthdays.unscheduled))
            }
            ForEach(entries) { entry in
                if let now, entry.id == nextEntry {
                    CalendarCurrentTimeMarker(time: now.formatted(calendarOverviewClock(week.calendar)))
                }
                switch entry {
                case .appointment(let appointment):
                    let canRemove = appointment.time != nil && practice.visitAttendance[appointment.id] == nil
                    CalendarOverviewAppointmentRow(appointment: appointment, calendar: week.calendar, style: .week,
                                                   selectDay: { selection = day.date },
                                                   openVisit: { openVisit(appointment.id, day.date) },
                                                   removeVisit: canRemove ? { removeVisit(appointment.removal) } : nil,
                                                   birthday: birthdays.phrase(for: appointment.id))
                case .blackout(let occurrence):
                    CalendarWeekBlackoutRow(occurrence: occurrence, calendar: week.calendar)
                }
            }
            if let now, nextEntry == nil {
                CalendarCurrentTimeMarker(time: now.formatted(calendarOverviewClock(week.calendar)))
            }
        }
        .padding(rowInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: height, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Schedule for \(day.date.formatted(dateFormat.weekday(.wide).month(.wide).day()))")
        .accessibilityHidden(entries.isEmpty && now == nil && birthdays.unscheduled.isEmpty)
    }
}

private struct CalendarWeekBirthdayRow: View {
    nonisolated static let height: CGFloat = 36

    let phrase: String

    var body: some View {
        BirthdayBanner(phrase: phrase)
            .frame(maxWidth: .infinity, minHeight: Self.height, maxHeight: Self.height, alignment: .leading)
    }
}

struct MonthCalendarView: View {
    let month: CalendarMonth
    let practice: CalendarPractice
    @Binding var selection: Date
    let clientIDs: Set<UUID>
    let openDay: (Date) -> Void
    let openVisit: (UUID, Date) -> Void

    private let weekdayHeight: CGFloat = 26
    private let dateHeight: CGFloat = 18
    private let verticalInset: CGFloat = 3
    private let rowSpacing: CGFloat = 2

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: month.calendar, timeZone: month.calendar.timeZone)
    }

    var body: some View {
        let filter = CalendarOverviewFilter(clientIDs: clientIDs)
        let weeks = month.weeks.map { week in
            week.map { date in date.map { CalendarOverviewDay(date: $0, practice: practice, filter: filter) } }
        }
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in
                let width = geometry.size.width / 7
                let height = max(0, (geometry.size.height - weekdayHeight) / CGFloat(weeks.count))
                TimelineView(.everyMinute) { context in
                    grid(weeks: weeks, width: width, height: height, now: context.date)
                }
            }
            .background(.background)
            .clipShape(.rect(cornerRadius: 10))
            .overlay {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(.quaternary)
                    .allowsHitTesting(false)
            }
            if filter.isActive, weeks.joined().allSatisfy({ $0?.appointments.isEmpty ?? true }) {
                Text("No matching appointments this month.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
    }

    private func grid(weeks: [[CalendarOverviewDay?]], width: CGFloat, height: CGFloat, now: Date) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(month.calendar.shortStandaloneWeekdaySymbols, id: \.self) { weekday in
                    Text(weekday)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: width, height: weekdayHeight)
                }
            }
            .background(Color.secondary.opacity(0.06))
            .accessibilityHidden(true)
            ForEach(weeks.indices, id: \.self) { week in
                HStack(spacing: 0) {
                    ForEach(weeks[week].indices, id: \.self) { column in
                        Group {
                            if let day = weeks[week][column] {
                                cell(for: day, width: width, height: height, now: now).id(day.id)
                            } else {
                                Color.secondary.opacity(0.05).frame(width: width, height: height)
                            }
                        }
                        .overlay(alignment: .leading) {
                            if column > 0 {
                                Rectangle().fill(.quaternary).frame(width: 1).allowsHitTesting(false)
                            }
                        }
                    }
                }
                .overlay(alignment: .top) {
                    Rectangle().fill(.quaternary).frame(height: 1).allowsHitTesting(false)
                }
            }
        }
    }

    private func cell(for day: CalendarOverviewDay, width: CGFloat, height: CGFloat, now: Date) -> some View {
        let isSelected = month.calendar.isDate(selection, inSameDayAs: day.date)
        let isToday = month.calendar.isDate(now, inSameDayAs: day.date)
        let count = day.appointments.count
        let availableHeight = max(0, height - dateHeight - 2 * verticalInset)
        let stackedHeight = CalendarOverviewAppointmentRow.Style.monthStacked.height
        let style: CalendarOverviewAppointmentRow.Style = CGFloat(count) * (stackedHeight + rowSpacing) <= availableHeight
            ? .monthStacked : .month
        let capacity = Int(availableHeight / (style.height + rowSpacing))
        let overflows = count > capacity
        let candidates = overflows && isToday ? day.appointments.filter { appointment in
            appointment.time.map { $0.end > now } ?? false
        } : day.appointments
        let birthdays = overviewBirthdays(on: day, now: now, practice: practice, included: clientIDs)
        return VStack(alignment: .leading, spacing: rowSpacing) {
            heading(for: day, isToday: isToday, isSelected: isSelected, appointmentCount: overflows ? count : 0,
                    birthdays: birthdays)
            ForEach(candidates.prefix(capacity)) { appointment in
                CalendarOverviewAppointmentRow(appointment: appointment, calendar: month.calendar, style: style,
                                               selectDay: { selection = day.date },
                                               openVisit: { openVisit(appointment.id, day.date) },
                                               birthday: birthdays.phrase(for: appointment.id))
            }
        }
        .padding(.horizontal, 5)
        .padding(.vertical, verticalInset)
        .frame(width: width, height: height, alignment: .topLeading)
        .background(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
        .contentShape(Rectangle())
        .gesture(TapGesture(count: 2).onEnded { openDay(day.date) }
            .exclusively(before: TapGesture().onEnded { selection = day.date }))
        .accessibilityElement(children: .contain)
    }

    private func heading(for day: CalendarOverviewDay, isToday: Bool, isSelected: Bool, appointmentCount: Int,
                         birthdays: ClientBirthday.Placement) -> some View {
        HStack(spacing: 4) {
            CalendarDateNumber(number: day.date.formatted(dateFormat.day()), isToday: isToday, diameter: dateHeight)
                .font(.callout.weight(.semibold).monospacedDigit())
                .accessibilityHidden(true)
            Spacer(minLength: 0)
            if !birthdays.isEmpty {
                BirthdaySymbol(phrase: ClientBirthday.phrase(for: birthdays.people))
                    .font(.caption2)
            }
            if appointmentCount > 0 {
                appointmentIndicator(count: appointmentCount)
            }
            CalendarBlackoutIndicator(blackouts: day.blackouts)
        }
        .frame(height: dateHeight)
        .contentShape(Rectangle())
        .focusable()
        .onKeyPress(.return) {
            openDay(day.date)
            return .handled
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(day.date.formatted(dateFormat.weekday(.wide).month(.wide).day().year()))
        .accessibilityValue(isToday ? "Today" : "")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: Text("Open in Day view")) { openDay(day.date) }
    }

    private func appointmentIndicator(count: Int) -> some View {
        let label = count == 1 ? "1 appointment" : "\(count) appointments"
        return HStack(spacing: 2) {
            Image(systemName: "clock")
            Text(count.formatted()).monospacedDigit().lineLimit(1)
        }
        .font(.caption2.weight(.medium))
        .foregroundStyle(Color.accentColor)
        .help(label)
        .accessibilityRepresentation { Text(label) }
    }
}
