import Foundation
import GRDB
import Testing
@testable import ViewerooApp
@testable import ViewerooCore

@Test func multipleStudiosMigrateAndRoundTripThroughTheCatalogAPI() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let path = folder.appending(path: "Catalog.sqlite").path
    do {
        let old = try DatabaseQueue(path: path)
        try Catalog.migrator.migrate(old, upTo: "video-orientation-v23")
        try await old.write { db in
            try db.execute(sql: """
                INSERT INTO library(id,name) VALUES (1,'First'), (2,'Second');
                INSERT INTO studio(id,name) VALUES ('original','Original'), ('blue','Blue');
                INSERT INTO customStudio(libraryID,name) VALUES (1,'Local');
                INSERT INTO entry(id,libraryID,path,fileSize,modified,manualStudio,manualSiteID,detectedStudio) VALUES
                    (1,1,'/sample/one.mov',10,0,'Original','original','Detected'),
                    (2,2,'/sample/one.mov',10,0,NULL,NULL,NULL);
                """)
        }
    }

    let catalog = try Catalog(path: path)
    let server = try CatalogAPIServer(catalog: catalog, key: "test-key", port: 0)
    defer { server.stop() }
    let port = try await startCatalogTestServer(server)
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let entries = "/v1/libraries/1/entries"
    let entry = entries + "/1"
    func request(_ route: String, patch: [String: Any]? = nil, status: Int = 200) async throws -> [String: Any] {
        let url = try #require(URL(string: "http://127.0.0.1:\(port)" + route))
        var request = URLRequest(url: url)
        request.setValue("Bearer test-key", forHTTPHeaderField: "Authorization")
        if let patch {
            request.httpMethod = "PATCH"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: patch)
        }
        let (data, response) = try await session.data(for: request)
        #expect((response as? HTTPURLResponse)?.statusCode == status)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    let before = try await request(entry)
    let revision = try #require(before["revision"] as? String)
    #expect(before["studios"] as? [String] == ["Original"])
    #expect(before["manualStudio"] as? String == "Original" && before["siteID"] as? String == "original")
    let names = [" original ", "blue", "local", "New Studio", "NEW STUDIO"]
    let saved = try await request(entry, patch: ["revision": revision, "addStudios": names])
    let updated = try #require(saved["revision"] as? String)
    let expected = ["Original", "Blue", "Local", "New Studio"]
    #expect(updated != revision && saved["studios"] as? [String] == expected)
    let repeated = try await request(entry, patch: ["revision": updated, "addStudios": names])
    #expect(repeated["revision"] as? String == updated)
    #expect(try catalog.entry(1)?.additionalStudios.count == 3)
    _ = try await request(entry, patch: ["revision": revision, "addStudios": ["Stale"]], status: 409)
    _ = try await request(entry, patch: ["revision": updated, "addStudios": ["Rolled back", "Unknown Studio"]], status: 400)
    _ = try await request("/v1/libraries/2/entries/1", patch: ["revision": updated, "addStudios": names], status: 404)
    let listing = try await request(entries)
    let listed = try #require((listing["entries"] as? [[String: Any]])?.first)
    #expect(listed["studios"] as? [String] == expected)
    #expect(try await request(entry)["revision"] as? String == updated)
    #expect(try await request("/v1/libraries/2/entries/2")["studios"] as? [String] == [])
    let reopened = try Catalog(path: path)
    #expect(try reopened.apiEntry(library: 1, id: 1).metadata.studios == expected)
    let first = try await reopened.snapshot(libraryID: 1)
    let second = try await reopened.snapshot(libraryID: 2)
    #expect(Set(first.studioOptions.filter(\.isCustom).map(\.name)) == ["Local", "New Studio"])
    #expect(second.studioOptions.filter(\.isCustom).isEmpty)
    try catalog.saveStudios([.init(id: "blue-2", name: "Blue")])
    _ = try await request(entry, patch: ["revision": updated, "addStudios": ["Blue"]], status: 400)
    let twins = try await request(entry, patch: ["revision": updated, "addStudios": [["siteID": "blue-2"]]])
    let identities = try #require(twins["studioAssignments"] as? [[String: String]])
    #expect(identities.filter { $0["name"] == "Blue" }.compactMap { $0["siteID"] } == ["blue", "blue-2"])
    try catalog.removeStudio(entryID: 1, studioID: "site:blue-2")
    let automatic = try await request(entry, patch: ["revision": updated, "studio": NSNull()])
    #expect(automatic["studios"] as? [String] == ["Detected", "Blue", "Local", "New Studio"])
    let cover = CoverCollectionID.studio(libraryID: 1, studioID: "name:detected")
    try catalog.saveCover(cover, entryID: 1, time: 1, image: Data([42]), custom: true)
    let current = try #require(automatic["revision"] as? String)
    let mixed = try await request(entry, patch: ["revision": current, "siteID": "original", "addStudios": ["Detected"]])
    #expect(mixed["studios"] as? [String] == ["Original", "Blue", "Local", "New Studio", "Detected"])
    #expect(try await catalog.coverImage(cover) == Data([42]))
}

