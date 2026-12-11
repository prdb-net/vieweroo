import Foundation
import PacanidoHTTP

/// Use the system libcurl for user-selected HTTP servers. URLSession retains its normal
/// App Transport Security policy for HTTPS and for the rest of the app.
enum PacanidoHTTPTransport {
    static func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        let progress = Progress(totalUnitCount: 1)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    continuation.resume(with: Result { try perform(request, progress: progress) })
                }
            }
        } onCancel: { progress.cancel() }
    }

    private static func perform(_ request: URLRequest, progress: Progress) throws -> (Data, URLResponse) {
        guard !progress.isCancelled else { throw CancellationError() }
        guard let url = request.url, url.scheme == "http", let method = request.httpMethod,
              let authorization = request.value(forHTTPHeaderField: "Authorization") else { throw PacanidoError.configuration }
        let idempotency = request.value(forHTTPHeaderField: "Idempotency-Key").map { "Idempotency-Key: " + $0 }
        let ifMatch = request.value(forHTTPHeaderField: "If-Match").map { "If-Match: " + $0 }
        var status = 0
        var data = Data()
        let body = request.httpBody
        let error = (body ?? Data()).withUnsafeBytes { bytes in
            pacanido_http_request(url.absoluteString, method, "Authorization: " + authorization, idempotency, ifMatch,
                                  body == nil ? nil : bytes.baseAddress, bytes.count, Int(request.timeoutInterval),
                                  &status, { pointer, count in
                                      if let pointer { data.append(pointer.assumingMemoryBound(to: UInt8.self), count: count) }
                                  }, { progress.isCancelled })
        }
        guard !progress.isCancelled else { throw CancellationError() }
        if let error { throw PacanidoError.transport(String(cString: error)) }
        guard let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)
        else { throw PacanidoError.response }
        return (data, response)
    }
}
