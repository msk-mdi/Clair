import Foundation

/// A record that can be merged between devices: the most recently modified copy wins.
public protocol SyncRecord: Codable, Sendable, Equatable {
    var key: String { get }
    var modifiedAt: Date { get }
    /// Fills in optional details this copy lacks from an older copy of the same record.
    func fillingGaps(from older: Self) -> Self
}

public extension SyncRecord {
    func fillingGaps(from older: Self) -> Self { self }
}

public struct SyncedHistoryEntry: SyncRecord {
    public var videoId: String
    public var title: String
    public var channelId: String
    public var channelName: String
    public var thumbnailURL: String?
    public var durationSeconds: Int
    public var watchedSeconds: Double
    public var lastWatchedAt: Date

    public var key: String { videoId }
    public var modifiedAt: Date { lastWatchedAt }

    public init(videoId: String, title: String, channelId: String, channelName: String, thumbnailURL: String?, durationSeconds: Int, watchedSeconds: Double, lastWatchedAt: Date) {
        self.videoId = videoId
        self.title = title
        self.channelId = channelId
        self.channelName = channelName
        self.thumbnailURL = thumbnailURL
        self.durationSeconds = durationSeconds
        self.watchedSeconds = watchedSeconds
        self.lastWatchedAt = lastWatchedAt
    }
}

public struct SyncedSubscription: SyncRecord {
    public var channelId: String
    public var name: String
    public var handle: String?
    public var avatarURL: String?
    public var subscribedAt: Date

    public var key: String { channelId }
    public var modifiedAt: Date { subscribedAt }

    public init(channelId: String, name: String, handle: String?, avatarURL: String?, subscribedAt: Date) {
        self.channelId = channelId
        self.name = name
        self.handle = handle
        self.avatarURL = avatarURL
        self.subscribedAt = subscribedAt
    }

    public func fillingGaps(from older: SyncedSubscription) -> SyncedSubscription {
        var copy = self
        copy.handle = handle ?? older.handle
        copy.avatarURL = avatarURL ?? older.avatarURL
        return copy
    }
}

public struct SyncedPlaylist: SyncRecord {
    /// Every device creates its own Watch Later with a random ID, so they all share this key.
    public static let watchLaterKey = "watch-later"

    public var key: String
    public var name: String
    public var createdAt: Date

    public var modifiedAt: Date { createdAt }

    public init(key: String, name: String, createdAt: Date) {
        self.key = key
        self.name = name
        self.createdAt = createdAt
    }
}

public struct SyncedPlaylistItem: SyncRecord {
    public var playlistKey: String
    public var videoId: String
    public var title: String
    public var channelId: String
    public var channelName: String
    public var thumbnailURL: String?
    public var durationSeconds: Int
    public var addedAt: Date
    public var sortOrder: Int

    public var key: String { "\(playlistKey)/\(videoId)" }
    public var modifiedAt: Date { addedAt }

    public init(playlistKey: String, videoId: String, title: String, channelId: String, channelName: String, thumbnailURL: String?, durationSeconds: Int, addedAt: Date, sortOrder: Int) {
        self.playlistKey = playlistKey
        self.videoId = videoId
        self.title = title
        self.channelId = channelId
        self.channelName = channelName
        self.thumbnailURL = thumbnailURL
        self.durationSeconds = durationSeconds
        self.addedAt = addedAt
        self.sortOrder = sortOrder
    }
}

/// One app setting. Merged one by one, so devices can change different settings between two syncs.
public struct SyncedSetting: SyncRecord {
    public var key: String
    public var value: String
    public var modifiedAt: Date

    public init(key: String, value: String, modifiedAt: Date) {
        self.key = key
        self.value = value
        self.modifiedAt = modifiedAt
    }

    /// Settings chosen before they were synced have no real date: without a rule for ties,
    /// each device would keep its own value.
    public func fillingGaps(from older: SyncedSetting) -> SyncedSetting {
        older.modifiedAt == modifiedAt && older.value > value ? older : self
    }
}

