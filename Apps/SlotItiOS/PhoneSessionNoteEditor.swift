import SlotItDomain
import SlotItStore
import SwiftUI

struct PhoneSessionNoteRequest: Identifiable, Sendable {
    enum Target: Sendable {
        case booking(UUID)
        case proposal(StandingVisit)
    }

    let id: UUID
    let target: Target
    let name: String
    let time: AppointmentTime
    let originalText: String?
    let expectedRevisionID: UUID?

    init(target: Target, name: String, time: AppointmentTime, note: SessionNote?) {
        self.init(id: UUID(), target: target, name: name, time: time,
                  originalText: note?.text, expectedRevisionID: note?.revisionID)
    }

    init(id: UUID, target: Target, name: String, time: AppointmentTime,
         originalText: String?, expectedRevisionID: UUID?) {
        self.id = id
        self.target = target
        self.name = name
        self.time = time
        self.originalText = originalText
        self.expectedRevisionID = expectedRevisionID
    }

    func recoveringBookingDraft(in store: PracticeStore) throws -> (request: Self, text: String?) {
        guard case .booking(let visitID) = target,
              let draft = try store.localDraft(), draft.kind == .sessionNote else { return (self, nil) }
        let recovery = try JSONDecoder().decode(PhoneNoteDraftRecovery.self, from: draft.payload)
        guard recovery.slotID == nil, recovery.visitID == visitID else { return (self, nil) }
        let request = Self(id: draft.id, target: target, name: name, time: time, originalText: recovery.originalText,
                           expectedRevisionID: recovery.expectedRevisionID)
        return (request, recovery.text)
    }

    var booksVisit: Bool {
        if case .proposal = target { return true }
        return false
    }
}

struct PhoneNoteDraftRecovery: Codable, Sendable {
    let visitID: UUID
    let slotID: UUID?
    let start: Date
    let duration: Int
    let originalText: String?
    let expectedRevisionID: UUID?
    let text: String

    init(request: PhoneSessionNoteRequest, text: String) {
        switch request.target {
        case .booking(let id):
            visitID = id
            slotID = nil
        case .proposal(let visit):
            visitID = visit.id
            slotID = visit.slot.id
        }
        start = request.time.start
        duration = request.time.duration
        originalText = request.originalText
        expectedRevisionID = request.expectedRevisionID
        self.text = text
    }

    @MainActor
    func resolve(id: UUID, in practice: PhonePractice, bookedOnly: Bool = false) async throws -> PhoneSessionNoteRequest? {
        if let slotID {
            guard !bookedOnly else { return nil }
            let day = try await practice.day(on: start)
            for entry in day.entries {
                if case .standing(let visit, false) = entry.kind, visit.id == visitID, visit.slot.id == slotID,
                   let time = visit.time, time.start == start, time.duration == duration {
                    return PhoneSessionNoteRequest(id: id, target: .proposal(visit), name: visit.slot.displayName,
                                                   time: time, originalText: originalText, expectedRevisionID: expectedRevisionID)
                }
            }
            return nil
        }
        let appointment: Appointment? = try await practice.reader.read { store in
            if bookedOnly {
                guard try store.bookingStates().contains(where: {
                    $0.id == visitID && $0.canEdit && $0.overlappingBookingIDs.isEmpty
                }) else { return nil }
            }
            return try store.appointments().first { $0.id == visitID }
        }
        guard let appointment else { return nil }
        return PhoneSessionNoteRequest(id: id, target: .booking(visitID), name: appointment.displayName,
                                       time: appointment.time, originalText: originalText,
                                       expectedRevisionID: expectedRevisionID)
    }
}

struct PhoneSessionNoteEditor: View {
    let practice: PhonePractice
    let request: PhoneSessionNoteRequest
    let developmentAccess: SessionNoteComparisonAccess?
    let didSave: () -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var text: String
    @State private var saving = false
    @State private var confirmingDiscard = false
    @State private var saveError: String?
    @State private var draftWriteFailed = false

    init(practice: PhonePractice, request: PhoneSessionNoteRequest, recoveredText: String? = nil,
         developmentAccess: SessionNoteComparisonAccess? = nil,
         didSave: @escaping () -> Void) {
        self.practice = practice
        self.request = request
        self.developmentAccess = developmentAccess
        self.didSave = didSave
        _text = State(initialValue: recoveredText ?? request.originalText ?? "")
    }

    private var hasChanges: Bool { SessionNote.content(text) != request.originalText }

    private var canEdit: Bool {
        guard let developmentAccess else { return true }
        return scenePhase == .active && !request.booksVisit && developmentAccess.allowsEdits
            && developmentAccess.saveEdit != nil && developmentAccess.isAvailable()
    }

