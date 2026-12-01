import AppKit
import AVFoundation
import Foundation
import Testing
@testable import ViewerooApp
@testable import ViewerooCore

private actor WorkflowServer {
    enum Mode { case online, offline, rejected, subscriptionRequired }
    var mode = Mode.online
    func setMode(_ value: Mode) { mode = value }

    func respond(to request: URLRequest) throws -> (Data, HTTPURLResponse) {
        let url = try #require(request.url)
        if mode == .offline { throw URLError(.notConnectedToInternet) }
        let restricted = mode == .subscriptionRequired && url.path == "/videos/identify"
            && request.value(forHTTPHeaderField: "X-Api-Key") == "expired-subscription"
        let status = mode == .rejected ? 401 : restricted ? 403 : 200
        let body: Any
        switch url.path {
        case "/user-identity":
            body = ["userHash": "fixture"]
        case "/sites":
            let sites = mode == .subscriptionRequired ? [["id": "studio", "title": "Sky Studio"]] : []
            body = ["items": sites, "totalCount": sites.count] as [String: Any]
        case "/tags":
            body = ["items": []]
        case "/videos/identify":
            let bytes = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
            let files = try #require(json["files"] as? [[String: Any]])
            body = ["results": try files.map {
                ["ref": try #require($0["ref"] as? String), "confidence": 0, "candidates": []] as [String: Any]
            }]
        case "/videos":
            body = ["items": [], "totalCount": 0]
        default:
            Issue.record("Unexpected local fixture request for \(url.path)")
            throw URLError(.unsupportedURL)
        }
        return (try JSONSerialization.data(withJSONObject: body),
                try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
    }
}

@MainActor
private final class WorkflowSecrets: SecretStore {
    var items: [String: Data] = [:]
    func read(_ account: String) throws -> Data? { items[account] }
    func write(_ data: Data?, account: String) throws { items[account] = data }
}

@MainActor
@Test func firstImportRecognizesLocalStudiosAndRecoversFromASubscriptionError() async throws {
    let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let folder = temporary.appending(path: "Sky Studio")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try await writeColorMovie(to: folder.appending(path: "Morning.mp4"))
    let suite = "vieweroo.subscription." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let server = WorkflowServer()
    await server.setMode(.subscriptionRequired)
    let model = LibraryModel(access: AccessController(store: WorkflowSecrets(), authenticate: { false }),
                             client: PRDBClient { try await server.respond(to: $0) },
                             preferences: preferences, directory: temporary.appending(path: "Support"),
                             cache: PreviewCache(root: temporary.appending(path: "Cache")))
    model.start()
    try await model.configure(key: "expired-subscription")
    model.createLibrary("Movies")
    model.addSources([folder])
    try await until { model.subscriptionRequired && model.entries.first?.studio == "Sky Studio" }
    let entry = try #require(model.entries.first)
    #expect(model.phase == .ready && entry.needsLookup && entry.availability == .available)
    #expect(model.networkStatus == PRDBError.subscriptionRequired.localizedDescription)
    model.openDetail(entry.id)
    #expect(model.change { try $0.setFavorite(entryID: entry.id, value: true) })

    model.retrySubscription()
    try await until { model.subscriptionRequired }
    await server.setMode(.online)
    model.retrySubscription()
    try await until { model.entries.first?.needsLookup == false }
    #expect(try model.access.apiKey() == "expired-subscription")

    await server.setMode(.subscriptionRequired)
    try FileManager.default.copyItem(at: entry.url, to: folder.appending(path: "Evening.mp4"))
    model.refresh()
    try await until { model.subscriptionRequired && model.entries.count == 2 }
    await server.setMode(.offline)
    await #expect(throws: URLError.self) { try await model.replacePRDBKey("new-subscription") }
    #expect(try model.access.apiKey() == "expired-subscription")
    await server.setMode(.subscriptionRequired)
    try await model.replacePRDBKey("new-subscription")
    try await until { !model.entries.contains(where: \.needsLookup) }
    model.handleNetwork(PRDBError.subscriptionRequired, key: "expired-subscription")
    model.handleNetwork(PRDBError.invalidKey, key: "expired-subscription")
    #expect(model.phase == .ready)
    #expect(try model.access.apiKey() == "new-subscription")
    #expect(!model.subscriptionRequired && model.networkStatus == nil)
    #expect(model.detailID == entry.id && model.entries.contains { $0.id == entry.id && $0.favorite })
}

@MainActor
@Test func changingLibrariesOrLockingDiscardsAKeyVerificationInFlight() async throws {
    _ = NSApplication.shared
    let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let suite = "vieweroo.key-verification." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let server = WorkflowServer()
    let (requests, started) = AsyncStream<Void>.makeStream()
    let (responses, complete) = AsyncStream<Void>.makeStream()
    let client = PRDBClient { request in
        if request.value(forHTTPHeaderField: "X-Api-Key") == "delayed-key" {
            started.yield()
            for await _ in responses { break }
        }
        return try await server.respond(to: request)
    }
    let model = LibraryModel(access: AccessController(store: WorkflowSecrets(), authenticate: { false }),
                             client: client, preferences: preferences, directory: temporary,
                             cache: PreviewCache(root: temporary.appending(path: "Cache")))
    model.start()
    try await model.configure(key: "saved-key")
    model.createLibrary("Original")
    let catalog = try #require(model.catalog)
    let other = try catalog.createLibrary(name: "Other")
    try model.access.setPIN(current: nil, new: "1234")
    model.pinEnabled = true
    var signals = requests.makeAsyncIterator()
    for lock in [false, true] {
        let verification = Task { try await model.replacePRDBKey("delayed-key") }
        _ = await signals.next()
        if lock { model.lock() } else { model.selectLibrary(other.id) }
        complete.yield()
        await #expect(throws: CancellationError.self) { try await verification.value }
        #expect(try model.access.apiKey() == "saved-key")
        #expect(model.phase == (lock ? .locked : .ready))
    }
    complete.finish()
    started.finish()
}

@MainActor
@Test func firstImportOfflineRelaunchAndAccessGates() async throws {
    // AppKit supplies the window list used to dismiss panels and sheets at lock time.
    _ = NSApplication.shared
    let fm = FileManager.default
    let suite = "vieweroo.workflow.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let temporary = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let source = temporary.appendingPathComponent("Synthetic Source")
    try fm.createDirectory(at: source, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: temporary) }
    let movie = source.appendingPathComponent("Colors.MP4")
    try await writeColorMovie(to: movie)
    let secrets = WorkflowSecrets()
    let server = WorkflowServer()
    func launch() -> LibraryModel {
        LibraryModel(access: AccessController(store: secrets, authenticate: { false }),
                     client: PRDBClient { try await server.respond(to: $0) },
                     preferences: preferences, directory: temporary.appendingPathComponent("Support"),
                     cache: PreviewCache(root: temporary.appendingPathComponent("Cache")))
    }
    let first = launch()
    first.start()
    #expect(first.phase == .setup)
    #expect(first.catalog == nil)
    try await first.configure(key: "fixture-access")
    #expect(first.phase == .ready)
    first.createLibrary("Synthetic Collection")
    #expect(first.notice?.text == "Library created")
    let libraryID = try #require(first.libraryID)
    first.addSources([source])
    try await until {
        guard let entry = first.entries.first else { return false }
        return !first.scanBusy && !entry.needsLookup && entry.videoInfo != nil && !PreviewCache.frames(in: first.previewDirectory(entry)).isEmpty
    }
    let entry = try #require(first.entries.first)
    #expect(entry.filename == "Colors.MP4")
    #expect(entry.videoInfo?.width == 96 && entry.videoInfo?.height == 64)
    #expect(entry.videoInfo?.codec == "H.264" && entry.videoInfo?.quality == "SD")
    #expect(entry.videoInfo?.container == "MPEG-4" && entry.videoInfo?.frameRate != nil)
    #expect(first.playback.player.currentItem == nil)
    first.change("Added to Favorites", kind: .favorite) { catalog in
        try catalog.setFavorite(entryID: entry.id, value: true)
        try catalog.setRating(entryID: entry.id, value: 1)
    }
    #expect(first.notice?.kind == .favorite)
    let confirmationID = first.notice?.id
    let reordered = first.change("Playlist order saved") { _ in throw CatalogError.invalidPlaylistOrder }
    #expect(!reordered && first.notice?.kind == .error && first.notice?.id != confirmationID)
    var formError: String?
    let previousNoticeID = first.notice?.id
    let formSaved = first.change("Title match saved", onFailure: { formError = $0 }) { _ in
        throw CatalogError.invalidValue
    }
    #expect(!formSaved && formError == CatalogError.invalidValue.localizedDescription)
    #expect(first.notice?.id == previousNoticeID)
    first.browse(.favorites)
    first.openDetail(entry.id)
    first.play(entry, at: 0)
    try await until { first.playback.position > 0.3 }
    first.endPlayback()
    #expect(first.shelf == .favorites)
    #expect(first.detailID == entry.id)
    try first.access.setPIN(current: nil, new: "0000")
    first.pinEnabled = true
    first.play(entry, at: 0)
    try await until { first.playback.position > 0.3 }
    first.lock()
    #expect(first.phase == .locked && first.entries.isEmpty && first.playlists.isEmpty)
    #expect(first.notice == nil)
    #expect(first.libraryID == nil && first.detailID == nil && !first.canGoBack)
    #expect(first.playback.player.currentItem == nil && !first.playback.player.allowsExternalPlayback)

    await server.setMode(.offline)
    let reopened = launch()
    reopened.start()
    #expect(reopened.phase == .locked && reopened.catalog == nil)
    #expect(throws: AccessError.self) { try reopened.unlock(pin: "1111") }
    #expect(reopened.phase == .locked)
    try reopened.unlock(pin: "0000")
    try await until { reopened.networkStatus != nil }
    #expect(reopened.phase == .ready && reopened.libraryID == libraryID)
    #expect(reopened.shelf == .favorites, "A library reopens in the view it was left in")
    let saved = try #require(reopened.entries.first)
    #expect(saved.videoInfo == entry.videoInfo)
    #expect(saved.id == entry.id && saved.favorite && saved.rating == 1)
    #expect(saved.playCount == 0 && saved.resume == 0 && saved.watchTime == 0)
    reopened.play(saved)
    try await until { reopened.playback.position > saved.resume + 0.2 }
    await server.setMode(.rejected)
    reopened.refresh()
    try await until { reopened.phase == .locked }
    #expect(try reopened.access.apiKey() == nil)
    #expect(!reopened.playing && reopened.playback.player.currentItem == nil)
    #expect(reopened.entries.isEmpty && reopened.sources.isEmpty && reopened.libraries.isEmpty)
    try reopened.unlock(pin: "0000")
    #expect(reopened.phase == .setup && reopened.entries.isEmpty)
}

@MainActor
@Test func switchingSuggestionsResumesTheLatestPositionAndKeepsTheBrowsingContext() async throws {
    _ = NSApplication.shared
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let folder = root.appendingPathComponent("Clips")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let firstURL = folder.appendingPathComponent("First.mp4")
    try await writeColorMovie(to: firstURL, seconds: 20)
    try fm.copyItem(at: firstURL, to: folder.appendingPathComponent("Second.mp4"))
    let suite = "vieweroo.suggestions.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let server = WorkflowServer()
    let model = LibraryModel(access: AccessController(store: WorkflowSecrets(), authenticate: { false }),
                             client: PRDBClient { try await server.respond(to: $0) },
                             preferences: preferences, directory: root.appendingPathComponent("Support"),
                             cache: PreviewCache(root: root.appendingPathComponent("Cache")))
    model.start()
    try await model.configure(key: "fixture-access")
    model.createLibrary("Clips")
    model.addSources([folder])
    try await until { model.entries.count == 2 && !model.scanBusy }
    let first = model.entries[0], second = model.entries[1]
    model.browse(.all)
    let origin = model.visit.id
    model.play(first, at: 0)
    #expect(model.detailID == first.id)
    try await until(timeout: .seconds(20)) { model.playback.position > 10.5 }
    model.play(second, in: model.mainPlayer)
    try await until { model.playback.title == second.title && model.playback.position > 0.15 }
    #expect(model.detailID == second.id)
    let saved = try #require(try model.catalog?.entry(first.id)?.resume)
    #expect(saved > 10.5)
    #expect(first.resume == 0)

    // The same old tile may still be visible when selected again.
    model.play(first, in: model.mainPlayer)
    try await until { model.playback.playing && model.playback.title == first.title }
    #expect(model.playback.position >= saved - 0.05)
    model.goBack()
    #expect(!model.playing && model.playback.player.currentItem == nil)
    #expect(model.visit.id == origin && model.visit.selectedTile == .video(first.id))
    let watched = try #require(try model.catalog?.entry(first.id))
    #expect(watched.playCount == 1 && watched.duration == 20)
    #expect(abs(watched.weightedPlays - watched.watchTime / 20) < 0.001)
    #expect(try model.catalog?.entry(second.id)?.playCount == 0)
    // The detail and context menu can still hold the tile from before playback.
    model.play(first)
    try await until { model.playback.playing }
    #expect(model.playback.position >= saved - 0.05)
    model.endPlayback()
    model.play(first, at: 0)
    try await until { model.playback.playing }
    #expect(model.playback.position < 1)
    model.endPlayback()
    model.play(first, at: 3)
    try await until { model.playback.playing }
    #expect((2.95..<4).contains(model.playback.position))
    model.endPlayback()
    try model.access.setPIN(current: nil, new: "0000")
    model.pinEnabled = true
    model.lock()
    model.play(second, in: model.mainPlayer)
    #expect(model.playback.player.currentItem == nil)
}

@MainActor
func until(timeout: Duration = .seconds(12), _ condition: @MainActor () -> Bool, sourceLocation: SourceLocation = #_sourceLocation) async throws {
    let deadline = ContinuousClock.now + timeout
    while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
    try #require(condition(), "Timed out waiting for the workflow", sourceLocation: sourceLocation)
}

@MainActor
@Test func backRestoresVisitsAndSkipsDeletedDestinations() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "vieweroo.navigation." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let server = WorkflowServer()
    let model = LibraryModel(access: AccessController(store: WorkflowSecrets(), authenticate: { false }),
                             client: PRDBClient { try await server.respond(to: $0) },
                             preferences: preferences, directory: root, cache: PreviewCache(root: root.appending(path: "Cache")))
    model.start()
    try await model.configure(key: "fixture-access")
    model.createLibrary("Clips")
    let catalog = try #require(model.catalog)
    let library = try #require(model.libraryID)
    let playlist = try catalog.createPlaylist(libraryID: library, name: "Saved")
    let folder = root.appending(path: "Media")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try await writeColorMovie(to: folder.appending(path: "First.mp4"))
    try FileManager.default.copyItem(at: folder.appending(path: "First.mp4"), to: folder.appending(path: "Second.mp4"))
    model.addSources([folder])
    try await until { model.entries.count == 2 && !model.scanBusy }
    let first = model.entries[0], second = model.entries[1]
    _ = try catalog.addToPlaylist(playlist.id, entryID: first.id)
    try catalog.setFavorite(entryID: second.id, value: true)
    try catalog.setRating(entryID: first.id, value: 1)
    try catalog.setTags(entryID: first.id, tags: ["Shared tag"])
    try catalog.setTags(entryID: second.id, tags: ["Shared tag"])
    await model.reload()?.value
    model.browse(.favorites)
    model.search("Shared tag")
    #expect(model.visibleVideos.map(\.id) == [second.id])
    model.setFilters(.init(selected: [.liked]))
    #expect(model.visibleVideos.isEmpty)
    model.browse(.liked)
    model.search("Shared tag")
    #expect(model.visibleVideos.map(\.id) == [first.id])
    model.browse(.all)
    model.search("shared TAG")
    #expect(model.visibleVideos.count == 2)
    model.browse(.playlists)
    model.search("saved")
    #expect(model.visiblePlaylists.map(\.id) == [playlist.id])
    model.search("First")
    #expect(model.visiblePlaylists.isEmpty)
    while model.canGoBack { model.goBack() }
    model.browse(.playlist(playlist.id))
    model.search("Second")
    #expect(model.visibleVideos.isEmpty)
    model.search("First")
    model.setFilters(.init(selected: [.liked]))
    #expect(model.visibleVideos.map(\.id) == [first.id])
    model.openDetail(first.id)
    let person = PRDBPerformer(id: "fixture", name: "Morgan Reed")
    model.browse(.performer(person), from: .performer(person.id))
    model.openDetail(second.id)

    model.goBack()
    #expect(model.shelf == .performer(person) && model.visit.selectedTile == .video(second.id))
    model.goBack()
    #expect(model.detailID == first.id && model.visit.selectedTile == .performer(person.id))
    model.goBack()
    #expect(model.visit.filters.selected == [.liked])
    #expect(model.query == "First" && model.detailID == nil && model.visit.selectedTile == .video(first.id))
    model.goBack()
    #expect(model.query.isEmpty && model.shelf == .playlist(playlist.id) && model.orderedIDs == [first.id])

    model.openDetail(first.id)
    model.browse(.favorites)
    try catalog.deleteEntry(first.id)
    await model.reload()?.value
    model.goBack()
    #expect(model.shelf == .playlist(playlist.id) && model.detailID == nil && model.orderedIDs.isEmpty)
    try catalog.deletePlaylist(playlist.id)
    await model.reload()?.value
    #expect(model.shelf == .studios && !model.canGoBack)
    model.browse(.liked)
    model.createLibrary("Another Library")
    #expect(model.libraryID != library && model.shelf == .studios && !model.canGoBack)
    let emptyLibrary = try #require(model.libraryID)
    model.selectLibrary(library)
    let previousLoad = model.reload()
    model.selectLibrary(emptyLibrary)
    let currentLoad = model.reload()
    await previousLoad?.value
    await currentLoad?.value
    #expect(!model.loadingLibrary && model.entries.isEmpty && model.sources.isEmpty)
    model.selectLibrary(library)
    let unlockedLoad = model.reload()
    try model.access.setPIN(current: nil, new: "1234")
    model.pinEnabled = true
    model.lock()
    await unlockedLoad?.value
    #expect(model.phase == .locked && model.entries.isEmpty && model.sources.isEmpty && model.libraries.isEmpty)
}

