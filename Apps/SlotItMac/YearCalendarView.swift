import AppKit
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
    @Environment(\.layoutDirection) private var layoutDirection
    @FocusState private var gridFocused: Bool
    @State private var firstClick: DateClick?

    private struct DateClick {
        let date: Date
        let previousSelection: Date
    }

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 3)

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                TimelineView(.everyMinute) { context in
                    let today = year.calendar.startOfDay(for: context.date)
                    let selectedDay = year.calendar.startOfDay(for: selection)
                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(year.months, id: \.start) { month in
                            YearMonthCanvas(month: month, today: today, selectedDay: selectedDay,
                                            gridFocused: gridFocused, click: clickDate, select: select,
                                            openMonth: openMonth)
                                .id(month.start)
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                }
            }
            .accessibilityLabel("Year calendar")
            .focusable()
            .focused($gridFocused)
            .focusEffectDisabled()
            .onAppear { gridFocused = true }
            .onKeyPress(keys: [.leftArrow, .rightArrow, .upArrow, .downArrow], phases: [.down, .repeat], action: moveSelection)
            .onKeyPress(.return, phases: .down) { press in
                guard press.modifiers.isEmpty else { return .ignored }
                openMonth(selection)
                return .handled
            }
            .onChange(of: selection, initial: true) { _, date in
                if firstClick?.date == date { return }
                firstClick = nil
                if let month = year.calendar.dateInterval(of: .month, for: date)?.start {
                    scroll.scrollTo(month)
                }
            }
        }
    }

    private func moveSelection(_ press: KeyPress) -> KeyPress.Result {
        guard press.modifiers.intersection([.command, .control, .option, .shift]).isEmpty else { return .ignored }
        let forward = layoutDirection == .rightToLeft ? -1 : 1
        let days: Int
        switch press.key {
        case .leftArrow: days = -forward
        case .rightArrow: days = forward
        case .upArrow: days = -7
        case .downArrow: days = 7
        default: return .ignored
        }
        let start = year.calendar.startOfDay(for: selection)
        if let next = year.calendar.date(byAdding: .day, value: days, to: start) { select(next) }
        return .handled
    }

    private func select(_ date: Date) {
        firstClick = nil
        selection = date
        gridFocused = true
    }

    private func clickDate(_ date: Date?, count: Int) {
        guard let date else {
            firstClick = nil
            return
        }
        if count == 2, let firstClick, firstClick.date == date {
            // Record the Year position before the double-click in navigation history.
            selection = firstClick.previousSelection
            self.firstClick = nil
            openMonth(date)
        } else {
            let previousSelection = selection
            select(date)
            firstClick = DateClick(date: date, previousSelection: previousSelection)
        }
    }
}

private struct YearMonthCanvas: View {
    let month: CalendarMonth
    let today: Date
    let selectedDay: Date
    let gridFocused: Bool
    let click: (Date?, Int) -> Void
    let select: (Date) -> Void
    let openMonth: (Date) -> Void
    @Environment(\.layoutDirection) private var layoutDirection

    private var dateFormat: Date.FormatStyle {
        Date.FormatStyle(calendar: month.calendar, timeZone: month.calendar.timeZone)
    }

