import SwiftUI

struct HelpSearchAction {
    let focus: () -> Void
    let previous: (() -> Void)?
    let next: (() -> Void)?
}

private struct HelpBlock: Decodable {
    let text: String
    let level: Int?
    let anchor: String?
    let imagePath: String?
    let caption: String?

    var formattedText: AttributedString {
        (try? AttributedString(markdown: text)) ?? AttributedString(text)
    }
}

private struct HelpSection: Identifiable {
    let page: String
    let chapter: String
    let heading: String
    let anchor: String
    var paragraphs: [String] = []

    var id: String { page + "#" + anchor }

    static func index(_ topics: [String: [HelpBlock]]) -> [Self] {
        var sections: [Self] = []
        for page in topics.keys.sorted() {
            guard let blocks = topics[page], let chapter = blocks.first?.text else { continue }
            for block in blocks {
                if let anchor = block.anchor {
                    sections.append(Self(page: page, chapter: chapter, heading: block.text, anchor: anchor))
                } else if sections.last?.page == page {
                    sections[sections.count - 1].paragraphs.append(String(block.formattedText.characters))
                    if let caption = block.caption { sections[sections.count - 1].paragraphs.append(caption) }
                }
            }
        }
        return sections
    }

    func result(for terms: [String]) -> HelpResult? {
        let body = paragraphs.joined(separator: " ")
        let searchable = heading + " " + body
        guard terms.allSatisfy({ searchable.localizedStandardContains($0) }) else { return nil }
        let paragraph = paragraphs.first { line in terms.contains { line.localizedStandardContains($0) } }
        let words = (paragraph ?? paragraphs.first ?? "").split(whereSeparator: \.isWhitespace)
        let match = words.firstIndex { word in terms.contains { String(word).localizedStandardContains($0) } } ?? 0
        let start = max(0, match - 7)
        let end = min(words.count, start + 25)
        let excerpt = (start > 0 ? "… " : "") + words[start..<end].joined(separator: " ") + (end < words.count ? " …" : "")
        return HelpResult(section: self, excerpt: excerpt, headingMatch: terms.allSatisfy { heading.localizedStandardContains($0) })
    }
}

private struct HelpResult: Identifiable {
    let section: HelpSection
    let excerpt: String
    let headingMatch: Bool
    var id: String { section.id }
}

private struct HelpPicture: Identifiable {
    let id: String
    let image: NSImage
    let description: String
    let caption: String
}

// Scroll after AppKit has laid out the newly opened chapter and its search controls.
private struct HelpReadingAnchor: NSViewRepresentable {
    final class Marker: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, let window, let scroll = enclosingScrollView,
                      let document = scroll.documentView else { return }
                window.contentView?.layoutSubtreeIfNeeded()
                let boundsInDocument = convert(bounds, to: document)
                let y = document.isFlipped ? boundsInDocument.minY :
                    boundsInDocument.maxY - scroll.contentView.bounds.height
                document.scroll(NSPoint(x: 0, y: y))
            }
        }
    }

    func makeNSView(context: Context) -> Marker { Marker() }
    func updateNSView(_ view: Marker, context: Context) {}
}

