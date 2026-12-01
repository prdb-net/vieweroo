import ViewerooCore

/// One player's view of the counted intervals for its current library entry.
struct WatchedTimeline: Sendable {
    let segments: [WatchedSegment]
    let highlights: [WatchedSegment]

    init(segments: [WatchedSegment] = [], duration: Double = 0) {
        let visible = segments.filter { $0.start < duration }.sorted { $0.start < $1.start }
        self.segments = visible

        // A replayed passage can have shoulders on either side of its most-watched part.
        // Offer its peak once. A drop in pass count between two peaks keeps both reachable.
        highlights = visible.indices.compactMap { index -> WatchedSegment? in
            let segment = visible[index]
            guard segment.passes > 1 else { return nil }
            if index > 0 {
                let before = visible[index - 1]
                if before.end == segment.start, before.passes > segment.passes { return nil }
            }
            if index + 1 < visible.count {
                let after = visible[index + 1]
                if segment.end == after.start, after.passes > segment.passes { return nil }
            }
            return segment
        }.sorted { $0.passes == $1.passes ? $0.start < $1.start : $0.passes > $1.passes }
    }

    func nextHighlight(after lastStart: Double?) -> WatchedSegment? {
        guard let lastStart, let index = highlights.firstIndex(where: { $0.start == lastStart }),
              index + 1 < highlights.count else { return highlights.first }
        return highlights[index + 1]
    }

    func passes(at time: Double) -> Int {
        var lower = 0
        var upper = segments.count
        while lower < upper {
            let middle = lower + (upper - lower) / 2
            if segments[middle].end <= time { lower = middle + 1 }
            else { upper = middle }
        }
        guard lower < segments.count, segments[lower].start <= time else { return 0 }
        return segments[lower].passes
    }
}
