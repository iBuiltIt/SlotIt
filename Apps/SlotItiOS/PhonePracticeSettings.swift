import SwiftUI

struct PhonePracticeSettings: View {
    let practice: PhonePractice
    let history: PhoneScheduleHistory
    let didChange: () -> Void
    let didRestore: () -> Void
    var cloudSetup: (() -> PhonePracticeSetupView)?
    @State private var sheet: Sheet?

    private enum Sheet: String, Identifiable {
        case pricing, backup, cloud, help, about
        var id: Self { self }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Practice") {
                    Button("Pricing", systemImage: "tag") { sheet = .pricing }
                    Button("Practice Backup", systemImage: "externaldrive") { sheet = .backup }
                    if cloudSetup != nil {
                        Button("Connect to iCloud", systemImage: "icloud") { sheet = .cloud }
                            .accessibilityIdentifier("settings.connectCloud")
                    }
                }
                Section("SlotIt") {
                    Button("Help", systemImage: "questionmark.circle") { sheet = .help }
                    Button("About SlotIt", systemImage: "info.circle") { sheet = .about }
                }
            }
            .buttonStyle(.plain)
            .navigationTitle("Settings")
            .sheet(item: $sheet) { choice in
                switch choice {
                case .pricing:
                    PhonePricingSettingsView(practice: practice, onEdit: history.record, didSave: didChange)
                case .backup:
                    PhoneBackupView(practice: practice, onRestored: didRestore)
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
}