    var body: some View {
        let name = month.start.formatted(dateFormat.month(.wide))
        let dates = month.weeks.flatMap { $0 }
        return VStack(alignment: .leading, spacing: 5) {
            Text(name)
                .font(.headline)
                .lineLimit(1)
                .accessibilityHidden(true)
            GeometryReader { geometry in
                let grid = YearMonthGrid(width: geometry.size.width, rightToLeft: layoutDirection == .rightToLeft)
                ZStack(alignment: .topLeading) {
                    if let slot = dates.firstIndex(of: selectedDay) {
                        selectionHighlight(in: grid.bounds(for: slot))
                    }
                    datesCanvas(dates, grid: grid)
                }
                .overlay {
                    YearDateClickArea { down, up, count in
                        let date = grid.slot(at: up).flatMap { slot in
                            grid.slot(at: down) == slot && dates.indices.contains(slot) ? dates[slot] : nil
                        }
                        click(date, count)
                    }
                    .accessibilityHidden(true)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel(name)
                .accessibilityChildren { accessibleDates(dates, grid: grid) }
            }
            .frame(height: YearMonthGrid.height)
        }
        .padding(8)
        .background(.background, in: .rect(cornerRadius: 9))
        .overlay {
            RoundedRectangle(cornerRadius: 9).strokeBorder(.quaternary).allowsHitTesting(false)
        }
    }

    private func datesCanvas(_ dates: [Date?], grid: YearMonthGrid) -> some View {
        Canvas { context, _ in
            for (index, weekday) in month.calendar.veryShortStandaloneWeekdaySymbols.enumerated() {
                let x = grid.bounds(for: index).midX
                context.draw(Text(weekday).font(.caption2.weight(.medium)).foregroundStyle(.secondary),
                             at: CGPoint(x: x, y: YearMonthGrid.weekdayHeight / 2))
            }
            for (index, date) in dates.enumerated() {
                guard let date else { continue }
                let rect = grid.bounds(for: index)
                let center = CGPoint(x: rect.midX, y: rect.midY)
                let isToday = date == today
                if isToday {
                    let circle = CGRect(x: center.x - 11, y: center.y - 11, width: 22, height: 22)
                    context.fill(Path(ellipseIn: circle), with: .color(CalendarCurrentTimeMarker.tint))
                }
                context.draw(Text(date.formatted(dateFormat.day()))
                    .font(.callout.weight(isToday ? .semibold : .regular).monospacedDigit())
                    .foregroundStyle(isToday ? Color.white : .primary), at: center)
            }
        }
        .accessibilityHidden(true)
    }

    private func selectionHighlight(in rect: CGRect) -> some View {
        let shape = RoundedRectangle(cornerRadius: 5)
        return shape.fill(Color.accentColor.opacity(0.16))
            .overlay { if gridFocused { shape.strokeBorder(Color.accentColor, lineWidth: 1.5) } }
            .padding(1)
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }

    private func accessibleDates(_ dates: [Date?], grid: YearMonthGrid) -> some View {
        ZStack(alignment: .topLeading) {
            ForEach(dates.indices, id: \.self) { index in
                if let date = dates[index] {
                    let rect = grid.bounds(for: index)
                    Button(date.formatted(dateFormat.weekday(.wide).month(.wide).day().year())) { select(date) }
                        .accessibilityValue(date == today ? "Today" : "")
                        .accessibilityAddTraits(date == selectedDay ? .isSelected : [])
                        .accessibilityAction(named: Text("Open in Month view")) { openMonth(date) }
                        .frame(width: rect.width, height: rect.height)
                        .position(x: rect.midX, y: rect.midY)
                }
            }
        }
        .frame(width: grid.width, height: YearMonthGrid.height)
    }
}

private struct YearDateClickArea: NSViewRepresentable {
    let onClick: (CGPoint, CGPoint, Int) -> Void

    func makeNSView(context: Context) -> ClickView { ClickView() }

    func updateNSView(_ view: ClickView, context: Context) { view.onClick = onClick }

    final class ClickView: NSView {
        var onClick: ((CGPoint, CGPoint, Int) -> Void)?
        private var press: (location: CGPoint, count: Int)?

        override var isFlipped: Bool { true }

        override func mouseDown(with event: NSEvent) {
            press = (convert(event.locationInWindow, from: nil), event.clickCount)
        }

        override func mouseUp(with event: NSEvent) {
            guard let press else { return }
            self.press = nil
            onClick?(press.location, convert(event.locationInWindow, from: nil), press.count)
        }
    }
}

private struct YearMonthGrid {
    static let weekdayHeight: CGFloat = 13
    private static let datesTop = weekdayHeight + 5
    private static let dayHeight: CGFloat = 24
    static let height = datesTop + 6 * dayHeight

    let width: CGFloat
    let rightToLeft: Bool

    private var dayWidth: CGFloat { width / 7 }

    func bounds(for slot: Int) -> CGRect {
        let column = rightToLeft ? 6 - slot % 7 : slot % 7
        return CGRect(x: CGFloat(column) * dayWidth, y: Self.datesTop + CGFloat(slot / 7) * Self.dayHeight,
                      width: dayWidth, height: Self.dayHeight)
    }

    func slot(at point: CGPoint) -> Int? {
        guard point.x >= 0, point.x < width, point.y >= Self.datesTop, point.y < Self.height else { return nil }
        let column = Int(point.x / dayWidth)
        let row = Int((point.y - Self.datesTop) / Self.dayHeight)
        return row * 7 + (rightToLeft ? 6 - column : column)
    }
}
