import Foundation

public actor ReturnDislikeClient {
    private let session: URLSession
    private var cache: [String: DislikeInfo] = [:]
    private var cacheOrder: [String] = []
    private let maxCacheEntries = 50

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetchVotes(videoId: String) async -> DislikeInfo? {
        guard !videoId.isEmpty,
              let url = URL(string: "https://returnyoutubedislikeapi.com/votes?videoId=\(videoId)") else {
            return nil
        }
        if let cached = cache[videoId] {
            return cached
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        request.setValue("Clair-iOS/1.0", forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                return nil
            }
            let info = try Self.parseVotes(data: data)
            storeCache(info, for: videoId)
            return info
        } catch {
            return nil
        }
    }

    private func storeCache(_ info: DislikeInfo, for key: String) {
        if cache[key] == nil {
            cacheOrder.append(key)
            if cacheOrder.count > maxCacheEntries {
                let oldest = cacheOrder.removeFirst()
                cache.removeValue(forKey: oldest)
            }
        }
        cache[key] = info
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