    var body: some View {
        NavigationStack {
            Group {
                if canEdit { noteForm }
                else { ContentUnavailableView("SlotIt data unavailable", systemImage: "lock") }
            }
            .navigationTitle("Visit Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(canEdit ? "Cancel" : "Close", action: cancel)
                        .keyboardShortcut(.cancelAction)
                        .disabled(saving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(request.booksVisit ? "Book & Save Note" : "Save", action: save)
                        .keyboardShortcut("s", modifiers: .command)
                        .disabled(!canEdit || !hasChanges || saving)
                        .accessibilityIdentifier("save-visit-note")
                }
            }
        }
        .onChange(of: text) { keepDraft() }
        .interactiveDismissDisabled(hasChanges || saving)
        .alert("Discard this note edit?", isPresented: $confirmingDiscard) {
            Button("Keep Editing", role: .cancel) {}
            Button("Discard Changes", role: .destructive) { discard() }
        }
        .alert("Couldn’t save the note", isPresented: Binding(
            get: { saveError != nil }, set: { if !$0 { saveError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(saveError ?? "")
        }
    }

    private var noteForm: some View {
        Form {
            Section {
                Text(request.name)
                    .font(.headline)
                Text(request.time.start.formatted(
                    Date.FormatStyle(calendar: practice.calendar, timeZone: practice.calendar.timeZone)
                        .weekday(.wide).month().day().year().hour().minute()
                ))
                .foregroundStyle(.secondary)
            }
            Section {
                TextEditor(text: $text)
                    .frame(minHeight: 180)
                    .accessibilityLabel("Visit note")
                    .accessibilityIdentifier("visit-note-text")
            } footer: {
                if draftWriteFailed {
                    Text("Couldn’t keep this draft for reopening. You can save the note here.")
                } else if request.originalText != nil && SessionNote.content(text) == nil {
                    Text("Saving an empty note removes it from this visit.")
                } else if request.booksVisit {
                    Text("Save to book this standing visit and keep its note.")
                }
            }
        }
    }

    private func cancel() {
        guard canEdit else {
            dismiss()
            return
        }
        if hasChanges { confirmingDiscard = true }
        else { discard() }
    }

    private func draftRecord() throws -> LocalPracticeDraft {
        let payload = try JSONEncoder().encode(PhoneNoteDraftRecovery(request: request, text: text))
        return LocalPracticeDraft(id: request.id, kind: .sessionNote, payload: payload)
    }

    private func keepDraft() {
        guard canEdit else { return }
        do {
            if hasChanges { try practice.store.saveLocalDraft(draftRecord()) }
            else { try practice.store.discardLocalDraft(id: request.id) }
            draftWriteFailed = false
        } catch {
            draftWriteFailed = true
        }
    }

    private func discard() {
        guard canEdit else {
            dismiss()
            return
        }
        do {
            try practice.store.discardLocalDraft(id: request.id)
            dismiss()
        } catch {
            saveError = "Couldn’t discard the draft. Try again."
        }
    }

    private func save() {
        guard canEdit, hasChanges, !saving else { return }
        saving = true
        do {
            try practice.store.saveLocalDraft(draftRecord())
            guard canEdit else {
                saving = false
                return
            }
            switch request.target {
            case .booking(let id):
                if let developmentAccess {
                    guard let saveEdit = developmentAccess.saveEdit else { throw PracticeSyncError.headChanged }
                    try saveEdit(.init(visitID: id, expectedRevisionID: request.expectedRevisionID,
                                       draftID: request.id, text: text))
                } else {
                    try practice.store.saveSessionNote(text, for: id, expectedRevisionID: request.expectedRevisionID,
                                                       completingDraft: request.id)
                }
            case .proposal(let occurrence):
                _ = try practice.store.bookStandingVisit(occurrence, withSessionNote: text,
                                                         expectedRevisionID: request.expectedRevisionID,
                                                         completingDraft: request.id)
            }
            didSave()
            dismiss()
        } catch SessionNoteError.changed {
            saving = false
            saveError = "This note changed while you were editing. Copy your text before reopening the note."
        } catch {
            saving = false
            saveError = "The visit or available time may have changed. Check the calendar before trying again."
        }
    }
}

struct PhonePreviousSessionNoteView: View {
    let note: PreviousSessionNote
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(note.time.start.formatted(
                        Date.FormatStyle(timeZone: note.time.zone).weekday(.wide).month().day().year()
                    ))
                    .foregroundStyle(.secondary)
                    Text(note.text)
                        .textSelection(.enabled)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
            }
            .navigationTitle("Previous Visit Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
