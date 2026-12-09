import Foundation

public actor ChannelRSSClient {
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetchChannelVideos(channelId: String) async throws -> [VideoSummary] {
        guard let url = URL(string: "https://www.youtube.com/feeds/videos.xml?channel_id=\(channelId)") else {
            return []
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            return []
        }
        return Self.parseAtomFeed(data: data)
    }

    public func fetchAggregatedFeed(channelIds: [String], maxConcurrency: Int = 8) async -> [VideoSummary] {
        guard !channelIds.isEmpty else { return [] }
        var allVideos: [VideoSummary] = []

        await withTaskGroup(of: [VideoSummary].self) { group in
            var iterator = channelIds.makeIterator()
            for _ in 0..<min(maxConcurrency, channelIds.count) {
                if let id = iterator.next() {
                    group.addTask { (try? await self.fetchChannelVideos(channelId: id)) ?? [] }
                }
            }

            while let batch = await group.next() {
                allVideos.append(contentsOf: batch)
                if let nextId = iterator.next() {
                    group.addTask { (try? await self.fetchChannelVideos(channelId: nextId)) ?? [] }
                }
            }
        }

        var seen = Set<String>()
        let unique = allVideos.filter { seen.insert($0.id).inserted }
        return unique.sorted { ($0.publishedDate ?? .distantPast) > ($1.publishedDate ?? .distantPast) }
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
    private var currentElement = ""
    private var currentText = ""

    private var videoId = ""
    private var channelId = ""
    private var title = ""
    private var authorName = ""
    private var publishedString = ""
    private var thumbnailURL: URL?
    private var viewCount: Int?
    private var isShort = false

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    private static let fallbackISOFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let relativeFormatter: RelativeDateTimeFormatter = {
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
        currentElement = elementName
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
                    let date = Self.isoFormatter.date(from: publishedString)
                        ?? Self.fallbackISOFormatter.date(from: publishedString)
                    let publishedText = date.map { Self.relativeFormatter.localizedString(for: $0, relativeTo: Date()) }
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