@MainActor
@Test func collectionRevisitsRestoreIndependentFiltersPositionsAndHistory() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "vieweroo.collection-memory." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let server = WorkflowServer()
    let model = LibraryModel(access: AccessController(store: WorkflowSecrets(), authenticate: { false }),
                             client: PRDBClient { try await server.respond(to: $0) }, preferences: preferences,
                             directory: root, cache: PreviewCache(root: root.appending(path: "Cache")))
    model.start()
    try await model.configure(key: "fixture-access")
    model.createLibrary("Archive")
    await model.reload()?.value
    let library = try #require(model.libraryID)
    let catalog = try #require(model.catalog)
    let playlist = try catalog.createPlaylist(libraryID: library, name: "First")
    let otherPlaylist = try catalog.createPlaylist(libraryID: library, name: "Second")
    try catalog.createStudio(libraryID: library, name: "Local")
    let person = PRDBPerformer(id: "p", name: "Person")
    let collections: [(Shelf, String)] = [
        (.studios, "Directory"), (.liked, "Positive"), (.frequent, "Repeated"),
        (.playlists, "Lists"), (.sources, "Folder"), (.playlist(playlist.id), "One"),
        (.playlist(otherPlaylist.id), "Two"), (.studio("Local"), "Local search"),
        (.studio("Twin", siteID: "a"), "First studio"), (.studio("Twin", siteID: "b"), "Second studio"),
        (.performer(person), "First performer"), (.performer(.init(id: "q", name: person.name)), "Second performer")
    ]
    for (scope, query) in collections {
        model.browse(scope)
        #expect(model.query.isEmpty)
        model.search(query)
    }
    for (scope, query) in collections {
        model.browse(scope)
        #expect(model.query == query)
    }
    model.browse(.performer(.init(id: "p", name: "Updated name")))
    #expect(model.query == "First performer")
    model.browse(.studio("New label", siteID: "a"))
    #expect(model.query == "First studio")
    #expect(model.renameStudio("Local", to: "Renamed", in: library) { Issue.record("\($0)") })
    model.browse(.studio("RENAMED"))
    #expect(model.query == "Local search")
    model.browse(.studios)
    model.deleteStudio("Renamed", in: library) { Issue.record("\($0)") }
    try catalog.createStudio(libraryID: library, name: "Renamed")
    model.browse(.studio("Renamed"))
    #expect(model.query.isEmpty)

    let videoFilters = CollectionFilters(qualities: ["4K"], tags: ["interview": "Interview"])
    model.browse(.all)
    model.refine(query: "No matching video", filters: videoFilters)
    let originalID = model.visit.id
    let originalPosition = model.visit.scroll
    let scroll = NSScrollView()
    scroll.contentView.setBoundsOrigin(NSPoint(x: 0, y: 180))
    originalPosition.view = scroll
    model.browse(.favorites)
    #expect(model.query.isEmpty && model.visit.filters.isEmpty)
    model.setFilters(.init(selected: [.unplayed]))
    model.browse(.all)
    #expect(model.query == "No matching video" && model.visit.filters == videoFilters && model.visibleVideos.isEmpty)
    #expect(model.visit.id != originalID && model.visit.scroll !== originalPosition && model.visit.scroll.origin.y == 180)
    model.refine(query: "Edited", filters: .init())
    model.goBack()
    #expect(model.shelf == .favorites && model.visit.filters.selected == [.unplayed])
    model.goBack()
    #expect(model.shelf == .favorites && model.visit.filters.isEmpty)
    model.goBack()
    #expect(model.visit.id == originalID && model.query == "No matching video" && model.visit.filters == videoFilters)
    model.refine(query: "", filters: .init())
    model.browse(.favorites)
    model.browse(.all)
    #expect(model.query.isEmpty && model.visit.filters.isEmpty)

    model.browse(.favorites)
    model.selectLibrary(library)
    #expect(model.visit.filters.selected == [.unplayed])
    model.createLibrary("Other")
    model.selectLibrary(library)
    model.browse(.favorites)
    #expect(model.query.isEmpty && model.visit.filters.isEmpty)
    model.search("Private query")
    model.browse(.studios)
    try model.access.setPIN(current: nil, new: "1234")
    model.pinEnabled = true
    model.lock()
    try model.unlock(pin: "1234")
    model.browse(.favorites)
    #expect(model.query.isEmpty && model.visit.filters.isEmpty)
}

