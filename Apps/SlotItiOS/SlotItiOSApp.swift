import SwiftUI
import SlotItStore

@main
struct SlotItiOSApp: App {
    var body: some Scene {
        WindowGroup {
            PhoneWorkspace()
        }
    }
}

private struct PhoneWorkspace: View {
    @State private var practice: PhonePractice?
    @State private var openError: String?
    @State private var openAttempt = 0

    var body: some View {
        Group {
            if let practice {
                DayView(practice: practice)
                    .environment(\.calendar, practice.calendar)
                    .environment(\.timeZone, practice.store.timeZone)
            } else if let openError {
                ContentUnavailableView {
                    Label("Couldn’t open SlotIt", systemImage: "calendar.badge.exclamationmark")
                } description: {
                    Text(openError)
                } actions: {
                    Button("Try Again") { openAttempt += 1 }
                }
            } else {
                ProgressView("Opening SlotIt…")
            }
        }
        .task(id: openAttempt) {
            openError = nil
            do {
                practice = try PhonePractice.open()
            } catch PracticeOpenError.newerPractice {
                openError = "Update SlotIt to open this practice."
            } catch {
                openError = "Try opening your practice again."
            }
        }
    }
}
