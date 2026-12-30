import Foundation

public struct VideoSummary: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let title: String
    public let channelId: String
    public let channelName: String
    public let channelAvatarURL: URL?
    public let thumbnailURL: URL?
    public let durationSeconds: Int?
    public let viewCountText: String?
    public let publishedText: String?
    public let publishedDate: Date?
    public let isShort: Bool
    public let isLive: Bool

    public init(
        id: String,
        title: String,
        channelId: String,
        channelName: String,
        channelAvatarURL: URL? = nil,
        thumbnailURL: URL? = nil,
        durationSeconds: Int? = nil,
        viewCountText: String? = nil,
        publishedText: String? = nil,
        publishedDate: Date? = nil,
        isShort: Bool = false,
        isLive: Bool = false
    ) {
        self.id = id
        self.title = title
        self.channelId = channelId
        self.channelName = channelName
        self.channelAvatarURL = channelAvatarURL
        self.thumbnailURL = thumbnailURL
        self.durationSeconds = durationSeconds
        self.viewCountText = viewCountText
        self.publishedText = publishedText
        self.publishedDate = publishedDate
        self.isShort = isShort
        self.isLive = isLive
    }

    public var bestThumbnailURL: URL? {
        thumbnailURL ?? URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg")
    }

    public var watchURL: URL {
        var components = URLComponents()
        components.scheme = "https"
        components.host = "www.youtube.com"
        components.path = "/watch"
        components.queryItems = [URLQueryItem(name: "v", value: id)]
        return components.url ?? URL(string: "https://www.youtube.com")!
    }

    public var formattedDuration: String? {
        if isLive { return "LIVE" }
        guard let seconds = durationSeconds, seconds > 0 else { return nil }
        return TimeFormatter.format(seconds: seconds)
    }
}

public struct VideoChapter: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let title: String
    public let startSeconds: Double
    public let thumbnailURL: URL?

    public init(id: String? = nil, title: String, startSeconds: Double, thumbnailURL: URL? = nil) {
        self.id = id ?? "\(Int(startSeconds))-\(title)"
        self.title = title
        self.startSeconds = startSeconds
        self.thumbnailURL = thumbnailURL
    }

    public var formattedStart: String {
        TimeFormatter.format(seconds: Int(startSeconds))
    }
}

public struct MediaStream: Sendable, Codable, Hashable {
    public let itag: Int
    public let url: URL
    public let mimeType: String
    public let qualityLabel: String?
    public let height: Int?
    public let bitrate: Int?
    public let isAudioOnly: Bool
    /// False for dubbed tracks; nil when the video has a single audio track.
    public let isDefaultAudio: Bool?

    public init(
        itag: Int,
        url: URL,
        mimeType: String,
        qualityLabel: String? = nil,
        height: Int? = nil,
        bitrate: Int? = nil,
        isAudioOnly: Bool = false,
        isDefaultAudio: Bool? = nil
    ) {
        self.itag = itag
        self.url = url
        self.mimeType = mimeType
        self.qualityLabel = qualityLabel
        self.height = height
        self.bitrate = bitrate
        self.isAudioOnly = isAudioOnly
        self.isDefaultAudio = isDefaultAudio
    }
}

public struct PlaybackStreams: Sendable, Codable, Hashable {
    public let hlsManifestURL: URL?
    public let progressiveFormats: [MediaStream]
    public let adaptiveVideoFormats: [MediaStream]
    public let adaptiveAudioFormats: [MediaStream]
    public let userAgent: String?

    public init(
        hlsManifestURL: URL? = nil,
        progressiveFormats: [MediaStream] = [],
        adaptiveVideoFormats: [MediaStream] = [],
        adaptiveAudioFormats: [MediaStream] = [],
        userAgent: String? = nil
    ) {
        self.hlsManifestURL = hlsManifestURL
        self.progressiveFormats = progressiveFormats
        self.adaptiveVideoFormats = adaptiveVideoFormats
        self.adaptiveAudioFormats = adaptiveAudioFormats
        self.userAgent = userAgent
    }

    public func with(hlsManifestURL: URL?, userAgent: String?) -> PlaybackStreams {
        PlaybackStreams(
            hlsManifestURL: hlsManifestURL,
            progressiveFormats: progressiveFormats,
            adaptiveVideoFormats: adaptiveVideoFormats,
            adaptiveAudioFormats: adaptiveAudioFormats,
            userAgent: userAgent
        )
    }