@MainActor
@Test func recentPlaylistsFollowNavigationAcrossLibrariesAndLaunches() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "vieweroo.recent-playlists." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let access = AccessController(store: WorkflowSecrets(), authenticate: { false })
    let server = WorkflowServer()
    func launch() -> LibraryModel {
        let model = LibraryModel(access: access, client: PRDBClient { try await server.respond(to: $0) },
                                 preferences: preferences, directory: root, cache: PreviewCache(root: root.appending(path: "Cache")))
        model.start()
        return model
    }
    let model = launch()
    try await model.configure(key: "fixture-access")
    model.createLibrary("Archive")
    let catalog = try #require(model.catalog)
    let library = try #require(model.libraryID)
    let lists = try (1...20).map { try catalog.createPlaylist(libraryID: library, name: String(format: "List %02d", $0)) }
    await model.reload()?.value
    #expect(model.playlists == lists && model.recentPlaylists.isEmpty)
    for list in lists.prefix(7) {
        model.browse(.playlists)
        model.browse(.playlist(list.id), from: .playlist(list.id))
    }
    model.goBack()
    #expect(model.shelf == .playlists && model.visit.selectedTile == .playlist(lists[6].id))
    #expect(model.recentPlaylists.map(\.id) == lists[2...6].reversed().map(\.id))
    model.browse(.playlist(lists[3].id))
    #expect(model.recentPlaylists.map(\.id) == [3, 6, 5, 4, 2].map { lists[$0].id })
    try catalog.deletePlaylist(lists[3].id)
    await model.reload()?.value
    let remaining = [6, 5, 4, 2, 1].map { lists[$0].id }
    #expect(model.recentPlaylists.map(\.id) == remaining)
    model.createLibrary("Second")
    await model.reload()?.value
    #expect(model.playlists.isEmpty && model.recentPlaylists.isEmpty)
    let reopened = launch()
    reopened.selectLibrary(library)
    await reopened.reload()?.value
    #expect(reopened.playlists.count == 19 && reopened.recentPlaylists.map(\.id) == remaining)
}

