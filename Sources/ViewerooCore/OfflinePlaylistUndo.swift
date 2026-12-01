import Darwin
import Foundation
import GRDB

/// One directory lock protects any number of hard links for the lifetime of a bulk Undo receipt.
/// Links are on the same volume as the saved movies and retain their bytes without copying them.
final class OfflineUndoFiles: Sendable {
    let directory: URL
    private let descriptor: Int32

    init(in parent: URL) throws {
        directory = parent.appendingPathComponent(UUID().uuidString + ".undo", isDirectory: true)
        guard mkdir(directory.path, 0o700) == 0 else { throw Self.fileError() }
        descriptor = Self.lock(directory)
        guard descriptor >= 0 else {
            let error = Self.fileError()
            _ = rmdir(directory.path)
            throw error
        }
    }

    private static func lock(_ directory: URL) -> Int32 {
        open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK | O_CLOEXEC)
    }

    static func fileError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }

    deinit {
        // Expiring a notice on the main thread may release the last links to many large files.
        if Thread.isMainThread {
            let directory = directory, descriptor = descriptor
            DispatchQueue.global(qos: .utility).async { Self.clean(directory, descriptor: descriptor) }
        } else {
            Self.clean(directory, descriptor: descriptor)
        }
    }

    static func cleanIfAbandoned(_ directory: URL) {
        guard directory.pathExtension == "undo", UUID(uuidString: directory.deletingPathExtension().lastPathComponent) != nil else { return }
        let descriptor = lock(directory)
        if descriptor >= 0 { clean(directory, descriptor: descriptor) }
    }

    private static func clean(_ directory: URL, descriptor: Int32) {
        defer { close(descriptor) }
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where Catalog.managedOfflineURL(name, in: directory) != nil {
            _ = unlinkat(descriptor, name, 0)
        }
        _ = rmdir(directory.path)
    }
}

struct RemovedOfflineItem: FetchableRecord, Decodable, Sendable {
    let filename: String
    let fileSize: Int64
    let modified: Double
    let generation: Int64

    static func retain(_ db: Database, playlist: Int64, entry: Int64, storage: URL,
                       files: inout OfflineUndoFiles?) throws -> Self? {
        guard let item = try fetchOne(db, sql: """
            SELECT c.filename, e.fileSize, e.modified, p.offlineGeneration AS generation
            FROM offlineItem i JOIN offlineCopy c USING(entryID) JOIN entry e ON e.id = i.entryID
            JOIN playlist p ON p.id = i.playlistID
            WHERE i.playlistID = ? AND i.entryID = ? AND offlinePath(c.filename, e.fileSize) IS NOT NULL
            """, arguments: [playlist, entry]),
              let source = Catalog.managedOfflineURL(item.filename, in: storage) else { return nil }
        let held = try files ?? OfflineUndoFiles(in: storage)
        files = held
        guard link(source.path, held.directory.appendingPathComponent(item.filename).path) == 0 else {
            throw OfflineUndoFiles.fileError()
        }
        return item
    }

    func restore(_ db: Database, playlist: Int64, entry: Int64, files: OfflineUndoFiles) throws {
        // A rescan or a later explicit removal of the playlist's downloads supersedes this copy.
        guard let row = try Row.fetchOne(db, sql: """
            SELECT (SELECT offlinePath(filename, e.fileSize) FROM offlineCopy WHERE entryID = e.id) AS existing
            FROM playlistItem i JOIN playlist p ON p.id = i.playlistID JOIN entry e ON e.id = i.entryID
            WHERE p.id = ? AND e.id = ? AND e.fileSize = ? AND e.modified = ? AND p.offlineGeneration = ?
            """, arguments: [playlist, entry, fileSize, modified, generation]) else { return }
        if row["existing"] as String? == nil {
            let held = files.directory.appendingPathComponent(filename)
            let newName = UUID().uuidString + "." + held.pathExtension
            let target = files.directory.deletingLastPathComponent().appendingPathComponent(newName)
            guard Catalog.offlineFile(held, hasSize: fileSize) else { throw OfflinePlaylistError.storage }
            guard link(held.path, target.path) == 0 else { throw OfflineUndoFiles.fileError() }
            db.afterNextTransaction(onCommit: { _ in }, onRollback: { _ in _ = unlink(target.path) })
            try Catalog.publishOfflineCopy(db, entryID: entry, filename: newName)
        }
        try db.execute(sql: "INSERT OR IGNORE INTO offlineItem(playlistID, entryID) VALUES (?,?)", arguments: [playlist, entry])
    }
}