    public var bestAudioStream: MediaStream? {
        let m4a = adaptiveAudioFormats.filter { $0.mimeType.lowercased().contains("audio/mp4") }
        let playable = m4a.isEmpty ? adaptiveAudioFormats : m4a
        let original = playable.filter { $0.isDefaultAudio == true }
        let candidates = original.isEmpty ? playable : original
        return candidates.max { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) }
    }

    public var bestProgressiveStream: MediaStream? {
        let mp4 = progressiveFormats.filter { $0.mimeType.lowercased().contains("video/mp4") }
        let candidates = mp4.isEmpty ? progressiveFormats : mp4
        return candidates.max { ($0.height ?? 0) < ($1.height ?? 0) }
    }

    public var bestAdaptiveMP4VideoStream: MediaStream? {
        let h264 = adaptiveVideoFormats.filter {
            let m = $0.mimeType.lowercased()
            return m.contains("video/mp4") && m.contains("avc1")
        }
        let mp4 = h264.isEmpty ? adaptiveVideoFormats.filter { $0.mimeType.lowercased().contains("video/mp4") } : h264
        return mp4.max { ($0.height ?? 0) < ($1.height ?? 0) }
    }

    /// Best video-only H.264 MP4 adaptive stream at or below `maxHeight` (or the smallest one if none fit).
    /// Video-only: must be paired with `bestAudioStream` for sound.
    public func adaptiveMP4VideoStream(maxHeight: Int?) -> MediaStream? {
        let h264 = adaptiveVideoFormats.filter {
            let m = $0.mimeType.lowercased()
            return m.contains("video/mp4") && m.contains("avc1")
        }
        guard let maxHeight else {
            return h264.max { ($0.height ?? 0, $0.bitrate ?? 0) < ($1.height ?? 0, $1.bitrate ?? 0) }
        }
        let fitting = h264.filter { ($0.height ?? 0) <= maxHeight }
        if let best = fitting.max(by: { ($0.height ?? 0, $0.bitrate ?? 0) < ($1.height ?? 0, $1.bitrate ?? 0) }) {
            return best
        }
        return h264.min { ($0.height ?? 0) < ($1.height ?? 0) }
    }

    public var primaryVideoURL: URL? {
        hlsManifestURL ?? bestProgressiveStream?.url ?? bestAdaptiveMP4VideoStream?.url
    }

    /// Ordered list of AVPlayer-compatible video URLs to try (HLS first, then progressive MP4, then adaptive H.264 MP4).
    public var playableVideoURLs: [URL] {
        var urls: [URL] = []
        if let hls = hlsManifestURL { urls.append(hls) }
        let mp4Progressive = progressiveFormats
            .filter { $0.mimeType.lowercased().contains("video/mp4") }
            .sorted { ($0.height ?? 0) > ($1.height ?? 0) }
            .map(\.url)
        urls.append(contentsOf: mp4Progressive)
        if let adaptive = bestAdaptiveMP4VideoStream?.url {
            urls.append(adaptive)
        }
        var seen = Set<URL>()
        return urls.filter { seen.insert($0).inserted }
    }

    public var availableHeights: [Int] {
        var heights = Set<Int>()
        for s in progressiveFormats + adaptiveVideoFormats {
            if let h = s.height, h >= 144 { heights.insert(h) }
        }
        if heights.isEmpty, hlsManifestURL != nil {
            return [360, 480, 720, 1080]
        }
        return heights.sorted(by: >)
    }
}