struct HelpView: View {
    private static let topics: [String: [HelpBlock]] = {
        guard let url = Bundle.main.url(forResource: "HelpTopics", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: [HelpBlock]].self, from: data)) ?? [:]
    }()
    private static let sections = HelpSection.index(topics)

    @State private var page = "index.md"
    @State private var targetBlock = 0
    @State private var navigationCount = 0
    @State private var query = ""
    @State private var selectedResultID: String?
    @State private var readingResult = false
    @FocusState private var searchFocused: Bool
    @State private var enlarged: HelpPicture?

    var body: some View {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        let searching = !terms.isEmpty
        let results = searching ? Self.sections.compactMap { $0.result(for: terms) }.sorted {
            if $0.headingMatch != $1.headingMatch { return $0.headingMatch }
            return $0.id < $1.id
        } : []
        let index = results.firstIndex { $0.id == selectedResultID }
        let showingList = searching && !readingResult
        let previous = adjacentAction(in: results, at: (index ?? 0) - 1)
        let next = adjacentAction(in: results, at: (index ?? -1) + 1)

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                if page != "index.md" || searching {
                    Button("Contents", systemImage: "list.bullet") {
                        updateQuery("")
                        navigate(to: "index.md")
                    }
                }
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Search Help", text: Binding(get: { query }, set: updateQuery))
                        .textFieldStyle(.plain)
                        .focused($searchFocused)
                        .onSubmit {
                            if let result = index.map({ results[$0] }) ?? results.first { open(result) }
                        }
                    if !query.isEmpty {
                        Button { updateQuery(""); searchFocused = true } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear search")
                    }
                }
                .padding(7)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 10)
            Divider()
            if readingResult, let index {
                HStack {
                    Button("Results", systemImage: "chevron.left") { readingResult = false }
                    Spacer()
                    Button("Previous") { previous?() }.disabled(previous == nil)
                        .help("Previous result (⌥←)")
                    Text("\(index + 1) of \(results.count)").monospacedDigit()
                    Button("Next") { next?() }.disabled(next == nil)
                        .help("Next result (⌥→)")
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 7)
                Divider()
            }
            ZStack {
                article
                    .opacity(showingList ? 0 : 1)
                    .disabled(showingList)
                    .accessibilityHidden(showingList)
                if searching {
                    searchResults(results)
                        .opacity(showingList ? 1 : 0)
                        .allowsHitTesting(showingList)
                        .disabled(!showingList)
                        .accessibilityHidden(!showingList)
                }
            }
        }
        .focusedSceneValue(\.helpSearchAction, HelpSearchAction(focus: { searchFocused = true },
                                                              previous: previous, next: next))
        .sheet(item: $enlarged) { picture in
            let available = NSScreen.main?.visibleFrame.size ?? CGSize(width: 1024, height: 768)
            VStack(alignment: .trailing, spacing: 12) {
                Image(nsImage: picture.image)
                    .resizable().scaledToFit()
                    .accessibilityLabel(picture.description)
                HStack {
                    Text(picture.caption)
                    Spacer()
                    Button("Close") { enlarged = nil }.keyboardShortcut(.cancelAction)
                }
            }
            .padding(20)
            .frame(width: min(picture.image.size.width + 40, available.width * 0.9),
                   height: min(picture.image.size.height + 96, available.height * 0.85))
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
    private var article: some View {
        if let blocks = Self.topics[page] {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(blocks.indices, id: \.self) { index in
                        paragraph(blocks[index])
                            .background {
                                if index == targetBlock {
                                    HelpReadingAnchor()
                                        .id(navigationCount)
                                        .allowsHitTesting(false)
                                        .accessibilityHidden(true)
                                }
                            }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(28)
            }
        } else {
            ContentUnavailableView("SlotIt couldn’t open this Help page", systemImage: "book.closed")
        }
    }

    @ViewBuilder
    private func searchResults(_ results: [HelpResult]) -> some View {
        if results.isEmpty {
            ContentUnavailableView("No matches in Help", systemImage: "magnifyingglass",
                                   description: Text("Try another word, such as “visit” or “client”."))
        } else {
            ScrollViewReader { scroll in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(results) { result in
                            Button { open(result) } label: {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(result.section.heading).font(.headline).foregroundStyle(Color.accentColor)
                                    if result.section.heading != result.section.chapter {
                                        Text(result.section.chapter).font(.caption).foregroundStyle(.secondary)
                                    }
                                    if !result.excerpt.isEmpty { Text(result.excerpt) }
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 10)
                                .padding(.horizontal, 8)
                                .background(result.id == selectedResultID ? Color.accentColor.opacity(0.15) : .clear,
                                            in: RoundedRectangle(cornerRadius: 6))
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(result.id == selectedResultID ? .isSelected : [])
                            .id(result.id)
                            Divider()
                        }
                    }
                    .padding(.horizontal, 24)
                }
                .onChange(of: readingResult) { _, reading in
                    if !reading, let selectedResultID { scroll.scrollTo(selectedResultID) }
                }
            }
        }
    }

    @ViewBuilder
    private func paragraph(_ block: HelpBlock) -> some View {
        if let level = block.level {
            Text(block.text)
                .font(level == 1 ? .largeTitle.weight(.semibold) : .title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.top, level == 1 ? 0 : 8)
        } else if let path = block.imagePath {
            if let url = Bundle.main.resourceURL?.appending(path: "manual").appending(path: path),
               let image = NSImage(contentsOf: url) {
                let caption = block.caption ?? ""
                let size = image.size
                let previewScale = min(2.0 / 3.0, 260 / size.width, 210 / size.height)
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        enlarged = HelpPicture(id: path, image: image, description: block.text, caption: caption)
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Image(nsImage: image)
                                .resizable().scaledToFit()
                                .frame(width: size.width * previewScale, height: size.height * previewScale)
                            Label("Enlarge picture", systemImage: "plus.magnifyingglass")
                                .font(.callout).foregroundStyle(Color.accentColor)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Enlarge picture. " + block.text)
                    .help("Enlarge picture")
                    Text(caption).font(.callout).foregroundStyle(.secondary)
                }
            } else { Text(block.text) }
        } else {
            Text(block.formattedText).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func open(_ result: HelpResult) {
        selectedResultID = result.id
        readingResult = true
        navigate(to: result.section.page, section: result.section.anchor)
    }

    private func adjacentAction(in results: [HelpResult], at index: Int) -> (() -> Void)? {
        guard results.indices.contains(index) else { return nil }
        return { open(results[index]) }
    }

    private func updateQuery(_ value: String) {
        guard query != value else { return }
        query = value
        selectedResultID = nil
        readingResult = false
    }

    private func navigate(to page: String, section: String? = nil) {
        searchFocused = false
        self.page = page
        targetBlock = section.flatMap { anchor in Self.topics[page]?.firstIndex { $0.anchor == anchor } } ?? 0
        navigationCount += 1
    }
}
