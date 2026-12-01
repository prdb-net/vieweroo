import AVFoundation
import Foundation
import GRDB
import Testing
@testable import ViewerooApp
@testable import ViewerooCore

@Suite struct OfflinePlaylistTests {
    private let files = FileManager.default

    @MainActor @Test func sharedCopiesPlayAfterRestartWithoutTheSource() async throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let source = root.appendingPathComponent("Drive")
        try files.createDirectory(at: source, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let movie = source.appendingPathComponent("Colors.MP4")
        try await writeColorMovie(to: movie)
        let original = try Data(contentsOf: movie)
        let path = root.appendingPathComponent("Catalog.sqlite").path
        let catalog = try Catalog(path: path)
        let library = try catalog.createLibrary(name: "Travel")
        let folder = try catalog.addSource(libraryID: library.id, url: source)
        try CatalogScanner(catalog: catalog).scan(source: folder)
        let entry = try #require(try catalog.entries(libraryID: library.id).first)
        let first = try catalog.createPlaylist(libraryID: library.id, name: "First").id
        let second = try catalog.createPlaylist(libraryID: library.id, name: "Second").id
        for playlist in [first, second] { try catalog.addToPlaylist(playlist, entryID: entry.id) }
        func summary(_ id: Int64) throws -> OfflinePlaylistSummary {
            let playlist = try #require(try catalog.playlists(libraryID: library.id).first { $0.id == id })
            return OfflinePlaylistSummary(playlist: playlist, entries: try catalog.playlistEntries(id))
        }
        #expect(try summary(first).additionalBytes == original.count)
        try catalog.setResume(entryID: entry.id, seconds: 1)
        try catalog.saveOfflineCopies(playlistID: first)
        let downloaded = try #require(try catalog.entry(entry.id)?.offlineURL)
        #expect(try Data(contentsOf: downloaded) == original)
        #expect(try summary(first).saved == 1)
        #expect(try summary(second).additionalBytes == 0 && summary(second).remaining == 1)

        let disconnected = root.appendingPathComponent("Disconnected")
        try files.moveItem(at: source, to: disconnected)
        let reopened = try Catalog(path: path)
        try reopened.checkSources(libraryID: library.id)
        try reopened.saveOfflineCopies(playlistID: second)
        try reopened.removeOfflineCopies(playlistID: first)
        let offline = try #require(try reopened.playlistEntries(second).first)
        #expect(offline.id == entry.id && offline.availability == .offline && offline.mediaURL == downloaded)
        #expect(offline.resume == 1 && LibraryModel.cinemaPlayable(offline))
        let player = PlayerController()
        player.open(entry: offline, startAt: offline.resume, previewDirectory: root, catalog: reopened)
        defer { player.stop() }
        let deadline = ContinuousClock.now + .seconds(15)
        while player.position < 1.1, player.error == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(player.error == nil && player.position >= 1.1)
        player.stop()
        try reopened.deletePlaylist(second)
        _ = try await reopened.snapshot(libraryID: library.id)
        #expect(!files.fileExists(atPath: downloaded.path))
        let remaining = try #require(try reopened.entry(entry.id))
        #expect(!remaining.mediaAvailable && remaining.resume == 1)
        #expect(try reopened.playlistEntryIDs(first) == [entry.id])
        #expect(try Data(contentsOf: disconnected.appendingPathComponent("Colors.MP4")) == original)
    }

    @Test func retriesDetectChangedMediaAndDiscardInterruptedFiles() throws {
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let folder = root.appendingPathComponent("Source")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        let movie = folder.appendingPathComponent("Clip.mov")
        try Data([1]).write(to: movie)
        let path = root.appendingPathComponent("Catalog.sqlite").path
        let catalog = try Catalog(path: path)
        let library = try catalog.createLibrary(name: "Archive")
        let source = try catalog.addSource(libraryID: library.id, url: folder)
        let scanner = CatalogScanner(catalog: catalog)
        try scanner.scan(source: source)
        let entry = try #require(try catalog.entries(libraryID: library.id).first)
        let playlist = try catalog.createPlaylist(libraryID: library.id, name: "Clips").id
        try catalog.addToPlaylist(playlist, entryID: entry.id)
        try Data([2, 3]).write(to: movie)
        #expect(throws: OfflinePlaylistError.self) { try catalog.saveOfflineCopies(playlistID: playlist) }
        #expect(try files.contentsOfDirectory(atPath: catalog.offlineMediaDirectory.path).isEmpty)
        try scanner.scan(source: source)
        // A release from a second caller while a transfer is starting cancels its claim,
        // even if it finishes staging after the release committed.
        #expect(throws: OfflinePlaylistError.self) {
            try catalog.saveOfflineCopies(playlistID: playlist) { _, _ in
                try? catalog.removeOfflineCopies(playlistID: playlist)
            }
        }
        #expect(try catalog.entry(entry.id)?.offlineURL == nil)
        #expect(try files.contentsOfDirectory(atPath: catalog.offlineMediaDirectory.path).isEmpty)
        try catalog.saveOfflineCopies(playlistID: playlist)
        let saved = try #require(try catalog.entry(entry.id)?.offlineURL)
        let second = try catalog.createPlaylist(libraryID: library.id, name: "Shared").id
        try catalog.addToPlaylist(second, entryID: entry.id)
        try catalog.saveOfflineCopies(playlistID: second)
        try files.removeItem(at: saved)
        try catalog.saveOfflineCopies(playlistID: playlist)
        #expect(try catalog.playlists(libraryID: library.id).allSatisfy { $0.offlineMemberIDs == [entry.id] })
        let replacement = try #require(try catalog.entry(entry.id)?.offlineURL)
        #expect(try Data(contentsOf: replacement) == Data([2, 3]))
        try Data([4, 5, 6]).write(to: movie)
        try scanner.scan(source: source)
        #expect(try catalog.entry(entry.id)?.offlineURL == nil)
        #expect(try catalog.playlists(libraryID: library.id)[0].offlineMemberIDs.isEmpty)
        let scratch = catalog.offlineMediaDirectory.appendingPathComponent(UUID().uuidString + ".partial")
        try Data([9]).write(to: scratch)
        let foreignDirectory = catalog.offlineMediaDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        try files.createDirectory(at: foreignDirectory, withIntermediateDirectories: false)
        _ = try Catalog(path: path)
        #expect(!files.fileExists(atPath: replacement.path) && !files.fileExists(atPath: scratch.path))
        #expect(files.fileExists(atPath: foreignDirectory.path))
        try catalog.saveOfflineCopies(playlistID: playlist)
        try catalog.removeOfflineCopies(playlistID: playlist)
        #expect(try Data(contentsOf: movie) == Data([4, 5, 6]))
    }
}
