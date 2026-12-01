import Foundation
import Testing
@testable import ViewerooCore

@Test func playlistUndoKeepsSharedAndLastOfflineCopiesUntilTheReceiptExpires() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let drive = root.appendingPathComponent("Drive")
    try files.createDirectory(at: drive, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    try Data([1]).write(to: drive.appendingPathComponent("First.mov"))
    try Data([2]).write(to: drive.appendingPathComponent("Second.mov"))
    let path = root.appendingPathComponent("Catalog.sqlite").path
    let catalog = try Catalog(path: path)
    let library = try catalog.createLibrary(name: "Travel")
    let source = try catalog.addSource(libraryID: library.id, url: drive)
    try CatalogScanner(catalog: catalog).scan(source: source)
    let ids = try catalog.entries(libraryID: library.id).map(\.id)
    try #require(ids.count == 2)
    let trip = try catalog.createPlaylist(libraryID: library.id, name: "Trip").id
    let shared = try catalog.createPlaylist(libraryID: library.id, name: "Shared").id
    for id in ids { try catalog.addToPlaylist(trip, entryID: id) }
    try catalog.addToPlaylist(shared, entryID: ids[1])
    try catalog.saveOfflineCopies(playlistID: trip)
    try catalog.saveOfflineCopies(playlistID: shared)
    let sharedURL = try #require(try catalog.entry(ids[1])?.offlineURL)
    try files.moveItem(at: drive, to: root.appendingPathComponent("Unmounted"))
    try catalog.checkSources(libraryID: library.id)
    func remove() throws -> BulkEditReceipt {
        try catalog.editVideos(in: library.id, entryIDs: ids, edit: .removeFromPlaylist(trip))
    }
    func retainedDirectories() throws -> [URL] {
        try files.contentsOfDirectory(at: catalog.offlineMediaDirectory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "undo" }
    }
    var receipt: BulkEditReceipt? = try remove()
    try catalog.releaseUnusedOfflineFiles()
    #expect(try catalog.entry(ids[0])?.mediaAvailable == false)
    #expect(try catalog.entry(ids[1])?.offlineURL == sharedURL)
    // Opening the same catalog from a second connection must preserve a live receipt's files.
    let second = try Catalog(path: path)
    #expect(try retainedDirectories().count == 1)
    try second.undoVideoEdit(try #require(receipt))
    receipt = nil
    #expect(try retainedDirectories().isEmpty)
    let restored = try catalog.playlistEntries(trip)
    #expect(restored.map(\.id) == ids)
    #expect(try restored.map { try Data(contentsOf: $0.mediaURL) } == [Data([1]), Data([2])])
    #expect(try catalog.playlists(libraryID: library.id).first { $0.id == trip }?.offlineMemberIDs == Set(ids))
    #expect(try catalog.entry(ids[1])?.offlineURL == sharedURL)

    receipt = try remove()
    try catalog.releaseUnusedOfflineFiles()
    #expect(try #require(receipt).changedCount == 2)
    receipt = nil
    #expect(try retainedDirectories().isEmpty)
    let remaining = try files.contentsOfDirectory(at: catalog.offlineMediaDirectory, includingPropertiesForKeys: nil)
    #expect(remaining.map(\.lastPathComponent) == [sharedURL.lastPathComponent])

    // Reproduce the on-disk state left when the process exits without releasing a receipt.
    let abandoned = catalog.offlineMediaDirectory.appendingPathComponent(UUID().uuidString + ".undo")
    try files.createDirectory(at: abandoned, withIntermediateDirectories: false)
    try files.linkItem(at: sharedURL, to: abandoned.appendingPathComponent(sharedURL.lastPathComponent))
    _ = try Catalog(path: path)
    #expect(!files.fileExists(atPath: abandoned.path))
    #expect(try Data(contentsOf: sharedURL) == Data([2]))
}