@MainActor
@Test func previewActivityCountsCachedSetsSeparatelyFromFailuresAndRetries() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let media = root.appending(path: "Media")
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    let good = media.appending(path: "Colors.mp4"), bad = media.appending(path: "Incomplete.mov")
    try await writeColorMovie(to: good)
    try Data("Incomplete".utf8).write(to: bad)
    let suite = "vieweroo.activity." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let server = WorkflowServer()
    let model = LibraryModel(access: AccessController(store: WorkflowSecrets(), authenticate: { false }),
                             client: PRDBClient { try await server.respond(to: $0) },
                             preferences: preferences, directory: root, cache: PreviewCache(root: root.appending(path: "Cache")))
    model.start()
    try await model.configure(key: "fixture")
    model.createLibrary("Archive")
    model.addSources([media])
    try await until { model.previews.total == 2 && model.previews.phase == .idle }
    #expect(model.previews.ready == 1 && model.previews.failures.first?.entry.url == bad)
    #expect(model.previews.remaining.isEmpty)
    let library = try #require(model.libraryID)
    model.createLibrary("Empty")
    #expect(model.previews.total == 0 && model.previews.failures.isEmpty)
    try FileManager.default.removeItem(at: bad)
    try FileManager.default.copyItem(at: good, to: bad)
    model.selectLibrary(library)
    model.refresh()
    try await until { !model.scanBusy && model.previews.ready == 2 && model.previews.phase == .idle }
    #expect(model.previews.failures.isEmpty)
    try model.access.setPIN(current: nil, new: "1234")
    model.pinEnabled = true
    model.lock()
    #expect(model.previews.total == 0 && model.previews.remaining.isEmpty && model.lookupActivity == nil)
}

