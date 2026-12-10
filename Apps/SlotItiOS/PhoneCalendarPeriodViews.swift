import SlotItDomain
import SwiftUI

struct PhoneCalendarWeekView: View {
    let days: [PhoneCalendarProjection.Day]
    let selected: Date
    let calendar: Calendar
    @Binding var scrollMark: String?
    let clock: () -> Date
    let birthdayCandidates: [ClientBirthday.Candidate]
    let includedClientIDs: Set<UUID>
    let openDay: (Date, UUID?) -> Void
    let removeVisit: ((PhoneCalendarProjection.Visit) -> Void)?

    static func dayMark(_ date: Date) -> String { "week.day.\(date.timeIntervalSinceReferenceDate)" }
    static func rowMark(_ id: String, on date: Date) -> String { "week.row.\(dayMark(date)).\(id)" }

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let now = clock()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(days) { day in
                        let birthdays = placement(for: day, now: now)
                        Button {
                            openDay(day.date, nil)
                        } label: {
                            HStack {
                                Text(PhoneCalendarLabels.date(day.date, calendar: calendar)).font(.headline)
                                if calendar.isDate(day.date, inSameDayAs: now) {
                                    Text("Today").foregroundStyle(.red)
                                }
                                if !birthdays.isEmpty {
                                    BirthdaySymbol(phrase: ClientBirthday.phrase(for: birthdays.people))
                                }
                                Spacer()
                                Image(systemName: "chevron.forward").accessibilityHidden(true)
                            }
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityHint("Opens this day")
                        .accessibilityAddTraits(calendar.isDate(day.date, inSameDayAs: selected) ? .isSelected : [])
                        .accessibilityIdentifier("calendar.week.day.\(AppointmentTime.dayKey(day.date, in: calendar))")
                        .id(Self.dayMark(day.date))
                        if !birthdays.unscheduled.isEmpty {
                            BirthdayBanner(phrase: ClientBirthday.phrase(for: birthdays.unscheduled))
                                .padding(.bottom, 4)
                        }

                        ForEach(PhoneCalendarDayRow.inOrder(day, now: now, calendar: calendar,
                                                         showCurrentTime: true)) { row in
                            PhoneCalendarRow(row: row, day: day.date, calendar: calendar, now: now,
                                             birthdays: birthdays, openDay: openDay, removeVisit: removeVisit)
                                .id(Self.rowMark(row.id, on: day.date))
                        }
                        if day.visits.isEmpty && day.blackouts.isEmpty {
                            Text("No visits")
                                .foregroundStyle(.secondary)
                                .padding(.vertical, 6)
                                .id("week.empty.\(Self.dayMark(day.date))")
                        }
                        Divider().padding(.vertical, 8)
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            .scrollPosition(id: $scrollMark, anchor: .top)
            .accessibilityIdentifier("calendar.week")
        }
    }

    private func placement(for day: PhoneCalendarProjection.Day, now: Date) -> ClientBirthday.Placement {
        phoneBirthdayPlacement(for: day, now: now, calendar: calendar, candidates: birthdayCandidates,
                               included: includedClientIDs)
    }
}

struct PhoneCalendarMonthView: View {
    let days: [PhoneCalendarProjection.Day]
    let selected: Date
    let calendar: Calendar
    @Binding var scrollMark: String?
    @Binding var showsAll: Bool
    let clock: () -> Date
    let birthdayCandidates: [ClientBirthday.Candidate]
    let includedClientIDs: Set<UUID>
    let selectDay: (Date) -> Void
    let openDay: (Date, UUID?) -> Void
    let removeVisit: ((PhoneCalendarProjection.Visit) -> Void)?

