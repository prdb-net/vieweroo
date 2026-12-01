import Testing
@testable import ViewerooApp
@testable import ViewerooCore

@Test func replayShortcutCyclesThroughDistinctPeaksInRankOrder() {
    let segments = [
        WatchedSegment(start: 25, end: 30, passes: 4),
        WatchedSegment(start: 15, end: 20, passes: 3),
        WatchedSegment(start: 5, end: 10, passes: 3),
        WatchedSegment(start: 10, end: 15, passes: 2),
        WatchedSegment(start: 0, end: 5, passes: 2),
        WatchedSegment(start: 35, end: 40, passes: 1),
        WatchedSegment(start: 50, end: 55, passes: 5),
    ]
    // History can predate a source file that was shortened.
    let timeline = WatchedTimeline(segments: segments, duration: 40)
    #expect(timeline.nextHighlight(after: nil)?.start == 25)
    #expect(timeline.nextHighlight(after: 25)?.start == 5)
    #expect(timeline.nextHighlight(after: 5)?.start == 15)
    #expect(timeline.nextHighlight(after: 15)?.start == 25)
    #expect(timeline.passes(at: 0) == 2)
    #expect(timeline.passes(at: 5) == 3)
    #expect(timeline.passes(at: 20) == 0)
    #expect(timeline.passes(at: 36) == 1)
    #expect(timeline.passes(at: 40) == 0)

    let singlePass = WatchedTimeline(segments: [.init(start: 0, end: 5, passes: 1)], duration: 5)
    #expect(singlePass.highlights.isEmpty)
    #expect(WatchedTimeline().passes(at: 0) == 0)
}
