import Darwin
import Foundation
import GRDB

public struct OfflinePlaylistSummary: Sendable {
    public let total: Int
    public let saved: Int
    public let unavailable: Int
    public let additionalBytes: Int64
    public var remaining: Int { total - saved - unavailable }

    public init(playlist: CatalogPlaylist, entries: [CatalogEntry]) {
        var saved = 0, unavailable = 0, bytes: Int64 = 0
        for entry in entries where playlist.memberIDs.contains(entry.id) {
            if entry.offlineURL != nil && playlist.offlineMemberIDs.contains(entry.id) { saved += 1 }
            else if !entry.mediaAvailable || entry.playbackFailure != nil { unavailable += 1 }
            else if entry.offlineURL == nil { bytes += entry.fileSize }
        }
        total = playlist.videoCount
        self.saved = saved
        self.unavailable = unavailable
        additionalBytes = bytes
    }
}

enum OfflinePlaylistError: LocalizedError {
    case storage, changed, insufficientSpace, playlistChanged

    var errorDescription: String? {
        switch self {
        case .storage: "The offline copies folder could not be opened."
        case .changed: "A source file changed. Refresh the library and try again."
        case .insufficientSpace: "There is not enough free space on this Mac for the remaining videos."
        case .playlistChanged: "The playlist changed. Reopen Offline Copies to see its current videos."
        }
    }
}

extension Catalog {
    static func managedOfflineURL(_ name: String, in directory: URL) -> URL? {
        let parts = name.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, UUID(uuidString: String(parts[0])) != nil,
              ["mov", "mp4", "m4v"].contains(parts[1]) else { return nil }
        return directory.appendingPathComponent(name, isDirectory: false)
    }

