import SlotItDomain
import SwiftUI

struct ClientFilterButtons: View {
    @Binding var filter: ClientViewFilter

    var body: some View {
        HStack(spacing: 4) {
            #if os(iOS)
            if filter.isActive { clearButton }
            filterButton
            #else
            filterButton
            if filter.isActive { clearButton }
            #endif
        }
    }

    private var filterButton: some View {
        Button(action: { filter.toggleChooser() }) {
            Label("Filter by client", systemImage: filter.isActive
                  ? "line.3.horizontal.decrease.circle.fill"
                  : "line.3.horizontal.decrease.circle")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .modifier(ClientFilterButtonMetrics())
        .accessibilityIdentifier("client-filter")
        .accessibilityValue(filter.isActive ? "On" : (filter.chooserOpen ? "Choosing" : ""))
        .help("Filter by client")
    }

    private var clearButton: some View {
        Button(action: { filter.clear() }) {
            Label("Clear client filter", systemImage: "xmark.circle")
        }
        .labelStyle(.iconOnly)
        .buttonStyle(.borderless)
        .modifier(ClientFilterButtonMetrics())
        .accessibilityIdentifier("client-filter.clear")
        .help("Clear client filter")
    }
}

private struct ClientFilterButtonMetrics: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        #if os(iOS)
        content.frame(minWidth: 44, minHeight: 44)
        #else
        content
        #endif
    }
}

struct ClientFilterChooser: View {
    @Binding var filter: ClientViewFilter
    let clients: [Client]
    var searchFocused: FocusState<Bool>.Binding
    var fillsWidth = false

    var body: some View {
        let listed = filter.listed(clients)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField("Search clients", text: $filter.search)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
                    .focused(searchFocused)
                    .accessibilityIdentifier("client-filter.search")
                if !filter.search.isEmpty {
                    Button { filter.search = "" } label: {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Clear search")
                    .accessibilityIdentifier("client-filter.search.clear")
                }
            }
            if clients.isEmpty {
                Text("No active clients")
                    .foregroundStyle(.secondary)
            } else if listed.isEmpty {
                Text("No matching clients")
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(listed) { client in
                            let selected = filter.selected.contains(client.id)
                            Button { filter.toggle(client.id) } label: {
                                Text(client.name)
                                    .fontWeight(selected ? .semibold : .regular)
                                    .foregroundStyle(selected ? Color.accentColor : Color.secondary)
                                    .frame(maxWidth: .infinity, minHeight: rowHeight, alignment: .leading)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                            .accessibilityIdentifier("client-filter.client.\(client.id.uuidString)")
                        }
                    }
                }
                .frame(maxHeight: 280)
            }
        }
        .frame(maxWidth: fillsWidth ? .infinity : 420, alignment: .leading)
    }

    private var rowHeight: CGFloat {
        #if os(iOS)
        44
        #else
        28
        #endif
    }
}
