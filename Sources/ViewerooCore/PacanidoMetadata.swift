import Foundation
import GRDB

/// Descriptive metadata and file identity for a single entry in the selected library.
public struct PacanidoEntry: Sendable {
    public let osHash: String?
    public let sizeBytes: Int64
    public let title: String?
    public let description: String?
    public let studios: [String]
    public let tags: [String]
    public let performers: [PRDBPerformer]
    public let category: String?
    public let prdbTitleID: String?

    public init(osHash: String?, sizeBytes: Int64, title: String? = nil, description: String? = nil,
                studios: [String] = [], tags: [String] = [], performers: [PRDBPerformer] = [],
                category: String? = nil, prdbTitleID: String? = nil) {
        self.osHash = osHash
        self.sizeBytes = sizeBytes
        self.title = title
        self.description = description
        self.studios = studios
        self.tags = tags
        self.performers = performers
        self.category = category
        self.prdbTitleID = prdbTitleID
    }

    fileprivate init(row: Row, directory: StudioDirectory, tagNames: [String: String]) throws {
        func text(_ value: String?) -> String? {
            guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
            return trimmed
        }
        func uniqueNames(_ values: [String]) -> [String] {
            var seen = Set<String>()
            return values.compactMap(text).filter { seen.insert($0.folding(options: .caseInsensitive, locale: nil)).inserted }
        }
        let hash = (row["hash"] as String?).flatMap { value -> String? in
            guard value.utf8.count == 16, value.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return nil }
            return value.lowercased()
        }
        let decoder = JSONDecoder()
        let match = (row["matchData"] as Data?).flatMap { try? decoder.decode(PRDBTitle.self, from: $0) }
        let tags = try decoder.decode([String].self, from: Data((row["tags"] as String).utf8))
        let additional = try decoder.decode([StudioAssignment].self, from: Data((row["additionalStudios"] as String).utf8))
        let studios = directory.assignedStudios(manualName: row["manualStudio"], manualSiteID: row["manualSiteID"],
                                                matched: match?.studio, detected: row["detectedStudio"], additional: additional)
        let orientation = (row["localOrientation"] as String?).flatMap(VideoOrientation.init(rawValue:)) ?? match?.orientation ?? .unknown
        let prdbTags = (match?.tagKeys ?? []).map { tagNames[$0] ?? $0 }
        var people = Set<String>()
        let performers = (match?.performers ?? []).compactMap { person -> PRDBPerformer? in
            guard let id = text(person.id), let name = text(person.name), people.insert(id).inserted else { return nil }
            return PRDBPerformer(id: id, name: name)
        }
        self.init(osHash: hash, sizeBytes: row["fileSize"], title: text(row["localTitle"]) ?? text(match?.title),
                  description: text(row["localDescription"]), studios: uniqueNames(studios.map(\.name)),
                  tags: uniqueNames(tags + prdbTags), performers: performers,
                  category: orientation == .unknown ? nil : orientation.label, prdbTitleID: text(match?.id))
    }
}

extension Catalog {
    /// Retain even unidentified or duplicate rows so the exporter can count skips and detect
    /// conflicting local identities before writing to the destination.
    public func pacanidoEntries(libraryID: Int64) async throws -> [PacanidoEntry] {
        let tagNames = try prdbTagDirectory()?.names ?? [:]
        return try await database.read { db in
            try Self.requireLibrary(db, libraryID)
            let directory = try StudioDirectory(Self.studioOptions(db, libraryID: libraryID))
            let rows = try Row.fetchCursor(db, sql: """
                SELECT hash, fileSize, localTitle, localDescription, localOrientation, matchData,
                       manualStudio, manualSiteID, detectedStudio, \(Self.entryCollectionsSQL)
                FROM entry e WHERE e.libraryID = ? ORDER BY e.id
                """, arguments: [libraryID])
            var result: [PacanidoEntry] = []
            while let row = try rows.next() {
                try Task.checkCancellation()
                result.append(try PacanidoEntry(row: row, directory: directory, tagNames: tagNames))
            }
            return result
        }
    }
}
