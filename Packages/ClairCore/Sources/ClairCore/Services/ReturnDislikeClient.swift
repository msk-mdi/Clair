import Foundation

public actor ReturnDislikeClient {
    private let session: URLSession
    private var cache = RecentCache<DislikeInfo>()

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetchVotes(videoId: String) async -> DislikeInfo? {
        if let cached = cache[videoId] { return cached }
        guard !videoId.isEmpty,
              let url = URL(string: "https://returnyoutubedislikeapi.com/votes?videoId=\(videoId)"),
              let (data, response) = try? await session.data(for: URLRequest(url: url, userAgent: "Clair-iOS/1.0", timeout: 5)),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let info = try? Self.parseVotes(data: data) else { return nil }
        cache.store(info, for: videoId)
        return info
    }

    public static func parseVotes(data: Data) throws -> DislikeInfo {
        struct RawResponse: Decodable {
            let id: String
            let likes: Int
            let dislikes: Int
            let rating: Double
            let viewCount: Int
        }
        let decoded = try JSONDecoder().decode(RawResponse.self, from: data)
        return DislikeInfo(
            videoId: decoded.id,
            likes: decoded.likes,
            dislikes: decoded.dislikes,
            rating: decoded.rating,
            viewCount: decoded.viewCount
        )
    }
}
