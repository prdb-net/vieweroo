import Foundation
import Testing
@testable import ViewerooApp
@testable import ViewerooCore

private let first = UUID()
private let second = UUID()

private func provider(rows: Any, status: Int = 200) throws -> PacanidoProvider {
    let data = try JSONSerialization.data(withJSONObject: rows)
    let connection = try PacanidoConnection(server: "https://example.invalid/backend/", providerKey: "fixture")
    return PacanidoProvider(connection) { request in
        let url = try #require(request.url)
        #expect(url.path == "/backend/api/provider/libraries")
        #expect(request.httpMethod == "GET" && request.httpBody == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        return (data, try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
    }
}

struct PacanidoDiscoveryTests {
    @Test func validProviderWithoutGrantsIsDistinctFromRevokedKey() async throws {
        #expect(try await provider(rows: []).libraries().isEmpty)
        do {
            _ = try await provider(rows: ["code": "invalid_provider_key"], status: 401).libraries()
            Issue.record("Expected an authentication error")
        } catch PacanidoError.http(401, "invalid_provider_key") {}
        let duplicate = ["id": first.uuidString, "name": "Duplicate", "writable": true] as [String: Any]
        await #expect(throws: PacanidoError.self) { try await provider(rows: [duplicate, duplicate]).libraries() }
    }

    @MainActor @Test func librariesShareVerifiedConnectionAndKeepLegacyTargetsScopedToTheirServer() async throws {
        let suite = "PacanidoDiscoveryTests." + UUID().uuidString
        let prefs = try #require(UserDefaults(suiteName: suite))
        defer { prefs.removePersistentDomain(forName: suite) }
        let directory = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { try? FileManager.default.removeItem(at: directory) }
        func launch() -> LibraryModel { LibraryModel(preferences: prefs, directory: directory) }
        let model = launch()
        let rows = try await provider(rows: [
            ["id": first.uuidString, "name": "Shared", "writable": true],
            ["id": second.uuidString, "name": "Archive", "writable": false]
        ]).libraries()
        #expect(rows.map(\.id) == [second, first])
        let writable = rows.filter(\.writable)
        let connection = try PacanidoConnection(name: "Cinema", server: "https://EXAMPLE.invalid:443/backend/", providerKey: "fixture")
        model.phase = .ready
        try model.setPacanidoConnection(connection)
        prefs.set(["library": first.uuidString, "server": " https://example.invalid/backend/ "], forKey: "pacanidoDestination.1")
        let reopened = launch()
        #expect(try reopened.access.pacanidoConnection() == connection)
        #expect((prefs.persistentDomain(forName: suite) ?? [:]).values.allSatisfy { !String(describing: $0).contains("fixture") })
        #expect(reopened.pacanidoSelection(for: 1, server: connection.server, writable: writable) == first)
        #expect(reopened.pacanidoSelection(for: 2, server: connection.server, writable: writable) == first)
        let differentServer = try PacanidoConnection.serverURL("https://other.invalid/backend")
        #expect(reopened.pacanidoSelection(for: 1, server: differentServer, writable: writable) == nil)
        #expect(reopened.pacanidoSelection(for: 1, server: connection.server, writable: []) == nil)
        prefs.set(["library": second.uuidString, "server": connection.server.absoluteString], forKey: "pacanidoDestination.2")
        #expect(reopened.pacanidoSelection(for: 2, server: connection.server, writable: writable) == nil)
        let two = try await provider(rows: [
            ["id": first.uuidString, "name": "First", "writable": true],
            ["id": second.uuidString, "name": "Second", "writable": true]
        ]).libraries()
        #expect(reopened.pacanidoSelection(for: 3, server: connection.server, writable: two) == nil)
        try model.setPacanidoConnection(nil)
        #expect(try launch().access.pacanidoConnection() == nil)
    }

    @Test func scanStatusBelongsToTheSelectedLibrary() async throws {
        let connection = try PacanidoConnection(server: "http://127.0.0.1:8000", providerKey: "fixture")
        let api = PacanidoProvider(connection) { request in
            let url = try #require(request.url)
            #expect(url.path.hasSuffix("/scan-status"))
            let json: [String: Any] = ["libraryId": first.uuidString, "scanning": true, "processing": ["paused": false],
                                       "folders": ["total": 2, "unreachable": 1],
                                       "files": ["total": 7, "availableWithOsHash": 3, "missing": 1, "withoutOsHash": 2]]
            return (try JSONSerialization.data(withJSONObject: json), try #require(HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let status = try await api.scanStatus(for: first)
        #expect(status.scanning && status.files.availableWithOsHash == 3 && status.folders.unreachable == 1)
        await #expect(throws: PacanidoError.self) { try await api.scanStatus(for: second) }
    }
}
