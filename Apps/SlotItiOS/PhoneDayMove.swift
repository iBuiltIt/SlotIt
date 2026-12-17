import SlotItDomain
import SlotItStore
import SwiftUI
import UIKit

struct PhoneDayMove {
    let entryID: String
    let visit: PlannedAttendeesTarget
    let original: AppointmentTime
    let name: String
    let isRepeating: Bool
    let calendar: Calendar
    let day: DateInterval
    let bounds: CGRect
    let origin: CGPoint
    private let occupied: [PhoneDay.Entry]
    private(set) var location: CGPoint
    private(set) var hasMoved = false
    private var scrollOffset: CGFloat = 0

    private static let pointsPerHour: CGFloat = 96
    private static let step: TimeInterval = 15 * 60
    private static let edge: CGFloat = 44

    init(entry: PhoneDay.Entry, visit: PlannedAttendeesTarget, original: AppointmentTime, name: String,
         isRepeating: Bool, calendar: Calendar, day: DateInterval, bounds: CGRect, origin: CGPoint,
         entries: [PhoneDay.Entry]) {
        entryID = entry.id
        self.visit = visit
        self.original = original
        self.name = name
        self.isRepeating = isRepeating
        self.calendar = calendar
        self.day = day
        self.bounds = bounds
        self.origin = origin
        location = origin
        occupied = entries.filter { candidate in
            guard candidate.id != entry.id, !candidate.interval.isEmpty else { return false }
            if case .available = candidate.kind { return false }
            return true
        }
    }

    private var initialTop: CGFloat { offset(for: original.start) - origin.y + bounds.minY + 16 }
    private var top: CGFloat { initialTop + scrollOffset }

    private func offset(for date: Date) -> CGFloat {
        date.timeIntervalSince(day.start) / 3600 * Self.pointsPerHour
    }

    func y(for date: Date) -> CGFloat { offset(for: date) - top }

    mutating func updateLocation(_ point: CGPoint) {
        location = point
        if abs(point.y - origin.y) > 6 { hasMoved = true }
    }

    mutating func scrollAtEdge() -> Bool {
        guard hasMoved, bounds.contains(location) else { return false }
        let edge = min(Self.edge, bounds.height / 3)
        let topPressure = max(0, edge - (location.y - bounds.minY)) / edge
        let bottomPressure = max(0, edge - (bounds.maxY - location.y)) / edge
        let next = top + (bottomPressure - topPressure) * 9
        let limit = max(0, offset(for: day.end) - bounds.height)
        let clamped = min(max(limit, initialTop), max(min(0, initialTop), next))
        guard clamped != top else { return false }
        scrollOffset = clamped - initialTop
        return true
    }

    var proposed: AppointmentTime? {
        guard bounds.contains(location) else { return nil }
        guard hasMoved else { return original }
        let seconds = original.start.timeIntervalSince(day.start)
            + (location.y - origin.y + scrollOffset) / Self.pointsPerHour * 3600
        let snapped = (seconds / Self.step).rounded() * Self.step
        let start = day.start.addingTimeInterval(snapped)
        guard day.start <= start, start < day.end else { return nil }
        let parts = calendar.dateComponents([.hour, .minute], from: start)
        let minute = (parts.hour ?? 0) * 60 + (parts.minute ?? 0)
        guard let time = try? AppointmentTime(day: day.start, minuteOfDay: minute, zone: original.zone,
                                             duration: original.duration),
              time.start == start else { return nil }
        return time
    }

    func fits(_ time: AppointmentTime) -> Bool {
        !occupied.contains { $0.interval.overlaps(time.start..<time.end) }
    }

    var dropTime: AppointmentTime? {
        guard hasMoved, let proposed, proposed != original, fits(proposed) else { return nil }
        return proposed
    }

    var visibleMarks: [Date] {
        let lower = max(0, Int(floor(top / Self.pointsPerHour * 4)))
        let upper = min(Int(day.duration / Self.step), Int(ceil((top + bounds.height) / Self.pointsPerHour * 4)))
        guard lower <= upper else { return [] }
        return (lower...upper).map { day.start.addingTimeInterval(Double($0) * Self.step) }
    }

    var visibleBlocks: [PhoneDay.Entry] {
        occupied.filter { y(for: $0.interval.lowerBound) < bounds.height && y(for: $0.interval.upperBound) > 0 }
    }
}