public struct VideoDetails: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let title: String
    public let channelId: String
    public let channelName: String
    public let channelAvatarURL: URL?
    public let subscriberCountText: String?
    public let thumbnailURL: URL?
    public let durationSeconds: Int
    public let viewCount: Int?
    public let viewCountText: String?
    public let publishedText: String?
    public let description: String
    public let isLive: Bool
    public let chapters: [VideoChapter]
    public let relatedVideos: [VideoSummary]
    /// `/next` continuation token for the first page of comments; nil when comments are off or not loaded yet.
    public let commentsContinuation: String?
    public let commentCountText: String?

    public init(
        id: String,
        title: String,
        channelId: String,
        channelName: String,
        channelAvatarURL: URL? = nil,
        subscriberCountText: String? = nil,
        thumbnailURL: URL? = nil,
        durationSeconds: Int = 0,
        viewCount: Int? = nil,
        viewCountText: String? = nil,
        publishedText: String? = nil,
        description: String = "",
        isLive: Bool = false,
        chapters: [VideoChapter] = [],
        relatedVideos: [VideoSummary] = [],
        commentsContinuation: String? = nil,
        commentCountText: String? = nil
    ) {
        self.id = id
        self.title = title
        self.channelId = channelId
        self.channelName = channelName
        self.channelAvatarURL = channelAvatarURL
        self.subscriberCountText = subscriberCountText
        self.thumbnailURL = thumbnailURL
        self.durationSeconds = durationSeconds
        self.viewCount = viewCount
        self.viewCountText = viewCountText
        self.publishedText = publishedText
        self.description = description
        self.isLive = isLive
        self.chapters = chapters
        self.relatedVideos = relatedVideos
        self.commentsContinuation = commentsContinuation
        self.commentCountText = commentCountText
    }

    public func merging(next: NextMetadata) -> VideoDetails {
        VideoDetails(
            id: id,
            title: title,
            channelId: channelId.isEmpty ? (next.channelId ?? "") : channelId,
            channelName: channelName,
            channelAvatarURL: next.channelAvatarURL ?? channelAvatarURL,
            subscriberCountText: next.subscriberCountText ?? subscriberCountText,
            thumbnailURL: thumbnailURL,
            durationSeconds: durationSeconds,
            viewCount: viewCount,
            viewCountText: viewCountText ?? next.viewCountText,
            publishedText: next.publishedText ?? publishedText,
            description: description,
            isLive: isLive,
            chapters: next.chapters.isEmpty ? chapters : next.chapters,
            relatedVideos: next.relatedVideos.isEmpty ? relatedVideos : next.relatedVideos,
            commentsContinuation: next.commentsContinuation ?? commentsContinuation,
            commentCountText: next.commentCountText ?? commentCountText
        )
    }

    /// What is worth saving with a download: related videos and comments need the network anyway.
    public var forOfflineUse: VideoDetails {
        VideoDetails(
            id: id,
            title: title,
            channelId: channelId,
            channelName: channelName,
            channelAvatarURL: channelAvatarURL,
            subscriberCountText: subscriberCountText,
            thumbnailURL: thumbnailURL ?? summary.bestThumbnailURL,
            durationSeconds: durationSeconds,
            viewCount: viewCount,
            viewCountText: viewCountText,
            publishedText: publishedText,
            description: description,
            chapters: chapters
        )
    }

    public var summary: VideoSummary {
        VideoSummary(
            id: id,
            title: title,
            channelId: channelId,
            channelName: channelName,
            channelAvatarURL: channelAvatarURL,
            thumbnailURL: thumbnailURL ?? URL(string: "https://i.ytimg.com/vi/\(id)/hqdefault.jpg"),
            durationSeconds: durationSeconds,
            viewCountText: viewCountText ?? viewCount.map { NumberFormatterHelper.compact($0) + " views" },
            publishedText: publishedText,
            isShort: false,
            isLive: isLive
        )
    }
}

public struct NextMetadata: Sendable, Codable, Hashable {
    public let channelId: String?
    public let channelAvatarURL: URL?
    public let subscriberCountText: String?
    public let viewCountText: String?
    public let publishedText: String?
    public let chapters: [VideoChapter]
    public let relatedVideos: [VideoSummary]
    public let commentsContinuation: String?
    public let commentCountText: String?

    public init(
        channelId: String? = nil,
        channelAvatarURL: URL? = nil,
        subscriberCountText: String? = nil,
        viewCountText: String? = nil,
        publishedText: String? = nil,
        chapters: [VideoChapter] = [],
        relatedVideos: [VideoSummary] = [],
        commentsContinuation: String? = nil,
        commentCountText: String? = nil
    ) {
        self.channelId = channelId
        self.channelAvatarURL = channelAvatarURL
        self.subscriberCountText = subscriberCountText
        self.viewCountText = viewCountText
        self.publishedText = publishedText
        self.chapters = chapters
        self.relatedVideos = relatedVideos
        self.commentsContinuation = commentsContinuation
        self.commentCountText = commentCountText
    }
}

public struct ChannelSummary: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let name: String
    public let handle: String?
    public let avatarURL: URL?
    public let subscriberCountText: String?
    public let descriptionSnippet: String?

    public init(
        id: String,
        name: String,
        handle: String? = nil,
        avatarURL: URL? = nil,
        subscriberCountText: String? = nil,
        descriptionSnippet: String? = nil
    ) {
        self.id = id
        self.name = name
        self.handle = handle
        self.avatarURL = avatarURL
        self.subscriberCountText = subscriberCountText
        self.descriptionSnippet = descriptionSnippet
    }
}

