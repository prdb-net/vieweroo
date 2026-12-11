import Foundation

public struct PacanidoConnection: Codable, Equatable, Sendable {
    public let name: String
    public let server: URL
    let providerKey: String

    public init(name: String = "", server: String, providerKey: String) throws {
        self.server = try Self.serverURL(server)
        let token = providerKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty, token.utf8.allSatisfy({ (33...126).contains($0) }) else { throw PacanidoError.token }
        self.providerKey = token
        let label = name.trimmingCharacters(in: .whitespacesAndNewlines)
        self.name = label.isEmpty ? self.server.host() ?? self.server.absoluteString : label
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(name: values.decode(String.self, forKey: .name),
                      server: values.decode(URL.self, forKey: .server).absoluteString,
                      providerKey: values.decode(String.self, forKey: .providerKey))
    }

    public func renamed(_ name: String) throws -> Self {
        try Self(name: name, server: server.absoluteString, providerKey: providerKey)
    }

    public static func serverURL(_ input: String) throws -> URL {
        guard var components = URLComponents(string: input.trimmingCharacters(in: .whitespacesAndNewlines)),
              let host = components.host?.lowercased(), !host.isEmpty,
              components.user == nil, components.password == nil, components.query == nil, components.fragment == nil,
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http"
        else { throw PacanidoError.configuration }
        components.host = host
        components.scheme = scheme
        if components.port == (scheme == "https" ? 443 : 80) { components.port = nil }
        while components.percentEncodedPath.hasSuffix("/") { components.percentEncodedPath.removeLast() }
        guard let url = components.url else { throw PacanidoError.configuration }
        return url
    }
}

public struct PacanidoLibrary: Decodable, Identifiable, Sendable {
    public let id: UUID
    public let name: String
    public let writable: Bool
}

public struct PacanidoScanStatus: Decodable, Sendable {
    public struct Files: Decodable, Sendable {
        public let total, availableWithOsHash, missing, withoutOsHash: Int
    }
    public struct Folders: Decodable, Sendable {
        public let total, unreachable: Int
    }
    public struct Processing: Decodable, Sendable {
        public let paused: Bool
    }
    let libraryId: UUID
    public let files: Files
    public let folders: Folders
    public let scanning: Bool
    public let processing: Processing
}

public struct PacanidoProvider: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    private let connection: PacanidoConnection
    private let root: URL
    private let transport: Transport

    public init(_ connection: PacanidoConnection) {
        if connection.server.scheme == "http" {
            self.init(connection, transport: PacanidoHTTPTransport.send)
            return
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.urlCredentialStorage = nil
        config.urlCache = nil
        let session = URLSession(configuration: config)
        let redirects = NoRedirects()
        self.init(connection) { try await session.data(for: $0, delegate: redirects) }
    }

    init(_ connection: PacanidoConnection, transport: @escaping Transport) {
        self.connection = connection
        self.root = connection.server.appending(path: "api/provider/libraries")
        self.transport = transport
    }

    public func libraries() async throws -> [PacanidoLibrary] {
        let rows: [PacanidoLibrary] = try await get("")
        guard Set(rows.map(\.id)).count == rows.count,
              rows.allSatisfy({ !$0.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty })
        else { throw PacanidoError.response }
        return rows.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func scanStatus(for id: UUID) async throws -> PacanidoScanStatus {
        let status: PacanidoScanStatus = try await get(id.uuidString.lowercased() + "/scan-status")
        guard status.libraryId == id else { throw PacanidoError.response }
        return status
    }

    public func library(_ id: UUID) -> PacanidoSync {
        PacanidoSync(provider: self, id: id)
    }

    func request(_ path: String, query: [URLQueryItem] = [], method: String = "GET", body: Data? = nil,
                 idempotencyKey: String? = nil, ifMatch: Int? = nil) async throws -> Data {
        try Task.checkCancellation()
        var url = path.isEmpty ? root : root.appending(path: path)
        if !query.isEmpty {
            guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
                throw PacanidoError.configuration
            }
            components.queryItems = query
            // ASP.NET decodes a literal plus in query values as a space.
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            guard let endpoint = components.url else { throw PacanidoError.configuration }
            url = endpoint
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        request.httpMethod = method
        request.httpBody = body
        request.setValue("Bearer " + connection.providerKey, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        request.setValue(idempotencyKey, forHTTPHeaderField: "Idempotency-Key")
        if let ifMatch { request.setValue("\"\(ifMatch)\"", forHTTPHeaderField: "If-Match") }
        let (data, response) = try await transport(request)
        guard let http = response as? HTTPURLResponse else { throw PacanidoError.response }
        guard (200..<300).contains(http.statusCode) else {
            struct Failure: Decodable { let code: String }
            let failure = try? JSONDecoder().decode(Failure.self, from: data)
            throw PacanidoError.http(http.statusCode, failure?.code)
        }
        return data
    }

    func get<T: Decodable>(_ path: String, query: [URLQueryItem] = []) async throws -> T {
        let data = try await request(path, query: query)
        do { return try JSONDecoder().decode(T.self, from: data) }
        catch { throw PacanidoError.response }
    }
}
