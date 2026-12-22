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
        guard totalLength > 0, chunkSize > 0,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        let baseItems = (components.queryItems ?? []).filter { $0.name != "range" }
        return stride(from: 0, to: totalLength, by: Int64.Stride(chunkSize)).compactMap { start in
            let end = min(start + chunkSize, totalLength) - 1
            components.queryItems = baseItems + [URLQueryItem(name: "range", value: "\(start)-\(end)")]
            return components.url.map { Chunk(url: $0, length: end - start + 1) }
        }
    }

    /// File size from the URL's `clen`, or from a `HEAD` request when it is missing.
    public static func totalLength(of url: URL, userAgent: String?, session: URLSession = .shared) async -> Int64? {
        if let clen = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "clen" })?.value.flatMap({ Int64($0) }) {
            return clen
        }
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 15
        if let userAgent { request.setValue(userAgent, forHTTPHeaderField: "User-Agent") }
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              (200...299).contains(http.statusCode),
              http.expectedContentLength > 0 else { return nil }
        return http.expectedContentLength
    }
}
