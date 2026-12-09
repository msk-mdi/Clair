import Foundation
import CryptoKit

public actor SponsorBlockClient {
    private let session: URLSession
    private let endpoint = "https://sponsor.ajay.app/api/skipSegments"

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public static func sha256Prefix(for videoId: String, length: Int = 4) -> String {
        let digest = SHA256.hash(data: Data(videoId.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return String(hex.prefix(length))
    }

    public func fetchSegments(
        videoId: String,
        categories: [SponsorCategory] = SponsorCategory.allCases
    ) async -> [SponsorSegment] {
        guard !videoId.isEmpty, !categories.isEmpty else { return [] }
        let prefix = Self.sha256Prefix(for: videoId)

        var components = URLComponents(string: "\(endpoint)/\(prefix)")
        components?.queryItems = categories.map { URLQueryItem(name: "category", value: $0.rawValue) }
        guard let url = components?.url else { return [] }

        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue("Clair-iOS/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return []
            }
            return try Self.parseSegments(data: data, matchingVideoId: videoId)
        } catch {
            return []
        }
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
