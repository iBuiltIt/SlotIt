import SlotItStore
import SwiftUI

struct PhoneBackupSummaryView: View {
    let summary: PracticeBackupSummary
    let restoring: Bool

    var body: some View {
        Section(restoring ? "Backup Details" : "Verified Copy") {
            LabeledContent("Backup date", value: summary.date.formatted(date: .abbreviated, time: .shortened))
            LabeledContent("Clients", value: summary.clients.formatted())
            LabeledContent("Bookings", value: summary.bookings.formatted())
            LabeledContent("Session credit", value: summary.remainingSessions.formatted())
            LabeledContent("Edits waiting to sync", value: summary.pending.formatted())
            if summary.payments.isEmpty {
                LabeledContent("Net payments", value: "0")
            } else {
                LabeledContent("Net payments") {
                    VStack(alignment: .trailing, spacing: 4) {
                        ForEach(summary.payments.keys.sorted { $0.code < $1.code }, id: \.self) { currency in
                            let units = summary.payments[currency, default: 0]
                            Text(currency.amount(units).formatted(Decimal.FormatStyle.Currency(code: currency.code)
                                .presentation(.isoCode).precision(.fractionLength(currency.fractionDigits))))
                        }
                    }
                }
            }
        }
        .accessibilityIdentifier("backup.summary")

        if !summary.linkedFiles.isEmpty {
            Section {
                DisclosureGroup("\(summary.linkedFiles.count) linked files") {
                    ForEach(Array(summary.linkedFiles.enumerated()), id: \.offset) { _, file in
                        Text(file).font(.subheadline)
                    }
                }
            } footer: {
                Text("Back up linked documents separately.")
            }
        }
        if restoring {
            Section {
                Text("Restore saves these records and pending edits into this practice.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
