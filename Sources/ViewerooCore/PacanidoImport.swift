import CryptoKit
import Foundation

private enum RecordKind: String, CaseIterable {
    case studios, people, tags, categories

    func key(name: String, externalID: String?, profile: PacanidoProfile) -> String? {
        if self == .people && profile.supportsPRDB(PacanidoProfile.personSlot) { return externalID }
        return name.folding(options: .caseInsensitive, locale: nil)
    }
}

private struct RemoteRecord: Decodable, Identifiable {
    let id: String
    let revision: Int
    let name: String
    let externalId1: String?
    let parentId: String?
}

private struct RemoteVideo: Decodable {
    struct Association: Decodable {
        let recordId: String
        let role: String
        let sortOrder: Int?
    }
    let id: String
    let revision: Int
    let title: String
    let description: String?
    let externalId1: String?
    let locked: Bool?
    let associations: [Association]
}

private struct DocumentRecord: Encodable {
    let id: String
    let name: String
    let externalId1: String?
}

private struct ImportDocument: Encodable {
    struct Video: Encodable {
        let id = "video"
        let title: String
        let description: String?
        let externalId1: String?
    }
    struct Version: Encodable {
        let fileName: String
        let relativeDirectory = ""
        let hashes: [String: String]
        let versionLabel: String?
    }
    struct Credit: Encodable {
        let videoId = "video"
        let personId: String
        let role = "Actor"
        let sortOrder: Int?
    }

    let schemaVersion = "1"
    let profileId: String?
    let profileRevision: Int?
    let providerProfileId: String?
    let providerProfileRevision: Int?
    let video: Video
    let versions: [Version]
    let studios: [DocumentRecord]
    let people: [DocumentRecord]
    let tags: [DocumentRecord]
    let categories: [DocumentRecord]
    let associatedIds: [String]
    var credits: [Credit] = []

    // Pacanido represents studio/tag/category membership separately from the records themselves.
    init(entry: PacanidoEntry, title: String, file: PacanidoFile, profile: PacanidoProfile) {
        profileId = profile.profileId
        profileRevision = profileId == nil ? nil : profile.revision
        providerProfileId = profileId == nil ? profile.providerProfileId : nil
        providerProfileRevision = providerProfileId == nil ? nil : profile.revision
        video = Video(title: title, description: entry.description, externalId1: profile.supportsPRDB(PacanidoProfile.videoSlot) ? entry.prdbTitleID : nil)
        versions = [Version(fileName: file.fileName, hashes: ["oshash": file.hashes["oshash"]?.value?.lowercased() ?? ""],
                            versionLabel: file.versionLabel)]
        func names(_ names: [String], kind: RecordKind) -> [DocumentRecord] {
            names.enumerated().map { DocumentRecord(id: "\(kind.rawValue)-\($0.offset)", name: $0.element, externalId1: nil) }
        }
        studios = names(entry.studios, kind: .studios)
        tags = names(entry.tags, kind: .tags)
        categories = names(entry.category.map { [$0] } ?? [], kind: .categories)
        associatedIds = (studios + tags + categories).map(\.id)
        people = entry.performers.enumerated().map {
            DocumentRecord(id: "people-\($0.offset)", name: $0.element.name,
                           externalId1: profile.supportsPRDB(PacanidoProfile.personSlot) ? $0.element.id : nil)
        }
    }

    func records(_ kind: RecordKind) -> [DocumentRecord] {
        switch kind {
        case .people: people
        case .studios: studios
        case .tags: tags
        case .categories: categories
        }
    }
}

private struct ImportPlan: Encodable {
    struct Binding: Encodable {
        let id: String
        let revision: Int
        let action: String
    }
    struct FileBinding: Encodable {
        let id: String
        let revision: Int
    }

    var document: ImportDocument
    var bindings: [String: Binding] = [:]
    let versions: [String: FileBinding]
}

struct PacanidoRecordIndex {
    fileprivate var records: [RecordKind: [String: [RemoteRecord]]] = [:]

    fileprivate mutating func insert(_ record: RemoteRecord, kind: RecordKind, profile: PacanidoProfile) {
        // Orientation maps to a top-level category. People use the profile's PRDB identity,
        // because different performers can share a name.
        if kind == .categories && record.parentId != nil { return }
        guard let key = kind.key(name: record.name, externalID: record.externalId1, profile: profile) else { return }
        records[kind, default: [:]][key, default: []].append(record)
    }
}

