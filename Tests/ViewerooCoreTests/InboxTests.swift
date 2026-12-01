import Foundation
import GRDB
import Testing
@testable import ViewerooCore

@Test func inboxMigratesExistingEntriesAndOnlyEnqueuesNewDiscoveries() throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    let media = root.appending(path: "Media")
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let existing = media.appending(path: "Existing.mp4")
    let fresh = media.appending(path: "Fresh.mp4")
    try Data().write(to: existing)
    try Data().write(to: fresh)
    let path = root.appending(path: "Catalog.sqlite").path
    do {
        let old = try DatabaseQueue(path: path)
        try Catalog.migrator.migrate(old, upTo: "additional-studios-v24")
        try old.write { db in
            try db.execute(sql: "INSERT INTO library(id,name) VALUES (1,'Archive')")
            try db.execute(sql: "INSERT INTO entry(libraryID,path,fileSize,modified,favorite) VALUES (1,?,0,0,1)",
                           arguments: [existing.path])
        }
    }

    let catalog = try Catalog(path: path)
    let source = try catalog.addSource(libraryID: 1, url: media)
    try CatalogScanner(catalog: catalog).scan(source: source)
    let entries = try catalog.entries(libraryID: 1)
    #expect(entries.map(\.inInbox) == [false, true])
    #expect(entries.first?.favorite == true)
    let id = try #require(entries.last?.id)
    let list = try catalog.createPlaylist(libraryID: 1, name: "Keep")
    try catalog.addToPlaylist(list.id, entryID: id)
    let organized = try catalog.editVideos(in: 1, entryIDs: entries.map(\.id), edit: .markOrganized)
    #expect(organized.changedCount == 1)
    try Data([1]).write(to: fresh)
    try CatalogScanner(catalog: catalog).scan(source: source)
    #expect(try Catalog(path: path).entries(libraryID: 1).allSatisfy { !$0.inInbox })
    #expect(try catalog.playlistEntryIDs(list.id) == [id])

    let second = try catalog.createLibrary(name: "Other")
    try CatalogScanner(catalog: catalog).scan(source: try catalog.addSource(libraryID: second.id, url: media))
    #expect(try catalog.entries(libraryID: second.id).allSatisfy(\.inInbox))
    try catalog.setTags(entryID: id, tags: ["Keep"])
    try catalog.undoVideoEdit(organized)
    #expect(try catalog.entries(libraryID: 1).map(\.inInbox) == [false, true])
    #expect(try catalog.entry(id)?.tags == ["Keep"])
}
