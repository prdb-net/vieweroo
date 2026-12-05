import Foundation

struct PacanidoHashFile: Decodable {
    let id: String
    let oshash: String?
    let sizeBytes: Int64
    let revision: Int
    let fileMissing: Bool
    let videoId: String?

    var identity: FileIdentity? { fileMissing ? nil : FileIdentity(oshash, sizeBytes) }
}

private struct HashSnapshot: Decodable {
    struct Item: Decodable {
        let kind: String
        let id: String
        let deleted: Bool
        let data: PacanidoHashFile
    }
    let cursor: Int64
    let nextOffset: Int?
    let items: [Item]
}

extension PacanidoSync {
    func hashSnapshot() async throws -> [PacanidoHashFile] {
        let limit = 500
        var rows: [PacanidoHashFile] = []
        var ids = Set<String>()
        var cursor: Int64?
        while true {
            var query = [URLQueryItem(name: "view", value: "hashes"), .init(name: "hash", value: "oshash"),
                         .init(name: "limit", value: String(limit)), .init(name: "offset", value: String(rows.count))]
            if let cursor { query.append(.init(name: "cursor", value: String(cursor))) }
            let page: HashSnapshot = try await get("snapshot", query: query)
            guard page.cursor >= 0, cursor == nil || cursor == page.cursor, page.items.count <= limit else {
                throw PacanidoError.response
            }
            cursor = page.cursor
            for item in page.items {
                guard item.kind == "files", !item.deleted, !item.id.isEmpty, item.id == item.data.id,
                      item.data.revision > 0, ids.insert(item.id).inserted else { throw PacanidoError.response }
                rows.append(item.data)
            }
            guard let next = page.nextOffset else { return rows }
            guard !page.items.isEmpty, next == rows.count else { throw PacanidoError.response }
        }
    }

    /// Imports need the current remote file name and version label, which the compact snapshot omits.
    func importFiles(_ candidates: [PacanidoHashFile], inventoryCount: Int) async throws -> [FileIdentity: [PacanidoFile]] {
        let hashes = Set(candidates.compactMap { $0.identity?.hash })
        let queries: [URLQueryItem]
        if hashes.count <= (inventoryCount + 499) / 500 {
            queries = hashes.sorted().map { .init(name: "oshash", value: $0) }
        } else {
            queries = [.init(name: "readyHash", value: "oshash")]
        }
        var result: [FileIdentity: [PacanidoFile]] = [:]
        for query in queries {
            let files: [PacanidoFile] = try await pages("files", query: [query])
            for file in files {
                guard file.libraryId == library, !file.id.isEmpty, file.revision > 0 else { throw PacanidoError.response }
                if let identity = file.identity, hashes.contains(identity.hash) {
                    result[identity, default: []].append(file)
                }
            }
        }
        return result
    }
}
