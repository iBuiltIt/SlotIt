import SwiftUI
import SlotItDomain

enum CalendarDisplayMode: String, CaseIterable {
    case day = "Day"
    case week = "Week"

    var pageUnit: Calendar.Component { self == .day ? .day : .weekOfYear }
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

extension CalendarPractice {
    func appointments(on day: Date) -> [Appointment] {
        guard let interval = calendar.dateInterval(of: .day, for: day) else { return [] }
        return appointments.filter { $0.time.start < interval.end && interval.start < $0.time.end }
    }

    func blackouts(on day: Date) -> [TrainerBlock.Occurrence] {
        trainerBlocks.compactMap { $0.occurrence(on: day) }
    }
}

struct CalendarClientFilter: View {
    @Binding var query: String
    let focus: FocusState<Bool>.Binding

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            TextField("Filter by client", text: $query)
                .textFieldStyle(.plain)
                .autocorrectionDisabled()
                .focused(focus)
            if !query.isEmpty {
                Button {
                    query = ""
                    focus.wrappedValue = true
                } label: {
                    Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear client filter")
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(.background, in: .rect(cornerRadius: 7))
        .overlay {
            RoundedRectangle(cornerRadius: 7)
                .strokeBorder(focus.wrappedValue ? Color.accentColor : Color.secondary.opacity(0.25),
                              lineWidth: focus.wrappedValue ? 2 : 1)
                .allowsHitTesting(false)
        }
    }
}

private struct CalendarOverviewAppointment: Identifiable {
    let id: UUID
    let name: String
    let time: AppointmentTime?
    let client: Client
    let group: GroupRoster?
    let isProjected: Bool

    init(_ appointment: Appointment) {
        id = appointment.id
        name = appointment.displayName
        time = appointment.time
        client = appointment.client
        group = appointment.group
        isProjected = false
    }

    init(_ visit: StandingVisit) {
        id = visit.id
        name = visit.slot.displayName
        time = visit.time
        client = visit.slot.client
        group = visit.slot.group?.roster
        isProjected = true
    }
}

private struct CalendarOverviewFilter {
    let query: String
    let clientIDs: Set<UUID>

    init(query: String, clients: [Client]) {
        self.query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmed = self.query
        clientIDs = trimmed.isEmpty ? [] : Set(clients.lazy.filter { $0.matchesName(trimmed) }.map(\.id))
    }

    func matches(_ appointment: CalendarOverviewAppointment) -> Bool {
        if query.isEmpty || appointment.name.localizedStandardContains(query) { return true }
        if let group = appointment.group {
            return group.members.contains { clientIDs.contains($0.id) || $0.name.localizedStandardContains(query) }
        }
        return clientIDs.contains(appointment.client.id) || appointment.client.matchesName(query)
    }
}

private struct CalendarOverviewDay: Identifiable {
    let date: Date
    let appointments: [CalendarOverviewAppointment]
    let blackouts: [TrainerBlock.Occurrence]

    var id: Date { date }

    @MainActor
    init(date: Date, practice: CalendarPractice, filter: CalendarOverviewFilter) {
        self.date = date
        let booked = practice.appointments(on: date).map(CalendarOverviewAppointment.init)
        let projected = practice.standingVisits(on: date).map(CalendarOverviewAppointment.init)
        appointments = (booked + projected).filter(filter.matches).sorted {
            let left = $0.time?.start ?? .distantFuture
            let right = $1.time?.start ?? .distantFuture
            return left != right ? left < right : $0.id.uuidString < $1.id.uuidString
        }
        blackouts = practice.blackouts(on: date)
    }
}

struct WeekCalendarView: View {
    let week: CalendarWeek
    let practice: CalendarPractice
    @Binding var selection: Date
    let query: String
    let openDay: (Date) -> Void

    private let headingHeight: CGFloat = 54
    private let rowHeight: CGFloat = 24
    private let rowSpacing: CGFloat = 3
    private let rowInset: CGFloat = 5

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: week.calendar, timeZone: week.calendar.timeZone)
    }