struct PhoneDayMoveGrid: View {
    let move: PhoneDayMove
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .caption2) private var gutter: CGFloat = 69

    var body: some View {
        GeometryReader { geometry in
            let width = min(gutter, geometry.size.width / 3)
            let track = max(0, geometry.size.width - width - 10)
            let proposed = move.proposed
            let fits = proposed.map { move.fits($0) } ?? false
            ZStack(alignment: .topLeading) {
                Color(uiColor: .systemBackground)
                ForEach(move.visibleMarks, id: \.self) { mark in
                    let onHour = move.calendar.component(.minute, from: mark) == 0
                    Rectangle()
                        .fill(Color.secondary.opacity(onHour ? 0.38 : 0.15))
                        .frame(width: track, height: 1)
                        .offset(x: width, y: move.y(for: mark))
                    if onHour {
                        Text(mark.formatted(clockFormat))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                            .frame(width: width - 8, alignment: .trailing)
                            .offset(y: move.y(for: mark) - 7)
                    }
                }
                ForEach(move.visibleBlocks) { block in
                    let top = max(0, move.y(for: block.interval.lowerBound))
                    let bottom = min(geometry.size.height, move.y(for: block.interval.upperBound))
                    let height = max(0, bottom - top)
                    RoundedRectangle(cornerRadius: 6)
                        .fill(PhoneCalendarVisitSurface.blackoutTint)
                        .overlay(alignment: .topLeading) {
                            if height >= 25 {
                                Text(blockName(block)).font(.caption).foregroundStyle(.secondary)
                                    .lineLimit(1).padding(5)
                            }
                        }
                        .frame(width: track, height: height)
                        .clipped()
                        .offset(x: width, y: top)
                }
                RoundedRectangle(cornerRadius: 7)
                    .strokeBorder(.secondary.opacity(0.55), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                    .frame(width: track, height: visitHeight(move.original))
                    .offset(x: width, y: move.y(for: move.original.start))
                if let proposed {
                    liftedCard(proposed, fits: fits, width: track)
                        .offset(x: width, y: move.y(for: proposed.start))
                }
            }
            .overlay(alignment: .top) {
                Text(proposed.map { timeRange($0) } ?? "Release to cancel")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.regularMaterial, in: .capsule)
                    .padding(.top, 4)
            }
            .clipped()
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var clockFormat: Date.FormatStyle {
        var format = Date.FormatStyle(date: .omitted, time: .shortened)
        format.timeZone = move.calendar.timeZone
        return format
    }

    private func timeRange(_ visit: AppointmentTime) -> String {
        "\(visit.start.formatted(clockFormat)) – \(visit.end.formatted(clockFormat))"
    }

    private func visitHeight(_ visit: AppointmentTime) -> CGFloat {
        max(1, move.y(for: visit.end) - move.y(for: visit.start))
    }

    private func liftedCard(_ time: AppointmentTime, fits: Bool, width: CGFloat) -> some View {
        let tint = move.isRepeating ? PhoneCalendarVisitSurface.repeatTint(for: colorScheme) : .blue
        let color = fits ? tint : .red
        return VStack(alignment: .leading, spacing: 2) {
            Text(move.name).font(.caption.weight(.semibold)).lineLimit(1)
            Text(fits ? timeRange(time) : "Time unavailable").font(.caption2).lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .frame(width: width, height: max(30, visitHeight(time)), alignment: .topLeading)
        .background(color.opacity(0.18), in: .rect(cornerRadius: 7))
        .background(Color(uiColor: .systemBackground), in: .rect(cornerRadius: 7))
        .overlay { RoundedRectangle(cornerRadius: 7).strokeBorder(color, lineWidth: 2) }
        .shadow(color: .black.opacity(0.18), radius: 6, y: 3)
    }

    private func blockName(_ entry: PhoneDay.Entry) -> String {
        switch entry.kind {
        case .booked(let visit, _): visit.displayName
        case .standing(let visit, _): visit.slot.displayName
        case .blackout(let block): block.displayName
        case .hold(_, let name): name
        case .available: ""
        }
    }
}

struct PhoneVisitPress: UIViewRepresentable {
    let handle: (UIGestureRecognizer.State, CGPoint) -> Void

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isAccessibilityElement = false
        let gesture = UILongPressGestureRecognizer(target: context.coordinator,
                                                  action: #selector(Coordinator.pressed(_:)))
        gesture.minimumPressDuration = 0.38
        gesture.allowableMovement = 10
        view.addGestureRecognizer(gesture)
        return view
    }

    func updateUIView(_ view: UIView, context: Context) { context.coordinator.handle = handle }

    func makeCoordinator() -> Coordinator { Coordinator(handle: handle) }

    @MainActor
    final class Coordinator: NSObject {
        var handle: (UIGestureRecognizer.State, CGPoint) -> Void

        init(handle: @escaping (UIGestureRecognizer.State, CGPoint) -> Void) { self.handle = handle }

        @objc func pressed(_ gesture: UILongPressGestureRecognizer) {
            handle(gesture.state, gesture.location(in: gesture.view?.window))
        }
    }
}
