import SwiftUI
import ViewerooCore

enum StudioGroup: Hashable {
    case all, custom, classic, platform(String)

    var label: String {
        switch self {
        case .all: "All Studios"
        case .custom: "My Studios"
        case .classic: "PRDB Studios"
        case let .platform(name): name
        }
    }

    func includes(_ studio: StudioOption) -> Bool {
        switch self {
        case .all: true
        case .custom: studio.isCustom
        case .classic: !studio.isCustom && studio.creator == nil && studio.name != "Unknown Studio"
        case let .platform(name): studio.creator?.platform == name
        }
    }
}

enum CollectionFilter: String, CaseIterable {
    case favoriteStudios = "Favorite studios"
    case favoriteVideos = "Favorite videos"
    case liked = "Liked videos"
    case available = "Available videos"
    case unplayed = "Unplayed videos"
    case populated = "With videos"
    case offline = "Offline folders"
}

struct CollectionFilters: Equatable {
    var selected: Set<CollectionFilter> = []
    var group = StudioGroup.all
    var qualities: Set<String> = []
    var orientations: Set<VideoOrientation> = []
    // Key studios by catalog identity and tags by their case-insensitive name.
    // Keep the display labels so chips can still be removed after a catalog edit.
    var studios: [String: String] = [:]
    var tags: [String: String] = [:]
    var isEmpty: Bool { selected.isEmpty && group == .all && qualities.isEmpty && orientations.isEmpty && studios.isEmpty && tags.isEmpty }

    func includes(_ tag: CatalogTag, term: String) -> Bool {
        (!selected.contains(.populated) || !tag.memberIDs.isEmpty)
            && (term.isEmpty || tag.name.localizedCaseInsensitiveContains(term))
    }

    func includes(_ playlist: CatalogPlaylist, term: String) -> Bool {
        (!selected.contains(.populated) || playlist.videoCount > 0)
            && (term.isEmpty || playlist.name.localizedCaseInsensitiveContains(term))
    }

    func includes(_ studio: StudioOption, favorites: Set<String>, term: String) -> Bool {
        guard group.includes(studio), !selected.contains(.favoriteStudios) || favorites.contains(studio.id) else { return false }
        return term.isEmpty || [studio.name, studio.creator?.platform, studio.creator?.handle.map { "@" + $0 }]
            .contains { $0?.localizedCaseInsensitiveContains(term) == true }
    }

    func includes(_ entry: CatalogEntry, directory: StudioDirectory, term: String) -> Bool {
        guard !selected.contains(.favoriteVideos) || entry.favorite,
              !selected.contains(.liked) || entry.rating > 0,
              !selected.contains(.available) || entry.mediaAvailable,
              !selected.contains(.unplayed) || entry.playCount == 0,
              qualities.isEmpty || qualities.contains(entry.videoInfo?.quality ?? "Unknown"),
              orientations.isEmpty || orientations.contains(entry.orientation),
              tags.isEmpty || entry.tags.contains(where: { tags[$0.lowercased()] != nil }) else { return false }
        if studios.isEmpty && term.isEmpty { return true }
        let assigned = directory.browsingStudios(for: entry)
        guard studios.isEmpty || assigned.contains(where: { studios[$0.id] != nil }) else { return false }
        guard !term.isEmpty else { return true }
        let fields = [entry.title, entry.match?.alternativeTitle, entry.filename]
        return fields.contains { $0?.localizedCaseInsensitiveContains(term) == true }
            || assigned.contains { studio in
                [studio.name, studio.creator?.platform, studio.creator?.handle.map { "@" + $0 }]
                    .contains { $0?.localizedCaseInsensitiveContains(term) == true }
            }
            || entry.tags.contains { $0.localizedCaseInsensitiveContains(term) }
            || entry.match?.performers.contains { $0.name.localizedCaseInsensitiveContains(term) } == true
    }
}

