import SwiftUI
import SlotItStore

enum VisitLockIndicator {
    static let label = "Time locked"

    static var inline: Text {
        Text(Image(systemName: "lock.fill")).font(.caption.weight(.semibold))
    }

    static func showsInHistory(for visit: SessionVisit, at date: Date) -> Bool {
        guard visit.outcome == nil, visit.time.end > date, !visit.wasRemoved,
              case .booking(let booking) = visit.source else { return false }
        return booking.phase == .confirmed
    }
}

struct AttendanceIndicator: View {
    let count: Int

    static func label(for count: Int) -> String {
        count == 1 ? "Attended" : "\(count) people attended"
    }

    var inline: Text {
        let mark = Text(Image(systemName: "checkmark"))
        let content = count > 1 ? Text("\(count)×\u{202F}\(mark)") : mark
        return content.font(.caption.weight(.semibold))
    }

    var body: some View {
        inline
            .fixedSize()
            .accessibilityLabel(Self.label(for: count))
            #if os(macOS)
            .help(Self.label(for: count))
            #endif
    }
}

struct PaymentDueIndicator: View {
    static let label = "Needs Payment"

    static func isDue(for visit: SessionVisit, at date: Date) -> Bool {
        visit.attentionIssues(at: date).contains { $0.kind == .needsPayment && !$0.isSleeping(at: date) }
    }

    static var inline: Text {
        let dollar = Image(systemName: "dollarsign")
        let warning = Image(systemName: "exclamationmark")
        return Text("\(dollar)\u{202F}\(warning)").font(.caption.weight(.semibold))
    }

    var body: some View {
        Self.inline
            .fixedSize()
            .accessibilityLabel(Self.label)
            #if os(macOS)
            .help(Self.label)
            #endif
    }
}

struct HistoryChargeDetails: View, Identifiable {
    let id: UUID
    let lines: [String]
    @Environment(\.dismiss) private var dismiss

    init(visit: SessionVisit, expected: Bool) {
        id = visit.id
        let charges = expected ? visit.expectedCharges : visit.charges
        lines = charges.isEmpty ? [expected ? "No session use expected." : "No sessions charged."] : charges.map { charge in
            let count = (Double(charge.quarterUnits) / 4).formatted()
            let sessions = charge.quarterUnits == 4 ? "\(count) session" : "\(count) sessions"
            let package = charge.package.map { " from a \($0.people)-person package (\($0.duration) min)" } ?? ""
            return expected ? "Expected to use \(sessions)\(package)." : "Charged \(sessions)\(package)."
        }
    }

    var body: some View {
        #if os(macOS)
        VStack(alignment: .leading, spacing: 14) {
            Text("Charge Details").font(.headline).accessibilityAddTraits(.isHeader)
            details
            Button("Done") { dismiss() }
                .keyboardShortcut(.defaultAction)
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(20)
        .frame(width: 360)
        #else
        NavigationStack {
            ScrollView { details.padding() }
                .navigationTitle("Charge Details")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { dismiss() }
                    }
                }
        }
        #endif
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(lines.indices, id: \.self) { index in
                Text(lines[index]).textSelection(.enabled)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

enum BirthdayMark {
    static let symbol = "gift"
    static let tint = Color(red: 0.55, green: 0.32, blue: 0.78)
}

struct BirthdaySymbol: View {
    let phrase: String
    var announces = true

    var body: some View {
        Image(systemName: BirthdayMark.symbol)
            .foregroundStyle(BirthdayMark.tint)
            .accessibilityLabel(phrase)
            .accessibilityHidden(!announces)
            #if os(macOS)
            .help(phrase)
            #endif
    }
}

struct BirthdayBanner: View {
    let phrase: String

    var body: some View {
        Label(phrase, systemImage: BirthdayMark.symbol)
            .font(.caption.weight(.semibold))
            .foregroundStyle(BirthdayMark.tint)
            .lineLimit(2)
            .accessibilityLabel(phrase)
            .accessibilityIdentifier("birthday.banner")
            #if os(macOS)
            .help(phrase)
            #endif
    }
}
