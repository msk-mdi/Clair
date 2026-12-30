import Foundation
import SwiftData
import ClairCore

@Model
public final class SubscribedChannel {
    @Attribute(.unique) public var channelId: String
    public var name: String
    public var handle: String?
    public var avatarURLString: String?
    public var subscribedAt: Date

    public init(
        channelId: String,
        name: String,
        handle: String? = nil,
        avatarURLString: String? = nil,
        subscribedAt: Date = Date()
    ) {
        self.channelId = channelId
        self.name = name
        self.handle = handle
        self.avatarURLString = avatarURLString
        self.subscribedAt = subscribedAt
    }

    public var avatarURL: URL? {
        avatarURLString.flatMap(URL.init(string:))
    }
}

@Model
public final class WatchHistoryEntry {
    @Attribute(.unique) public var videoId: String
    public var title: String
    public var channelId: String
    public var channelName: String
    public var thumbnailURLString: String?
    public var durationSeconds: Int
    public var watchedSeconds: Double
    public var lastWatchedAt: Date

    public init(
        videoId: String,
        title: String,
        channelId: String,
        channelName: String,
        thumbnailURLString: String? = nil,
        durationSeconds: Int = 0,
        watchedSeconds: Double = 0,
        lastWatchedAt: Date = Date()
    ) {
        self.videoId = videoId
        self.title = title
        self.channelId = channelId
        self.channelName = channelName
        self.thumbnailURLString = thumbnailURLString
        self.durationSeconds = durationSeconds
        self.watchedSeconds = watchedSeconds
        self.lastWatchedAt = lastWatchedAt
    }

    public var progress: Double {
        guard durationSeconds > 0 else { return 0 }
        return min(1.0, max(0.0, watchedSeconds / Double(durationSeconds)))
    }

    public var thumbnailURL: URL? {
        thumbnailURLString.flatMap(URL.init(string:))
            ?? URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")
    }

    public var videoSummary: VideoSummary {
        VideoSummary(
            id: videoId,
            title: title,
            channelId: channelId,
            channelName: channelName,
            thumbnailURL: thumbnailURL,
            durationSeconds: durationSeconds > 0 ? durationSeconds : nil
        )
    }
}

@Model
public final class LocalPlaylist {
    @Attribute(.unique) public var id: UUID
    public var name: String
    public var isSystemWatchLater: Bool
    public var createdAt: Date
    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist)
    public var items: [PlaylistItem]

    public init(
        id: UUID = UUID(),
        name: String,
        isSystemWatchLater: Bool = false,
        createdAt: Date = Date(),
        items: [PlaylistItem] = []
    ) {
        self.id = id
        self.name = name
        self.isSystemWatchLater = isSystemWatchLater
        self.createdAt = createdAt
        self.items = items
    }

    public var sortedItems: [PlaylistItem] {
        // Items added on two devices before they synced can share a sortOrder.
        items.sorted { ($0.sortOrder, $0.addedAt) < ($1.sortOrder, $1.addedAt) }
    }
}

@Model
public final class PlaylistItem {
    @Attribute(.unique) public var id: UUID
    public var videoId: String
    public var title: String
    public var channelId: String
    public var channelName: String
    public var thumbnailURLString: String?
    public var durationSeconds: Int
    public var addedAt: Date
    public var sortOrder: Int
    public var playlist: LocalPlaylist?

    public init(
        id: UUID = UUID(),
        videoId: String,
        title: String,
        channelId: String = "",
        channelName: String,
        thumbnailURLString: String? = nil,
        durationSeconds: Int = 0,
        addedAt: Date = Date(),
        sortOrder: Int = 0,
        playlist: LocalPlaylist? = nil
    ) {
        self.id = id
        self.videoId = videoId
        self.title = title
        self.channelId = channelId
        self.channelName = channelName
        self.thumbnailURLString = thumbnailURLString
        self.durationSeconds = durationSeconds
        self.addedAt = addedAt
        self.sortOrder = sortOrder
        self.playlist = playlist
    }

    public var videoSummary: VideoSummary {
        VideoSummary(
            id: videoId,
            title: title,
            channelId: channelId,
            channelName: channelName,
            thumbnailURL: thumbnailURLString.flatMap(URL.init(string:))
                ?? URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg"),
            durationSeconds: durationSeconds > 0 ? durationSeconds : nil
        )
    }
}

public enum DownloadedMediaKind: String, Codable, Sendable {
    case video
    case audio
}

@Model
public final class DownloadedItem {
    @Attribute(.unique) public var videoId: String
    public var title: String
    public var channelId: String
    public var channelName: String
    public var durationSeconds: Int
    /// `~/...` from the home folder, or, for older downloads, a path in Application Support.
    /// Never absolute: the container moves when the app is updated.
    public var localRelativePath: String
    public var mediaKindRaw: String
    public var qualityLabel: String
    public var fileSizeBytes: Int64
    @Attribute(.externalStorage) public var thumbnailData: Data?
    public var downloadedAt: Date
    /// An encoded `OfflineDetails`; nil for downloads made before chapters and segments were saved.
    @Attribute(.externalStorage) public var detailsData: Data?

    public init(
        videoId: String,
        title: String,
        channelId: String,
        channelName: String,
        durationSeconds: Int,
        localRelativePath: String,
        mediaKind: DownloadedMediaKind,
        qualityLabel: String,
        fileSizeBytes: Int64,
        thumbnailData: Data? = nil,
        downloadedAt: Date = Date(),
        details: OfflineDetails? = nil
    ) {
        self.videoId = videoId
        self.title = title
        self.channelId = channelId
        self.channelName = channelName
        self.durationSeconds = durationSeconds
        self.localRelativePath = localRelativePath
        self.mediaKindRaw = mediaKind.rawValue
        self.qualityLabel = qualityLabel
        self.fileSizeBytes = fileSizeBytes
        self.thumbnailData = thumbnailData
        self.downloadedAt = downloadedAt
        self.detailsData = details.flatMap { try? JSONEncoder().encode($0.forSaving) }
    }

    public var details: OfflineDetails {
        get {
            detailsData.flatMap { try? JSONDecoder().decode(OfflineDetails.self, from: $0) }
                ?? OfflineDetails(video: VideoDetails(
                    id: videoId,
                    title: title,
                    channelId: channelId,
                    channelName: channelName,
                    thumbnailURL: URL(string: "https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg"),
                    durationSeconds: durationSeconds
                ))
        }
        set { detailsData = try? JSONEncoder().encode(newValue.forSaving) }
    }

    public var mediaKind: DownloadedMediaKind {
        DownloadedMediaKind(rawValue: mediaKindRaw) ?? .video
    }

    public var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    private static let appSupportURL: URL? = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first

    public var localFileURL: URL? {
        Self.fileURL(forStoredPath: localRelativePath)
    }

    static func fileURL(forStoredPath path: String) -> URL? {
        if path.hasPrefix("~/") {
            return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(String(path.dropFirst(2)))
        }
        return appSupportURL?.appendingPathComponent(path)
    }

    /// The `~/...` form of a file in the app's container; nil outside of it.
    static func storedPath(for url: URL) -> String? {
        // Looks for the container's own folder rather than a prefix: iOS gives the same place
        // as `/var/...`, `/private/var/...` or, for HLS downloads, `/.nofollow/...`.
        let container = "/" + URL(fileURLWithPath: NSHomeDirectory()).lastPathComponent + "/"
        guard let range = url.path.range(of: container) else { return nil }
        return "~/" + url.path[range.upperBound...]
    }
}
