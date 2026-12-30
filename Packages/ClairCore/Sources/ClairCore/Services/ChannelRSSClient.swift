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
        var request = URLRequest(url: url, timeoutInterval: 10)
        // YouTube marks feeds as fresh for up to 15 minutes, which saves reloading them all after a relaunch.
        request.cachePolicy = forceRefresh ? .reloadIgnoringLocalCacheData : .useProtocolCachePolicy
        request.setValue(cached?.etag, forHTTPHeaderField: "If-None-Match")
        request.setValue(cached?.lastModified, forHTTPHeaderField: "If-Modified-Since")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        // A 304 may leave these headers out.
        let unchanged = http.statusCode == 304 ? cached : nil
        guard http.isSuccess || unchanged != nil else {
            if let cached { return cached.videos }
            throw InnerTubeError.httpError(http.statusCode)
        }
        let videos: [VideoSummary]
        if let unchanged {
            videos = unchanged.videos
        } else {
            videos = await Task.detached(priority: .userInitiated) { Self.parseAtomFeed(data: data) }.value
        }
        cache[channelId] = CachedFeed(
            videos: videos,
            etag: http.value(forHTTPHeaderField: "ETag") ?? unchanged?.etag,
            lastModified: http.value(forHTTPHeaderField: "Last-Modified") ?? unchanged?.lastModified,
            fetchedAt: Date()
        )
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
            var remaining = channelIds.makeIterator()
            func startNext() {
                guard let id = remaining.next() else { return }
                group.addTask { await self.videosOrCached(channelId: id, forceRefresh: forceRefresh, maxAge: maxAge) }
            }
            for _ in 0..<maxConcurrency { startNext() }
            while let result = await group.next() {
                switch result {
                case .success(let videos):
                    loadedCount += 1
                    allVideos += videos
                case .failure(let error):
                    lastError = error
                }
                startNext()
            }
        }

        if loadedCount == 0, let lastError { throw lastError }
        return allVideos.uniqued(by: \.id).sorted { ($0.publishedDate ?? .distantPast) > ($1.publishedDate ?? .distantPast) }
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

    private var currentText = ""
    /// The video being read; nil outside of an `<entry>`.
    private var entry: VideoSummary?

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
            entry = VideoSummary(id: "", title: "Untitled", channelId: "", channelName: "Unknown Channel")
        } else if elementName == "media:thumbnail", let url = attributeDict["url"] {
            entry?.thumbnailURL = URL(string: url)
        } else if elementName == "media:statistics", let views = attributeDict["views"].flatMap({ Int($0) }) {
            entry?.viewCountText = NumberFormatterHelper.compact(views) + " views"
        } else if elementName == "link", attributeDict["href"]?.contains("/shorts/") == true {
            entry?.isShort = true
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
        let text = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        currentText = ""
        guard !text.isEmpty || elementName == "entry" else { return }
        switch elementName {
        case "yt:videoId": entry?.id = text
        case "yt:channelId": entry?.channelId = text
        case "title": entry?.title = text
        case "name": entry?.channelName = text
        case "published":
            guard let date = (try? isoFractionalStyle.parse(text)) ?? (try? isoStandardStyle.parse(text)) else { return }
            entry?.publishedDate = date
            entry?.publishedText = relativeFormatter.localizedString(for: date, relativeTo: referenceDate)
        case "entry":
            if var video = entry, !video.id.isEmpty {
                video.thumbnailURL = video.bestThumbnailURL
                videos.append(video)
            }
            entry = nil
        default: break
        }
    }
}