    static func offlineFile(_ url: URL, hasSize size: Int64) -> Bool {
        var directory = stat()
        guard lstat(url.deletingLastPathComponent().path, &directory) == 0,
              directory.st_mode & S_IFMT == S_IFDIR else { return false }
        var info = stat()
        return lstat(url.path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG && info.st_size == size
    }

    private func verifyOfflineDirectory(create: Bool = false) throws -> Bool {
        if create {
            try FileManager.default.createDirectory(at: offlineMediaDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        }
        var info = stat()
        if lstat(offlineMediaDirectory.path, &info) != 0, errno == ENOENT { return false }
        guard info.st_mode & S_IFMT == S_IFDIR else { throw OfflinePlaylistError.storage }
        return true
    }

    // Final files become visible under the catalog writer lock. After a crash, the same
    // lock lets us reclaim unpublished files without racing another catalog connection.
    func reconcileOfflineStorage() throws {
        try database.write { db in
            guard try verifyOfflineDirectory() else {
                try db.execute(sql: "DELETE FROM offlineGarbage")
                return
            }
            let names = try Set(String.fetchAll(db, sql: "SELECT filename FROM offlineCopy"))
            for file in try FileManager.default.contentsOfDirectory(at: offlineMediaDirectory, includingPropertiesForKeys: nil) {
                let name = file.lastPathComponent
                if Self.managedOfflineURL(name, in: offlineMediaDirectory) != nil, !names.contains(name) {
                    // unlink never recurses into a directory, even if it has an unexpected media name.
                    _ = unlink(file.path)
                } else if file.pathExtension == "partial", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil {
                    // O_EXLOCK on the creating open protects a transfer in another process.
                    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_EXLOCK | O_NONBLOCK)
                    if fd >= 0 { _ = unlink(file.path); close(fd) }
                } else {
                    OfflineUndoFiles.cleanIfAbandoned(file)
                }
            }

        }
    }

    /// Retire only opaque filenames recorded by the deletion trigger. A crash or
    /// failed unlink leaves the work in SQLite for the next cleanup.
    public func releaseUnusedOfflineFiles() throws {
        let pending = try database.read { try Bool.fetchOne($0, sql: "SELECT EXISTS(SELECT 1 FROM offlineGarbage)") == true }
        guard pending else { return }
        try database.write { db in
            let exists = try verifyOfflineDirectory()
            for name in try String.fetchAll(db, sql: "SELECT filename FROM offlineGarbage") {
                if exists, let file = Self.managedOfflineURL(name, in: offlineMediaDirectory) {
                    if unlink(file.path) != 0, errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                }
                try db.execute(sql: "DELETE FROM offlineGarbage WHERE filename = ?", arguments: [name])
            }
        }
    }

    public func removeOfflineCopies(playlistID: Int64) throws {
        try database.write { db in
            try db.execute(sql: "UPDATE playlist SET offlineGeneration = offlineGeneration + 1 WHERE id = ?", arguments: [playlistID])
            try db.execute(sql: "DELETE FROM offlineItem WHERE playlistID = ?", arguments: [playlistID])
        }
        try releaseUnusedOfflineFiles()
    }

    /// Copies complete members individually. A retry can reuse both completed work
    /// and copies owned by another playlist. Transferring video bytes runs outside the database lock.
    public func saveOfflineCopies(playlistID: Int64, progress: @Sendable (Int, Int) -> Void = { _, _ in }) throws {
        let (generation, playlist) = try database.read { db in
            guard let row = try Row.fetchOne(db, sql: "SELECT libraryID, offlineGeneration FROM playlist WHERE id = ?", arguments: [playlistID]),
                  let playlist = try Self.fetchPlaylists(db, libraryID: row["libraryID"]).first(where: { $0.id == playlistID })
            else { throw OfflinePlaylistError.playlistChanged }
            return (row["offlineGeneration"] as Int64, playlist)
        }
        let entries = try playlistEntries(playlistID)
        let summary = OfflinePlaylistSummary(playlist: playlist, entries: entries)
        _ = try verifyOfflineDirectory(create: true)
        let space = try offlineMediaDirectory.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        if let available = space.volumeAvailableCapacityForImportantUsage, summary.additionalBytes > available {
            throw OfflinePlaylistError.insufficientSpace
        }
        let pending = entries.filter {
            $0.mediaAvailable && $0.playbackFailure == nil && ($0.offlineURL == nil || !playlist.offlineMemberIDs.contains($0.id))
        }
        for (index, entry) in pending.enumerated() {
            try Task.checkCancellation()
            progress(index, pending.count)
            try saveOfflineEntry(entry, playlistID: playlistID, generation: generation)
        }
        progress(pending.count, pending.count)
        try releaseUnusedOfflineFiles()
    }

    /// Replacing a missing or damaged file also repairs every playlist that owns this entry.
    static func publishOfflineCopy(_ db: Database, entryID: Int64, filename: String) throws {
        try db.execute(sql: "INSERT OR IGNORE INTO offlineGarbage SELECT filename FROM offlineCopy WHERE entryID = ?",
                       arguments: [entryID])
        try db.execute(sql: """
            INSERT INTO offlineCopy(entryID, filename) VALUES (?,?)
            ON CONFLICT(entryID) DO UPDATE SET filename = excluded.filename
            """, arguments: [entryID, filename])
    }

    private func saveOfflineEntry(_ entry: CatalogEntry, playlistID: Int64, generation: Int64) throws {
        let manager = FileManager.default
        var temporary: URL?
        var stagedFile: FileHandle?
        defer {
            if let temporary { _ = unlink(temporary.path) }
            try? stagedFile?.close()
        }
        if entry.offlineURL == nil {
            let partial = offlineMediaDirectory.appendingPathComponent(UUID().uuidString + ".partial")
            let fd = open(partial.path, O_WRONLY | O_CREAT | O_EXCL | O_EXLOCK, S_IRUSR | S_IWUSR)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            stagedFile = output
            temporary = partial
            func checkSource() throws {
                let values = try URL(fileURLWithPath: entry.path).resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                guard values.fileSize.map(Int64.init) == entry.fileSize,
                      values.contentModificationDate?.timeIntervalSince1970 == entry.modified else { throw OfflinePlaylistError.changed }
            }
            try checkSource()
            let source = try FileHandle(forReadingFrom: entry.url)
            defer { try? source.close() }
            while true {
                try Task.checkCancellation()
                guard let chunk = try source.read(upToCount: 1 << 20), !chunk.isEmpty else { break }
                try output.write(contentsOf: chunk)
            }
            try checkSource()
            guard try output.offset() == UInt64(entry.fileSize) else { throw OfflinePlaylistError.changed }
            try output.synchronize()
        }
        var published: URL?
        do {
            try database.write { db in
                try Task.checkCancellation()
                guard let row = try Row.fetchOne(db, sql: """
                    SELECT e.path, e.fileSize, e.modified, p.offlineGeneration,
                           (SELECT offlinePath(filename,e.fileSize) FROM offlineCopy WHERE entryID = e.id) AS existing
                    FROM playlistItem i JOIN playlist p ON p.id = i.playlistID JOIN entry e ON e.id = i.entryID
                    WHERE p.id = ? AND e.id = ?
                    """, arguments: [playlistID, entry.id]), (row["offlineGeneration"] as Int64) == generation else {
                    throw OfflinePlaylistError.playlistChanged
                }
                guard (row["path"] as String) == entry.path, (row["fileSize"] as Int64) == entry.fileSize,
                      (row["modified"] as Double) == entry.modified else { throw OfflinePlaylistError.changed }
                if (row["existing"] as String?) == nil {
                    let name = UUID().uuidString + "." + entry.url.pathExtension.lowercased()
                    guard let temporary, let target = Self.managedOfflineURL(name, in: offlineMediaDirectory) else {
                        throw OfflinePlaylistError.changed
                    }
                    try manager.moveItem(at: temporary, to: target)
                    published = target
                    try Self.publishOfflineCopy(db, entryID: entry.id, filename: name)
                }
                try db.execute(sql: "INSERT OR IGNORE INTO offlineItem(playlistID, entryID) VALUES (?,?)", arguments: [playlistID, entry.id])
            }
        } catch {
            if let published { _ = unlink(published.path) }
            throw error
        }
    }
}
