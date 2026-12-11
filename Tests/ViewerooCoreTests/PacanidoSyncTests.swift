import Foundation
import Testing
@testable import ViewerooCore

private let library = "2a6771d7-a571-4e98-b6bf-57a8b8fbf032"
private let digest = "aeae302291f903cb"
private let other = "0123456789abcdef"
private let size: Int64 = 256_000
private let fileID = "58b0adca-6e9a-499b-8ad1-30614335e55a"

private func file(_ id: String = fileID, hash: String = digest, bytes: Int64 = size,
                  libraryID: String = library, hashStatus: String = "ready") -> [String: Any] {
    ["id": id, "libraryId": libraryID, "revision": 7, "fileName": "Destination.mp4",
     "sizeBytes": bytes, "analysisStatus": "ready", "availability": "available", "fileMissing": false, "folderReachable": true,
     "hashes": ["oshash": ["value": hash, "status": hashStatus]]]
}

private func reply(_ request: URLRequest, _ json: Any, status: Int = 200) throws -> (Data, URLResponse) {
    let url = try #require(request.url)
    #expect(url.path.hasPrefix("/backend/api/provider/libraries/\(library)/"))
    #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-key")
    return try (JSONSerialization.data(withJSONObject: json), #require(
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
}

private func inventory(_ request: URLRequest, _ files: [[String: Any]], nextOffset: Int? = nil) throws -> (Data, URLResponse) {
    if request.url?.lastPathComponent == "files" { return try reply(request, files) }
    #expect(request.url?.lastPathComponent == "snapshot")
    let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
    #expect(query.contains(.init(name: "hash", value: "oshash")))
    #expect(query.contains(.init(name: "view", value: "hashes")))
    let items = files.map { file -> [String: Any] in
        let hashes = file["hashes"] as? [String: [String: String]]
        var data = file.filter { ["id", "revision", "videoId", "availability", "sizeBytes", "fileMissing", "folderReachable"].contains($0.key) }
        data["oshash"] = hashes?["oshash"]?["status"] == "ready" ? hashes?["oshash"]?["value"] : nil
        return ["kind": "files", "id": file["id"]!, "deleted": false, "data": data]
    }
    return try reply(request, ["cursor": 42, "nextOffset": nextOffset as Any, "items": items])
}

private func client(_ transport: @escaping @Sendable (URLRequest) async throws -> (Data, URLResponse)) throws -> PacanidoSync {
    try PacanidoSync(baseURL: "https://pacanido.invalid/backend", libraryID: library,
                     providerKey: "fixture-key", transport: transport)
}

struct PacanidoSyncTests {
    @Test func paginationChecksLaterPagesForCollidingFilesBeforeWriting() async throws {
        let api = try client { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.lastPathComponent == "snapshot")
            let url = try #require(request.url)
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            #expect(!url.absoluteString.contains(digest))
            if query.contains(.init(name: "offset", value: "500")) {
                #expect(query.contains(.init(name: "cursor", value: "42")))
                return try inventory(request, [file(UUID().uuidString)])
            }
            #expect(query.contains(.init(name: "offset", value: "0")))
            var rows = [file()]
            for _ in 1..<500 { rows.append(file(UUID().uuidString, hash: other)) }
            return try inventory(request, rows, nextOffset: 500)
        }
        let result = try await api.send([PacanidoEntry(osHash: digest, sizeBytes: size, title: "Test")])
        #expect(result.conflicts == 1)
        #expect(result.processed == 1)
    }

    @Test func wrongSizeMissingOrInvalidHashesAndLocalDuplicatesNeverWrite() async throws {
        let api = try client { request in
            #expect(request.httpMethod == "GET")
            #expect(request.url?.lastPathComponent == "snapshot")
            return try inventory(request, [file(), file(UUID().uuidString, hash: other, hashStatus: "pending")])
        }
        let entries = [PacanidoEntry(osHash: digest.uppercased(), sizeBytes: size, title: "First"),
                       PacanidoEntry(osHash: digest, sizeBytes: size, title: "Second"),
                       PacanidoEntry(osHash: digest, sizeBytes: size + 8, title: "Wrong size"),
                       PacanidoEntry(osHash: other, sizeBytes: size, title: "Pending at destination"),
                       PacanidoEntry(osHash: nil, sizeBytes: size, title: "No hash"),
                       PacanidoEntry(osHash: "invalid", sizeBytes: size, title: "Invalid hash")]
        let report = try await api.send(entries)
        #expect(report.remoteFilesWithHash == 1)
        #expect(report.uniqueFileMatches == 0)
        #expect(report.missingLocalHash == 2)
        #expect(report.noRemoteMatch == 2)
        #expect(report.skipped == 4)
        #expect(report.conflicts == 2)
        #expect(report.processed == entries.count)
    }

    @Test func reportsAUniqueFileMatchEvenWithoutDescriptiveMetadata() async throws {
        let api = try client { request in
            #expect(request.url?.lastPathComponent == "snapshot")
            var missing = file(UUID().uuidString, hash: other)
            missing["availability"] = "folderUnavailable"
            missing["folderReachable"] = false
            missing["fileMissing"] = true
            return try inventory(request, [file(), missing])
        }
        let report = try await api.send([PacanidoEntry(osHash: digest, sizeBytes: size),
                                         PacanidoEntry(osHash: other, sizeBytes: size, title: "Removed from destination")])
        #expect(report.remoteFilesWithHash == 1)
        #expect(report.uniqueFileMatches == 1)
        #expect(report.matchedWithoutMetadata == 1)
        #expect(report.noRemoteMatch == 1)
        #expect(report.skipped == 2 && report.processed == 2 && report.sent == 0)
    }

    @Test func foreignInventoryFailsBeforeAnyWrite() async throws {
        let api = try client { request in
            #expect(request.httpMethod == "GET")
            return try inventory(request, [file(libraryID: UUID().uuidString)])
        }
        await #expect(throws: PacanidoError.self) {
            try await api.send([PacanidoEntry(osHash: digest, sizeBytes: size, title: "Test")])
        }
    }

    @Test func matchedVersionsMustAgreeBeforeUpdatingTheirSharedVideo() async throws {
        for agree in [true, false] {
            let videoID = UUID().uuidString
            let secondID = UUID().uuidString
            let api = try client { request in
                #expect(request.httpMethod == "GET")
                switch request.url?.lastPathComponent {
                case "snapshot", "files":
                    var first = file()
                    var second = file(secondID, hash: other)
                    first["videoId"] = videoID
                    second["videoId"] = videoID
                    return try inventory(request, [first, second])
                case "profile" where agree:
                    return try reply(request, ["providerProfileId": "active", "revision": 1])
                case videoID where agree:
                    return try reply(request, ["id": videoID, "revision": 1, "title": "Shared", "associations": []])
                default:
                    Issue.record("Unexpected request")
                    return try reply(request, [:], status: 400)
                }
            }
            let entries = [PacanidoEntry(osHash: digest, sizeBytes: size, title: "Shared"),
                           PacanidoEntry(osHash: other, sizeBytes: size, title: agree ? "Shared" : "Different")]
            let report = try await api.send(entries)
            #expect(report.unchanged == (agree ? 2 : 0))
            #expect(report.conflicts == (agree ? 0 : 2))
        }
    }

    @Test func offlineKnownFilesMatchButChangesAfterTheSnapshotPreventWrites() async throws {
        for changed in [false, true] {
            let api = try client { request in
                var row = file()
                row["availability"] = "folderUnavailable"
                row["folderReachable"] = false
                if request.url?.lastPathComponent == "files" {
                    #expect(request.url?.query()?.contains("oshash=" + digest) == true)
                    if changed { row["revision"] = 8 }
                }
                switch request.url?.lastPathComponent {
                case "files", "snapshot": return try inventory(request, [row])
                case "profile" where !changed: return try reply(request, ["providerProfileId": "active", "revision": 1])
                case "imports" where !changed: return try reply(request, ["mapping": ["video": "synthetic"], "unresolved": []])
                default: Issue.record("Unexpected request"); return try reply(request, [:], status: 400)
                }
            }
            let report = try await api.send([PacanidoEntry(osHash: digest, sizeBytes: size, title: "Test")])
            #expect(report.uniqueFileMatches == 1 && report.conflicts == (changed ? 1 : 0))
            #expect(report.sent == (changed ? 0 : 1))
        }
    }

    @Test func exactPerformerLookupDetectsDuplicateExternalIDsBeforeImport() async throws {
        let api = try client { request in
            switch request.url?.lastPathComponent {
            case "files", "snapshot": return try inventory(request, [file()])
            case "profile":
                return try reply(request, ["providerProfileId": "vieweroo", "revision": 1,
                                           "definition": ["externalIds": ["people.externalId1": "PRDB performer ID"]]])
            case "people":
                let query = URLComponents(url: try #require(request.url), resolvingAgainstBaseURL: false)?.queryItems ?? []
                #expect(query.contains(.init(name: "externalId1", value: "001+A&B")))
                #expect(request.url?.absoluteString.contains("001%2BA%26B") == true)
                return try reply(request, ["person-a", "person-b"].map {
                    ["id": $0, "name": "Former name", "revision": 2, "externalId1": "001+A&B"] as [String: Any]
                })
            default: Issue.record("Unexpected request"); return try reply(request, [:], status: 400)
            }
        }
        let entry = PacanidoEntry(osHash: digest, sizeBytes: size, performers: [.init(id: "001+A&B", name: "Current name")])
        let report = try await api.send([entry])
        #expect(report.conflicts == 1 && report.sent == 0)
    }

    @Test func repeatTransferPreservesAssignedVideosAndForeignProfileFields() async throws {
        actor Server {
            let videoID = UUID().uuidString
            var title = "Old title"
            var writes = 0

            func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
                switch (request.httpMethod, request.url?.lastPathComponent) {
                case ("GET", "snapshot"), ("GET", "files"):
                    var row = file()
                    row["videoId"] = videoID
                    return try inventory(request, [row])
                case ("GET", "profile"):
                    return try reply(request, ["profileId": "active-profile", "revision": 3,
                                               "definition": ["externalIds": ["videos.externalId1": "Remote ID"]]])
                case ("GET", videoID):
                    return try reply(request, ["id": videoID, "title": title, "revision": 11 + writes,
                                               "externalId1": "remote-value", "associations": []])
                case ("POST", "imports"):
                    let data = try #require(request.httpBody)
                    let plan = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    let bindings = try #require(plan["bindings"] as? [String: [String: Any]])
                    #expect(bindings["video"]?["id"] as? String == videoID)
                    #expect(bindings["video"]?["revision"] as? Int == 11)
                    #expect(bindings["video"]?["action"] as? String == "update")
                    let document = try #require(plan["document"] as? [String: Any])
                    let video = try #require(document["video"] as? [String: Any])
                    #expect(document["profileId"] as? String == "active-profile")
                    #expect(document["profileRevision"] as? Int == 3)
                    #expect(document["providerProfileId"] == nil && document["providerProfileRevision"] == nil)
                    #expect(video["externalId1"] == nil)
                    title = try #require(video["title"] as? String)
                    writes += 1
                    return try reply(request, ["mapping": ["video": videoID], "unresolved": []])
                default:
                    Issue.record("Unexpected request")
                    return try reply(request, [:], status: 400)
                }
            }
        }
        let server = Server()
        let api = try client { try await server.handle($0) }
        let entries = [PacanidoEntry(osHash: digest, sizeBytes: size, title: "New title", prdbTitleID: "prdb-title")]
        let first = try await api.send(entries)
        let second = try await api.send(entries)
        #expect(first.sent == 1)
        #expect(second.unchanged == 1)
        #expect(await server.writes == 1)
    }

    @Test func takeoverRequiresConsentAnUnlockedVideoAndCurrentRevisions() async throws {
        enum Scenario: CaseIterable { case declined, locked, reassignedFile, staleVideo, importConflict, success }
        actor Server {
            let scenario: Scenario
            var imports = 0
            var patches = 0

            init(_ scenario: Scenario) { self.scenario = scenario }

            func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
                switch (request.httpMethod, request.url?.lastPathComponent) {
                case ("GET", "snapshot"), ("GET", "files"):
                    var row = file()
                    row["videoId"] = scenario == .reassignedFile && imports > 0 ? "other" : "destination"
                    return try inventory(request, [row])
                case ("GET", "profile"):
                    return try reply(request, ["profileId": "org.pacanido.standard", "revision": 1])
                case ("GET", "destination"):
                    return try reply(request, ["id": "destination", "revision": 4, "locked": scenario == .locked,
                                               "title": "Original", "associations": []])
                case ("PATCH", "destination"):
                    let data = try #require(request.httpBody)
                    #expect(try JSONDecoder().decode([String: Bool].self, from: data) == ["takeover": true])
                    #expect(request.value(forHTTPHeaderField: "If-Match") == "\"4\"")
                    patches += 1
                    if scenario == .staleVideo { return try reply(request, ["code": "stale_revision"], status: 412) }
                    return try reply(request, [:], status: 204)
                case ("POST", "imports"):
                    let data = try #require(request.httpBody)
                    let plan = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    #expect(plan["takeover"] == nil && plan["replace"] == nil && plan["locked"] == nil)
                    let bindings = try #require(plan["bindings"] as? [String: [String: Any]])
                    #expect(bindings["video"]?["revision"] as? Int == 4 + patches)
                    imports += 1
                    if patches == 0 { return try reply(request, ["code": "not_owner"], status: 403) }
                    if scenario == .importConflict { return try reply(request, ["code": "stale_file"], status: 409) }
                    return try reply(request, ["mapping": ["video": "destination"], "unresolved": []])
                default: Issue.record("Unexpected request"); return try reply(request, [:], status: 400)
                }
            }
        }
        for scenario in Scenario.allCases {
            let server = Server(scenario)
            let api = try client { try await server.handle($0) }
            let entry = PacanidoEntry(osHash: digest, sizeBytes: size, title: "Updated")
            let report = try await api.send([entry], takeOwnership: scenario != .declined)
            #expect(report.processed == 1)
            #expect(report.ownershipRequired == (scenario == .declined ? 1 : 0))
            #expect(report.locked == (scenario == .locked ? 1 : 0))
            #expect(report.sent == (scenario == .success ? 1 : 0))
            #expect(report.conflicts == ([.reassignedFile, .staleVideo, .importConflict].contains(scenario) ? 1 : 0))
            #expect(report.takenOver == ([.importConflict, .success].contains(scenario) ? 1 : 0))
            #expect(await server.patches == ([.staleVideo, .importConflict, .success].contains(scenario) ? 1 : 0))
        }
    }

    @Test func importUsesOnlyMatchedMetadataAndChecksTheDestinationRevision() async throws {
        actor Server {
            var writes = 0

            func handle(_ request: URLRequest) throws -> (Data, URLResponse) {
                switch (request.httpMethod, request.url?.lastPathComponent) {
                case ("GET", "snapshot"), ("GET", "files"): return try inventory(request, [file()])
                case ("GET", "profile"):
                    return try reply(request, ["providerProfileId": "another-provider", "revision": 1,
                                               "definition": ["externalIds": ["videos.externalId1": "Other source"]]])
                case ("POST", "imports"):
                    let data = try #require(request.httpBody)
                    let plan = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
                    let document = try #require(plan["document"] as? [String: Any])
                    let video = try #require(document["video"] as? [String: Any])
                    #expect(document["providerProfileId"] as? String == "another-provider")
                    #expect(video["externalId1"] == nil)
                    #expect(video["title"] as? String == "Matched title")
                    let assignments = try #require(plan["versions"] as? [String: [String: Any]])
                    #expect(assignments.count == 1)
                    #expect(assignments["0"]?["id"] as? String == fileID)
                    #expect(assignments["0"]?["revision"] as? Int == 7)
                    #expect(!String(decoding: data, as: UTF8.self).contains("Unmatched title"))
                    writes += 1
                    return try reply(request, ["code": "stale_file"], status: 409)
                default:
                    Issue.record("Unexpected request")
                    return try reply(request, [:], status: 400)
                }
            }
        }
        let server = Server()
        let api = try client { try await server.handle($0) }
        let report = try await api.send([PacanidoEntry(osHash: digest, sizeBytes: size, title: "Matched title", prdbTitleID: "prdb-title"),
                                         PacanidoEntry(osHash: other, sizeBytes: size, title: "Unmatched title")])
        #expect(await server.writes == 1)
        #expect(report.conflicts == 1)
        #expect(report.skipped == 1)
        #expect(report.sent == 0)
    }
}
