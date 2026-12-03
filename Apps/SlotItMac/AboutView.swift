import AppKit
import SwiftUI

struct AboutCommand: View {
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        Button("About SlotIt") { openWindow(id: "about") }
    }
}

struct AboutView: View {
    private enum Page {
        case summary, terms, unlicense, thirdParty
    }

    private enum Component: String, CaseIterable, Identifiable {
        case grdb = "GRDB.swift (MIT)"
        case sqlite = "SQLite (public domain)"

        var id: Self { self }
        var notice: String {
            switch self {
            case .grdb:
                AboutView.bundledText("GRDB-LICENSE", extension: "txt")
            case .sqlite:
                """
                SlotIt uses the SQLite library supplied by macOS.

                The SQLite authors dedicated the SQLite code and documentation to the public domain.

                https://sqlite.org/copyright.html
                """
            }
        }
    }

    @Environment(\.dismissWindow) private var dismissWindow
    @State private var page: Page = .summary
    @State private var component: Component = .grdb
    @State private var copiedVersion = false

    private let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "Unknown"
    private let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "Unknown"

    var body: some View {
        VStack(spacing: 18) {
            switch page {
            case .summary:
                summary
            case .terms:
                detail(title: "License and terms", text: Self.terms)
            case .unlicense:
                detail(title: "Unlicense", text: Self.unlicense)
            case .thirdParty:
                detail(title: "Third-party software", text: component.notice)
            }

            HStack {
                if page != .summary {
                    Button("Back") { page = page == .unlicense ? .terms : .summary }
                        .keyboardShortcut(.cancelAction)
                }
                Spacer()
                if page == .terms {
                    Button("Read full Unlicense…") { page = .unlicense }
                }
                if page == .summary {
                    Button("Close", action: close)
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button("Close", action: close)
                }
            }
        }
        .padding(24)
        .frame(minWidth: 470, minHeight: 390)
        .onDisappear {
            page = .summary
            component = .grdb
            copiedVersion = false
        }
    }

    private var summary: some View {
        VStack(spacing: 10) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .scaledToFit()
                .frame(width: 88, height: 88)
                .accessibilityHidden(true)
            Text("SlotIt")
                .font(.system(size: 28, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            Text("Who’s coming, and when?")
            Text("Version \(version) · Build \(build)")
                .foregroundStyle(.secondary)
            Button(copiedVersion ? "Copied" : "Copy version information", action: copyVersion)
            Text("© 2026 Stefan Wessels")
                .padding(.top, 6)
            Text("Provided as is, without warranty.")
                .foregroundStyle(.secondary)
            HStack(spacing: 12) {
                Button("License and terms…") { page = .terms }
                Button("Third-party software…") {
                    component = .grdb
                    page = .thirdParty
                }
            }
            .padding(.top, 6)
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func detail(title: String, text: String) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            if page == .thirdParty {
                Picker("Third-party component", selection: $component) {
                    ForEach(Component.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .labelsHidden()
            }
            ScrollView {
                Text(verbatim: text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .id(page == .thirdParty ? component.id : nil)
            .background(.background, in: RoundedRectangle(cornerRadius: 8))
            .overlay {
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color(nsColor: .separatorColor))
                    .allowsHitTesting(false)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func close() {
        dismissWindow(id: "about")
    }

    private func copyVersion() {
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        let os = ProcessInfo.processInfo.operatingSystemVersionString
        let information = "SlotIt \(version)\nBuild \(build)\nmacOS \(os) (\(architecture))"
        NSPasteboard.general.clearContents()
        copiedVersion = NSPasteboard.general.setString(information, forType: .string)
    }

    private static let terms = bundledText("SlotIt-Terms", extension: "txt")
    private static let unlicense = bundledText("LICENSE")

    private nonisolated static func bundledText(_ name: String, extension fileExtension: String? = nil) -> String {
        guard let url = Bundle.main.url(forResource: name, withExtension: fileExtension),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "SlotIt couldn’t open this notice."
        }
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
