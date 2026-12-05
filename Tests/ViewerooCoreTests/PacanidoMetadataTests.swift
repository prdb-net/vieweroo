import Foundation
import GRDB
import Testing
@testable import ViewerooCore

@Test func pacanidoExportUsesTheSelectedLibraryAndItsDescriptiveMetadata() async throws {
    let catalog = try Catalog(path: ":memory:")
    let local = try catalog.createLibrary(name: "Local")
    let other = try catalog.createLibrary(name: "Other")
    try await catalog.database.write { db in
        try db.execute(sql: """
            INSERT INTO entry(id, libraryID, path, fileSize, modified, hash, localTitle, localDescription)
            VALUES (1, ?, '/example/private-name.mov', 200000, 1, '12ABCDEF01234567', 'Edited title', 'Edited description'),
                   (2, ?, '/example/private-name.mov', 200000, 1, '12ABCDEF01234567', 'Other title', NULL),
                   (3, ?, '/example/keep-filename-local.mov', 200000, 1, '12ABCDEF01234567', NULL, NULL),
                   (4, ?, '/example/pending.mp4', 100, 1, NULL, NULL, NULL)
            """, arguments: [local.id, other.id, local.id, local.id])
    }
    let person = PRDBPerformer(id: "actor", name: "Sample Actor", portraitURL: URL(string: "https://example.invalid/portrait"))
    let matched = PRDBTitle(id: "prdb-id", title: "PRDB title", studio: .init(id: "studio", name: "Original Studio"),
                            performers: [person], tagKeys: ["test", "untranslated"], orientation: .straight)
    try catalog.confirmMatch(entryID: 1, title: matched)
    try catalog.setManualStudio(entryID: 1, name: "Assigned Studio")
    try catalog.addStudio(entryID: 1, name: "Another Studio")
    try catalog.setTags(entryID: 1, tags: ["Library tag", "Research"])
    try catalog.setLocalOrientation(entryID: 1, value: .trans)
    try await catalog.savePRDBTagDirectory(.init(names: ["test": "research"]))

    let entries = try await catalog.pacanidoEntries(libraryID: local.id)
    #expect(entries.count == 3)
    let entry = try #require(entries.first)
    #expect(entry.osHash == "12abcdef01234567" && entry.sizeBytes == 200000)
    #expect(entry.title == "Edited title" && entry.description == "Edited description")
    #expect(entry.studios == ["Assigned Studio", "Another Studio"])
    #expect(entry.tags == ["Library tag", "Research", "untranslated"])
    #expect(entry.category == "Trans" && entry.prdbTitleID == "prdb-id")
    #expect(entry.performers == [PRDBPerformer(id: "actor", name: "Sample Actor")])
    // Even an empty local duplicate must participate in the hash uniqueness check.
    #expect(entries[1].osHash == entry.osHash && entries[1].title == nil)
    #expect(entries[1].category == nil && entries[1].tags.isEmpty && entries[1].studios.isEmpty)
    #expect(entries[2].osHash == nil && entries[2].title == nil)

    try catalog.confirmMatch(entryID: 3, title: matched)
    let next = try await catalog.pacanidoEntries(libraryID: local.id)
    #expect(next[1].title == "PRDB title" && next[1].category == "Straight")
    #expect(next[1].studios == ["Original Studio"])
    #expect(try await catalog.pacanidoEntries(libraryID: other.id).map(\.title) == ["Other title"])
}

@Test func preparingAnExportHashesOnlyTheFileVersionThatWasCataloged() async throws {
    let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appending(path: "Sample.mp4")
    try Data(repeating: 3, count: 160_000).write(to: file)
    let catalog = try Catalog(path: ":memory:")
    let library = try catalog.createLibrary(name: "Hash test")
    let source = try catalog.addSource(libraryID: library.id, url: root)
    let scanner = CatalogScanner(catalog: catalog)
    try scanner.scan(source: source)
    try Data(repeating: 4, count: 160_000).write(to: file)
    try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_700_000_000)], ofItemAtPath: file.path)
    try await LibraryJobs.cacheMissingHashes(libraryID: library.id, catalog: catalog)
    let stale = try await catalog.pacanidoEntries(libraryID: library.id)
    #expect(stale.count == 1 && stale[0].osHash == nil)
    try scanner.scan(source: source)
    try await LibraryJobs.cacheMissingHashes(libraryID: library.id, catalog: catalog)
    let refreshed = try await catalog.pacanidoEntries(libraryID: library.id)
    let hash = try #require(try OSHash.compute(url: file))
    #expect(refreshed.count == 1 && refreshed[0].osHash == hash)
}