    private static let previewLimit = 3
    static let selectionMark = "month.selection"
    static func rowMark(_ id: String) -> String { "month.row.\(id)" }

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let now = clock()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    grid(now: now).id("month.grid")
                    if let day = days.first(where: { calendar.isDate($0.date, inSameDayAs: selected) }) {
                        let birthdays = placement(for: day, now: now)
                        Divider()
                        dayHeading(day.date)
                        if !birthdays.unscheduled.isEmpty {
                            BirthdayBanner(phrase: ClientBirthday.phrase(for: birthdays.unscheduled))
                        }
                        ForEach(monthRows(for: day, now: now)) { row in
                                PhoneCalendarRow(row: row, day: day.date, calendar: calendar, now: now,
                                                 birthdays: birthdays, openDay: openDay, removeVisit: removeVisit)
                                    .id(Self.rowMark(row.id))
                        }
                        if day.visits.isEmpty && day.blackouts.isEmpty {
                            Text("No visits").foregroundStyle(.secondary)
                        }
                        if day.visits.count > Self.previewLimit && !showsAll {
                            Button("Show all \(day.visits.count) visits") { showsAll = true }
                                .accessibilityIdentifier("calendar.month.overflow")
                        }
                    }
                }
                .scrollTargetLayout()
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
            .scrollPosition(id: $scrollMark, anchor: .top)
            .accessibilityIdentifier("calendar.month")
        }
    }

    private func grid(now: Date) -> some View {
        let columns = Array(repeating: GridItem(.flexible(minimum: 1), spacing: 2), count: 7)
        let weekday = days.first.map { calendar.component(.weekday, from: $0.date) } ?? 1
        return LazyVGrid(columns: columns, spacing: 4) {
            ForEach(Array(calendar.veryShortStandaloneWeekdaySymbols.enumerated()), id: \.offset) { _, symbol in
                Text(symbol).font(.caption).foregroundStyle(.secondary).accessibilityHidden(true)
            }
            ForEach(0..<(weekday - 1), id: \.self) { _ in Color.clear.accessibilityHidden(true) }
            ForEach(days) { day in
                dayButton(day, now: now)
            }
        }
    }

    private func dayButton(_ day: PhoneCalendarProjection.Day, now: Date) -> some View {
        let isToday = calendar.isDate(day.date, inSameDayAs: now)
        let isSelected = calendar.isDate(day.date, inSameDayAs: selected)
        return Button { selectDay(day.date) } label: {
            VStack(spacing: 2) {
                Text("\(calendar.component(.day, from: day.date))")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(isToday ? Color.white : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .padding(.horizontal, 4)
                    .background {
                        if isToday { Capsule().fill(PhoneCalendarVisitSurface.todayTint) }
                    }
                ZStack {
                    Text("0").hidden().accessibilityHidden(true)
                    HStack(spacing: 2) {
                        if !placement(for: day, now: now).isEmpty {
                            Image(systemName: BirthdayMark.symbol)
                                .foregroundStyle(BirthdayMark.tint)
                                .accessibilityHidden(true)
                        }
                        if !day.blackouts.isEmpty {
                            Image(systemName: "nosign").foregroundStyle(.secondary)
                        }
                        if !day.visits.isEmpty {
                            Text("\(day.visits.count)").foregroundStyle(Color.accentColor)
                        }
                    }
                }
                .font(.caption2.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.65)
            }
            .frame(maxWidth: .infinity, minHeight: 44)
            .background {
                if isSelected { RoundedRectangle(cornerRadius: 8).fill(Color.accentColor.opacity(0.15)) }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(PhoneCalendarLabels.date(day.date, calendar: calendar))
        .accessibilityValue(dayAccessibilityValue(day, isToday: isToday))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("calendar.month.day.\(AppointmentTime.dayKey(day.date, in: calendar))")
    }

    private func dayAccessibilityValue(_ day: PhoneCalendarProjection.Day, isToday: Bool) -> String {
        var parts = isToday ? ["Today"] : []
        let birthdays = placement(for: day, now: clock())
        if !birthdays.isEmpty { parts.append(ClientBirthday.phrase(for: birthdays.people)) }
        parts.append(day.visits.count == 1 ? "1 visit" : "\(day.visits.count) visits")
        if !day.blackouts.isEmpty { parts.append("Blackout") }
        return parts.joined(separator: ", ")
    }

    private func placement(for day: PhoneCalendarProjection.Day, now: Date) -> ClientBirthday.Placement {
        phoneBirthdayPlacement(for: day, now: now, calendar: calendar, candidates: birthdayCandidates,
                               included: includedClientIDs)
    }

    private func dayHeading(_ date: Date) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack { selectedDate(date); Spacer(); openDayButton(date) }
            VStack(alignment: .leading) { selectedDate(date); openDayButton(date) }
        }
        .id(Self.selectionMark)
    }

    private func selectedDate(_ date: Date) -> some View {
        Text(PhoneCalendarLabels.date(date, calendar: calendar)).font(.headline)
    }

    private func openDayButton(_ date: Date) -> some View {
        Button("Open Day", systemImage: "chevron.forward") { openDay(date, nil) }
            .accessibilityIdentifier("calendar.month.openDay")
    }

    private func monthRows(for day: PhoneCalendarProjection.Day, now: Date) -> [PhoneCalendarDayRow] {
        let visits: [PhoneCalendarProjection.Visit]
        if showsAll || day.visits.count <= Self.previewLimit {
            visits = day.visits
        } else if calendar.isDate(day.date, inSameDayAs: now) {
            visits = Array(day.visits.lazy.filter { now < $0.time.end }.prefix(Self.previewLimit))
        } else {
            visits = Array(day.visits.prefix(Self.previewLimit))
        }
        let visible = PhoneCalendarProjection.Day(date: day.date, visits: visits, blackouts: day.blackouts)
        return PhoneCalendarDayRow.inOrder(visible, now: now, calendar: calendar, showCurrentTime: false)
    }
}

