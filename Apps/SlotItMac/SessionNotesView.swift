import SwiftUI
import SlotItDomain
import SlotItStore

struct SessionNoteRequest: Identifiable {
    enum Target {
        case booking(UUID)
        case proposal(StandingVisit)
    }

    let id = UUID()
    let target: Target
    let name: String
    let time: AppointmentTime
    var note: SessionNote?
    var verifiedAccess: SessionNoteComparisonAccess? = nil

    var title: String { note?.text == nil ? "Add Note…" : "Edit Note…" }
    var dateLabel: String {
        time.start.formatted(Date.FormatStyle(timeZone: time.zone).weekday(.wide).month(.wide).day().year().hour().minute())
    }

    var booksVisit: Bool {
        if case .proposal = target { return true }
        return false
    }
}

struct SessionNoteEditor: View {
    let practice: CalendarPractice
    let request: SessionNoteRequest
    @Environment(\.dismiss) private var dismiss
    @Environment(\.requiresVerifiedSessionNoteEditing) private var requiresVerifiedNoteEditing
    @FocusState private var editorFocused: Bool
    @State private var text: String
    @State private var error: String?

    init(practice: CalendarPractice, request: SessionNoteRequest) {
        self.practice = practice
        self.request = request
        _text = State(initialValue: request.note?.text ?? "")
    }

    private var hasChanges: Bool { SessionNote.content(text) != request.note?.text }

    private var canReadNote: Bool {
        if let access = request.verifiedAccess { return access.isAvailable() }
        return !requiresVerifiedNoteEditing
    }

    var body: some View {
        Group {
            if canReadNote {
                editor
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    Text("SlotIt data unavailable").font(.headline)
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                .padding(22)
                .frame(width: 450)
            }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Session Note").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 3) {
                Text(request.name).font(.headline)
                Text(request.dateLabel).foregroundStyle(.secondary)
            }
            TextEditor(text: $text)
                .font(.body)
                .scrollContentBackground(.hidden)
                .padding(4)
                .frame(height: 160)
                .background(.background, in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.quaternary).allowsHitTesting(false) }
                .accessibilityLabel("Session note")
                .focused($editorFocused)
            if !request.booksVisit && request.note?.text != nil && SessionNote.content(text) == nil {
                Text("Saving an empty note removes it from this visit.").foregroundStyle(.secondary)
            }
            if let error { Text(error).foregroundStyle(.red).accessibilityAddTraits(.updatesFrequently) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(request.booksVisit ? "Book Visit & Save Note" : "Save", action: save)
                    .keyboardShortcut("s", modifiers: .command)
                    .buttonStyle(.borderedProminent)
                    .disabled(!hasChanges)
            }
        }
        .padding(22)
        .frame(width: 450)
        .background { QuitDraftObserver { hasChanges ? "the session note for \(request.name)" : nil } }
        .onAppear { editorFocused = true }
    }

    private func save() {
        guard canReadNote else { return }
        do {
            try practice.saveSessionNote(text, for: request)
            dismiss()
        } catch SessionNoteError.changed {
            error = "This note changed while you were editing. You can copy your text before reopening the note."
        } catch let failure {
            error = saveMessage(failure)
        }
    }
}

struct SessionNoteButton: View {
    static let iconWidth: CGFloat = 22

    let text: String
    var previousTime: AppointmentTime?
    var edit: (() -> Void)?
    @State private var isOpen = false

    private var title: String { previousTime == nil ? "This Session’s Note" : "Previous Session’s Note" }
    private var date: String? {
        previousTime.map { time in
            time.start.formatted(Date.FormatStyle(timeZone: time.zone).weekday(.wide).month(.wide).day().year())
        }
    }

    var body: some View {
        Button {
            if let edit { edit() } else { isOpen = true }
        } label: {
            Image(systemName: previousTime == nil ? "note.text" : "clock.arrow.circlepath")
                .font(.system(size: 13, weight: .medium))
                .frame(width: Self.iconWidth, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .help(([title, date].compactMap { $0 } + [text]).joined(separator: "\n"))
        .accessibilityLabel(title)
        .popover(isPresented: $isOpen) {
            VStack(alignment: .leading, spacing: 8) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                if let date { Text(date).foregroundStyle(.secondary) }
                ScrollView {
                    Text(verbatim: text).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(maxHeight: 220)
            }
            .padding(16)
            .frame(width: 320)
        }
    }
}
