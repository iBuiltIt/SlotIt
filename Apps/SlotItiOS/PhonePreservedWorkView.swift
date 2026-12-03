import SlotItStore
import SwiftUI

struct PhonePreservedWorkView: View {
    let summary: PracticePreservedWorkSummary

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                if summary.total == 0 {
                    ContentUnavailableView("No preserved work", systemImage: "tray")
                } else {
                    Section {
                        LabeledContent("Visit moves", value: summary.moves.formatted())
                            .accessibilityIdentifier("preserved-work.moves")
                        LabeledContent("Attendance changes", value: summary.attendanceChanges.formatted())
                            .accessibilityIdentifier("preserved-work.attendance")
                        LabeledContent("Unfinished drafts", value: summary.drafts.formatted())
                            .accessibilityIdentifier("preserved-work.drafts")
                        if summary.otherChanges > 0 {
                            LabeledContent("Other edits", value: summary.otherChanges.formatted())
                                .accessibilityIdentifier("preserved-work.other")
                        }
                    } footer: {
                        Text("SlotIt kept this work on this iPhone when it opened the restored practice.")
                    }
                }
            }
            .navigationTitle("Preserved Work")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
                }
            }
        }
    }
}