@MainActor
@Test func playlistCinemaUsesPlayableMembersAndRestoresTheFilteredPlaylist() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "vieweroo.cinema." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let server = WorkflowServer()
    let model = LibraryModel(access: AccessController(store: WorkflowSecrets(), authenticate: { false }),
                             client: PRDBClient { try await server.respond(to: $0) },
                             preferences: preferences, directory: root, cache: PreviewCache(root: root.appending(path: "Cache")))
    model.start()
    try await model.configure(key: "fixture-access")
    model.createLibrary("Cinema")
    let catalog = try #require(model.catalog)
    let libraryID = try #require(model.libraryID)
    let list = try catalog.createPlaylist(libraryID: libraryID, name: "Double Feature")
    model.browse(.playlist(list.id))
    model.startCinema()
    #expect(!model.cinemaMode && !model.playing)

    let folder = root.appending(path: "Media")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let movie = folder.appending(path: "First.mp4")
    try await writeColorMovie(to: movie)
    try FileManager.default.copyItem(at: movie, to: folder.appending(path: "Second.mp4"))
    model.addSources([folder])
    try await until { model.entries.count == 2 && !model.scanBusy }
    let first = model.entries[0], second = model.entries[1]
    _ = try catalog.addToPlaylist(list.id, entryID: first.id)
    _ = try catalog.addToPlaylist(list.id, entryID: second.id)
    try catalog.setPlaybackFailure(entryID: first.id, message: "Unsupported video", fileSize: first.fileSize, modified: first.modified)
    await model.reload()?.value
    model.search("No matches")
    model.startCinema()
    #expect(!model.cinemaMode && !model.playing)
    model.search("First")
    model.startCinema()
    #expect(!model.cinemaMode && !model.playing)
    model.search("Second")
    let origin = model.visit.id
    model.startCinema()
    #expect(model.cinemaMode && model.playing && model.detailID == second.id)
    try catalog.removeFromPlaylist(list.id, entryID: second.id)
    await model.reload()?.value
    #expect(!model.cinemaMode && model.playback.player.currentItem == nil)
    #expect(model.visit.id == origin && model.query == "Second" && model.shelf == .playlist(list.id))
    model.startCinema()
    #expect(!model.cinemaMode && !model.playing)
}

