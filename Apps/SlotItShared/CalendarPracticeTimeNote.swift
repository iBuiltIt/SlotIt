import SwiftUI

struct CalendarPracticeTimeNote: View {
    let practiceTimeZone: TimeZone

    @Environment(\.locale) private var locale
    @Environment(\.scenePhase) private var scenePhase
    @State private var deviceTimeZoneID = TimeZone.autoupdatingCurrent.identifier

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if practiceTimeZone.identifier != deviceTimeZoneID {
                let name = practiceTimeZone.localizedName(for: .generic, locale: locale) ?? practiceTimeZone.identifier
                Text("Times in \(name)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("calendar.practice-time")
                    #if os(iOS)
                    .padding(.horizontal)
                    .padding(.bottom, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.regularMaterial)
                    #else
                    .padding(.top, 2)
                    #endif
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in
            updateDeviceTimeZone()
        }
        .onChange(of: scenePhase, initial: true) {
            if scenePhase == .active { updateDeviceTimeZone() }
        }
    }

    private func updateDeviceTimeZone() {
        deviceTimeZoneID = TimeZone.autoupdatingCurrent.identifier
    }
}
