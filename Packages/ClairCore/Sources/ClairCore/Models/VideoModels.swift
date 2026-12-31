import Foundation

public struct VideoSummary: Sendable, Codable, Identifiable, Hashable {
    public var id: String
    public var title: String
    public var channelId: String
    public var channelName: String
    public var channelAvatarURL: URL?
    public var thumbnailURL: URL?
    public var durationSeconds: Int?
    public var viewCountText: String?
    public var publishedText: String?
    public var publishedDate: Date?
    public var isShort: Bool
    public var isLive: Bool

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

    public var bestThumbnailURL: URL? { thumbnailURL ?? Self.defaultThumbnailURL(videoId: id) }

    public static func defaultThumbnailURL(videoId: String) -> URL? {
        URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }

    public var watchURL: URL {
        URL(string: "https://www.youtube.com/watch")!.appending(queryItems: [URLQueryItem(name: "v", value: id)])
    }

    public var formattedDuration: String? {
        if isLive { return "LIVE" }
        guard let seconds = durationSeconds, seconds > 0 else { return nil }
        return TimeFormatter.format(seconds: seconds)
    }
}

public struct VideoChapter: Sendable, Codable, Identifiable, Hashable {
    public var id: String
    public var title: String
    public var startSeconds: Double
    public var thumbnailURL: URL?

    init(title: String, startSeconds: Double, thumbnailURL: URL? = nil) {
        id = "\(Int(startSeconds))-\(title)"
        self.title = title
        self.startSeconds = startSeconds
        self.thumbnailURL = thumbnailURL
    }

    public var formattedStart: String {
        TimeFormatter.format(seconds: Int(startSeconds))
    }
}

extension [VideoChapter] {
    /// The chapter playing at `time`; the first one when `time` comes before it.
    public func chapter(at time: Double) -> VideoChapter? {
        last { $0.startSeconds <= time } ?? first
    }
}

public struct MediaStream: Sendable, Codable, Hashable {
    public var itag: Int
    public var url: URL
    public var mimeType: String
    public var qualityLabel: String?
    public var height: Int?
    public var bitrate: Int?
    public var isAudioOnly: Bool = false
    /// False for dubbed tracks; nil when the video has a single audio track.
    public var isDefaultAudio: Bool?

    func isType(_ type: String) -> Bool { mimeType.lowercased().contains(type) }
}

public struct PlaybackStreams: Sendable, Codable, Hashable {
    public var hlsManifestURL: URL?
    public var progressiveFormats: [MediaStream] = []
    public var adaptiveVideoFormats: [MediaStream] = []
    public var adaptiveAudioFormats: [MediaStream] = []
    public var userAgent: String?

    public var bestAudioStream: MediaStream? {
        let m4a = adaptiveAudioFormats.filter { $0.isType("audio/mp4") }
        let playable = m4a.isEmpty ? adaptiveAudioFormats : m4a
        let original = playable.filter { $0.isDefaultAudio == true }
        return (original.isEmpty ? playable : original).max { ($0.bitrate ?? 0) < ($1.bitrate ?? 0) }
    }

    public var bestProgressiveStream: MediaStream? {
        let mp4 = progressiveFormats.filter { $0.isType("video/mp4") }
        return (mp4.isEmpty ? progressiveFormats : mp4).max { ($0.height ?? 0) < ($1.height ?? 0) }
    }

    public var bestAdaptiveMP4VideoStream: MediaStream? {
        let mp4 = h264Formats.isEmpty ? adaptiveVideoFormats.filter { $0.isType("video/mp4") } : h264Formats
        return mp4.max { ($0.height ?? 0) < ($1.height ?? 0) }
    }

    private var h264Formats: [MediaStream] {
        adaptiveVideoFormats.filter { $0.isType("video/mp4") && $0.isType("avc1") }
    }

    /// Best video-only H.264 MP4 adaptive stream at or below `maxHeight` (or the smallest one if none fit).
    /// Video-only: must be paired with `bestAudioStream` for sound.
    public func adaptiveMP4VideoStream(maxHeight: Int?) -> MediaStream? {
        h264Formats.filter { ($0.height ?? 0) <= maxHeight ?? .max }
            .max { ($0.height ?? 0, $0.bitrate ?? 0) < ($1.height ?? 0, $1.bitrate ?? 0) }
            ?? h264Formats.min { ($0.height ?? 0) < ($1.height ?? 0) }
    }