struct PhoneCalendarYearView: View {
    let selected: Date
    let calendar: Calendar
    @Binding var scrollMark: String?
    let clock: () -> Date
    let openMonth: (Date) -> Void
    @Environment(\.dynamicTypeSize) private var dynamicType

    static func monthMark(_ date: Date, calendar: Calendar) -> String {
        "year.month.\(calendar.component(.month, from: date))"
    }

    var body: some View {
        TimelineView(.everyMinute) { _ in
            let columns = Array(repeating: GridItem(.flexible(minimum: 1)), count: dynamicType.isAccessibilitySize ? 1 : 2)
            let now = clock()
            ScrollView {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(PhoneCalendarPeriod.months(inYearOf: selected, calendar: calendar), id: \.self) { month in
                        monthButton(month, now: now)
                            .id(Self.monthMark(month, calendar: calendar))
                    }
                }
                .scrollTargetLayout()
                .padding(12)
            }
            .scrollPosition(id: $scrollMark, anchor: .top)
            .accessibilityIdentifier("calendar.year")
        }
    }

    private func monthButton(_ month: Date, now: Date) -> some View {
        var format = Date.FormatStyle().month(.wide)
        format.timeZone = calendar.timeZone
        let title = month.formatted(format)
        let currentMonth = calendar.isDate(month, equalTo: now, toGranularity: .month)
        let selectedMonth = calendar.isDate(month, equalTo: selected, toGranularity: .month)
        return Button { openMonth(month) } label: {
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(.headline).lineLimit(1)
                miniCalendar(month, now: now).accessibilityHidden(true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(8)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(currentMonth ? "Contains today" : "")
        .accessibilityHint("Opens this month")
        .accessibilityAddTraits(selectedMonth ? .isSelected : [])
        .accessibilityIdentifier("calendar.year.month.\(calendar.component(.month, from: month))")
    }

    private func miniCalendar(_ month: Date, now: Date) -> some View {
        let columns = Array(repeating: GridItem(.flexible(minimum: 1), spacing: 0), count: 7)
        let days = PhoneCalendarPeriod.month.days(containing: month, calendar: calendar)
        let leading = calendar.component(.weekday, from: month) - 1
        return LazyVGrid(columns: columns, spacing: 2) {
            ForEach(0..<leading, id: \.self) { _ in blankMiniDay }
            ForEach(days, id: \.self) { date in
                let isToday = calendar.isDate(now, inSameDayAs: date)
                let isSelected = calendar.isDate(selected, inSameDayAs: date)
                Text("\(calendar.component(.day, from: date))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(isToday ? Color.white : .primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.5)
                    .padding(1)
                    .background {
                        if isToday { Circle().fill(PhoneCalendarVisitSurface.todayTint) }
                        else if isSelected { Circle().fill(Color.accentColor.opacity(0.20)) }
                    }
                    .overlay {
                        if isToday && isSelected { Circle().strokeBorder(Color.accentColor, lineWidth: 1) }
                    }
            }
            ForEach(0..<(42 - leading - days.count), id: \.self) { _ in blankMiniDay }
        }
    }

    private var blankMiniDay: some View {
        Text("0").font(.caption2.monospacedDigit()).lineLimit(1).padding(1).hidden()
    }
}

private enum PhoneCalendarDayRow: Identifiable {
    case visit(PhoneCalendarProjection.Visit)
    case blackout(TrainerBlock.Occurrence)
    case currentTime(Date)

    var id: String {
        switch self {
        case .visit(let visit): "visit.\(visit.id)"
        case .blackout(let block): "blackout.\(block.id)"
        case .currentTime: "now"
        }
    }

    var start: Date {
        switch self {
        case .visit(let visit): visit.time.start
        case .blackout(let block): block.interval.lowerBound
        case .currentTime(let time): time
        }
    }

    static func inOrder(_ day: PhoneCalendarProjection.Day, now: Date, calendar: Calendar,
                        showCurrentTime: Bool) -> [Self] {
        var rows = day.visits.map(Self.visit) + day.blackouts.map(Self.blackout)
        if showCurrentTime && calendar.isDate(day.date, inSameDayAs: now) { rows.append(.currentTime(now)) }
        return rows.sorted { ($0.start, $0.id) < ($1.start, $1.id) }
    }
}

private func phoneBirthdayPlacement(for day: PhoneCalendarProjection.Day, now: Date, calendar: Calendar,
                                    candidates: [ClientBirthday.Candidate], included: Set<UUID>) -> ClientBirthday.Placement {
    guard calendar.isDate(day.date, inSameDayAs: now) else { return .none }
    let people = ClientBirthday.matching(on: AppointmentTime.dayKey(day.date, in: calendar),
                                         candidates: candidates, included: included)
    let visits = day.visits.map { ClientBirthday.Visit(id: $0.visitID, participantIDs: Array($0.sessionIDs)) }
    return .place(people, on: visits)
}

private struct PhoneCalendarRow: View {
    let row: PhoneCalendarDayRow
    let day: Date
    let calendar: Calendar
    let now: Date
    var birthdays: ClientBirthday.Placement = .none
    let openDay: (Date, UUID?) -> Void
    let removeVisit: ((PhoneCalendarProjection.Visit) -> Void)?

    var body: some View {
        switch row {
        case .visit(let visit):
            HStack(spacing: 0) {
                visitButton(visit)
                if let removeVisit, visit.removal != nil, visit.time.start > now {
                    Button { removeVisit(visit) } label: {
                        PhoneRowActionIcon(systemName: "minus.circle")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Remove This Visit, \(visit.name)")
                    .accessibilityIdentifier("calendar.remove.\(visit.id)")
                }
            }
            .modifier(PhoneCalendarVisitSurface(isRepeating: visit.isRepeating, isPaused: visit.status.isPaused))
            .padding(.bottom, 2)
        case .blackout(let block):
            rowContent(title: block.block.displayName) {
                Text(block.block.isAllDay ? "All day" : PhoneCalendarLabels.range(block.interval, calendar: calendar))
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } indicators: {
                Image(systemName: "lock.fill").foregroundStyle(.secondary).accessibilityHidden(true)
            }
            .padding(8)
            .background(PhoneCalendarVisitSurface.blackoutTint, in: .rect(cornerRadius: 5))
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("calendar.\(row.id)")
            .padding(.bottom, 2)
        case .currentTime(let time):
            HStack {
                Circle().fill(.red).frame(width: 6, height: 6).accessibilityHidden(true)
                Text(PhoneCalendarLabels.time(time, calendar: calendar)).font(.caption.monospacedDigit())
                Rectangle().fill(.red).frame(height: 1).accessibilityHidden(true)
            }
            .foregroundStyle(.red)
            .accessibilityLabel("Current time, \(PhoneCalendarLabels.time(time, calendar: calendar))")
        }
    }

    private func visitButton(_ visit: PhoneCalendarProjection.Visit) -> some View {
        Button { openDay(day, visit.visitID) } label: {
            rowContent(title: visit.name, isPaused: visit.status.isPaused) {
                Text(PhoneCalendarLabels.range(visit.time.start..<visit.time.end, calendar: calendar))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                if let label = visit.status.label { Text(label).font(.subheadline) }
            } indicators: {
                HStack(spacing: 6) {
                    if let phrase = birthdayPhrase(for: visit) {
                        BirthdaySymbol(phrase: phrase).font(.subheadline)
                    }
                    if visit.isRepeating { PhoneCalendarRepeatIcon() }
                    if visit.isLocked {
                        Image(systemName: "lock.fill").accessibilityLabel("Time locked")
                    }
                    if let icon = visit.status.icon {
                        Image(systemName: icon).accessibilityHidden(true)
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("calendar.\(row.id)")
    }

    private func birthdayPhrase(for visit: PhoneCalendarProjection.Visit) -> String? {
        let named = birthdays.people.filter { visit.sessionIDs.contains($0.clientID) }
        guard !named.isEmpty else { return nil }
        return ClientBirthday.phrase(for: named)
    }

    private func rowContent<Details: View, Indicators: View>(
        title: String, isPaused: Bool = false, @ViewBuilder details: () -> Details,
        @ViewBuilder indicators: () -> Indicators
    ) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.headline).foregroundStyle(isPaused ? .secondary : .primary)
                details()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            indicators()
        }
    }
}

struct PhoneCalendarVisitSurface: ViewModifier {
    static let blackoutTint = Color(red: 0.36, green: 0.43, blue: 0.53).opacity(0.22)
    static let todayTint = Color(red: 0.78, green: 0.13, blue: 0.20)

    @Environment(\.colorScheme) private var colorScheme
    let isRepeating: Bool
    let isPaused: Bool
    var showsLeadingEdge = false

    func body(content: Content) -> some View {
        let tint = isPaused ? Color.secondary : isRepeating ? Self.repeatTint(for: colorScheme) : .blue
        content
            .background(tint.opacity(showsLeadingEdge ? 0.17 : 0.14),
                        in: .rect(cornerRadius: showsLeadingEdge ? 7 : 5))
            .overlay(alignment: .leading) {
                if showsLeadingEdge {
                    Capsule().fill(tint).frame(width: 3).padding(.vertical, 5)
                        .allowsHitTesting(false)
                }
            }
    }

    static func repeatTint(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.74, green: 0.60, blue: 0.99)
            : Color(red: 0.46, green: 0.27, blue: 0.78)
    }
}

struct PhoneCalendarRepeatIcon: View {
    @Environment(\.colorScheme) private var colorScheme

    static let label = "Repeating appointment"
    private static let symbol = Image(systemName: "repeat")
    private static let font = Font.caption.weight(.semibold)

    static func inline(for colorScheme: ColorScheme) -> Text {
        Text(symbol).font(font).foregroundColor(PhoneCalendarVisitSurface.repeatTint(for: colorScheme))
    }

    var body: some View {
        Self.symbol
            .font(Self.font)
            .foregroundStyle(PhoneCalendarVisitSurface.repeatTint(for: colorScheme))
            .accessibilityLabel(Self.label)
    }
}

private enum PhoneCalendarLabels {
    static func date(_ date: Date, calendar: Calendar) -> String {
        var format = Date.FormatStyle().weekday(.wide).day().month(.wide)
        format.timeZone = calendar.timeZone
        return date.formatted(format)
    }

    static func time(_ date: Date, calendar: Calendar) -> String {
        var format = Date.FormatStyle(date: .omitted, time: .shortened)
        format.timeZone = calendar.timeZone
        return date.formatted(format)
    }

    static func range(_ interval: Range<Date>, calendar: Calendar) -> String {
        let start = time(interval.lowerBound, calendar: calendar)
        let end = time(interval.upperBound, calendar: calendar)
        if calendar.isDate(interval.lowerBound, inSameDayAs: interval.upperBound) {
            return "\(start) – \(end)"
        }
        let components = calendar.dateComponents([.hour, .minute], from: interval.upperBound)
        return components.hour == 0 && components.minute == 0 ? "\(start) to midnight" : "\(start) to \(end) next day"
    }
}
