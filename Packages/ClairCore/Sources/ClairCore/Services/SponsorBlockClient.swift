import Foundation
import CryptoKit

public actor SponsorBlockClient {
    private let session: URLSession
    private let endpoint = "https://sponsor.ajay.app/api/skipSegments"
    private var cache: [String: [SponsorSegment]] = [:]
    private var cacheOrder: [String] = []
    private let maxCacheEntries = 50

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public static func sha256Prefix(for videoId: String, length: Int = 4) -> String {
        guard length > 0 else { return "" }
        let digest = SHA256.hash(data: Data(videoId.utf8))
        let byteCount = (length + 1) / 2
        let hexChars: [Character] = Array("0123456789abcdef")
        var result = ""
        result.reserveCapacity(length)
        for byte in digest.prefix(byteCount) {
            result.append(hexChars[Int(byte >> 4)])
            if result.count < length {
                result.append(hexChars[Int(byte & 0x0F)])
            }
        }
        return result
    }

    public func fetchSegments(
        videoId: String,
        categories: [SponsorCategory] = SponsorCategory.allCases
    ) async -> [SponsorSegment] {
        await loadSegments(videoId: videoId, categories: categories) ?? []
    }

    /// nil when SponsorBlock couldn't be reached, as opposed to a video without segments.
    public func loadSegments(
        videoId: String,
        categories: [SponsorCategory] = SponsorCategory.allCases
    ) async -> [SponsorSegment]? {
        guard !videoId.isEmpty, !categories.isEmpty else { return [] }
        let cacheKey = "\(videoId)|\(categories.map(\.rawValue).sorted().joined(separator: ","))"
        if let cached = cache[cacheKey] {
            return cached
        }
        let prefix = Self.sha256Prefix(for: videoId)

        var components = URLComponents(string: "\(endpoint)/\(prefix)")
        components?.queryItems = categories.map { URLQueryItem(name: "category", value: $0.rawValue) }
        guard let url = components?.url else { return [] }

        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue("Clair-iOS/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 404 {
                storeCache([], for: cacheKey)
                return []
            }
            guard http.statusCode == 200 else {
                return nil
            }
            let segments = try Self.parseSegments(data: data, matchingVideoId: videoId)
            storeCache(segments, for: cacheKey)
            return segments
        } catch {
            return nil
        }
    }

    private func storeCache(_ segments: [SponsorSegment], for key: String) {
        if cache[key] == nil {
            cacheOrder.append(key)
            if cacheOrder.count > maxCacheEntries {
                let oldest = cacheOrder.removeFirst()
                cache.removeValue(forKey: oldest)
            }
        }
        cache[key] = segments
    }

    public static func parseSegments(data: Data, matchingVideoId videoId: String) throws -> [SponsorSegment] {
        struct RawEntry: Decodable {
            let videoID: String
            let segments: [RawSegment]
        }
        struct RawSegment: Decodable {
            let UUID: String
            let category: String
            let segment: [Double]
            let actionType: String?
        }

        let entries = try JSONDecoder().decode([RawEntry].self, from: data)
        guard let match = entries.first(where: { $0.videoID == videoId }) else {
            return []
        }

        return match.segments.compactMap { raw in
            guard raw.segment.count >= 2,
                  let cat = SponsorCategory(rawValue: raw.category) else { return nil }
            let start = raw.segment[0]
            let end = raw.segment[1]
            guard end > start else { return nil }
            return SponsorSegment(
                uuid: raw.UUID,
                category: cat,
                startTime: start,
                endTime: end,
                actionType: raw.actionType ?? "skip"
            )
        }
        .sorted { $0.startTime < $1.startTime }
    }
}
