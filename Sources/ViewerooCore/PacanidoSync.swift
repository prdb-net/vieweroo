import Foundation

public struct PacanidoSyncReport: Sendable, Equatable {
    public internal(set) var sent = 0
    public internal(set) var unchanged = 0
    public internal(set) var remoteFilesWithHash = 0
    public internal(set) var uniqueFileMatches = 0
    public internal(set) var missingLocalHash = 0
    public internal(set) var noRemoteMatch = 0
    public internal(set) var matchedWithoutMetadata = 0
    public internal(set) var takenOver = 0
    public internal(set) var ownershipRequired = 0
    public internal(set) var locked = 0
    public var skipped: Int { missingLocalHash + noRemoteMatch + matchedWithoutMetadata + ownershipRequired + locked }
    public internal(set) var conflicts = 0
    public internal(set) var rejected = 0
    public var processed: Int { sent + unchanged + skipped + conflicts + rejected }

    public init() {}
}

enum PacanidoError: LocalizedError {
    case configuration, libraryID, token, response, ambiguousRecord
    case transport(String)
    case http(Int, String?)

    var errorDescription: String? {
        switch self {
        case .configuration: "Enter an HTTP or HTTPS server URL."
        case .transport(let reason): "Pacanido connection failed. \(reason)."
        case .libraryID: "Select a Pacanido library."
        case .token: "Enter a Pacanido API key."
        case .response: "Pacanido returned an unexpected response. Check the server URL and API version."
        case .ambiguousRecord: "More than one Pacanido record matches this metadata."
        case .http(401, _): "Pacanido rejected the API key. Update the connection with a valid key."
        case .http(403, _): "Grant this API key write access to the destination library in Pacanido."
        case .http(404, _): "Pacanido could not find this endpoint. Check the server URL and use Pacanido 0.1.0-rc.4 or later."
        case .http(429, _): "Pacanido is limiting requests. Try again later."
        case .http(let status, _): "Pacanido returned HTTP \(status). Check the destination and try again."
        }
    }
}

struct FileIdentity: Hashable {
    let hash: String
    let size: Int64

    init?(_ rawHash: String?, _ size: Int64) {
        guard size >= 131_072, let hash = rawHash?.lowercased(), hash.utf8.count == 16,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        self.hash = hash
        self.size = size
    }
}

struct PacanidoFile: Decodable {
    struct Digest: Decodable {
        let value: String?
        let status: String
    }

    let id: String
    let libraryId: String
    let revision: Int
    let sizeBytes: Int64
    let fileName: String
    let versionLabel: String?
    let videoId: String?
    let fileMissing: Bool
    let hashes: [String: Digest]

    var identity: FileIdentity? {
        guard !fileMissing,
              let hash = hashes["oshash"], hash.status == "ready" else { return nil }
        return FileIdentity(hash.value, sizeBytes)
    }
}

struct PacanidoProfile: Decodable {
    struct Definition: Decodable {
        let externalIds: [String: String]?
    }
    static let videoSlot = "videos.externalId1"
    static let personSlot = "people.externalId1"
    static let viewerooSlots = [videoSlot: "PRDB title ID", personSlot: "PRDB performer ID"]

    let profileId: String?
    let providerProfileId: String? // Used before Pacanido rc.12.
    let revision: Int
    let definition: Definition?

    func supportsPRDB(_ slot: String) -> Bool {
        guard let source = definition?.externalIds?[slot] else { return false }
        return source == Self.viewerooSlots[slot]
    }
}

public struct PacanidoSync: Sendable {
    let provider: PacanidoProvider
    let library: String

    public init(baseURL: String, libraryID: String, providerKey: String) throws {
        let connection = try PacanidoConnection(server: baseURL, providerKey: providerKey)
        try self.init(provider: PacanidoProvider(connection), libraryID: libraryID)
    }

    init(baseURL: String, libraryID: String, providerKey: String, transport: @escaping PacanidoProvider.Transport) throws {
        let connection = try PacanidoConnection(server: baseURL, providerKey: providerKey)
        try self.init(provider: PacanidoProvider(connection, transport: transport), libraryID: libraryID)
    }

    init(provider: PacanidoProvider, libraryID: String) throws {
        guard let id = UUID(uuidString: libraryID.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            throw PacanidoError.libraryID
        }
        self.init(provider: provider, id: id)
    }

    init(provider: PacanidoProvider, id: UUID) {
        self.provider = provider
        library = id.uuidString.lowercased()
    }