extension Shelf {
    /// The top-level view a library reopens in after this one was shown.
    var landingName: String? {
        switch self {
        case .studios: "studios"
        case .all: "all"
        case .inbox: "inbox"
        case .favorites: "favorites"
        case .liked: "liked"
        case .tags, .tag: "tags"
        case .frequent: "history"
        case .playlists, .playlist: "playlists"
        case .studio, .performer, .settings, .sources: nil
        }
    }

    init?(landingName: String) {
        let views: [Shelf] = [.studios, .all, .inbox, .favorites, .liked, .tags, .frequent, .playlists]
        guard let view = views.first(where: { $0.landingName == landingName }) else { return nil }
        self = view
    }

    var supportsBulkEdit: Bool {
        switch self {
        case .all, .inbox, .favorites, .liked, .frequent, .tag, .playlist, .playlists, .studio, .performer: true
        default: false
        }
    }

    var searchPrompt: String? {
        switch self {
        case .tags: "Search tags"
        case .tag: "Search this tag’s videos"
        case .studios: "Search studios"
        case .all: "Search videos"
        case .inbox: "Search inbox"
        case .favorites: "Search favorites"
        case .liked: "Search liked videos"
        case .frequent: "Search watch history"
        case .studio: "Search this studio’s videos"
        case .performer: "Search this performer’s videos"
        case .playlist: "Search this playlist"
        case .playlists: "Search playlists"
        case .sources: "Search folders"
        case .settings: nil
        }
    }

    var isVideoCollection: Bool {
        switch self {
        case .all, .inbox, .favorites, .liked, .frequent, .studio, .performer, .playlist, .tag: true
        case .studios, .playlists, .sources, .settings, .tags: false
        }
    }

    var filterOptions: [CollectionFilter] {
        switch self {
        case .studios: [.favoriteStudios]
        case .playlists, .tags: [.populated]
        case .sources: [.offline]
        case .favorites: [.liked, .available, .unplayed]
        case .liked: [.favoriteVideos, .available, .unplayed]
        case .frequent: [.favoriteVideos, .liked, .available]
        case .settings: []
        default: [.favoriteVideos, .liked, .available, .unplayed]
        }
    }
}

struct CollectionSearchField: View {
    let prompt: String
    @Binding var text: String
    var focusChanged: (Bool) -> Void = { _ in }
    @FocusState private var focused: Bool

    var body: some View {
        HStack(spacing: VSpace.unit) {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField(prompt, text: $text)
                .textFieldStyle(.plain).focused($focused)
                .accessibilityLabel(prompt)
            if !text.isEmpty {
                Button {
                    text = ""
                    focused = true
                } label: { Image(systemName: "xmark.circle.fill") }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel("Clear search").help("Clear search")
            }
        }
        .padding(.horizontal, VSpace.tight).padding(.vertical, VSpace.unit)
        .background(.background, in: RoundedRectangle(cornerRadius: 6))
        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(focused ? Color.accentColor : Color.secondary.opacity(0.45)) }
        .onChange(of: focused) { focusChanged(focused) }
        .focusedSceneValue(\.librarySearch, Binding(get: { focused }, set: { focused = $0 }))
    }
}

struct FiltersButton: View {
    let active: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label("Filters", systemImage: "slider.horizontal.3").labelStyle(.titleAndIcon)
                .foregroundStyle(active ? Color.accentColor : Color.primary)
        }
        .help("Filters").accessibilityLabel("Filters")
    }
}

struct SortButton: View {
    @Bindable var model: LibraryModel

    var body: some View {
        let shelf = model.shelf
        Menu {
            Picker("Sort By", selection: $model.videoSort) {
                ForEach(shelf.sortOptions) { option in Text(option.label(in: shelf)).tag(option) }
            }
            .pickerStyle(.inline)
        } label: {
            Label("Sort", systemImage: "arrow.up.arrow.down").labelStyle(.titleAndIcon)
                .foregroundStyle(model.videoSort == shelf.sortOptions.first ? Color.primary : Color.accentColor)
        }
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Sort: \(model.videoSort.label(in: shelf))")
        .accessibilityLabel("Sort")
        .accessibilityValue(model.videoSort.label(in: shelf))
    }
}

