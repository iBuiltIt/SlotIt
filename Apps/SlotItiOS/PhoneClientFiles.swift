import QuickLook
import SlotItDomain
import SlotItStore
import SwiftUI
import UniformTypeIdentifiers

struct PhoneClientFile: Codable, Equatable {
    let url: URL
    private let bookmark: Data

    init(picking url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        self.url = url
        bookmark = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    var location: ClientFileLocation { ClientFileLocation(url: url, bookmark: bookmark) }
}

// Keep the security scope open until the system preview or share sheet closes.
final class PhoneFilePreview: Sendable, Identifiable {
    let url: URL
    private let scoped: Bool

    private init(url: URL) {
        self.url = url
        scoped = url.startAccessingSecurityScopedResource()
    }

    deinit {
        if scoped { url.stopAccessingSecurityScopedResource() }
    }

    static func open(_ bookmark: Data) async throws -> PhoneFilePreview {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: .withoutUI, relativeTo: nil,
                          bookmarkDataIsStale: &stale)
        guard !stale, url.isFileURL else { throw CocoaError(.fileReadNoPermission) }
        let preview = PhoneFilePreview(url: url)
        var error: NSError?
        var readable = false
        NSFileCoordinator().coordinate(readingItemAt: url, options: .withoutChanges, error: &error) { file in
            readable = FileManager.default.isReadableFile(atPath: file.path)
        }
        if let error { throw error }
        guard readable else { throw CocoaError(.fileReadNoPermission) }
        return preview
    }
}

struct PhoneClientFiles: View {
    let practice: PhonePractice
    let profile: ClientProfile
    let files: [ClientReference]
    let locations: [UUID: ClientFileLocation]
    let didChange: (ClientProfile, PhoneProfileEditReceipt?) -> Void

    var body: some View {
        Section {
            ForEach(files) { reference in
                PhoneClientFileRow(practice: practice, profile: profile, reference: reference,
                                   bookmark: locations[reference.id]?.bookmark, didChange: didChange)
            }
        } header: {
            Text("Files")
        } footer: {
            Text("Locating a file gives SlotIt access on this iPhone only.")
        }
    }
}

private struct PhoneClientFileRow: View {
    let practice: PhonePractice
    let profile: ClientProfile
    let reference: ClientReference
    let bookmark: Data?
    let didChange: (ClientProfile, PhoneProfileEditReceipt?) -> Void

    @Environment(\.phoneConnectedHistoryCanWrite) private var canWrite
    @State private var locatingRevision: UUID?
    @State private var picking = false
    @State private var opening = false
    @State private var preview: PhoneFilePreview?
    @State private var unavailable = false
    @State private var failure: String?

    var body: some View {
        HStack {
            if bookmark != nil {
                Button {
                    opening = true
                } label: {
                    Label(reference.label, systemImage: "doc")
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                if opening {
                    ProgressView()
                } else {
                    Menu {
                        Button("Locate File…") { locate() }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Options for \(reference.label)")
                }
            } else {
                Text(reference.label)
                Spacer()
                Button { locate() } label: {
                    Text("Locate File…").frame(minHeight: 44).contentShape(Rectangle())
                }
                .accessibilityLabel("Locate File for \(reference.label)")
            }
        }
        .buttonStyle(.borderless)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.data], onCompletion: link)
        .onChange(of: bookmark) {
            opening = false
            preview = nil
        }
        .task(id: opening) {
            guard opening, let bookmark else { return }
            do {
                let file = try await PhoneFilePreview.open(bookmark)
                guard !Task.isCancelled else { return }
                preview = file
            } catch {
                guard !Task.isCancelled else { return }
                unavailable = true
            }
            opening = false
        }
        .sheet(item: $preview) { file in
            NavigationStack {
                Group {
                    if QLPreviewController.canPreview(file.url as NSURL) {
                        PhoneDocumentPreview(file: file)
                    } else {
                        ContentUnavailableView("Preview unavailable", systemImage: "doc")
                    }
                }
                .navigationTitle(file.url.lastPathComponent)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Done") { preview = nil }
                    }
                    ToolbarItem(placement: .primaryAction) {
                        ShareLink(item: file.url)
                    }
                }
            }
        }
        .alert("Couldn’t open the file", isPresented: $unavailable) {
            Button("Locate File…") { locate() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Check that “\(reference.label)” is available in Files or choose it again on this iPhone.")
        }
        .alert("Couldn’t link the file", isPresented: Binding(
            get: { failure != nil }, set: { if !$0 { failure = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(failure ?? "")
        }
    }

    private func locate() {
        locatingRevision = profile.revisionID
        picking = true
    }

    private func link(_ result: Result<URL, Error>) {
        guard let locatingRevision, canWrite?() != false else { return }
        do {
            let file = try PhoneClientFile(picking: result.get())
            let edit = try practice.store.editClientProfile(clientID: profile.client.id,
                expectedRevisionID: locatingRevision, name: profile.client.name, details: profile.details,
                fileLocations: [reference.id: file.location])
            let receipt = edit.before == edit.after ? nil :
                PhoneProfileEditReceipt(title: "Locate File", before: edit.before, after: edit.after)
            didChange(edit.after.profile, receipt)
        } catch {
            failure = (error as? ScheduleError) == .clientProfileChanged
                ? "This profile changed. Check the file label and try again."
                : "Check that you can open the file in Files, then try again."
        }
    }
}

private struct PhoneDocumentPreview: UIViewControllerRepresentable {
    let file: PhoneFilePreview

    func makeCoordinator() -> Coordinator { Coordinator(file: file) }

    func makeUIViewController(context: Context) -> QLPreviewController {
        let controller = QLPreviewController()
        controller.dataSource = context.coordinator
        return controller
    }

    func updateUIViewController(_ controller: QLPreviewController, context: Context) {}

    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let file: PhoneFilePreview

        init(file: PhoneFilePreview) { self.file = file }

        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }

        func previewController(_ controller: QLPreviewController, previewItemAt index: Int) -> QLPreviewItem {
            file.url as NSURL
        }
    }
}