public enum SearchFilter: String, Sendable, CaseIterable, Identifiable {
    case all = "All"
    case videos = "Videos"
    case channels = "Channels"

    public var id: String { rawValue }

    public var innerTubeParams: String? {
        switch self {
        case .all: return nil
        case .videos: return "EgIQAQ%3D%3D"
        case .channels: return "EgIQAg%3D%3D"
        }
    }
}

public enum SearchItem: Sendable, Hashable, Identifiable {
    case video(VideoSummary)
    case channel(ChannelSummary)

    public var id: String {
        switch self {
        case .video(let v): return "v-\(v.id)"
        case .channel(let c): return "c-\(c.id)"
        }
    }
}

public struct SearchPage: Sendable, Hashable {
    public let items: [SearchItem]
    public let continuationToken: String?

    public init(items: [SearchItem], continuationToken: String?) {
        self.items = items
        self.continuationToken = continuationToken
    }
}

public struct BrowsePage: Sendable, Hashable {
    public let videos: [VideoSummary]
    public let channelHeader: ChannelSummary?
    public let bannerURL: URL?
    public let continuationToken: String?

    public init(
        videos: [VideoSummary],
        channelHeader: ChannelSummary? = nil,
        bannerURL: URL? = nil,
        continuationToken: String? = nil
    ) {
        self.videos = videos
        self.channelHeader = channelHeader
        self.bannerURL = bannerURL
        self.continuationToken = continuationToken
    }
}

// MARK: - Comments

public struct VideoComment: Sendable, Hashable, Identifiable {
    public let id: String
    public let authorName: String
    public let authorChannelId: String?
    public let authorAvatarURL: URL?
    public let text: String
    public let publishedText: String?
    public let likeCountText: String?
    public let replyCountText: String?
    /// Continuation token that loads this thread's replies (top-level comments only).
    public let repliesContinuation: String?
    public let isPinned: Bool
    /// The author is the video's uploader.
    public let isCreator: Bool
    public let isVerified: Bool
    public let isHearted: Bool

    public init(
        id: String,
        authorName: String,
        authorChannelId: String? = nil,
        authorAvatarURL: URL? = nil,
        text: String,
        publishedText: String? = nil,
        likeCountText: String? = nil,
        replyCountText: String? = nil,
        repliesContinuation: String? = nil,
        isPinned: Bool = false,
        isCreator: Bool = false,
        isVerified: Bool = false,
        isHearted: Bool = false
    ) {
        self.id = id
        self.authorName = authorName
        self.authorChannelId = authorChannelId
        self.authorAvatarURL = authorAvatarURL
        self.text = text
        self.publishedText = publishedText
        self.likeCountText = likeCountText
        self.replyCountText = replyCountText
        self.repliesContinuation = repliesContinuation
        self.isPinned = isPinned
        self.isCreator = isCreator
        self.isVerified = isVerified
        self.isHearted = isHearted
    }
}

public enum CommentSort: String, Sendable, CaseIterable, Identifiable {
    case top = "Top"
    case newest = "Newest"
    public var id: String { rawValue }
}

public struct CommentsPage: Sendable, Hashable {
    public let comments: [VideoComment]
    public let continuationToken: String?
    /// Only present on the first page, from the comments header.
    public let totalCountText: String?
    /// Continuation tokens that reload the list in another order. Only present on the first page.
    public let sortTokens: [CommentSort: String]

    public init(
        comments: [VideoComment],
        continuationToken: String? = nil,
        totalCountText: String? = nil,
        sortTokens: [CommentSort: String] = [:]
    ) {
        self.comments = comments
        self.continuationToken = continuationToken
        self.totalCountText = totalCountText
        self.sortTokens = sortTokens
    }
}

// MARK: - Discover categories

