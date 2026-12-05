import Foundation
import GRDB

enum StudioAddition {
    case name(String), siteID(String)

    init(name: String, siteID: String?) {
        self = siteID.map(Self.siteID) ?? .name(name.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}

public struct StudioAssignment: Decodable, Identifiable, Hashable, Sendable {
    public let id: Int64
    public let name: String
    public let siteID: String?
}

public struct StudioOption: Identifiable, Hashable, Sendable {
    public let name: String
    public let isCustom: Bool
    public let siteID: String?
    public let creator: CreatorAccount?
    public var id: String { siteID.map { "site:" + $0 } ?? "name:" + name.folding(options: .caseInsensitive, locale: nil) }

    public init(name: String, isCustom: Bool, siteID: String? = nil, creator: CreatorAccount? = nil) {
        self.name = name
        self.isCustom = isCustom
        self.siteID = siteID
        self.creator = creator
    }
}

/// Resolve modern catalog identities first. Older manual selections have only a name,
/// so attach account metadata to those only when the name identifies a single site.
public struct StudioDirectory: Sendable {
    public let options: [StudioOption]
    private let sites: [String: StudioOption]
    private let names: [String: [StudioOption]]

    public init(_ options: [StudioOption] = []) {
        self.options = options
        sites = Dictionary(uniqueKeysWithValues: options.compactMap { option in option.siteID.map { ($0, option) } })
        names = Dictionary(grouping: options) { $0.name.folding(options: .caseInsensitive, locale: nil) }
    }

    public func site(_ id: String) -> StudioOption? { sites[id] }

    fileprivate func named(_ name: String) -> [StudioOption] {
        names[name.folding(options: .caseInsensitive, locale: nil)] ?? []
    }

    /// A name-only identity may become a site identity after a directory update.
    func currentID(for savedID: String) -> String {
        guard savedID.hasPrefix("name:"), let matches = names[String(savedID.dropFirst(5))],
              matches.count == 1 else { return savedID }
        return matches[0].id
    }

    public func studio(for entry: CatalogEntry) -> StudioOption {
        primaryStudio(manualName: entry.manualStudio, manualSiteID: entry.manualSiteID,
                      matched: entry.match?.studio, detected: entry.detectedStudio)
            ?? resolve(name: "Unknown Studio", siteID: nil)
    }

    private func primaryStudio(manualName: String?, manualSiteID: String?, matched: PRDBStudio?,
                               detected: String?) -> StudioOption? {
        let linked = manualName == nil ? matched : nil
        guard let name = manualName ?? linked?.name ?? detected else { return nil }
        return resolve(name: name, siteID: manualSiteID ?? linked?.id, creator: linked?.creator)
    }

    public func resolve(name: String, siteID: String?, creator: CreatorAccount? = nil) -> StudioOption {
        if let siteID {
            return sites[siteID] ?? StudioOption(name: name, isCustom: false, siteID: siteID, creator: creator)
        }
        if let matches = names[name.folding(options: .caseInsensitive, locale: nil)], matches.count == 1 {
            return matches[0]
        }
        return StudioOption(name: name, isCustom: false)
    }

    /// The primary studio comes first, followed by additional assignments in insertion order.
    public func assignedStudios(for entry: CatalogEntry) -> [StudioOption] {
        assignedStudios(manualName: entry.manualStudio, manualSiteID: entry.manualSiteID, matched: entry.match?.studio,
                        detected: entry.detectedStudio, additional: entry.additionalStudios)
    }

    func assignedStudios(manualName: String?, manualSiteID: String?, matched: PRDBStudio?, detected: String?,
                         additional: [StudioAssignment]) -> [StudioOption] {
        let primary = primaryStudio(manualName: manualName, manualSiteID: manualSiteID, matched: matched, detected: detected)
        var result = primary.map { [$0] } ?? []
        guard !additional.isEmpty else { return result }
        var ids = Set(result.map(\.id))
        for assignment in additional {
            let option = resolve(name: assignment.name, siteID: assignment.siteID)
            if ids.insert(option.id).inserted { result.append(option) }
        }
        return result
    }

    public func browsingStudios(for entry: CatalogEntry) -> [StudioOption] {
        let assigned = assignedStudios(for: entry)
        return assigned.isEmpty ? [StudioOption(name: "Unknown Studio", isCustom: false)] : assigned
    }
}

extension Catalog {
    static func migrateStudioNames(_ db: Database) throws {
        try db.execute(sql: """
            CREATE TABLE customStudio (
                libraryID INTEGER NOT NULL REFERENCES library ON DELETE CASCADE,
                name TEXT NOT NULL COLLATE swiftCaseInsensitiveCompare,
                PRIMARY KEY(libraryID, name)
            );
            CREATE TABLE metadataStudio (name TEXT PRIMARY KEY COLLATE swiftCaseInsensitiveCompare NOT NULL);
            CREATE INDEX studio_by_name ON studio(name COLLATE swiftCaseInsensitiveCompare);
            CREATE VIEW prdbStudioName AS
                SELECT name COLLATE swiftCaseInsensitiveCompare AS name FROM studio
                UNION SELECT name FROM metadataStudio;
            INSERT OR IGNORE INTO metadataStudio SELECT DISTINCT detectedStudio FROM entry WHERE detectedStudio IS NOT NULL;
            """)
        // Old catalogs also contain PRDB titles and suggestions received before a directory refresh.
        let decoder = JSONDecoder()
        let rows = try Row.fetchCursor(db, sql: "SELECT matchData, candidateData FROM entry WHERE matchData IS NOT NULL OR candidateData IS NOT NULL")
        while let row = try rows.next() {
            if let data: Data = row["matchData"] {
                try rememberStudio(db, decoder.decode(PRDBTitle.self, from: data).studio?.name)
            }
            if let data: Data = row["candidateData"] {
                for title in try decoder.decode([PRDBTitle].self, from: data) { try rememberStudio(db, title.studio?.name) }
            }
        }
        try db.execute(sql: """
            INSERT OR IGNORE INTO customStudio(libraryID, name)
            SELECT libraryID, manualStudio FROM entry
            WHERE manualStudio IS NOT NULL AND manualStudio != ''
                AND NOT EXISTS (SELECT 1 FROM prdbStudioName WHERE name = entry.manualStudio)
            ORDER BY id;
            UPDATE entry SET manualStudio = COALESCE(
                (SELECT name FROM prdbStudioName WHERE name = entry.manualStudio),
                (SELECT name FROM customStudio WHERE libraryID = entry.libraryID AND name = entry.manualStudio))
            WHERE manualStudio IS NOT NULL;
            """)
    }

    static func rememberStudio(_ db: Database, _ name: String?) throws {
        guard let name, !name.isEmpty else { return }
        try db.execute(sql: "INSERT OR IGNORE INTO metadataStudio(name) VALUES (?)", arguments: [name])
    }

    /// The studio name to store for a recognized studio. A recognition run can outlive a
    /// rename or deletion of one of the library's own studios, so such a studio is looked up
    /// again inside the write and yields no name once it is gone. Its name also stays out of
    /// the shared metadata names, where it would stop being custom.
    static func detectedStudioName(_ db: Database, _ studio: PRDBStudio?, entryID: Int64) throws -> String? {
        guard let studio, !studio.name.isEmpty else { return nil }
        let own = try String.fetchOne(db, sql: """
            SELECT c.name FROM customStudio c JOIN entry e ON e.libraryID = c.libraryID
            WHERE e.id = ? AND c.name = ?
            """, arguments: [entryID, studio.name])
        if studio.isCustom { return own }
        if own == nil { try rememberStudio(db, studio.name) }
        return studio.name
    }

    /// The PRDB directory together with the library's own studios, for folder and file name clues.
    func recognizableStudios(libraryID: Int64) throws -> [PRDBStudio] {
        try database.read { db in
            let custom = try String.fetchAll(db, sql: """
                SELECT name FROM customStudio c WHERE libraryID = ?
                    AND NOT EXISTS (SELECT 1 FROM prdbStudioName WHERE name = c.name)
                """, arguments: [libraryID])
            return try Self.fetchStudios(db) + custom.map(PRDBStudio.custom)
        }
    }

    static func studioOptions(_ db: Database, libraryID: Int64) throws -> [StudioOption] {
        try Row.fetchAll(db, sql: """
            SELECT name, 0 AS isCustom, id, creatorData FROM studio
            UNION ALL
            SELECT name, 0, NULL, NULL FROM metadataStudio m
                WHERE NOT EXISTS (SELECT 1 FROM studio WHERE name = m.name COLLATE swiftCaseInsensitiveCompare)
            UNION ALL
            SELECT name, 1, NULL, NULL FROM customStudio c WHERE libraryID = ?
                AND NOT EXISTS (SELECT 1 FROM prdbStudioName WHERE name = c.name)
            ORDER BY name COLLATE swiftCaseInsensitiveCompare
            """, arguments: [libraryID]).map { row in
                let data: Data? = row["creatorData"]
                return try StudioOption(name: row["name"], isCustom: row["isCustom"], siteID: row["id"],
                                        creator: data.map { try JSONDecoder().decode(CreatorAccount.self, from: $0) })
            }
    }

    private static func existingStudio(_ db: Database, libraryID: Int64, name: String) throws -> String? {
        try String.fetchOne(db, sql: """
            SELECT name FROM prdbStudioName WHERE name = ?
            UNION ALL SELECT name FROM customStudio WHERE libraryID = ? AND name = ? LIMIT 1
            """, arguments: [name, libraryID, name])
    }

    private static func validateStudioName(_ name: String) throws {
        guard !name.isEmpty, name.caseInsensitiveCompare("Unknown Studio") != .orderedSame else {
            throw CatalogError.invalidStudioName
        }
    }

    private static func insertStudio(_ db: Database, libraryID: Int64, name: String) throws {
        try validateStudioName(name)
        try db.execute(sql: "INSERT INTO customStudio(libraryID,name) VALUES (?,?)", arguments: [libraryID, name])
    }

    // A directory refresh can give a previously name-only studio a PRDB identity.
    // Carry its favorite across only when that name now identifies exactly one site.
    static func favoriteStudioIDs(_ db: Database, libraryID: Int64, options: [StudioOption]) throws -> Set<String> {
        let saved = try Set(String.fetchAll(db, sql: "SELECT studioID FROM studioFavorite WHERE libraryID = ?", arguments: [libraryID]))
        guard saved.contains(where: { $0.hasPrefix("name:") }) else { return saved }
        let byName = Dictionary(grouping: options.filter { $0.siteID != nil }) { StudioOption(name: $0.name, isCustom: false).id }
        return Set(saved.map { key in
            guard let sites = byName[key], sites.count == 1 else { return key }
            return sites[0].id
        })
    }

    public func setStudioFavorite(libraryID: Int64, studio: StudioOption, favorite: Bool) throws {
        try database.write { db in
            if favorite {
                try db.execute(sql: "INSERT OR IGNORE INTO studioFavorite(libraryID, studioID) VALUES (?, ?)",
                               arguments: [libraryID, studio.id])
            } else {
                try db.execute(sql: "DELETE FROM studioFavorite WHERE libraryID = ? AND studioID = ?",
                               arguments: [libraryID, studio.id])
                if let id = studio.siteID {
                    let ids = try String.fetchAll(db, sql: "SELECT id FROM studio WHERE name = ? COLLATE swiftCaseInsensitiveCompare",
                                                  arguments: [studio.name])
                    if ids == [id] {
                        try db.execute(sql: "DELETE FROM studioFavorite WHERE libraryID = ? AND studioID = ?",
                                       arguments: [libraryID, StudioOption(name: studio.name, isCustom: false).id])
                    }
                }
            }
        }
    }

    static func studioCovers(_ db: Database, libraryID: Int64) throws -> [String: CatalogCover] {
        let rows = try Row.fetchAll(db, sql: """
            SELECT studioID, entryID, time, revision, 1 AS custom FROM studioCover WHERE libraryID = ?
            """, arguments: [libraryID])
        return rows.reduce(into: [:]) { $0[$1["studioID"]] = CatalogCover($1) }
    }

    /// Studio membership is derived from matches, assignments and the directory.
    /// Only the sources of saved frames need checking after one of those changes.
    static func reconcileStudioCovers(_ db: Database, entryID: Int64? = nil) throws {
        let scope = entryID == nil ? "" : " WHERE entryID = ?"
        let rows = try Row.fetchAll(db, sql: "SELECT libraryID, studioID, entryID FROM studioCover" + scope,
                                    arguments: entryID.map { [$0] } ?? [])
        let libraries = Dictionary(grouping: rows) { $0["libraryID"] as Int64 }
        for (libraryID, covers) in libraries {
            let directory = try StudioDirectory(studioOptions(db, libraryID: libraryID))
            for row in covers {
                let oldID: String = row["studioID"]
                let source: Int64 = row["entryID"]
                guard let entry = try fetchEntry(db, id: source) else { continue }
                let members = directory.browsingStudios(for: entry)
                if members.contains(where: { $0.id == oldID }) { continue }
                let currentID = directory.currentID(for: oldID)
                if members.contains(where: { $0.id == currentID }) {
                    try db.execute(sql: "UPDATE OR IGNORE studioCover SET studioID = ? WHERE libraryID = ? AND studioID = ?",
                                   arguments: [currentID, libraryID, oldID])
                }
                try db.execute(sql: "DELETE FROM studioCover WHERE libraryID = ? AND studioID = ?", arguments: [libraryID, oldID])
            }
        }
    }

    public func createStudio(libraryID: Int64, name: String) throws {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        try database.write { db in
            try Self.requireLibrary(db, libraryID)
            guard try Self.existingStudio(db, libraryID: libraryID, name: name) == nil else {
                throw CatalogError.duplicateStudio
            }
            try Self.insertStudio(db, libraryID: libraryID, name: name)
        }
    }

    public func setManualStudio(entryID: Int64, name: String?, siteID: String? = nil) throws {
        try database.write { db in
            guard let libraryID = try Int64.fetchOne(db, sql: "SELECT libraryID FROM entry WHERE id = ?", arguments: [entryID]) else {
                throw CatalogError.invalidValue
            }
            try Self.setManualStudio(db, libraryID: libraryID, entryID: entryID, name: name, siteID: siteID)
            try Self.reconcileStudioCovers(db, entryID: entryID)
        }
    }

    static func setManualStudio(_ db: Database, libraryID: Int64, entryID: Int64, name: String?, siteID: String?) throws {
        let clean = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var selection: String?
        if let siteID {
            guard let name = try String.fetchOne(db, sql: "SELECT name FROM studio WHERE id = ?", arguments: [siteID]) else {
                throw CatalogError.studioUnavailable
            }
            selection = name
        } else if !clean.isEmpty {
            if let existing = try Self.existingStudio(db, libraryID: libraryID, name: clean) {
                selection = existing
            } else {
                try Self.insertStudio(db, libraryID: libraryID, name: clean)
                selection = clean
            }
        }
        try db.execute(sql: "UPDATE entry SET manualStudio = ?, manualSiteID = ? WHERE id = ?", arguments: [selection, siteID, entryID])
    }

    /// A catalog API page needs only the sites that could resolve one of its assignments.
    static func assignmentDirectory(_ db: Database, entries: [CatalogEntry], additions: [StudioAddition] = []) throws -> StudioDirectory {
        var lookupNames = Set<String>()
        var lookupIDs = Set<String>()
        for addition in additions {
            switch addition {
            case let .name(name): lookupNames.insert(name)
            case let .siteID(id): lookupIDs.insert(id)
            }
        }
        for entry in entries {
            if let name = entry.studio { lookupNames.insert(name) }
            if let id = entry.manualSiteID ?? entry.match?.studio?.id { lookupIDs.insert(id) }
            for assignment in entry.additionalStudios {
                lookupNames.insert(assignment.name)
                if let id = assignment.siteID { lookupIDs.insert(id) }
            }
        }
        var sites: [String: StudioOption] = [:]
        func collect(_ keys: Set<String>, column: String) throws {
            let values = Array(keys)
            for first in stride(from: 0, to: values.count, by: 400) {
                let chunk = Array(values[first..<min(first + 400, values.count)])
                let query: SQL = "SELECT id, name FROM studio WHERE \(sql: column) IN \(chunk)"
                for row in try SQLRequest<Row>(literal: query).fetchAll(db) {
                    let id: String = row["id"]
                    sites[id] = StudioOption(name: row["name"], isCustom: false, siteID: id)
                }
            }
        }
        try collect(lookupNames, column: "name COLLATE swiftCaseInsensitiveCompare")
        try collect(lookupIDs, column: "id")
        return StudioDirectory(Array(sites.values))
    }

    @discardableResult
    static func addStudios(_ db: Database, entry: CatalogEntry, additions: [StudioAddition]) throws -> [Int64] {
        let directory = try assignmentDirectory(db, entries: [entry], additions: additions)
        var assigned = Set(directory.assignedStudios(for: entry).map(\.id))
        var inserted: [Int64] = []
        for addition in additions {
            let selection: StudioOption
            switch addition {
            case let .siteID(id):
                guard let site = directory.site(id) else { throw CatalogError.invalidValue }
                selection = site
            case let .name(name):
                try validateStudioName(name)
                let matches = directory.named(name)
                if matches.count > 1 { throw CatalogError.ambiguousStudio }
                if let site = matches.first {
                    selection = site
                } else if let existing = try existingStudio(db, libraryID: entry.libraryID, name: name) {
                    selection = StudioOption(name: existing, isCustom: false)
                } else {
                    try insertStudio(db, libraryID: entry.libraryID, name: name)
                    selection = StudioOption(name: name, isCustom: true)
                }
            }
            guard assigned.insert(selection.id).inserted else { continue }
            try db.execute(sql: "INSERT INTO entryStudio(entryID, name, siteID) VALUES (?, ?, ?)",
                           arguments: [entry.id, selection.name, selection.siteID])
            inserted.append(db.lastInsertedRowID)
        }
        return inserted
    }

    public func addStudio(entryID: Int64, name: String, siteID: String? = nil) throws {
        try database.write { db in
            guard let entry = try Self.fetchEntry(db, id: entryID) else { throw CatalogError.invalidValue }
            let added = try Self.addStudios(db, entry: entry, additions: [.init(name: name, siteID: siteID)])
            if !added.isEmpty { try Self.reconcileStudioCovers(db, entryID: entryID) }
        }
    }

    public func removeStudio(entryID: Int64, studioID: String) throws {
        try database.write { db in
            guard let entry = try Self.fetchEntry(db, id: entryID) else { throw CatalogError.invalidValue }
            let directory = try Self.assignmentDirectory(db, entries: [entry])
            if entry.manualStudio != nil, directory.studio(for: entry).id == studioID {
                try db.execute(sql: "UPDATE entry SET manualStudio = NULL, manualSiteID = NULL WHERE id = ?", arguments: [entryID])
            }
            for assignment in entry.additionalStudios where directory.resolve(name: assignment.name, siteID: assignment.siteID).id == studioID {
                try db.execute(sql: "DELETE FROM entryStudio WHERE id = ?", arguments: [assignment.id])
            }
            try Self.reconcileStudioCovers(db, entryID: entryID)
        }
    }

    public func renameCustomStudio(libraryID: Int64, name: String, to newName: String) throws {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        try Self.validateStudioName(clean)
        try database.write { db in
            if clean.caseInsensitiveCompare(name) != .orderedSame,
               try Self.existingStudio(db, libraryID: libraryID, name: clean) != nil {
                throw CatalogError.duplicateStudio
            }
            try db.execute(sql: """
                UPDATE customStudio SET name = ? WHERE libraryID = ? AND name = ?
                    AND NOT EXISTS (SELECT 1 FROM prdbStudioName WHERE name = ?)
                """, arguments: [clean, libraryID, name, name])
            guard db.changesCount == 1 else { throw CatalogError.studioUnavailable }
            try db.execute(sql: "UPDATE studioCover SET studioID = ? WHERE libraryID = ? AND studioID = ?",
                           arguments: [StudioOption(name: clean, isCustom: true).id, libraryID, StudioOption(name: name, isCustom: true).id])
            try db.execute(sql: "UPDATE studioFavorite SET studioID = ? WHERE libraryID = ? AND studioID = ?",
                           arguments: [StudioOption(name: clean, isCustom: true).id, libraryID, StudioOption(name: name, isCustom: true).id])
            try db.execute(sql: """
                UPDATE entry SET manualStudio = ? WHERE manualSiteID IS NULL AND libraryID = ? AND manualStudio = ? COLLATE swiftCaseInsensitiveCompare
                """, arguments: [clean, libraryID, name])
            try db.execute(sql: """
                UPDATE entryStudio SET name = ? WHERE siteID IS NULL AND name = ?
                    AND entryID IN (SELECT id FROM entry WHERE libraryID = ?)
                """, arguments: [clean, name, libraryID])
            try Self.releaseDetectedStudio(db, libraryID: libraryID, name: name)
        }
    }

    /// Folders recognized under a custom studio's old name are recognized again under the
    /// current names. A matched video keeps the guess out of sight, so release it there too,
    /// or it would return as a name without a studio when the match is removed.
    private static func releaseDetectedStudio(_ db: Database, libraryID: Int64, name: String) throws {
        try db.execute(sql: """
            UPDATE entry SET detectedStudio = NULL
            WHERE libraryID = ? AND detectedStudio = ? COLLATE swiftCaseInsensitiveCompare
            """, arguments: [libraryID, name])
        // A cover frame may come from a video that was a member through its folder only.
        if db.changesCount > 0 { try reconcileStudioCovers(db) }
    }

    public func deleteCustomStudio(libraryID: Int64, name: String) throws {
        try database.write { db in
            try db.execute(sql: """
                DELETE FROM customStudio WHERE libraryID = ? AND name = ?
                    AND NOT EXISTS (SELECT 1 FROM prdbStudioName WHERE name = ?)
                """, arguments: [libraryID, name, name])
            guard db.changesCount == 1 else { throw CatalogError.studioUnavailable }
            try db.execute(sql: "DELETE FROM studioCover WHERE libraryID = ? AND studioID = ?",
                           arguments: [libraryID, StudioOption(name: name, isCustom: true).id])
            try db.execute(sql: "DELETE FROM studioFavorite WHERE libraryID = ? AND studioID = ?",
                           arguments: [libraryID, StudioOption(name: name, isCustom: true).id])
            try db.execute(sql: """
                UPDATE entry SET manualStudio = NULL WHERE manualSiteID IS NULL AND libraryID = ? AND manualStudio = ? COLLATE swiftCaseInsensitiveCompare
                """, arguments: [libraryID, name])
            try db.execute(sql: """
                DELETE FROM entryStudio WHERE siteID IS NULL AND name = ?
                    AND entryID IN (SELECT id FROM entry WHERE libraryID = ?)
                """, arguments: [name, libraryID])
            try Self.releaseDetectedStudio(db, libraryID: libraryID, name: name)
        }
    }
}
