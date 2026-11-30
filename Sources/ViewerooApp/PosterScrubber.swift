import SwiftUI
import ViewerooCore

struct PosterScrubber: View {
    let directory: URL
    let revision: Int
    @State private var fraction: CGFloat?

    var body: some View {
        GeometryReader { geometry in
            Color.clear
                .contentShape(Rectangle())
                .overlay {
                    if let fraction {
                        CachedPreview(directory: directory, revision: revision, fraction: fraction)
                            .id(directory)
                            .allowsHitTesting(false)
                    }
                }
                .onContinuousHover { phase in
                    switch phase {
                    case .active(let point):
                        fraction = min(1, max(0, point.x / max(1, geometry.size.width)))
                    case .ended:
                        fraction = nil
                    }
                }
        }
    }
}

// Read the manifest only for the image under the pointer. A newly published
// generation can become available while the pointer is still over that image.
private struct CachedPreview: View {
    let directory: URL
    let revision: Int
    let fraction: CGFloat
    @State private var frames: [PreviewFrame] = []
    @State private var still: (image: NSImage, time: Double, index: Int)?

    var body: some View {
        let index = min(Int(fraction * CGFloat(frames.count)), frames.count - 1)
        let frame = frames.indices.contains(index) ? frames[index] : nil
        Color.clear
            .overlay {
                if let still {
                    Image(nsImage: still.image).resizable().scaledToFill()
                }
            }
            .clipped()
            .overlay {
                if let still {
                    GeometryReader { geometry in
                        let compact = geometry.size.width < 120
                        VStack(alignment: .leading, spacing: VSpace.unit) {
                            if !compact && frames.count > 1 {
                                PreviewFrameStrip(count: frames.count, current: still.index)
                            }
                            Text(clockLabel(still.time))
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .foregroundStyle(.white)
                                .background(.black.opacity(0.84), in: RoundedRectangle(cornerRadius: 4))
                        }
                        .padding(compact ? VSpace.unit : VSpace.tight)
                    }
                }
            }
            .task(id: revision) {
                let available = await Task.detached(priority: .utility) { PreviewCache.frames(in: directory) }.value
                if !Task.isCancelled { frames = available }
            }
            .task(id: frame?.url) {
                guard let frame else { still = nil; return }
                let bytes = await Task.detached(priority: .userInitiated) { try? Data(contentsOf: frame.url) }.value
                guard !Task.isCancelled else { return }
                still = bytes.flatMap(NSImage.init(data:)).map { ($0, frame.time, index) }
            }
    }
}

/// One mark per cached still. Highlight the image already on screen even while the next one loads.
private struct PreviewFrameStrip: View {
    let count: Int
    let current: Int

    var body: some View {
        Canvas { context, size in
            let step = size.width / CGFloat(count)
            let gap = min(2, step / 3)
            for index in 0..<count {
                let rect = CGRect(x: CGFloat(index) * step + gap / 2, y: 1,
                                  width: step - gap, height: size.height - 2)
                context.fill(Path(roundedRect: rect, cornerRadius: 1),
                             with: .color(.white.opacity(index == current ? 1 : 0.30)))
            }
        }
        .frame(height: 5)
        .background(.black.opacity(0.76), in: Capsule())
        .accessibilityHidden(true)
    }
}
