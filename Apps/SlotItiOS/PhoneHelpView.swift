import SwiftUI
import UIKit

struct PhoneHelpView: View {
    private struct ReadingPlace {
        let location: PhoneHelpLocation
        let block: Int
    }

    private let topics: PhoneHelpTopics
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searchFocused: Bool
    @AccessibilityFocusState private var focusedResult: String?
    @State private var location: PhoneHelpLocation
    @State private var target: Int
    @State private var visibleBlock: Int?
    @State private var jump = UUID()
    @State private var completedJump: UUID?
    @State private var history: [ReadingPlace] = []
    @State private var forwardHistory: [ReadingPlace] = []
    @State private var query = ""
    @State private var selectedResult: String?
    @State private var readingResult = false
    @State private var picture: PhoneHelpPicture?

    init(topic: String = PhoneHelpTopics.contents, section: String? = nil, bundle: Bundle = .main) {
        let topics = PhoneHelpTopics(bundle: bundle)
        self.topics = topics
        let location = topics.blocks(in: topic) == nil
            ? PhoneHelpLocation(topic: PhoneHelpTopics.contents)
            : PhoneHelpLocation(topic: topic, section: section)
        _location = State(initialValue: location)
        _target = State(initialValue: topics.blockIndex(for: location))
    }

    var body: some View {
        let results = topics.search(query)
        let index = results.firstIndex { $0.id == selectedResult }
        NavigationStack {
            VStack(spacing: 0) {
                searchField(results, index: index)
                if readingResult, let index {
                    resultControls(results, index: index)
                }
                Divider()
                ZStack {
                    article
                        .opacity(showingResults ? 0 : 1)
                        .disabled(showingResults)
                        .allowsHitTesting(!showingResults)
                        .accessibilityHidden(showingResults)
                    if searching {
                        searchResults(results)
                            .opacity(showingResults ? 1 : 0)
                            .disabled(!showingResults)
                            .allowsHitTesting(showingResults)
                            .accessibilityHidden(!showingResults)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("SlotIt Help")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    if location.topic != PhoneHelpTopics.contents || searching {
                        Button("Contents", action: openContents)
                            .accessibilityIdentifier("help.contents")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.cancelAction)
                        .accessibilityIdentifier("help.close")
                }
            }
        }
        .safeAreaInset(edge: .bottom, alignment: .leading, spacing: 0) {
            if !showingResults {
                PhoneNavigationControls(canGoBack: !history.isEmpty, canGoForward: !forwardHistory.isEmpty,
                                        back: goBack, forward: goForward, accessibilityPrefix: "sheet")
            }
        }
        .sheet(item: $picture) { image in PhoneHelpPictureView(picture: image) }
        .environment(\.openURL, OpenURLAction { url in
            guard let destination = topics.target(for: url, in: location.topic) else { return .discarded }
            navigate(to: destination, remembering: true)
            return .handled
        })
    }

    private var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    private var showingResults: Bool { searching && !readingResult }

    private func searchField(_ results: [PhoneHelpTopics.Match], index: Int?) -> some View {
        HStack(spacing: 4) {
            Button("Find in Help", systemImage: "magnifyingglass") { searchFocused = true }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .keyboardShortcut("f", modifiers: .command)
            TextField("Search Help", text: Binding(get: { query }, set: updateQuery))
                .focused($searchFocused)
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
                .accessibilityIdentifier("help.search")
                .onSubmit {
                    if let result = index.map({ results[$0] }) ?? results.first { open(result) }
                }
            if !query.isEmpty {
                Button("Clear Search", systemImage: "xmark.circle.fill") {
                    updateQuery("")
                    searchFocused = true
                }
                .labelStyle(.iconOnly)
                .frame(minWidth: 44, minHeight: 44)
                .accessibilityIdentifier("help.clearSearch")
            }
        }
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    private func resultControls(_ results: [PhoneHelpTopics.Match], index: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                resultsButton
                Spacer(minLength: 4)
                adjacentControls(results, index: index)
            }
            HStack(spacing: 8) {
                Button("Results", systemImage: "list.bullet") { readingResult = false }
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
                    .accessibilityIdentifier("help.results")
                Spacer(minLength: 4)
                adjacentControls(results, index: index, compact: true)
            }
            VStack(alignment: .leading, spacing: 2) {
                resultsButton
                adjacentControls(results, index: index, vertical: true)
            }
        }
        .padding(.horizontal)
        .padding(.bottom, 8)
    }

    private var resultsButton: some View {
        Button("Results", systemImage: "chevron.backward") {
            readingResult = false
        }
        .accessibilityIdentifier("help.results")
    }

    private func adjacentControls(_ results: [PhoneHelpTopics.Match], index: Int, vertical: Bool = false,
                                  compact: Bool = false) -> some View {
        let layout = vertical ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
                              : AnyLayout(HStackLayout(spacing: compact ? 8 : 12))
        return layout {
            matchStep("Previous", icon: "chevron.left", compact: compact) { openAdjacent(results, at: index - 1) }
                .disabled(index == 0)
                .keyboardShortcut(.leftArrow, modifiers: .option)
                .accessibilityIdentifier("help.previousMatch")
            Text("\(index + 1) of \(results.count)").monospacedDigit().foregroundStyle(.secondary)
            matchStep("Next", icon: "chevron.right", compact: compact) { openAdjacent(results, at: index + 1) }
                .disabled(index + 1 == results.count)
                .keyboardShortcut(.rightArrow, modifiers: .option)
                .accessibilityIdentifier("help.nextMatch")
        }
    }

