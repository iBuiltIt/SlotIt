import SwiftUI

struct HelpView: View {
    private struct Block: Decodable {
        let text: String
        let level: Int?
        let anchor: String?
    }

    private enum Target: Hashable {
        case top
        case section(String)
    }

    private static let topics: [String: [Block]] = {
        guard let url = Bundle.main.url(forResource: "HelpTopics", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: [Block]].self, from: data)) ?? [:]
    }()

    @State private var page = "index.md"
    @State private var target = Target.top

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if page != "index.md" {
                Button("Contents", systemImage: "chevron.left") { navigate(to: "index.md") }
                    .padding(.horizontal, 28)
                    .padding(.vertical, 12)
                Divider()
            }
            if let blocks = Self.topics[page] {
                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 14) {
                            ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                                paragraph(block)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(28)
                        .id(Target.top)
                    }
                    .onChange(of: page) { scroll.scrollTo(target, anchor: .top) }
                    .onChange(of: target) { scroll.scrollTo(target, anchor: .top) }
                }
            } else {
                ContentUnavailableView("SlotIt couldn’t open this Help page", systemImage: "book.closed")
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            guard url.scheme == nil, url.host == nil else { return .discarded }
            let path = url.path.isEmpty ? page : url.path
            guard Self.topics[path] != nil else { return .discarded }
            navigate(to: path, section: url.fragment(percentEncoded: false))
            return .handled
        })
    }

    @ViewBuilder
    private func paragraph(_ block: Block) -> some View {
        if let level = block.level, let anchor = block.anchor {
            Text(block.text)
                .font(level == 1 ? .largeTitle.weight(.semibold) : .title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.top, level == 1 ? 0 : 8)
                .id(Target.section(anchor))
        } else {
            Text((try? AttributedString(markdown: block.text)) ?? AttributedString(block.text))
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func navigate(to page: String, section: String? = nil) {
        target = section.map(Target.section) ?? .top
        self.page = page
    }
}