    func request(_ path: String, query: [URLQueryItem] = [], method: String = "GET", body: Data? = nil,
                 idempotencyKey: String? = nil) async throws -> Data {
        try await provider.request(library + "/" + path, query: query, method: method, body: body,
                                   idempotencyKey: idempotencyKey)
    }

    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        try await provider.get(library + "/" + path, query: query)
    }

    func pages<T: Decodable & Identifiable>(_ path: String, query: [URLQueryItem] = []) async throws -> [T] {
        let limit = 500
        var rows: [T] = []
        var ids: Set<T.ID> = []
        while true {
            let page: [T] = try await get(path, query: query + [
                URLQueryItem(name: "limit", value: String(limit)),
                URLQueryItem(name: "offset", value: String(rows.count))
            ])
            // An inventory that moved between pages cannot establish a unique match.
            guard page.count <= limit, page.allSatisfy({ ids.insert($0.id).inserted }) else {
                throw PacanidoError.response
            }
            rows.append(contentsOf: page)
            if page.count < limit { return rows }
        }
    }

    private func selectedProfile() async throws -> PacanidoProfile {
        let id = "vieweroo-" + library
        let current: PacanidoProfile
        do {
            current = try await get("profile")
        } catch PacanidoError.http(404, "profile_unassigned") {
            let fields = ["externalIds": PacanidoProfile.viewerooSlots]
            do {
                _ = try await request("profiles/" + id, method: "PUT", body: JSONEncoder().encode(fields))
            } catch PacanidoError.http(409, "conflict") {
                // A previous attempt may have registered the profile before selection.
            }
            _ = try await request("profile", method: "PUT", body: JSONEncoder().encode(["providerProfileId": id]))
            current = try await get("profile")
        }
        guard let id = current.profileId ?? current.providerProfileId, !id.isEmpty, current.revision > 0 else {
            throw PacanidoError.response
        }
        return current
    }

    public func send(_ entries: [PacanidoEntry], takeOwnership: Bool = false,
                     progress: @Sendable (PacanidoSyncReport) async -> Void = { _ in }) async throws -> PacanidoSyncReport {
        let files = try await hashSnapshot()
        var report = PacanidoSyncReport()
        var byIdentity: [FileIdentity: [PacanidoHashFile]] = [:]
        for file in files {
            if let identity = file.identity {
                byIdentity[identity, default: []].append(file)
                report.remoteFilesWithHash += 1
            }
        }
        let identities = entries.map { FileIdentity($0.osHash, $0.sizeBytes) }
        let localCounts = Dictionary(identities.compactMap { $0 }.map { ($0, 1) }, uniquingKeysWith: +)
        var candidates: [(entry: PacanidoEntry, file: PacanidoHashFile)] = []
        var metadataByVideo: [String: PacanidoEntry] = [:]
        var conflictingVideos = Set<String>()
        for (entry, identity) in zip(entries, identities) {
            guard let identity else {
                report.missingLocalHash += 1
                continue
            }
            guard let matches = byIdentity[identity] else {
                report.noRemoteMatch += 1
                continue
            }
            guard localCounts[identity] == 1, matches.count == 1, let file = matches.first else {
                report.conflicts += 1
                continue
            }
            report.uniqueFileMatches += 1
            guard entry.hasProviderMetadata else {
                report.matchedWithoutMetadata += 1
                continue
            }
            candidates.append((entry, file))
            // A Pacanido video can have several versions. Every uniquely matched
            // version must agree on the metadata shared by that video.
            if let id = file.videoId {
                if let previous = metadataByVideo[id] {
                    if !entry.hasSameMetadata(as: previous) { conflictingVideos.insert(id) }
                } else {
                    metadataByVideo[id] = entry
                }
            }
        }
        let imports = candidates.filter { candidate in
            guard let id = candidate.file.videoId else { return true }
            return !conflictingVideos.contains(id)
        }
        report.conflicts += candidates.count - imports.count
        await progress(report)
        guard !imports.isEmpty else { return report }
        let details = try await importFiles(imports.map(\.file), inventoryCount: files.count)
        let verified = imports.compactMap { candidate -> (PacanidoEntry, PacanidoFile)? in
            guard let identity = candidate.file.identity, let matches = details[identity],
                  matches.count == 1, let file = matches.first, file.id == candidate.file.id,
                  file.revision == candidate.file.revision, file.videoId == candidate.file.videoId else { return nil }
            return (candidate.entry, file)
        }
        report.conflicts += imports.count - verified.count
        guard !verified.isEmpty else { return report }
        let profile = try await selectedProfile()
        var performerIDs: [String: Set<String>] = [:]
        if !profile.supportsPRDB(PacanidoProfile.personSlot) {
            for (entry, _) in imports {
                for person in entry.performers {
                    performerIDs[person.name.folding(options: .caseInsensitive, locale: nil), default: []].insert(person.id)
                }
            }
        }
        let ambiguousNames = Set(performerIDs.compactMap { $0.value.count > 1 ? $0.key : nil })
        var records = PacanidoRecordIndex()
        for (entry, file) in verified {
            try Task.checkCancellation()
            do {
                if entry.performers.contains(where: { ambiguousNames.contains($0.name.folding(options: .caseInsensitive, locale: nil)) }) {
                    throw PacanidoError.ambiguousRecord
                }
                if try await submit(entry, file: file, profile: profile, records: &records,
                                    takeOwnership: takeOwnership, takenOver: &report.takenOver) {
                    report.sent += 1
                } else {
                    report.unchanged += 1
                }
            } catch PacanidoError.http(403, "not_owner") {
                report.ownershipRequired += 1
            } catch PacanidoError.http(409, "video_locked") {
                report.locked += 1
            } catch PacanidoError.http(409, let code) where
                ["stale_file", "stale_record", "duplicate_name", "conflict"].contains(code) {
                records = PacanidoRecordIndex()
                report.conflicts += 1
            } catch PacanidoError.http(400, "invalid_field"), PacanidoError.http(400, "invalid_code") {
                report.rejected += 1
            } catch PacanidoError.ambiguousRecord {
                report.conflicts += 1
            } catch PacanidoError.http(404, "unknown_video"), PacanidoError.http(412, "stale_revision") {
                report.conflicts += 1
            } catch {
                // A takeover may have committed before its metadata import failed.
                await progress(report)
                throw error
            }
            await progress(report)
        }
        return report
    }
}

extension PacanidoFile: Identifiable {}

private extension PacanidoEntry {
    func hasSameMetadata(as other: PacanidoEntry) -> Bool {
        title == other.title && description == other.description && prdbTitleID == other.prdbTitleID &&
            category == other.category && Set(studios) == Set(other.studios) &&
            Set(tags) == Set(other.tags) && performers == other.performers
    }

    var hasProviderMetadata: Bool {
        title != nil || description != nil || prdbTitleID != nil || category != nil ||
            !studios.isEmpty || !tags.isEmpty || !performers.isEmpty
    }
}
