import SwiftUI
import ViewerooCore

struct CoverCollection: Identifiable, Sendable {
    let id: CoverCollectionID
    let name: String
    let memberIDs: [Int64]
    let cover: CatalogCover?

    let tile: BrowseTile
    let shelf: Shelf
    let symbol: String

    init(_ tag: CatalogTag) {
        id = .tag(tag.id)
        name = tag.name
        memberIDs = tag.memberIDs
        cover = tag.cover
        tile = .tag(tag.id)
        shelf = .tag(tag.id)
        symbol = "tag"
    }

    init(_ playlist: CatalogPlaylist) {
        id = .playlist(playlist.id)
        name = playlist.name
        memberIDs = playlist.orderedMemberIDs
        cover = playlist.cover
        tile = .playlist(playlist.id)
        shelf = .playlist(playlist.id)
        symbol = "list.and.film"
    }

    init(studio: StudioOption, libraryID: Int64, memberIDs: [Int64], cover: CatalogCover?) {
        id = .studio(libraryID: libraryID, studioID: studio.id)
        name = studio.name
        self.memberIDs = memberIDs
        self.cover = cover
        tile = .studio(studio.name, siteID: studio.siteID)
        shelf = .studio(studio.name, siteID: studio.siteID)
        symbol = "film.stack"
    }

    var videoCountLabel: String { memberIDs.count == 1 ? "1 video" : "\(memberIDs.count) videos" }
}

struct CollectionCoverTile: View {
    let model: LibraryModel
    let collection: CoverCollection
    @Binding var selection: Set<Int64>?
    let chooseCover: () -> Void

    var body: some View {
        let checked: Bool? = if case let .playlist(id) = collection.id { selection?.contains(id) } else { nil }
        let selected = checked ?? (model.visit.selectedTile == collection.tile)
        Button {
            if case let .playlist(id) = collection.id, let checked {
                NSApp.keyWindow?.makeFirstResponder(nil)
                if checked { selection?.remove(id) } else { selection?.insert(id) }
            } else {
                model.browse(collection.shelf, from: collection.tile)
            }
        } label: {
            CollectionCoverLabel(title: collection.name, detail: collection.videoCountLabel, selected: selected) {
                CollectionCoverImage(model: model, id: collection.id, cover: collection.cover, symbol: collection.symbol)
            }
            .overlay(alignment: .topTrailing) { if let checked { SelectionCheckmark(checked: checked) } }
        }
        .buttonStyle(.plain)
        .help(collection.name)
        .accessibilityLabel(collection.name)
        .accessibilityValue(collection.videoCountLabel)
        .accessibilityAddTraits(selected ? .isSelected : [])
        .contextMenu {
            if checked == nil { Button("Choose Cover…", action: chooseCover).disabled(collection.memberIDs.isEmpty) }
        }
    }
}

/// A collection reads as one cover. The shade follows the text height, including wrapped names.
struct CollectionCoverLabel<Artwork: View>: View {
    let title: String
    let detail: String
    let selected: Bool
    var reservesFavoriteSpace = false
    @ViewBuilder let artwork: () -> Artwork
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VSpace.tight, style: .continuous)
        artwork()
            .overlay(alignment: .bottomLeading) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.title3.bold())
                        .lineLimit(2)
                    Text(detail)
                        .font(.caption.weight(.medium).monospacedDigit())
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .multilineTextAlignment(.leading)
                .padding(.leading, VSpace.control)
                .padding(.trailing, reservesFavoriteSpace ? 40 : VSpace.control)
                .padding(.vertical, VSpace.tight)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background {
                    if reduceTransparency || contrast == .increased {
                        Color.black
                    } else {
                        // Keep even the first line readable over a white frame.
                        LinearGradient(colors: [.black.opacity(0.68), .black.opacity(0.88)],
                                       startPoint: .top, endPoint: .bottom)
                            .overlay(alignment: .top) {
                                LinearGradient(colors: [.clear, .black.opacity(0.68)],
                                               startPoint: .top, endPoint: .bottom)
                                    .frame(height: 22)
                                    .offset(y: -22)
                            }
                    }
                }
            }
            .clipShape(shape)
            .overlay {
                if selected { shape.strokeBorder(Color.accentColor, lineWidth: 3) }
            }
            .contentShape(shape)
    }
}

/// Borrow the parallel cuts and warm linen of the Vieweroo mark for covers awaiting a still.
struct EmptyCollectionCover: View {
    let symbol: String

    var body: some View {
        Rectangle().fill(CollectionPalette.ink)
            .aspectRatio(16/9, contentMode: .fit)
            .overlay {
                Canvas { context, size in
                    for edge in [0.62, 0.78] {
                        var splice = Path()
                        let x = size.width * edge
                        splice.move(to: CGPoint(x: x, y: 0))
                        splice.addLine(to: CGPoint(x: x + size.width * 0.12, y: 0))
                        splice.addLine(to: CGPoint(x: x - size.height * 0.6 + size.width * 0.12, y: size.height))
                        splice.addLine(to: CGPoint(x: x - size.height * 0.6, y: size.height))
                        splice.closeSubpath()
                        context.fill(splice, with: .color(CollectionPalette.linen.opacity(0.32)))
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                Image(systemName: symbol)
                    .font(.title2.weight(.medium))
                    .foregroundStyle(CollectionPalette.linen)
                    .padding(VSpace.control)
            }
            .accessibilityHidden(true)
    }
}

struct CollectionCoverImage: View {
    let model: LibraryModel
    let id: CoverCollectionID
    let cover: CatalogCover?
    let symbol: String
    @State private var held: (revision: String, image: NSImage)?

    var body: some View {
        // Each saved frame has its own revision, so a decoded cover never goes stale.
        let key = cover.map { "cover:" + $0.revision }
        let image = (held?.revision == cover?.revision ? held?.image : nil) ?? key.flatMap(ArtworkCache.shared.image)
        EmptyCollectionCover(symbol: symbol)
            .overlay {
                if let image { Image(nsImage: image).resizable().scaledToFill() }
            }
            .clipped()
            .task(id: cover?.revision) {
                guard let cover, let key else { held = nil; return }
                let catalog = model.catalog, id = id
                let image = await ArtworkCache.shared.load(key) { try? await catalog?.coverImage(id) }
                if !Task.isCancelled, let image { held = (cover.revision, image) }
            }
    }
}

struct SelectionCheckmark: View {
    let checked: Bool

    var body: some View {
        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 24, weight: .semibold))
            .foregroundStyle(.white, Color.accentColor)
            .background(.black.opacity(0.72), in: Circle())
            .padding(VSpace.tight)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}
