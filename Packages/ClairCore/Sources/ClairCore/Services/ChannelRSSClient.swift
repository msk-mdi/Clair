import Foundation

public actor ChannelRSSClient {
    private struct CachedFeed {
        let videos: [VideoSummary]
        let etag: String?
        let lastModified: String?
        let fetchedAt: Date
    }

    private let session: URLSession
    private let cacheTTL: TimeInterval
    private var cache: [String: CachedFeed] = [:]

    public init(session: URLSession = .shared, cacheTTL: TimeInterval = 300) {
        self.session = session
        self.cacheTTL = cacheTTL
    }

    /// `maxAge` replaces the default lifetime of feeds already in memory.
    public func fetchChannelVideos(
        channelId: String,
        forceRefresh: Bool = false,
        maxAge: TimeInterval? = nil
    ) async throws -> [VideoSummary] {
        let now = Date()
        let cached = cache[channelId]
        if !forceRefresh, let cached, now.timeIntervalSince(cached.fetchedAt) < (maxAge ?? cacheTTL) {
            return cached.videos
        }

        guard let url = URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\(channelId)") else {
            return []
        }
        var request = URLRequest(url: url)
        // YouTube marks feeds as fresh for up to 15 minutes, which saves reloading them all after a relaunch.
        request.cachePolicy = forceRefresh ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
        request.timeoutInterval = 10
        if let etag = cached?.etag {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }
        if let lastModified = cached?.lastModified {
            request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
        }

        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 304, let cached {
                cache[channelId] = CachedFeed(
                    videos: cached.videos,
                    etag: http.value(forHTTPHeaderField: "ETag") ?? cached.etag,
                    lastModified: http.value(forHTTPHeaderField: "Last-Modified") ?? cached.lastModified,
                    fetchedAt: Date()
                )
                return cached.videos
            }
            guard (200...299).contains(http.statusCode) else {
                if let cached { return cached.videos }
                throw InnerTubeError.httpError(http.statusCode)
            }
            let videos = await Task.detached(priority: .userInitiated) {
                Self.parseAtomFeed(data: data)
            }.value
            cache[channelId] = CachedFeed(
                videos: videos,
                etag: http.value(forHTTPHeaderField: "ETag"),
                lastModified: http.value(forHTTPHeaderField: "Last-Modified"),
                fetchedAt: Date()
            )
            return videos
        }

        let videos = await Task.detached(priority: .userInitiated) {
            Self.parseAtomFeed(data: data)
        }.value
        cache[channelId] = CachedFeed(videos: videos, etag: nil, lastModified: nil, fetchedAt: Date())
        return videos
    }

    /// Channels that fail to load keep their cached videos. Throws only when no channel has anything to show.
    public func fetchAggregatedFeed(
        channelIds: [String],
        maxConcurrency: Int = 24,
        forceRefresh: Bool = false,
        maxAge: TimeInterval? = nil
    ) async throws -> [VideoSummary] {
        guard !channelIds.isEmpty else { return [] }
        var allVideos: [VideoSummary] = []
        var loadedCount = 0
        var lastError: Error?

        await withTaskGroup(of: Result<[VideoSummary], Error>.self) { group in
            var iterator = channelIds.makeIterator()
            for _ in 0..<min(maxConcurrency, channelIds.count) {
                if let id = iterator.next() {
                    group.addTask { await self.videosOrCached(channelId: id, forceRefresh: forceRefresh, maxAge: maxAge) }
                }
            }

            while let batch = await group.next() {
                switch batch {
                case .success(let videos):
                    loadedCount += 1
                    allVideos.append(contentsOf: videos)
                case .failure(let error):
                    lastError = error
                }
                if let nextId = iterator.next() {
                    group.addTask { await self.videosOrCached(channelId: nextId, forceRefresh: forceRefresh, maxAge: maxAge) }
                }
            }
        }

        if loadedCount == 0, let lastError { throw lastError }

        var seen = Set<String>()
        let unique = allVideos.filter { seen.insert($0.id).inserted }
        return unique.sorted { ($0.publishedDate ?? .distantPast) > ($1.publishedDate ?? .distantPast) }
    }

    private func videosOrCached(
        channelId: String,
        forceRefresh: Bool,
        maxAge: TimeInterval?
    ) async -> Result<[VideoSummary], Error> {
        do {
            return .success(try await fetchChannelVideos(channelId: channelId, forceRefresh: forceRefresh, maxAge: maxAge))
        } catch {
            return cache[channelId].map { .success($0.videos) } ?? .failure(error)
        }
    }

    public func clearCache() {
        cache.removeAll()
    }

    public static func parseAtomFeed(data: Data) -> [VideoSummary] {
        let delegate = AtomFeedParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.parse()
        return delegate.videos
    }
}

private final class AtomFeedParserDelegate: NSObject, XMLParserDelegate {
    var videos: [VideoSummary] = []

    private var inEntry = false
    private var currentText = ""

    private var videoId = ""
    private var channelId = ""
    private var title = ""
    private var authorName = ""
    private var publishedString = ""
    private var thumbnailURL: URL?
    private var viewCount: Int?
    private var isShort = false

    private let referenceDate = Date()
    private let isoFractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private let isoStandardStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)
    private let relativeFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        currentText = ""

        if elementName == "entry" {
            inEntry = true
            videoId = ""
            channelId = ""
            title = ""
            authorName = ""
            publishedString = ""
            thumbnailURL = nil
            viewCount = nil
            isShort = false
        } else if inEntry {
            if elementName == "media:thumbnail", let urlStr = attributeDict["url"] {
                thumbnailURL = URL(string: urlStr)
            } else if elementName == "media:statistics", let views = attributeDict["views"], let intVal = Int(views) {
                viewCount = intVal
            } else if elementName == "link", let href = attributeDict["href"], href.contains("/shorts/") {
                isShort = true
            }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if inEntry {
            switch elementName {
            case "yt:videoId": videoId = trimmed
            case "yt:channelId": channelId = trimmed
            case "title": title = trimmed
            case "name": authorName = trimmed
            case "published": publishedString = trimmed
            case "entry":
                if !videoId.isEmpty {
                    let date = (try? isoFractionalStyle.parse(publishedString))
                        ?? (try? isoStandardStyle.parse(publishedString))
                    let publishedText = date.map { relativeFormatter.localizedString(for: $0, relativeTo: referenceDate) }
                    let viewsText = viewCount.map { NumberFormatterHelper.compact($0) + " views" }
                    videos.append(VideoSummary(
                        id: videoId,
                        title: title.isEmpty ? "Untitled" : title,
                        channelId: channelId,
                        channelName: authorName.isEmpty ? "Unknown Channel" : authorName,
                        thumbnailURL: thumbnailURL ?? URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg"),
                        viewCountText: viewsText,
                        publishedText: publishedText,
                        publishedDate: date,
                        isShort: isShort
                    ))
                }
                inEntry = false
            default:
                break
            }
        }
        currentText = ""
    }
}