    /// Ordered list of AVPlayer-compatible video URLs to try (HLS first, then progressive MP4, then adaptive H.264 MP4).
    public var playableVideoURLs: [URL] {
        let progressive = progressiveFormats
            .filter { $0.isType("video/mp4") }
            .sorted { ($0.height ?? 0) > ($1.height ?? 0) }
        let urls = [hlsManifestURL] + progressive.map(\.url) + [bestAdaptiveMP4VideoStream?.url]
        return urls.compactMap { $0 }.uniqued(by: \.self)
    }
}

extension Sequence {
    /// Keeps the first element of each key.
    func uniqued<Key: Hashable>(by key: (Element) -> Key) -> [Element] {
        var seen = Set<Key>()
        return filter { seen.insert(key($0)).inserted }
    }
}

public struct VideoDetails: Sendable, Codable, Identifiable, Hashable {
    public var id: String
    public var title: String
    public var channelId: String
    public var channelName: String
    public var channelAvatarURL: URL?
    public var subscriberCountText: String?
    public var thumbnailURL: URL?
    public var durationSeconds: Int
    public var viewCount: Int?
    public var viewCountText: String?
    public var publishedText: String?
    public var description: String
    public var isLive: Bool
    public var chapters: [VideoChapter]
    public var relatedVideos: [VideoSummary]
    /// `/next` continuation token for the first page of comments; nil when comments are off or not loaded yet.
    public var commentsContinuation: String?
    public var commentCountText: String?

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
        var merged = self
        if channelId.isEmpty { merged.channelId = next.channelId ?? "" }
        merged.channelAvatarURL = next.channelAvatarURL ?? channelAvatarURL
        merged.subscriberCountText = next.subscriberCountText ?? subscriberCountText
        merged.viewCountText = viewCountText ?? next.viewCountText
        merged.publishedText = next.publishedText ?? publishedText
        if !next.chapters.isEmpty { merged.chapters = next.chapters }
        if !next.relatedVideos.isEmpty { merged.relatedVideos = next.relatedVideos }
        merged.commentsContinuation = next.commentsContinuation ?? commentsContinuation
        merged.commentCountText = next.commentCountText ?? commentCountText
        return merged
    }

    /// What is worth saving with a download: related videos and comments need the network anyway.
    public var forOfflineUse: VideoDetails {
        var saved = self
        saved.thumbnailURL = summary.thumbnailURL
        saved.isLive = false
        saved.relatedVideos = []
        saved.commentsContinuation = nil
        saved.commentCountText = nil
        return saved
    }

    public var summary: VideoSummary {
        VideoSummary(
            id: id,
            title: title,
            channelId: channelId,
            channelName: channelName,
            channelAvatarURL: channelAvatarURL,
            thumbnailURL: thumbnailURL ?? VideoSummary.defaultThumbnailURL(videoId: id),
            durationSeconds: durationSeconds,
            viewCountText: viewCountText ?? viewCount.map { NumberFormatterHelper.compact($0) + " views" },
            publishedText: publishedText,
            isLive: isLive
        )
    }
}

public struct NextMetadata: Sendable, Codable, Hashable {
    public var channelId: String?
    public var channelAvatarURL: URL?
    public var subscriberCountText: String?
    public var viewCountText: String?
    public var publishedText: String?
    public var chapters: [VideoChapter] = []
    public var relatedVideos: [VideoSummary] = []
    public var commentsContinuation: String?
    public var commentCountText: String?
}

public struct ChannelSummary: Sendable, Codable, Identifiable, Hashable {
    public var id: String
    public var name: String
    public var handle: String?
    public var avatarURL: URL?
    public var subscriberCountText: String?
    public var descriptionSnippet: String?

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
        case .all: nil
        case .videos: "EgIQAQ%3D%3D"
        case .channels: "EgIQAg%3D%3D"
        }
    }
}

public enum SearchItem: Sendable, Hashable, Identifiable {
    case video(VideoSummary)
    case channel(ChannelSummary)

    public var id: String {
        switch self {
        case .video(let v): "v-\(v.id)"
        case .channel(let c): "c-\(c.id)"
        }
    }

    public var video: VideoSummary? {
        if case .video(let video) = self { return video }
        return nil
    }
}

public struct SearchPage: Sendable, Hashable {
    public var items: [SearchItem]
    public var continuationToken: String?
}

public struct BrowsePage: Sendable, Hashable {
    public var videos: [VideoSummary]
    public var channelHeader: ChannelSummary?
    public var bannerURL: URL?
    public var continuationToken: String?
}

// MARK: - Comments

