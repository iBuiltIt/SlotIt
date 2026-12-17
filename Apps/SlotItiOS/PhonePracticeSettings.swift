import SwiftUI

struct PhonePracticeSettings: View {
    let practice: PhonePractice
    let history: PhoneScheduleHistory
    let didChange: () -> Void
    let didRestore: () -> Void
    var cloudSetup: (() -> PhonePracticeSetupView)?
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.tracksPayments) private var tracksPayments
    @ScaledMetric(relativeTo: .body) private var iconWidth = 24.0
    @State private var sheet: Sheet?

    private enum Sheet: String, Identifiable {
        case hours, pricing, backup, cloud, help, about
        var id: Self { self }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Account") {
                    PaymentTrackingToggle(enabled: tracksPayments) { enabled in
                        try practice.store.setTracksPayments(enabled)
                        didChange()
                    }
                    settingsButton("Practice Hours", icon: "clock", opens: .hours)
                    if tracksPayments { settingsButton("Pricing", icon: "tag", opens: .pricing) }
                    settingsButton("Backup & Restore", icon: "externaldrive", opens: .backup)
                    if cloudSetup != nil {
                        settingsButton("Connect to iCloud", icon: "icloud", opens: .cloud)
                            .accessibilityIdentifier("settings.connectCloud")
                    }
                }
                Section("SlotIt") {
                    settingsButton("Help", icon: "questionmark.circle", opens: .help)
                    settingsButton("About SlotIt", icon: "info.circle", opens: .about)
                }
            }
            .buttonStyle(.plain)
            .navigationTitle("Settings")
            .phoneWorkspaceMenu()
            .sheet(item: $sheet) { choice in
                switch choice {
                case .hours:
                    PracticeHoursSettings(store: practice.store, reader: practice.reader, didSave: { didChange() })
                case .pricing:
                    PhonePricingSettingsView(practice: practice, onEdit: history.record, didSave: didChange)
                case .backup:
                    PhoneBackupView(practice: practice, destination: .local(didRestore))
                case .cloud:
                    cloudSetup?()
                case .help:
                    PhoneHelpView()
                case .about:
                    PhoneAboutView()
                }
            }
        }
    }

    private func settingsButton(_ title: LocalizedStringKey, icon: String, opens destination: Sheet) -> some View {
        Button { sheet = destination } label: {
            if dynamicTypeSize.isAccessibilitySize {
                HStack(alignment: .firstTextBaseline, spacing: 12) {
                    Image(systemName: icon)
                        .foregroundStyle(.tint)
                        .frame(width: iconWidth)
                        .accessibilityHidden(true)
                    Text(title)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            } else {
                Label(title, systemImage: icon)
            }
        }
    }
}
