import Foundation

struct PhoneHelpLocation: Equatable {
    let topic: String
    var section: String? = nil
}

struct PhoneHelpTopics {
    static let contents = "index.md"

    struct Block: Decodable {
        let text: String
        let level: Int?
        let anchor: String?
        let imagePath: String?
        let caption: String?

        var attributedText: AttributedString {
            (try? AttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
                ?? AttributedString(text)
        }
    }

    struct Match: Identifiable {
        let location: PhoneHelpLocation
        let chapter: String
        let heading: String
        let excerpt: String
        fileprivate let headingMatch: Bool

        var id: String { location.topic + "#" + (location.section ?? "") }
    }

    private struct Section {
        let topic: String
        let chapter: String
        let heading: String
        let anchor: String
        var paragraphs: [String] = []

        func match(_ terms: [String]) -> Match? {
            let searchable = ([heading] + paragraphs).joined(separator: " ")
            guard terms.allSatisfy({ searchable.localizedStandardContains($0) }) else { return nil }
            let paragraph = paragraphs.first { text in terms.contains { text.localizedStandardContains($0) } }
            let words = (paragraph ?? paragraphs.first ?? "").split(whereSeparator: \.isWhitespace)
            let firstMatch = words.firstIndex { word in terms.contains { String(word).localizedStandardContains($0) } } ?? 0
            let start = max(0, firstMatch - 7)
            let end = min(words.count, start + 25)
            let excerpt = (start > 0 ? "… " : "") + words[start..<end].joined(separator: " ") + (end < words.count ? " …" : "")
            return Match(location: PhoneHelpLocation(topic: topic, section: anchor), chapter: chapter, heading: heading,
                         excerpt: excerpt, headingMatch: terms.allSatisfy { heading.localizedStandardContains($0) })
        }
    }

    private let manualRoot: URL?
    private let topics: [String: [Block]]
    private let sections: [Section]

    init(bundle: Bundle) {
        let url = bundle.url(forResource: "HelpTopics", withExtension: "json")
        let index = url.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([String: [Block]].self, from: $0) } ?? [:]
        self.init(index: index, manualRoot: bundle.resourceURL?.appending(path: "manual", directoryHint: .isDirectory))
    }

    init(index: [String: [Block]], manualRoot: URL?) {
        self.topics = index
        self.manualRoot = manualRoot
        var sections: [Section] = []
        for topic in index.keys.sorted() {
            guard let blocks = index[topic], let chapter = blocks.first?.text else { continue }
            for block in blocks {
                if let anchor = block.anchor {
                    sections.append(Section(topic: topic, chapter: chapter, heading: block.text, anchor: anchor))
                } else if sections.last?.topic == topic {
                    sections[sections.count - 1].paragraphs.append(String(block.attributedText.characters))
                    if let caption = block.caption { sections[sections.count - 1].paragraphs.append(caption) }
                }
            }
        }
        self.sections = sections
    }

    func blocks(in topic: String) -> [Block]? { topics[topic] }

    func blockIndex(for location: PhoneHelpLocation) -> Int {
        guard let anchor = location.section else { return 0 }
        return topics[location.topic]?.firstIndex { $0.anchor == anchor } ?? 0
    }

    func target(for link: URL, in topic: String) -> PhoneHelpLocation? {
        guard link.scheme == nil, link.host == nil, link.query() == nil else { return nil }
        let path = link.path(percentEncoded: false)
        let destination = path.isEmpty ? topic : path
        guard let blocks = topics[destination] else { return nil }
        let anchor = link.fragment(percentEncoded: false)
        if let anchor, !blocks.contains(where: { $0.anchor == anchor }) { return nil }
        return PhoneHelpLocation(topic: destination, section: anchor)
    }

    func pictureURL(_ path: String) -> URL? {
        guard let manualRoot, path.hasPrefix("images/"), !path.split(separator: "/").contains("..") else { return nil }
        return manualRoot.appending(path: path, directoryHint: .notDirectory)
    }

    func search(_ query: String) -> [Match] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return [] }
        return sections.compactMap { $0.match(terms) }.sorted {
            if $0.headingMatch != $1.headingMatch { return $0.headingMatch }
            return $0.id < $1.id
        }
    }
}