    private var clock: Date.VerbatimFormatStyle {
        Date.VerbatimFormatStyle(format: "\(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits)",
                                 locale: .current, timeZone: week.calendar.timeZone, calendar: week.calendar)
    }

    var body: some View {
        let filter = CalendarOverviewFilter(query: query, clients: practice.clients)
        let days = week.dates.map { CalendarOverviewDay(date: $0, practice: practice, filter: filter) }
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geometry in
                let rowCount = days.map(\.appointments.count).max() ?? 0
                let rowsHeight = CGFloat(rowCount) * rowHeight + CGFloat(max(0, rowCount - 1)) * rowSpacing
                let columnHeight = max(geometry.size.height - headingHeight - 1, rowsHeight + 2 * rowInset)
                ScrollView {
                    LazyVStack(spacing: 0, pinnedViews: [.sectionHeaders]) {
                        Section {
                            columns(for: days) { day in
                                appointments(for: day, height: columnHeight)
                            }
                        } header: {
                            VStack(spacing: 0) {
                                columns(for: days, content: heading)
                                Rectangle().fill(.quaternary).frame(height: 1)
                            }
                            .background(.background)
                        }
                    }
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicators(.visible, axes: .vertical)
                .accessibilityLabel("Week appointments")
                .id(week.dates.first)
                .background(.background)
                .clipShape(.rect(cornerRadius: 10))
                .overlay {
                    RoundedRectangle(cornerRadius: 10)
                        .strokeBorder(.quaternary)
                        .allowsHitTesting(false)
                }
            }
            if !filter.query.isEmpty, days.allSatisfy({ $0.appointments.isEmpty }) {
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

    private func heading(for day: CalendarOverviewDay) -> some View {
        let isSelected = week.calendar.isDate(selection, inSameDayAs: day.date)
        return HStack(spacing: 4) {
            VStack(alignment: .leading, spacing: 2) {
                Text(day.date.formatted(dateFormat.weekday(.abbreviated)))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Text(day.date.formatted(dateFormat.day()))
                    .font(.title2.weight(.semibold).monospacedDigit())
                    .foregroundStyle(week.calendar.isDateInToday(day.date) ? Color.accentColor : .primary)
            }
            .accessibilityHidden(true)
            Spacer(minLength: 0)
            if !day.blackouts.isEmpty {
                let titles = day.blackouts.map(\.block.displayName).joined(separator: ", ")
                Image(systemName: "calendar.badge.minus")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .help(titles)
                    .accessibilityLabel(titles)
            }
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
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityAction(named: Text("Open in Day view")) { openDay(day.date) }
    }

    private func appointments(for day: CalendarOverviewDay, height: CGFloat) -> some View {
        VStack(alignment: .leading, spacing: rowSpacing) {
            ForEach(day.appointments) { appointment in
                row(for: appointment)
            }
        }
        .padding(rowInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: height, alignment: .topLeading)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Appointments for \(day.date.formatted(dateFormat.weekday(.wide).month(.wide).day()))")
        .accessibilityHidden(day.appointments.isEmpty)
    }

    private func row(for appointment: CalendarOverviewAppointment) -> some View {
        let time = appointment.time?.start.formatted(clock)
        let label = time.map { "\($0), \(appointment.name)" } ?? "\(appointment.name), Needs a new time"
        return HStack(spacing: 4) {
            if let time {
                Text(time).monospacedDigit().foregroundStyle(.secondary).fixedSize()
            } else {
                Image(systemName: "exclamationmark.circle").foregroundStyle(.secondary)
            }
            Text(appointment.name)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .font(.caption)
        .padding(.horizontal, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .frame(height: rowHeight)
        .background(appointment.isProjected ? Color.secondary.opacity(0.09) : Color.accentColor.opacity(0.11),
                    in: .rect(cornerRadius: 5))
        .clipped()
        .help(label)
        .accessibilityRepresentation { Text(label) }
    }
}