@MainActor
@Test func multipleStudiosShareVideoViewsFiltersAndCovers() async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let catalog = try Catalog(path: ":memory:")
    let library = try catalog.createLibrary(name: "Archive")
    let source = try catalog.addSource(libraryID: library.id, url: folder)
    let movie = folder.appending(path: "Clip.mp4")
    try Data([1]).write(to: movie)
    let scanner = CatalogScanner(catalog: catalog)
    try scanner.scan(source: source)
    let id = try #require(try catalog.entries(libraryID: library.id).first?.id)
    try catalog.confirmMatch(entryID: id, title: .init(id: "t", title: "Clip", studio: .init(id: "a", name: "Primary")))
    try catalog.addStudio(entryID: id, name: "Second")
    try Data([1, 2]).write(to: movie)
    try scanner.scan(source: source)
    let snapshot = try await catalog.snapshot(libraryID: library.id)
    let suite = "vieweroo-studio-" + UUID().uuidString
    let preferences = try #require(UserDefaults(suiteName: suite))
    defer { preferences.removePersistentDomain(forName: suite) }
    let model = LibraryModel(preferences: preferences, directory: folder, cache: PreviewCache(root: folder))
    model.libraryID = library.id
    model.phase = .ready
    model.entries = snapshot.entries
    model.studioDirectory = StudioDirectory(snapshot.studioOptions)
    let tiles = model.visibleStudios
    #expect(Set(tiles.map(\.id)) == ["site:a", "name:second"])
    let choices = VideoFilterChoices(entries: snapshot.entries, directory: model.studioDirectory, applied: .init())
    #expect(Set(choices.studios.map(\.id)) == Set(tiles.map(\.id)))
    #expect(choices.studios.allSatisfy { $0.count == 1 })
    for tile in tiles {
        #expect(tile.count == 1 && tile.cover?.id == id)
        model.browse(.studio(tile.studio.name, siteID: tile.studio.siteID))
        #expect(model.visibleVideos.map(\.id) == [id])
        model.browse(.all)
        model.setFilters(.init(studios: [tile.id: tile.studio.name]))
        #expect(model.visibleVideos.map(\.id) == [id])
    }
    model.refine(query: "SECOND", filters: .init(studios: ["site:a": "Primary", "name:second": "Second"]))
    #expect(model.visibleVideos.map(\.id) == [id])

    let cover = CoverCollectionID.studio(libraryID: library.id, studioID: "name:second")
    let image = Data([1, 2, 3])
    try catalog.saveCover(cover, entryID: id, time: 1, image: image, custom: true)
    let batch = try catalog.editVideos(in: library.id, entryIDs: [id], edit: .addStudio(name: "Third", siteID: nil))
    try catalog.addStudio(entryID: id, name: "Fourth")
    try catalog.undoVideoEdit(batch)
    #expect(try catalog.entry(id)?.additionalStudios.map(\.name) == ["Second", "Fourth"])
    try catalog.renameCustomStudio(libraryID: library.id, name: "Second", to: "Renamed")
    #expect(try await catalog.coverImage(.studio(libraryID: library.id, studioID: "name:renamed")) == image)
    #expect(try catalog.entry(id)?.additionalStudios.map(\.name) == ["Renamed", "Fourth"])
    try catalog.deleteCustomStudio(libraryID: library.id, name: "Renamed")
    #expect(try catalog.apiEntry(library: library.id, id: id).metadata.studios == ["Primary", "Fourth"])
    try catalog.setManualStudio(entryID: id, name: "Fourth")
    #expect(try catalog.apiEntry(library: library.id, id: id).metadata.studios == ["Fourth"])
    try catalog.removeStudio(entryID: id, studioID: "name:fourth")
    #expect(try catalog.apiEntry(library: library.id, id: id).metadata.studios == ["Primary"])
}