/// A Discover category, backed by one of YouTube's public destination channels
/// (the old `FE…` category feeds such as `FEtrending` / `FEgaming` now return HTTP 400).
public enum DiscoverCategory: String, Sendable, CaseIterable, Identifiable, Codable {
    case home
    case music
    case gaming
    case news
    case sports
    case live
    case learning
    case fashion

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .home: return "For You"
        case .music: return "Music"
        case .gaming: return "Gaming"
        case .news: return "News"
        case .sports: return "Sports"
        case .live: return "Live"
        case .learning: return "Learning"
        case .fashion: return "Fashion & Beauty"
        }
    }

    public var systemImage: String {
        switch self {
        case .home: return "sparkles"
        case .music: return "music.note"
        case .gaming: return "gamecontroller"
        case .news: return "newspaper"
        case .sports: return "sportscourt"
        case .live: return "dot.radiowaves.left.and.right"
        case .learning: return "lightbulb"
        case .fashion: return "hanger"
        }
    }

    /// `/browse` id; nil for the home feed, which goes through `fetchDiscoverFeed`'s fallbacks.
    public var browseId: String? {
        switch self {
        case .home: return nil
        case .music: return "UC-9-kyTW8ZkZNDHQJ6FgpwQ"
        case .gaming: return "UCOpNcN46UbXVtpKMrmU4Abg"
        case .news: return "UCYfdidRxbB8Qhf0Nx7ioOYw"
        case .sports: return "UCEgdi0XIXXZ-qJOFPf4JSKw"
        case .live: return "UC4R8DWoMoI7CAwX8_LjQHig"
        case .learning: return "UCtFRv9O2AHqOZjjynzrv-xg"
        case .fashion: return "UCrpQ4p1Ql_hG8rKXIKM1MOQ"
        }
    }
}

public enum SponsorCategory: String, Sendable, Codable, CaseIterable, Identifiable {
    case sponsor = "sponsor"
    case selfpromo = "selfpromo"
    case interaction = "interaction"
    case intro = "intro"
    case outro = "outro"
    case preview = "preview"
    case musicOfftopic = "music_offtopic"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sponsor: return "Sponsor"
        case .selfpromo: return "Self-Promotion"
        case .interaction: return "Interaction Reminder"
        case .intro: return "Intro / Intermission"
        case .outro: return "Outro / Endcards"
        case .preview: return "Preview / Recap"
        case .musicOfftopic: return "Non-Music Section"
        }
    }

    public var defaultAction: SponsorAction {
        switch self {
        case .sponsor, .selfpromo, .interaction: return .autoSkip
        case .intro, .outro, .preview, .musicOfftopic: return .manualButton
        }
    }
}

public enum SponsorAction: String, Sendable, Codable, CaseIterable, Identifiable {
    case autoSkip = "Auto-Skip"
    case manualButton = "Skip Button"
    case disabled = "Off"

    public var id: String { rawValue }
}

public struct SponsorSegment: Sendable, Codable, Identifiable, Hashable {
    public var id: String { uuid }
    public let uuid: String
    public let category: SponsorCategory
    public let startTime: Double
    public let endTime: Double
    public let actionType: String

    public init(uuid: String, category: SponsorCategory, startTime: Double, endTime: Double, actionType: String = "skip") {
        self.uuid = uuid
        self.category = category
        self.startTime = startTime
        self.endTime = endTime
        self.actionType = actionType
    }

    public func contains(_ time: Double) -> Bool {
        time >= startTime && time < endTime - 0.3
    }
}

public struct DislikeInfo: Sendable, Codable, Hashable {
    public let videoId: String
    public let likes: Int
    public let dislikes: Int
    public let rating: Double
    public let viewCount: Int

    public init(videoId: String, likes: Int, dislikes: Int, rating: Double, viewCount: Int) {
        self.videoId = videoId
        self.likes = likes
        self.dislikes = dislikes
        self.rating = rating
        self.viewCount = viewCount
    }

    public var likeRatio: Double {
        let total = likes + dislikes
        guard total > 0 else { return 0.5 }
        return Double(likes) / Double(total)
    }
}

public struct ImportedChannel: Sendable, Codable, Identifiable, Hashable {
    public let id: String
    public let name: String

    public init(id: String, name: String) {
        self.id = id
        self.name = name
    }
}

public enum TimeFormatter {
    public static func format(seconds: Int) -> String {
        let clamped = max(0, seconds)
        let hours = clamped / 3600
        let minutes = (clamped % 3600) / 60
        let secs = clamped % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }

    public static func parseDuration(_ text: String) -> Int? {
        let cleaned = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = cleaned.split(separator: ":").compactMap { Int($0) }
        switch parts.count {
        case 2: return parts[0] * 60 + parts[1]
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        default: return nil
        }
    }
}

public enum NumberFormatterHelper {
    public static func compact(_ count: Int) -> String {
        switch count {
        case 1_000_000_000...:
            return String(format: "%.1fB", Double(count) / 1_000_000_000)
        case 1_000_000...:
            return String(format: "%.1fM", Double(count) / 1_000_000)
        case 1_000...:
            return String(format: "%.1fK", Double(count) / 1_000)
        default:
            return "\(count)"
        }
    }
}