struct CollectionFilterButton: View {
    let shelf: Shelf
    var platforms: [String] = []
    @Binding var filters: CollectionFilters
    @State private var open = false

    var body: some View {
        FiltersButton(active: !filters.isEmpty) { open.toggle() }
        .popover(isPresented: $open, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: VSpace.control) {
                Text("Filters").font(.headline)
                ForEach(shelf.filterOptions, id: \.self) { option in
                    Toggle(option.rawValue, isOn: Binding(get: { filters.selected.contains(option) }, set: { enabled in
                        if enabled { filters.selected.insert(option) } else { filters.selected.remove(option) }
                    }))
                }
                if shelf == .studios {
                    Picker("Group", selection: $filters.group) {
                        ForEach([StudioGroup.all, .custom, .classic] + platforms.map(StudioGroup.platform), id: \.self) { group in
                            Text(group.label).tag(group)
                        }
                    }
                }
            }.padding(VSpace.group).frame(minWidth: 200, alignment: .leading)
        }
    }
}

struct FilterChips: View {
    @Binding var filters: CollectionFilters

    var body: some View {
        ChipRows {
            ForEach(CollectionFilter.allCases.filter(filters.selected.contains), id: \.self) { option in
                chip(option.rawValue) { filters.selected.remove(option) }
            }
            ForEach(VideoFilterChoices.qualities.filter(filters.qualities.contains), id: \.self) { quality in
                chip(quality) { filters.qualities.remove(quality) }
            }
            ForEach(VideoOrientation.allCases.filter(filters.orientations.contains), id: \.self) { value in
                chip("Orientation: " + value.label) { filters.orientations.remove(value) }
            }
            ForEach(filters.studios.keys.sorted { filters.studios[$0, default: ""] < filters.studios[$1, default: ""] }, id: \.self) { id in
                chip(filters.studios[id, default: id]) { filters.studios.removeValue(forKey: id) }
            }
            ForEach(filters.tags.keys.sorted(), id: \.self) { id in
                chip(filters.tags[id, default: id]) { filters.tags.removeValue(forKey: id) }
            }
            if filters.group != .all {
                chip(filters.group.label) { filters.group = .all }
            }
        }.font(.callout)
    }

    private func chip(_ label: String, remove: @escaping () -> Void) -> some View {
        MetadataChip(name: label, removeLabel: "Remove filter: " + label, remove: remove)
    }
}

struct CollectionHeading<Actions: View>: View {
    let title: String
    let count: String
    @Binding var filters: CollectionFilters
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: VSpace.tight) {
                heading.fixedSize(horizontal: true, vertical: false)
                if !filters.isEmpty { FilterChips(filters: $filters).fixedSize() }
                Spacer(minLength: 0)
                actions().fixedSize()
            }
            VStack(alignment: .leading, spacing: VSpace.tight) {
                HStack {
                    heading.fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    actions().fixedSize()
                }
                if !filters.isEmpty { wrappingChips }
            }
            // Beside open details the collection can be one tile wide. Give the title its own
            // line there, so it wraps between words.
            VStack(alignment: .leading, spacing: VSpace.tight) {
                heading
                actions().fixedSize()
                if !filters.isEmpty { wrappingChips }
            }
        }
    }

    /// Chips wrap, so their width must not decide which layout fits.
    private var wrappingChips: some View {
        FilterChips(filters: $filters).frame(minWidth: 0, idealWidth: 0, maxWidth: .infinity, alignment: .leading)
    }

    private var heading: some View {
        HStack(alignment: .firstTextBaseline, spacing: VSpace.tight) {
            Text(title).font(.system(.largeTitle, design: .serif, weight: .semibold))
                .accessibilityAddTraits(.isHeader).textSelection(.enabled)
            Text(count).font(.callout.monospacedDigit()).foregroundStyle(.secondary).fixedSize()
        }
    }
}

extension LibraryModel {
    var filterBinding: Binding<CollectionFilters> {
        Binding(get: { self.visit.filters }, set: { self.setFilters($0) })
    }

    var searchTerm: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }
    var narrowed: Bool { !searchTerm.isEmpty || !visit.filters.isEmpty }
}
