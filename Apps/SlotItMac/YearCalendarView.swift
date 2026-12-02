import SwiftUI

struct CalendarYear {
    let calendar: Calendar
    let start: Date
    let months: [CalendarMonth]

    init?(containing date: Date, calendar: Calendar) {
        var sundayFirst = calendar
        sundayFirst.firstWeekday = 1
        guard let start = sundayFirst.dateInterval(of: .year, for: date)?.start else { return nil }
        self.calendar = sundayFirst
        self.start = start
        months = (0..<12).compactMap { offset in
            sundayFirst.date(byAdding: .month, value: offset, to: start)
                .flatMap { CalendarMonth(containing: $0, calendar: sundayFirst) }
        }
    }

    var title: String {
        start.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).year())
    }
}

struct YearCalendarView: View {
    let year: CalendarYear
    @Binding var selection: Date
    let openMonth: (Date) -> Void
    @FocusState private var focusedDate: Date?

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 3)

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: year.calendar, timeZone: year.calendar.timeZone)
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                TimelineView(.everyMinute) { context in
                    let today = year.calendar.startOfDay(for: context.date)
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(year.months, id: \.start) { month in
                            calendar(for: month, today: today)
                                .id(month.start)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
            }
            .accessibilityLabel("Year calendar")
            .onChange(of: selection, initial: true) { _, date in
                if let month = year.calendar.dateInterval(of: .month, for: date)?.start {
                    scroll.scrollTo(month)
                }
            }
        }
    }

    private func calendar(for month: CalendarMonth, today: Date) -> some View {
        let name = month.start.formatted(dateFormat.month(.wide))
        return VStack(alignment: .leading, spacing: 5) {
            Text(name)
                .font(.headline)
                .lineLimit(1)
                .accessibilityHidden(true)
            HStack(spacing: 0) {
                ForEach(Array(year.calendar.veryShortStandaloneWeekdaySymbols.enumerated()), id: \.offset) { _, weekday in
                    Text(weekday)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            .accessibilityHidden(true)
            VStack(spacing: 0) {
                ForEach(0..<6) { week in
                    HStack(spacing: 0) {
                        ForEach(0..<7) { weekday in
                            if week < month.weeks.count, let date = month.weeks[week][weekday] {
                                dateCell(date, isToday: today == date)
                            } else {
                                Color.clear.frame(maxWidth: .infinity).frame(height: 24)
                            }
                        }
                    }
                }
            }
        }
        .padding(8)
        .background(.background, in: .rect(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9).strokeBorder(.quaternary).allowsHitTesting(false)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
    }

    private func dateCell(_ date: Date, isToday: Bool) -> some View {
        let isSelected = year.calendar.isDate(selection, inSameDayAs: date)
        return CalendarDateNumber(number: date.formatted(dateFormat.day()), isToday: isToday, diameter: 22)
            .font(.callout.weight(isToday || isSelected ? .semibold : .regular).monospacedDigit())
            .frame(maxWidth: .infinity)
            .frame(height: 24)
            .background {
                if isSelected {
                    RoundedRectangle(cornerRadius: 5).fill(Color.accentColor.opacity(0.16)).padding(1)
                }
            }
            .contentShape(Rectangle())
            .gesture(TapGesture(count: 2).onEnded { openMonth(date) }
                .exclusively(before: TapGesture().onEnded { select(date) }))
            .focusable()
            .focused($focusedDate, equals: date)
            .onKeyPress(.return) {
                openMonth(date)
                return .handled
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(date.formatted(dateFormat.weekday(.wide).month(.wide).day().year()))
            .accessibilityValue(isToday ? "Today" : "")
            .accessibilityAddTraits(isSelected ? [.isButton, .isSelected] : .isButton)
            .accessibilityAction { select(date) }
            .accessibilityAction(named: Text("Open in Month view")) { openMonth(date) }
    }

    private func select(_ date: Date) {
        selection = date
        focusedDate = date
    }
}