extension PacanidoSync {
    /// Each import binds the exact file revision in the same transaction that writes the
    /// video and associations, including updates to files already assigned to a video.
    func submit(_ entry: PacanidoEntry, file: PacanidoFile, profile: PacanidoProfile,
                records: inout PacanidoRecordIndex, takeOwnership: Bool, takenOver: inout Int) async throws -> Bool {
        let video: RemoteVideo?
        if let id = file.videoId {
            guard isSafeSegment(id) else { throw PacanidoError.response }
            video = try await get("videos/" + id)
            guard video?.id == id, let revision = video?.revision, revision > 0, revision < Int.max else { throw PacanidoError.response }
        } else {
            video = nil
        }

        let basename = (file.fileName as NSString).deletingPathExtension
        let title = entry.title ?? video?.title ?? (basename.isEmpty ? file.fileName : basename)
        let document = ImportDocument(entry: entry, title: title, file: file, profile: profile)
        var plan = ImportPlan(document: document, versions: ["0": .init(id: file.id, revision: file.revision)])
        var changed = video == nil || title != video?.title
            || (entry.description != nil && entry.description != video?.description)
            || (document.video.externalId1 != nil && document.video.externalId1 != video?.externalId1)
        if let video {
            plan.bindings["video"] = .init(id: video.id, revision: video.revision, action: "update")
        }
        for kind in RecordKind.allCases {
            let items = document.records(kind)
            if items.isEmpty { continue }
            try await loadRecords(kind, items: items, profile: profile, into: &records)
            for (index, item) in items.enumerated() {
                let key = kind.key(name: item.name, externalID: item.externalId1, profile: profile)
                let matches = key.flatMap { records.records[kind]?[$0] } ?? []
                guard matches.count <= 1 else { throw PacanidoError.ambiguousRecord }
                let match = matches.first
                if let match {
                    plan.bindings[item.id] = .init(id: match.id, revision: match.revision, action: "reuse")
                }
                let role = kind == .people ? "Actor" : ""
                let association = video?.associations.first { $0.recordId == match?.id && $0.role == role }
                if association == nil { changed = true }
                if kind == .people {
                    // Preserve the credit order chosen by the destination for existing actors.
                    let order = association == nil ? index : association?.sortOrder
                    plan.document.credits.append(.init(personId: item.id, sortOrder: order))
                }
            }
        }
        guard changed else { return false }

        if video?.locked == true { throw PacanidoError.http(409, "video_locked") }
        let data: Data
        do {
            data = try await postImport(plan)
        } catch PacanidoError.http(403, "not_owner") {
            guard takeOwnership, let video, video.locked == false, let identity = file.identity else {
                throw PacanidoError.http(403, "not_owner")
            }
            // Ownership covers the whole video. Recheck the file assignment before claiming it.
            let rows: [PacanidoFile] = try await pages("files", query: [.init(name: "oshash", value: identity.hash)])
            let matches = rows.filter { $0.identity == identity }
            guard matches.count == 1, let match = matches.first, match.libraryId == library,
                  match.id == file.id, match.videoId == video.id, match.revision == file.revision else {
                throw PacanidoError.http(409, "stale_file")
            }
            // An import with takeover:true replaces metadata and artwork. A takeover-only PATCH
            // preserves both and advances the video revision once. Bind that revision on retry
            // so another writer's intervening edit is reported as a conflict.
            _ = try await provider.request(library + "/videos/" + video.id, method: "PATCH",
                                           body: JSONEncoder().encode(["takeover": true]), ifMatch: video.revision)
            takenOver += 1
            plan.bindings["video"] = .init(id: video.id, revision: video.revision + 1, action: "update")
            data = try await postImport(plan)
        }
        struct Result: Decodable {
            let unresolved: [String]
            let mapping: [String: String]
        }
        guard let result = try? JSONDecoder().decode(Result.self, from: data),
              result.unresolved.isEmpty, result.mapping["video"] != nil else { throw PacanidoError.response }
        for kind in RecordKind.allCases {
            for item in document.records(kind) where plan.bindings[item.id] == nil {
                guard let id = result.mapping[item.id] else { throw PacanidoError.response }
                records.insert(RemoteRecord(id: id, revision: 1, name: item.name, externalId1: item.externalId1,
                                            parentId: nil), kind: kind, profile: profile)
            }
        }
        return true
    }

    private func postImport(_ plan: ImportPlan) async throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let payload = try encoder.encode(plan)
        let key = "vieweroo-" + SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        return try await request("imports", method: "POST", body: payload, idempotencyKey: key)
    }

    private func loadRecords(_ kind: RecordKind, items: [DocumentRecord], profile: PacanidoProfile,
                             into records: inout PacanidoRecordIndex) async throws {
        if kind == .people && profile.supportsPRDB(PacanidoProfile.personSlot) {
            let ids = Set(items.compactMap(\.externalId1)).filter { records.records[kind]?[$0] == nil }.sorted()
            guard ids.allSatisfy({ $0.count <= 36 }) else { throw PacanidoError.http(400, "invalid_field") }
            for start in stride(from: 0, to: ids.count, by: 32) {
                let batch = ids[start..<min(start + 32, ids.count)]
                let filters = batch.map { URLQueryItem(name: "externalId1", value: $0) }
                let rows: [RemoteRecord] = try await pages("records/people", query: filters)
                for id in batch { records.records[kind, default: [:]][id] = [] }
                for row in rows {
                    guard let id = row.externalId1, batch.contains(id) else { throw PacanidoError.response }
                    records.insert(row, kind: kind, profile: profile)
                }
            }
        } else if records.records[kind] == nil {
            let rows: [RemoteRecord] = try await pages("records/" + kind.rawValue)
            records.records[kind] = [:]
            for row in rows { records.insert(row, kind: kind, profile: profile) }
        }
    }

    private func isSafeSegment(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }
}