@MainActor
@Test func collectionCinemaKeepsTheFilteredLaunchOrderThroughPlaybackAndReactions() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "vieweroo.cinema.collections." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let server = WorkflowServer()
    let model = LibraryModel(access: AccessController(store: WorkflowSecrets(), authenticate: { false }),
                             client: PRDBClient { try await server.respond(to: $0) },
                             preferences: preferences, directory: root, cache: PreviewCache(root: root.appending(path: "Cache")))
    model.start()
    try await model.configure(key: "fixture-access")
    model.createLibrary("Cinema")
    let catalog = try #require(model.catalog)
    let folder = root.appending(path: "Media")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let movie = folder.appending(path: "Scene A.mp4")
    try await writeColorMovie(to: movie, seconds: 31)
    for name in ["Scene B.mp4", "Scene C.mp4", "Outtake.mp4"] {
        try FileManager.default.copyItem(at: movie, to: folder.appending(path: name))
    }
    model.addSources([folder])
    try await until { model.entries.count == 4 && !model.scanBusy }
    let scenes = model.entries.filter { $0.filename.hasPrefix("Scene") }
    try #require(scenes.count == 3)
    let first = scenes[0], second = scenes[1]
    for entry in model.entries {
        try catalog.setTags(entryID: entry.id, tags: ["Program"])
        try catalog.setFavorite(entryID: entry.id, value: true)
        if entry.id != scenes[2].id { try catalog.setRating(entryID: entry.id, value: 1) }
        let session = try catalog.beginSession(entryID: entry.id)
        try catalog.recordInterval(sessionID: session, start: 0, end: entry.id == second.id ? 20 : 10)
    }
    await model.reload()?.value
    let tag = try #require(model.tags.first { $0.name == "Program" })
    model.browse(.tags)
    model.startCinema()
    #expect(!model.cinemaMode)

    for shelf: Shelf in [.all, .tag(tag.id), .liked, .favorites, .frequent] {
        model.browse(shelf)
        let filters = CollectionFilters(selected: shelf == .liked ? [.favoriteVideos] : [.liked])
        model.refine(query: "Scene", filters: filters)
        let origin = model.visit.id
        let expected = shelf == .frequent ? [second.id, first.id] : [first.id, second.id]
        #expect(model.visibleVideos.map(\.id) == expected)
        let clicked = try #require(model.visibleVideos.last)
        let firstVisible = try #require(model.visibleVideos.first)
        let scroll = model.visit.scroll
        model.openDetail(firstVisible.id)
        model.openDetail(clicked.id)
        #expect(!model.playing && model.detailID == clicked.id && model.visit.scroll === scroll)
        #expect(model.visibleVideos.map(\.id) == expected)
        model.play(clicked)
        #expect(model.detailID == clicked.id && model.cinemaQueue.map(\.id) == expected)
        model.goBack()
        #expect(model.visit.id == origin && model.visit.selectedTile == .video(clicked.id))
        model.startCinema()
        #expect(model.detailID == expected.first && model.cinemaQueue.map(\.id) == expected)
        let next = try #require(model.cinemaQueue.last)
        model.play(next, in: model.mainPlayer)
        if shelf == .frequent {
            let session = try catalog.beginSession(entryID: first.id)
            try catalog.recordInterval(sessionID: session, start: 0, end: 30)
            try catalog.setRating(entryID: second.id, value: 0)
        }
        await model.reload()?.value
        #expect(model.detailID == next.id && model.cinemaQueue.map(\.id) == expected)
        model.goBack()
        #expect(model.visit.id == origin && model.query == "Scene" && model.visit.filters == filters)
        #expect(!model.cinemaMode && !model.playing)
    }
    #expect(model.visibleVideos.map(\.id) == [first.id])
}

@MainActor
@Test func detachedCinemaKeepsItsItemWhileTheLibraryPlaysAndLocks() async throws {
    _ = NSApplication.shared
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let folder = root.appendingPathComponent("Clips")
    try fm.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let firstURL = folder.appendingPathComponent("First.mp4")
    try await writeColorMovie(to: firstURL, seconds: 20)
    try fm.copyItem(at: firstURL, to: folder.appendingPathComponent("Second.mp4"))
    let suite = "vieweroo.detached.\(UUID().uuidString)"
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let server = WorkflowServer()
    let model = LibraryModel(access: AccessController(store: WorkflowSecrets(), authenticate: { false }),
                             client: PRDBClient { try await server.respond(to: $0) },
                             preferences: preferences, directory: root.appendingPathComponent("Support"),
                             cache: PreviewCache(root: root.appendingPathComponent("Cache")))
    model.start()
    try await model.configure(key: "fixture-access")
    model.createLibrary("Clips")
    model.addSources([folder])
    try await until { model.entries.count == 2 && !model.scanBusy }
    model.browse(.all)
    let origin = model.visit.id
    let queue = model.visibleVideos
    model.startCinema()
    try await until { model.playback.playing }
    let item = try #require(model.playback.player.currentItem)
    model.detachMainPlayer()
    let detached = try #require(model.secondPlayer)
    #expect(detached.playback.player.currentItem === item)
    #expect(detached.cinemaQueue.map(\.id) == queue.map(\.id))
    #expect(!model.playing && model.visit.id == origin)

    model.play(queue[1])
    try await until { model.playback.playing && detached.playback.playing }
    #expect(model.playback.muted && !detached.playback.muted)
    #expect(model.playback.player.currentItem !== item)
    model.playback.togglePlayback()
    #expect(detached.playback.wantsPlayback)
    model.pinEnabled = true
    model.lock()
    #expect(model.secondPlayer == nil && !model.playing)
    #expect(detached.playback.player.currentItem == nil && model.playback.player.currentItem == nil)
}

