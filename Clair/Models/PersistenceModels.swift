import Foundation
import SwiftData
import ClairCore

@Model
final class SubscribedChannel {
    @Attribute(.unique) var channelId: String
    var name: String
    var handle: String?
    var avatarURLString: String?
    var subscribedAt: Date

    init(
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

    var avatarURL: URL? {
        avatarURLString.flatMap(URL.init(string:))
    }
}

@Model
final class WatchHistoryEntry {
    @Attribute(.unique) var videoId: String
    var title: String
    var channelId: String
    var channelName: String
    var thumbnailURLString: String?
    var durationSeconds: Int
    var watchedSeconds: Double
    var lastWatchedAt: Date

    init(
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

    var progress: Double {
        guard durationSeconds > 0 else { return 0 }
        return min(1.0, max(0.0, watchedSeconds / Double(durationSeconds)))
    }

    var thumbnailURL: URL? {
        thumbnailURLString.flatMap(URL.init(string:)) ?? VideoSummary.defaultThumbnailURL(videoId: videoId)
    }

    var videoSummary: VideoSummary {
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
final class LocalPlaylist {
    @Attribute(.unique) var id: UUID
    var name: String
    var isSystemWatchLater: Bool
    var createdAt: Date
    @Relationship(deleteRule: .cascade, inverse: \PlaylistItem.playlist)
    var items: [PlaylistItem]

    init(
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

    var sortedItems: [PlaylistItem] {
        // Items added on two devices before they synced can share a sortOrder.
        items.sorted { ($0.sortOrder, $0.addedAt) < ($1.sortOrder, $1.addedAt) }
    }

    func contains(videoId: String) -> Bool { items.contains { $0.videoId == videoId } }

    /// Adds the video, or removes it if it's already there.
    func toggle(_ video: VideoSummary, in context: ModelContext) {
        let existing = items.filter { $0.videoId == video.id }
        if existing.isEmpty {
            items.append(PlaylistItem(
                videoId: video.id,
                title: video.title,
                channelId: video.channelId,
                channelName: video.channelName,
                thumbnailURLString: video.bestThumbnailURL?.absoluteString,
                durationSeconds: video.durationSeconds ?? 0,
                // Not `items.count`: after deletions that can be lower than an existing item's order.
                sortOrder: (items.map(\.sortOrder).max() ?? -1) + 1,
                playlist: self
            ))
        } else {
            items.removeAll { $0.videoId == video.id }
            existing.forEach(context.delete)
        }
        try? context.save()
    }
}

@Model
final class PlaylistItem {
    @Attribute(.unique) var id: UUID
    var videoId: String
    var title: String
    var channelId: String
    var channelName: String
    var thumbnailURLString: String?
    var durationSeconds: Int
    var addedAt: Date
    var sortOrder: Int
    var playlist: LocalPlaylist?

    init(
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

    var videoSummary: VideoSummary {
        VideoSummary(
            id: videoId,
            title: title,
            channelId: channelId,
            channelName: channelName,
            thumbnailURL: thumbnailURLString.flatMap(URL.init(string:)) ?? VideoSummary.defaultThumbnailURL(videoId: videoId),
            durationSeconds: durationSeconds > 0 ? durationSeconds : nil
        )
    }
}

enum DownloadedMediaKind: String, Codable, Sendable {
    case video
    case audio
}

@Model
final class DownloadedItem {
    @Attribute(.unique) var videoId: String
    var title: String
    var channelId: String
    var channelName: String
    var durationSeconds: Int
    /// `~/...` from the home folder, or, for older downloads, a path in Application Support.
    /// Never absolute: the container moves when the app is updated.
    var localRelativePath: String
    var mediaKindRaw: String
    var qualityLabel: String
    var fileSizeBytes: Int64
    @Attribute(.externalStorage) var thumbnailData: Data?
    var downloadedAt: Date
    /// An encoded `OfflineDetails`; nil for downloads made before chapters and segments were saved.
    @Attribute(.externalStorage) var detailsData: Data?

    init(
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

    var details: OfflineDetails {
        get {
            detailsData.flatMap { try? JSONDecoder().decode(OfflineDetails.self, from: $0) }
                ?? OfflineDetails(video: VideoDetails(
                    id: videoId,
                    title: title,
                    channelId: channelId,
                    channelName: channelName,
                    thumbnailURL: VideoSummary.defaultThumbnailURL(videoId: videoId),
                    durationSeconds: durationSeconds
                ))
        }
        set { detailsData = try? JSONEncoder().encode(newValue.forSaving) }
    }

    var mediaKind: DownloadedMediaKind {
        DownloadedMediaKind(rawValue: mediaKindRaw) ?? .video
    }

    var formattedSize: String {
        ByteCountFormatter.string(fromByteCount: fileSizeBytes, countStyle: .file)
    }

    var localFileURL: URL { Self.fileURL(forStoredPath: localRelativePath) }

    static func fileURL(forStoredPath path: String) -> URL {
        path.hasPrefix("~/")
            ? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent(String(path.dropFirst(2)))
            : URL.applicationSupportDirectory.appendingPathComponent(path)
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