/// Live records plus the dates of deleted ones, so a deletion isn't undone by another device's copy.
/// Deletion dates are kept forever: a retired device's file can stay in the folder indefinitely.
public struct SyncCollection<Record: SyncRecord>: Codable, Sendable, Equatable {
    public private(set) var live: [String: Record]
    public private(set) var deleted: [String: Date]

    public init(_ records: [Record] = []) {
        live = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: Self.newest)
        deleted = [:]
    }

    private static func newest(_ a: Record, _ b: Record) -> Record {
        a.modifiedAt >= b.modifiedAt ? a.fillingGaps(from: b) : b.fillingGaps(from: a)
    }

    public func merged(with other: SyncCollection) -> SyncCollection {
        let deletions = deleted.merging(other.deleted, uniquingKeysWith: max)
        var result = SyncCollection()
        result.live = live.merging(other.live, uniquingKeysWith: Self.newest).filter { key, record in
            deletions[key].map { record.modifiedAt > $0 } ?? true
        }
        result.deleted = deletions.filter { result.live[$0.key] == nil }
        return result
    }

    /// Treats every record that was live at the last sync and is now missing as deleted.
    func recordingDeletions(since base: SyncCollection, now: Date) -> SyncCollection {
        var result = self
        result.deleted = base.deleted
        for (key, record) in base.live where live[key] == nil {
            result.deleted[key] = max(now, record.modifiedAt)
        }
        return result
    }
}

/// The library as one device sees it. Each device writes one of these to the sync folder.
public struct SyncDocument: Codable, Sendable, Equatable {
    public static let currentVersion = 1

    public var version = SyncDocument.currentVersion
    public var deviceId: String
    public var deviceName: String
    public var savedAt: Date
    public var history: SyncCollection<SyncedHistoryEntry>
    public var subscriptions: SyncCollection<SyncedSubscription>
    public var playlists: SyncCollection<SyncedPlaylist>
    public var playlistItems: SyncCollection<SyncedPlaylistItem>
    /// nil in files written by versions that didn't sync settings.
    public var settings: SyncCollection<SyncedSetting>?

    public init(
        deviceId: String,
        deviceName: String,
        savedAt: Date = Date(),
        history: [SyncedHistoryEntry] = [],
        subscriptions: [SyncedSubscription] = [],
        playlists: [SyncedPlaylist] = [],
        playlistItems: [SyncedPlaylistItem] = [],
        settings: [SyncedSetting]? = nil
    ) {
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.savedAt = savedAt
        self.history = SyncCollection(history)
        self.subscriptions = SyncCollection(subscriptions)
        self.playlists = SyncCollection(playlists)
        self.playlistItems = SyncCollection(playlistItems)
        self.settings = settings.map { SyncCollection($0) }
    }

    /// Adds deletions made on this device since `base`, the result of its previous sync.
    /// Not for settings: they are never deleted, and one missing here comes from a newer version of Clair.
    public func recordingDeletions(since base: SyncDocument?, now: Date = Date()) -> SyncDocument {
        guard let base else { return self }
        var result = self
        result.history = history.recordingDeletions(since: base.history, now: now)
        result.subscriptions = subscriptions.recordingDeletions(since: base.subscriptions, now: now)
        result.playlists = playlists.recordingDeletions(since: base.playlists, now: now)
        result.playlistItems = playlistItems.recordingDeletions(since: base.playlistItems, now: now)
        return result
    }

    /// Combines the records of both documents and keeps this document's device details.
    public func merged(with other: SyncDocument) -> SyncDocument {
        var result = self
        result.history = history.merged(with: other.history)
        result.subscriptions = subscriptions.merged(with: other.subscriptions)
        result.playlists = playlists.merged(with: other.playlists)
        result.playlistItems = playlistItems.merged(with: other.playlistItems)
        if let theirs = other.settings { result.settings = settings?.merged(with: theirs) ?? theirs }
        return result
    }

    public func hasSameRecords(as other: SyncDocument) -> Bool {
        history == other.history && subscriptions == other.subscriptions
            && playlists == other.playlists && playlistItems == other.playlistItems
            && settings == other.settings
    }
}
