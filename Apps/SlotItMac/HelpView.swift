import SwiftUI

struct HelpView: View {
    @State private var page = "index.md"
    @State private var section: String?
    private let directory = Bundle.main.resourceURL?.appending(path: "manual", directoryHint: .isDirectory)

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if page != "index.md" {
                Button("Contents", systemImage: "chevron.left") { navigate(to: "index.md") }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 12)
                Divider()
            }
            if let source {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(Array(source.components(separatedBy: "\n\n").enumerated()), id: \.offset) { _, block in
                                paragraph(block.trimmingCharacters(in: .whitespacesAndNewlines))
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(28)
                        .id("top")
                    }
                    .onChange(of: page) { scroll.scrollTo(section ?? "top", anchor: .top) }
                    .onChange(of: section) { scroll.scrollTo(section ?? "top", anchor: .top) }
                }
            } else {
                ContentUnavailableView("SlotIt couldn’t open this Help page", systemImage: "book.closed")
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == nil, url.host == nil else { return .discarded }
            let path = url.path.isEmpty ? page : url.path
            guard path.hasSuffix(".md"), !path.contains("/"),
                  directory?.appending(path: path).checkResourceIsReachableOrFalse == true
            else { return .discarded }
            navigate(to: path, section: url.fragment)
            return .handled
        })
    }

    private var source: String? {
        guard let url = directory?.appending(path: page) else { return nil }
        return try? String(contentsOf: url, encoding: .utf8)
    }

    @ViewBuilder
    private func paragraph(_ block: String) -> some View {
        if block.hasPrefix("# ") {
            Text(block.dropFirst(2)).font(.largeTitle.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
        } else if block.hasPrefix("## ") {
            let title = String(block.dropFirst(3))
            Text(title).font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.top, 8)
                .id(title.lowercased().replacingOccurrences(of: " ", with: "-"))
        } else {
            Text((try? AttributedString(markdown: block)) ?? AttributedString(block))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func navigate(to page: String, section: String? = nil) {
        self.section = section
        self.page = page
    }
}

private extension URL {
    var checkResourceIsReachableOrFalse: Bool { (try? checkResourceIsReachable()) == true }
}
