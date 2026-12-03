import SwiftUI
import UIKit

struct PhoneAboutView: View {
    var bundle = Bundle.main

    @Environment(\.dismiss) private var dismiss
    @AccessibilityFocusState private var copyFocused: Bool
    @State private var copied = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("Version", value: version)
                        .accessibilityIdentifier("about.version")
                    LabeledContent("Build", value: build)
                        .accessibilityIdentifier("about.build")
                    Button("Copy Version Information", systemImage: "document.on.document", action: copyVersion)
                        .accessibilityIdentifier("about.copyVersion")
                    if copied {
                        Label("Copied", systemImage: "checkmark.circle")
                            .foregroundStyle(.secondary)
                            .accessibilityFocused($copyFocused)
                            .accessibilityIdentifier("about.copied")
                            .onAppear { copyFocused = true }
                    }
                }
                Section {
                    NavigationLink {
                        terms
                    } label: {
                        Text("License and Terms")
                    }
                    .accessibilityIdentifier("about.terms")
                    NavigationLink {
                        thirdParty
                    } label: {
                        Text("Third-Party Software")
                    }
                    .accessibilityIdentifier("about.thirdParty")
                } footer: {
                    Text("© 2026 Stefan Wessels")
                }
            }
            .navigationTitle("About SlotIt")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { closeButton }
            }
        }
    }

    private var version: String { bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown" }
    private var build: String { bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown" }
    private var closeButton: some View {
        Button("Close") { dismiss() }
            .keyboardShortcut(.cancelAction)
            .accessibilityIdentifier("about.close")
    }

    private var terms: some View {
        List {
            Section {
                Text(verbatim: notice("SlotIt-Terms", extension: "txt"))
                    .textSelection(.enabled)
            }
            NavigationLink {
                textPage(title: "Unlicense", text: notice("LICENSE"))
            } label: {
                Text("Read Full Unlicense")
            }
            .accessibilityIdentifier("about.unlicense")
        }
        .navigationTitle("License and Terms")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { closeButton } }
    }

    private var thirdParty: some View {
        List {
            NavigationLink("GRDB.swift (MIT)") {
                textPage(title: "GRDB.swift", text: notice("GRDB-LICENSE", extension: "txt"))
            }
            .accessibilityIdentifier("about.grdb")
            NavigationLink("SQLite (Public Domain)") {
                textPage(title: "SQLite", text: """
                    SlotIt uses the SQLite library supplied by iOS.

                    The SQLite authors dedicated the SQLite code and documentation to the public domain.

                    https://sqlite.org/copyright.html
                    """)
            }
            .accessibilityIdentifier("about.sqlite")
        }
        .navigationTitle("Third-Party Software")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { closeButton } }
    }

    private func textPage(title: String, text: String) -> some View {
        ScrollView {
            Text(verbatim: reflowNotice(text))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
                .accessibilityIdentifier("about.notice")
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .confirmationAction) { closeButton } }
    }

    private func reflowNotice(_ text: String) -> String {
        text.components(separatedBy: "\n\n").map { paragraph in
            if paragraph.hasPrefix("SlotIt\nCopyright") { return paragraph }
            return paragraph.split(separator: "\n").joined(separator: " ")
        }.joined(separator: "\n\n")
    }

    private func notice(_ name: String, extension fileExtension: String? = nil) -> String {
        guard let url = bundle.url(forResource: name, withExtension: fileExtension),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "SlotIt couldn’t open this notice."
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func copyVersion() {
        UIPasteboard.general.string = "SlotIt \(version)\nBuild \(build)\niOS \(UIDevice.current.systemVersion)"
        copied = true
        copyFocused = true
    }
}