public struct VideoComment: Sendable, Hashable, Identifiable {
    public var id: String
    public var authorName: String
    public var authorChannelId: String?
    public var authorAvatarURL: URL?
    public var text: String
    public var publishedText: String?
    public var likeCountText: String?
    public var replyCountText: String?
    /// Continuation token that loads this thread's replies (top-level comments only).
    public var repliesContinuation: String?
    public var isPinned: Bool = false
    /// The author is the video's uploader.
    public var isCreator: Bool = false
    public var isVerified: Bool = false
    public var isHearted: Bool = false
}

public enum CommentSort: String, Sendable, CaseIterable, Identifiable {
    case top = "Top"
    case newest = "Newest"
    public var id: String { rawValue }
}

public struct CommentsPage: Sendable, Hashable {
    public var comments: [VideoComment]
    public var continuationToken: String?
    /// Only present on the first page, from the comments header.
    public var totalCountText: String?
    /// Continuation tokens that reload the list in another order. Only present on the first page.
    public var sortTokens: [CommentSort: String] = [:]
}

// MARK: - Discover categories

/// A Discover category, backed by one of YouTube's public destination channels
/// (the old `FE…` category feeds such as `FEtrending` / `FEgaming` now return HTTP 400).
public enum DiscoverCategory: String, Sendable, CaseIterable, Identifiable, Codable {
    case home, music, gaming, news, sports, live, learning, fashion

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .home: "For You"
        case .music: "Music"
        case .gaming: "Gaming"
        case .news: "News"
        case .sports: "Sports"
        case .live: "Live"
        case .learning: "Learning"
        case .fashion: "Fashion & Beauty"
        }
    }

    public var systemImage: String {
        switch self {
        case .home: "sparkles"
        case .music: "music.note"
        case .gaming: "gamecontroller"
        case .news: "newspaper"
        case .sports: "sportscourt"
        case .live: "dot.radiowaves.left.and.right"
        case .learning: "lightbulb"
        case .fashion: "hanger"
        }
    }

    /// `/browse` id; nil for the home feed, which goes through `fetchDiscoverFeed`'s fallbacks.
    public var browseId: String? {
        switch self {
        case .home: nil
        case .music: "UC-9-kyTW8ZkZNDHQJ6FgpwQ"
        case .gaming: "UCOpNcN46UbXVtpKMrmU4Abg"
        case .news: "UCYfdidRxbB8Qhf0Nx7ioOYw"
        case .sports: "UCEgdi0XIXXZ-qJOFPf4JSKw"
        case .live: "UC4R8DWoMoI7CAwX8_LjQHig"
        case .learning: "UCtFRv9O2AHqOZjjynzrv-xg"
        case .fashion: "UCrpQ4p1Ql_hG8rKXIKM1MOQ"
        }
    }
}

public enum SponsorCategory: String, Sendable, Codable, CaseIterable, Identifiable {
    case sponsor, selfpromo, interaction, intro, outro, preview
    case musicOfftopic = "music_offtopic"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .sponsor: "Sponsor"
        case .selfpromo: "Self-Promotion"
        case .interaction: "Interaction Reminder"
        case .intro: "Intro / Intermission"
        case .outro: "Outro / Endcards"
        case .preview: "Preview / Recap"
        case .musicOfftopic: "Non-Music Section"
        }
    }

    public var defaultAction: SponsorAction {
        switch self {
        case .sponsor, .selfpromo, .interaction: .autoSkip
        case .intro, .outro, .preview, .musicOfftopic: .manualButton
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
    public var uuid: String
    public var category: SponsorCategory
    public var startTime: Double
    public var endTime: Double
    public var actionType: String = "skip"

    public func contains(_ time: Double) -> Bool {
        time >= startTime && time < endTime - 0.3
    }
}

public struct DislikeInfo: Sendable, Codable, Hashable {
    public var videoId: String
    public var likes: Int
    public var dislikes: Int
    public var rating: Double
    public var viewCount: Int

    public var likeRatio: Double {
        let total = likes + dislikes
        guard total > 0 else { return 0.5 }
        return Double(likes) / Double(total)
    }
}

public struct ImportedChannel: Sendable, Codable, Identifiable, Hashable {
    public var id: String
    public var name: String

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
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ":").compactMap { Int($0) }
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
        case 1_000_000_000...: String(format: "%.1fB", Double(count) / 1_000_000_000)
        case 1_000_000...: String(format: "%.1fM", Double(count) / 1_000_000)
        case 1_000...: String(format: "%.1fK", Double(count) / 1_000)
        default: "\(count)"
        }
    }
}