    private func matchStep(_ title: LocalizedStringKey, icon: String, compact: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            if compact {
                Label(title, systemImage: icon)
                    .labelStyle(.iconOnly)
                    .frame(minWidth: 44, minHeight: 44)
            } else {
                Text(title)
            }
        }
    }

    @ViewBuilder
    private var article: some View {
        if let blocks = topics.blocks(in: location.topic) {
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        ForEach(blocks.indices, id: \.self) { index in
                            paragraph(blocks[index]).id(index)
                        }
                    }
                    .scrollTargetLayout()
                    .frame(maxWidth: 660, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding()
                }
                .scrollPosition(id: $visibleBlock, anchor: .top)
                .accessibilityIdentifier("help.article.\(location.topic)")
                .task(id: jump) {
                    let requested = jump
                    guard completedJump != requested else { return }
                    await Task.yield()
                    guard !Task.isCancelled, requested == jump else { return }
                    scroll.scrollTo(target, anchor: .top)
                    completedJump = requested
                }
            }
        } else {
            ContentUnavailableView("SlotIt couldn’t open this Help page", systemImage: "book.closed")
        }
    }

    @ViewBuilder
    private func paragraph(_ block: PhoneHelpTopics.Block) -> some View {
        if let level = block.level {
            Text(block.text)
                .font(level == 1 ? .title.weight(.semibold) : .title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)
                .padding(.top, level == 1 ? 0 : 7)
                .accessibilityIdentifier("help.heading.\(block.anchor ?? "")")
        } else if let path = block.imagePath {
            if let url = topics.pictureURL(path), let image = UIImage(contentsOfFile: url.path(percentEncoded: false)) {
                let preview = PhoneHelpPicture(id: path, image: image, description: block.text, caption: block.caption)
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        picture = preview
                    } label: {
                        VStack(alignment: .leading, spacing: 5) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFit()
                                .frame(maxWidth: 236, maxHeight: 144, alignment: .leading)
                                .accessibilityHidden(true)
                            Label("Enlarge Picture", systemImage: "plus.magnifyingglass")
                                .font(.callout)
                                .foregroundStyle(Color.accentColor)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Enlarge picture. \(block.text)")
                    .accessibilityIdentifier("help.picture.\(url.lastPathComponent)")
                    if let caption = block.caption { Text(caption).font(.callout).foregroundStyle(.secondary) }
                }
            } else {
                Text(block.text)
            }
        } else {
            Text(block.attributedText).fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func searchResults(_ results: [PhoneHelpTopics.Match]) -> some View {
        if results.isEmpty {
            ContentUnavailableView("No matches in Help", systemImage: "magnifyingglass",
                                   description: Text("Try another word, such as “visit” or “client”."))
        } else {
            ScrollViewReader { scroll in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(results) { result in
                            resultRow(result).id(result.id)
                            Divider()
                        }
                    }
                    .padding(.horizontal)
                }
                .scrollDismissesKeyboard(.interactively)
                .task(id: showingResults) {
                    guard showingResults, let selectedResult else { return }
                    await Task.yield()
                    guard !Task.isCancelled else { return }
                    scroll.scrollTo(selectedResult, anchor: .center)
                    focusedResult = selectedResult
                }
            }
        }
    }

    private func resultRow(_ result: PhoneHelpTopics.Match) -> some View {
        let selected = result.id == selectedResult
        return Button { open(result) } label: {
            VStack(alignment: .leading, spacing: 4) {
                Text(result.heading).font(.headline).foregroundStyle(Color.accentColor)
                if result.heading != result.chapter { Text(result.chapter).font(.subheadline).foregroundStyle(.secondary) }
                if !result.excerpt.isEmpty { Text(result.excerpt) }
            }
            .padding(10)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(selected ? Color.accentColor.opacity(0.15) : .clear, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .accessibilityFocused($focusedResult, equals: result.id)
        .accessibilityIdentifier("help.result.\(result.id)")
    }

    private func updateQuery(_ text: String) {
        guard text != query else { return }
        query = text
        readingResult = false
        selectedResult = nil
    }

    private func openContents() {
        updateQuery("")
        navigate(to: PhoneHelpLocation(topic: PhoneHelpTopics.contents), remembering: true)
    }

    private func open(_ result: PhoneHelpTopics.Match) {
        readingResult = true
        selectedResult = result.id
        forwardHistory.removeAll()
        navigate(to: result.location, remembering: false)
    }

    private func openAdjacent(_ results: [PhoneHelpTopics.Match], at index: Int) {
        if results.indices.contains(index) { open(results[index]) }
    }

    private func goBack() {
        guard let place = history.popLast() else { return }
        forwardHistory.append(currentPlace)
        navigate(to: place.location, remembering: false, block: place.block)
    }

    private func goForward() {
        guard let place = forwardHistory.popLast() else { return }
        history.append(currentPlace)
        navigate(to: place.location, remembering: false, block: place.block)
    }

    private var currentPlace: ReadingPlace {
        ReadingPlace(location: location, block: visibleBlock ?? target)
    }

    private func navigate(to next: PhoneHelpLocation, remembering: Bool, block: Int? = nil) {
        let nextBlock = block ?? topics.blockIndex(for: next)
        if remembering && (next != location || currentPlace.block != nextBlock) {
            history.append(currentPlace)
            forwardHistory.removeAll()
        }
        searchFocused = false
        location = next
        target = nextBlock
        visibleBlock = nil
        jump = UUID()
    }
}