@MainActor
@Test func catalogAPIKeyCoversEveryLibraryAndFollowsTheAccessGate() async throws {
    _ = NSApplication.shared
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let suite = "vieweroo.catalog-api." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let secrets = WorkflowSecrets()
    let server = WorkflowServer()
    let model = LibraryModel(access: AccessController(store: secrets, authenticate: { false }),
                             client: PRDBClient { try await server.respond(to: $0) }, preferences: preferences,
                             directory: root, cache: PreviewCache(root: root.appending(path: "Previews")), catalogPort: 0)
    model.start()
    try await model.configure(key: "fixture-prdb")
    #expect(!model.catalogAPIEnabled && model.catalogAPIURL == nil)
    model.createLibrary("First")
    let first = try #require(model.libraryID)
    model.setCatalogAPIEnabled(true)
    defer { model.stopCatalogAPI() }
    try await until { model.catalogAPIURL != nil }
    var base = try #require(model.catalogAPIURL)
    let key = try #require(try model.access.catalogKey())
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    func request(_ route: String, _ token: String?, method: String = "GET", json: [String: Any]? = nil) async throws -> (Int, Data) {
        var request = URLRequest(url: try #require(URL(string: base + route)), timeoutInterval: 3)
        if let token { request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization") }
        request.httpMethod = method
        if let json {
            request.httpBody = try JSONSerialization.data(withJSONObject: json)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let (data, response) = try await session.data(for: request)
        return (try #require(response as? HTTPURLResponse).statusCode, data)
    }
    #expect(try await request("/libraries", nil).0 == 401)
    #expect(try await request("/libraries", "fixture-prdb").0 == 401)
    let catalog = try #require(model.catalog)
    let second = try catalog.createLibrary(name: "Later")
    let list = try await request("/libraries", key)
    #expect(list.0 == 200)
    let names = try #require(JSONSerialization.jsonObject(with: list.1) as? [[String: Any]])
    #expect(names.compactMap { $0["id"] as? Int64 } == [first, second.id])
    let media = root.appending(path: "Media")
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    let originalFile = media.appending(path: "Colors.mp4")
    await model.work[.availability]?.value
    for id in [first, second.id] {
        let source = try catalog.addSource(libraryID: id, url: media)
        try CatalogScanner(catalog: catalog).scan(source: source)
    }
    try await writeColorMovie(to: originalFile)
    // A valid MP4 padding box makes the playable fixture large enough for OSHash.
    var movie = try Data(contentsOf: originalFile)
    movie.append(contentsOf: [0, 2, 0, 0, 0x66, 0x72, 0x65, 0x65])
    movie.append(Data(count: 131072 - 8))
    try movie.write(to: originalFile)
    let hash = try #require(try OSHash.compute(url: originalFile))
    let refresh = "/libraries/\(second.id)/refresh"
    #expect(try await request(refresh, nil, method: "POST", json: [:]).0 == 401)
    #expect(try await request(refresh, key, method: "POST", json: ["path": "Other"]).0 == 400)
    #expect(try await request("/libraries/99999/refresh", key, method: "POST", json: [:]).0 == 404)
    for _ in 0..<2 {
        let (status, body) = try await request(refresh, key, method: "POST", json: [:])
        #expect(status == 202)
        #expect(try JSONDecoder().decode([String: Int64].self, from: body) == ["libraryID": second.id])
    }
    try await until { (try? catalog.entries(libraryID: second.id).first?.hash) == hash && model.scans[second.id] == nil }
    #expect(model.libraryID == first)
    #expect(try catalog.entries(libraryID: first).isEmpty)
    let matches = try await request("/libraries/\(second.id)/entries?osHash=\(hash)&fileSize=\(movie.count)", key)
    let page = try #require(JSONSerialization.jsonObject(with: matches.1) as? [String: Any])
    let records = try #require(page["entries"] as? [[String: Any]])
    let entry = try #require(try catalog.entries(libraryID: second.id).first)
    #expect(records.compactMap { $0["id"] as? Int64 } == [entry.id])
    #expect(try await request("/libraries/\(first)/refresh", key, method: "POST", json: [:]).0 == 202)
    try await until { model.entries.first?.hash == hash && !model.scanBusy }
    let route = "/libraries/\(second.id)/entries/\(entry.id)"
    func revision(of route: String) async throws -> String {
        let (_, body) = try await request(route, key)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["path"] == nil && json["watchTime"] == nil)
        return try #require(json["revision"] as? String)
    }
    let updated = try await request(route, key, method: "PATCH", json: ["title": "Imported", "revision": try await revision(of: route)])
    #expect(updated.0 == 200 && model.libraryID == first)
    model.selectLibrary(second.id)
    try await until { model.entries.first?.title == "Imported" && model.entries.first?.needsLookup == false }
    let tags = "/libraries/\(second.id)/tags"
    struct Tag: Decodable, Equatable { let id: Int64; let name: String }
    let created = try await request(tags, key, method: "POST", json: ["name": " Color study "])
    #expect(created.0 == 201)
    let tag = try JSONDecoder().decode(Tag.self, from: created.1)
    #expect(tag.name == "Color study")
    try await until { model.tags.contains { $0.id == tag.id && $0.memberIDs.isEmpty } }
    let listed = try await request(tags, key)
    #expect(listed.0 == 200)
    #expect(try JSONDecoder().decode([Tag].self, from: listed.1) == [tag])
    #expect(try await request(tags, key, method: "POST", json: ["name": "color STUDY"]).0 == 409)
    #expect(try await request("/libraries/99999/tags", key, method: "POST", json: ["name": "Other"]).0 == 404)
    let next = try await request(route, key, method: "PATCH", json: [
        "title": "Corrected", "revision": try await revision(of: route), "addTags": ["COLOR Study", "Indigo"]
    ])
    #expect(next.0 == 200)
    try await until { model.entries.first?.title == "Corrected" && model.entries.first?.tags.count == 2 }
    #expect(model.tags.first(where: { $0.id == tag.id })?.memberIDs == [entry.id])
    let otherTags = try await request("/libraries/\(first)/tags", key)
    #expect(try JSONDecoder().decode([Tag].self, from: otherTags.1).isEmpty)

    let current = try #require(model.entries.first)
    model.play(current)
    model.playback.togglePlayback()
    try await until { model.playback.ready }
    let firstEntry = try #require(try catalog.entries(libraryID: first).first)
    let firstRoute = "/libraries/\(first)/entries/\(firstEntry.id)"
    let renameRequest = [
        "basename": "New colors", "revision": try await revision(of: firstRoute)
    ]
    #expect(try await request(firstRoute + "/rename", nil, method: "POST", json: renameRequest).0 == 401)
    let renamed = try await request(firstRoute + "/rename", key, method: "POST", json: renameRequest)
    #expect(renamed.0 == 200)
    let renameBody = try #require(JSONSerialization.jsonObject(with: renamed.1) as? [String: Any])
    #expect(renameBody["filename"] as? String == "New colors.mp4")
    #expect(renameBody["path"] == nil)
    let renamedFile = media.appending(path: "New colors.mp4").standardizedFileURL
    try await until {
        guard let asset = model.playback.player.currentItem?.asset as? AVURLAsset else { return false }
        return model.entries.first?.filename == "New colors.mp4" && asset.url.standardizedFileURL == renamedFile && model.playback.ready
    }
    #expect(model.mainPlayer.entryID == entry.id && !model.playback.wantsPlayback)
    #expect(model.entries.first?.title == "Corrected")
    #expect(!FileManager.default.fileExists(atPath: originalFile.path))
    try model.access.setPIN(current: nil, new: "1234")
    model.pinEnabled = true
    model.lock()
    #expect(model.catalogAPIURL == nil)
    await #expect(throws: URLError.self) { _ = try await request("/libraries", key) }
    try model.unlock(pin: "1234")
    try await until { model.catalogAPIURL != nil }
    base = try #require(model.catalogAPIURL)
    #expect(try await request(route, key).0 == 200)
    model.setCatalogAPIEnabled(false)
    #expect(try model.access.catalogKey() == nil && model.catalogAPIURL == nil)
    model.setCatalogAPIEnabled(true)
    try await until { model.catalogAPIURL != nil }
    base = try #require(model.catalogAPIURL)
    #expect(try await request(route, key).0 == 401)
    #expect(try await request(route, model.access.catalogKey()).0 == 200)
    model.setCatalogAPIEnabled(false)
    model.lock()
}

@MainActor
@Test func libraryReopensInItsLastViewAndStartsInAllVideosWithoutIdentifiedStudios() async throws {
    let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let folder = temporary.appending(path: "Media")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for name in ["One.mp4", "Two.mp4"] { try Data(name.utf8).write(to: folder.appending(path: name)) }
    let suite = "vieweroo.landing." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let server = WorkflowServer()
    let secrets = WorkflowSecrets()
    func launch() -> LibraryModel {
        LibraryModel(access: AccessController(store: secrets, authenticate: { false }),
                     client: PRDBClient { try await server.respond(to: $0) },
                     preferences: preferences, directory: temporary.appending(path: "Support"),
                     cache: PreviewCache(root: temporary.appending(path: "Cache")))
    }
    func ready(_ model: LibraryModel) async throws {
        try await until { model.phase == .ready && !model.loadingLibrary && model.entries.count == 2 }
    }
    let first = launch()
    first.start()
    try await first.configure(key: "fixture")
    first.createLibrary("Movies")
    first.addSources([folder])
    try await ready(first)
    #expect(first.shelf == .studios, "A new library keeps its studio overview while the first import runs")
    first.lock()

    // No view was chosen yet, and no studio is identified.
    let second = launch()
    second.start()
    try await ready(second)
    #expect(second.shelf == .all && !second.canGoBack)
    second.browse(.frequent)
    second.browse(.settings)
    second.browse(.sources)

    let third = launch()
    third.start()
    try await ready(third)
    #expect(third.shelf == .frequent, "Settings and folders are not a view to reopen in")
    third.browse(.studios)

    let fourth = launch()
    fourth.start()
    try await ready(fourth)
    #expect(fourth.shelf == .studios, "A chosen studio overview is kept, also without identified studios")
}

@MainActor
@Test func inboxReviewFollowsTheFilteredOrderAndReturnsToTheGrid() async throws {
    _ = NSApplication.shared
    let temporary = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: temporary) }
    let folder = temporary.appending(path: "Media")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    let movie = folder.appending(path: "Set A.mp4")
    try await writeColorMovie(to: movie)
    for name in ["Set B", "Other"] {
        try FileManager.default.copyItem(at: movie, to: folder.appending(path: name + ".mp4"))
    }
    let suite = "vieweroo.inbox." + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let server = WorkflowServer()
    let model = LibraryModel(access: AccessController(store: WorkflowSecrets(), authenticate: { false }),
                             client: PRDBClient { try await server.respond(to: $0) },
                             preferences: preferences, directory: temporary.appending(path: "Support"),
                             cache: PreviewCache(root: temporary.appending(path: "Cache")))
    model.start()
    defer { model.conceal(.locked) }
    try await model.configure(key: "fixture")
    model.createLibrary("Movies")
    model.addSources([folder])
    try await until { model.inboxCount == 3 && !model.scanBusy }
    model.browse(.inbox)
    #expect(model.videoSort == .added && Shelf(landingName: "inbox") == .inbox)
    model.search("Set")
    let visible = model.visibleVideos
    try #require(visible.count == 2)
    model.openDetail(visible[0].id)
    #expect(model.change { try $0.setTags(entryID: visible[0].id, tags: ["Checked"]) })
    model.markOrganized(visible[0])
    #expect(model.detailID == visible[1].id && model.inboxCount == 2)
    model.markOrganized(visible[1])
    #expect(model.shelf == .inbox && model.detailID == nil && model.visibleVideos.isEmpty)
    #expect(model.inboxCount == 1 && model.query == "Set")
    model.undoBulkEdit(try #require(model.notice))
    try await until { model.visibleVideos.map(\.id) == [visible[1].id] }
    model.browse(.all)
    #expect(model.visibleVideos.count == 3)
    #expect(model.visibleVideos.first { $0.id == visible[0].id }?.tags == ["Checked"])
}
