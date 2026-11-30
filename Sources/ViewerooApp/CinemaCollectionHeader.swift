import SwiftUI
import ViewerooCore

/// Shows exactly where Cinema Mode will start in the current result order.
struct CinemaCollectionHeader: View {
    let model: LibraryModel
    let first: CatalogEntry
    let count: String
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: VSpace.unit) {
                Text(model.collectionTitle)
                    .font(.system(size: 34, weight: .semibold, design: .serif))
                    .lineLimit(3)
                    .help(model.collectionTitle)
                    .accessibilityAddTraits(.isHeader)
                    .textSelection(.enabled)
                Text(count).font(.subheadline.monospacedDigit())
                CinemaMenu(model: model, available: true)
                    .padding(.top, VSpace.tight)
            }
            .foregroundStyle(CollectionPalette.linen)
            .padding(.vertical, VSpace.group)
            .padding(.leading, VSpace.section)
            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)

            VStack(alignment: .trailing, spacing: 2) {
                Text("Starts with").font(.caption.weight(.medium))
                Text(first.title).font(.title3.bold()).lineLimit(2)
            }
            .multilineTextAlignment(.trailing)
            .foregroundStyle(.white)
            .padding(.leading, 54)
            .padding([.vertical, .trailing], VSpace.group)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .background {
                if reduceTransparency || contrast == .increased {
                    Color.black
                } else {
                    LinearGradient(colors: [.black.opacity(0.65), .black.opacity(0.88)],
                                   startPoint: .top, endPoint: .bottom)
                        .overlay(alignment: .top) {
                            LinearGradient(colors: [.clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                                .frame(height: 32).offset(y: -32)
                        }
                }
            }
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .background {
                Poster(model: model, entry: first, scrubbable: false)
                    .aspectRatio(16/9, contentMode: .fill)
            }
            .mask(SpliceMask())
            .accessibilityElement(children: .combine)
        }
        .frame(minHeight: 128)
        .background(CollectionPalette.darkInk)
        .clipShape(RoundedRectangle(cornerRadius: VSpace.control))
        .environment(\.colorScheme, .dark)
    }
}

/// The narrow strip and angled leading edge follow the cuts in the app icon.
private struct SpliceMask: Shape {
    func path(in rect: CGRect) -> Path {
        let cut = min(54, rect.width * 0.20)
        var path = Path()
        path.addLines([CGPoint(x: cut, y: 0), CGPoint(x: cut + 5, y: 0),
                       CGPoint(x: 5, y: rect.height), CGPoint(x: 0, y: rect.height)])
        path.closeSubpath()
        path.addLines([CGPoint(x: cut + 12, y: 0), CGPoint(x: rect.width, y: 0),
                       CGPoint(x: rect.width, y: rect.height), CGPoint(x: 12, y: rect.height)])
        path.closeSubpath()
        return path
    }
}

struct CinemaMenu: View {
    let model: LibraryModel
    let available: Bool

    var body: some View {
        Menu {
            DisplayChoices { model.startCinema(on: $0) }
        } label: {
            Label("Cinema Mode", systemImage: "play.fill")
        } primaryAction: { model.startCinema() }
        .fixedSize()
        .disabled(!available)
        .help("Play the visible videos in order")
    }
}
