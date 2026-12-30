import Foundation
import CryptoKit

public actor SponsorBlockClient {
    private let session: URLSession
    private var cache = RecentCache<[SponsorSegment]>()

    public init(session: URLSession = .shared) {
        self.session = session
    }

    static func sha256Prefix(for videoId: String, length: Int = 4) -> String {
        let digest = SHA256.hash(data: Data(videoId.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(length))
    }

    /// nil when SponsorBlock couldn't be reached, as opposed to a video without segments.
    public func loadSegments(
        videoId: String,
        categories: [SponsorCategory] = SponsorCategory.allCases
    ) async -> [SponsorSegment]? {
        guard !videoId.isEmpty, !categories.isEmpty else { return [] }
        let cacheKey = "\(videoId)|\(categories.map(\.rawValue).sorted().joined(separator: ","))"
        if let cached = cache[cacheKey] { return cached }

        let url = URL(string: "https://sponsor.ajay.app/api/skipSegments/\(Self.sha256Prefix(for: videoId))")!
            .appending(queryItems: categories.map { URLQueryItem(name: "category", value: $0.rawValue) })
        guard let (data, response) = try? await session.data(for: URLRequest(url: url, userAgent: "Clair-iOS/1.0", timeout: 5)),
              let status = (response as? HTTPURLResponse)?.statusCode, status == 200 || status == 404,
              let segments = status == 404 ? [] : try? Self.parseSegments(data: data, matchingVideoId: videoId) else { return nil }
        cache.store(segments, for: cacheKey)
        return segments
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
        let segments = entries.first { $0.videoID == videoId }?.segments ?? []
        return segments.compactMap { raw in
            guard raw.segment.count >= 2, raw.segment[1] > raw.segment[0],
                  let category = SponsorCategory(rawValue: raw.category) else { return nil }
            return SponsorSegment(
                uuid: raw.UUID, category: category, startTime: raw.segment[0], endTime: raw.segment[1],
                actionType: raw.actionType ?? "skip"
            )
        }
        .sorted { $0.startTime < $1.startTime }
    }
}
