import Foundation

/// Splits a googlevideo file into `&range=` URLs. A plain GET, or one range much over 10 MB, is throttled
/// to about 32 KB/s; ranges up to 10 MB come at full speed.
public enum StreamChunks {
    public static let chunkSize: Int64 = 10_000_000

    public struct Chunk: Sendable, Equatable {
        public let url: URL
        public let length: Int64
    }

    public static func chunks(for url: URL, totalLength: Int64, chunkSize: Int64 = chunkSize) -> [Chunk] {
        stride(from: 0, to: totalLength, by: Int64.Stride(chunkSize)).map { start in
            let end = min(start + chunkSize, totalLength) - 1
            return Chunk(url: rangeURL(url, start: start, end: end), length: end - start + 1)
        }
    }

    /// googlevideo.com wants the `range=start-end` query parameter: it rejects the HTTP Range header past the start.
    public static func rangeURL(_ url: URL, start: Int64, end: Int64) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        let items = (components.queryItems ?? []).filter { $0.name != "range" }
        components.queryItems = items + [URLQueryItem(name: "range", value: "\(start)-\(end)")]
        return components.url ?? url
    }

    /// The size some URLs carry in `clen`.
    public static func declaredLength(of url: URL) -> Int64? {
        URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first { $0.name == "clen" }?.value.flatMap { Int64($0) }
    }

    /// File size from the URL's `clen`, or from a `HEAD` request when it is missing.
    public static func totalLength(
        of url: URL, userAgent: String?, session: URLSession = .shared, timeout: TimeInterval = 15
    ) async -> Int64? {
        if let declared = declaredLength(of: url) { return declared }
        var request = URLRequest(url: url, userAgent: userAgent, timeout: timeout)
        request.httpMethod = "HEAD"
        guard let (_, response) = try? await session.data(for: request),
              response.isSuccess, response.expectedContentLength > 0 else { return nil }
        return response.expectedContentLength
    }
}

public extension URLRequest {
    init(url: URL, userAgent: String?, timeout: TimeInterval) {
        self.init(url: url, timeoutInterval: timeout)
        setValue(userAgent, forHTTPHeaderField: "User-Agent")
    }
}

public extension URLResponse {
    var isSuccess: Bool { (self as? HTTPURLResponse).map { (200...299).contains($0.statusCode) } ?? false }
}

/// Keeps the values stored last, up to `limit`.
struct RecentCache<Value> {
    private let limit = 50
    private var values: [String: Value] = [:]
    private var order: [String] = []

    subscript(key: String) -> Value? { values[key] }

    mutating func store(_ value: Value, for key: String) {
        if values.updateValue(value, forKey: key) == nil { order.append(key) }
        if order.count > limit { values[order.removeFirst()] = nil }
    }
}
