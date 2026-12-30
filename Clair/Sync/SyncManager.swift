import SwiftUI
import SwiftData
import OSLog
import ClairCore

/// Syncs history, subscriptions, playlists and settings through a folder the user picks, usually in iCloud Drive.
/// Access comes from the Files picker, so no iCloud entitlement (paid developer account) is needed.
@MainActor
@Observable
public final class SyncManager {
    public private(set) var folderName: String?
    public private(set) var isSyncing = false
    public private(set) var lastSyncedAt: Date?
    /// Names of the other devices found in the folder at the last sync.
    public private(set) var otherDevices: [String] = []
    /// A problem or a pending download to show in Settings.
    public private(set) var statusMessage: String?

    public var isEnabled: Bool { folderName != nil }

    private let context: ModelContext
    private let settings: AppSettings
    private let defaults: UserDefaults
    private let logger = Logger(subsystem: "com.clair.Clair", category: "Sync")
    private var bookmark: Data?
    private var needsAnotherSync = false
    private var retryTask: Task<Void, Never>?
    private var retriesLeft = 0

    private enum Keys {
        static let bookmark = "clair.sync.folderBookmark"
        static let folderName = "clair.sync.folderName"
        static let deviceId = "clair.sync.deviceId"
        static let lastSyncedAt = "clair.sync.lastSyncedAt"
    }

    private enum SyncError: LocalizedError {
        case folderUnavailable

        var errorDescription: String? {
            "Clair can't open the sync folder. Choose it again."
        }
    }

    public init(context: ModelContext, settings: AppSettings, defaults: UserDefaults = .standard) {
        self.context = context
        self.settings = settings
        self.defaults = defaults
        bookmark = defaults.data(forKey: Keys.bookmark)
        folderName = bookmark == nil ? nil : defaults.string(forKey: Keys.folderName) ?? "Folder"
        lastSyncedAt = defaults.object(forKey: Keys.lastSyncedAt) as? Date
    }

    // MARK: - Setup

    public func chooseFolder(_ url: URL) {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try url.bookmarkData()
            bookmark = data
            folderName = url.lastPathComponent
            defaults.set(data, forKey: Keys.bookmark)
            defaults.set(url.lastPathComponent, forKey: Keys.folderName)
            sync()
        } catch {
            statusMessage = error.localizedDescription
        }
    }

    /// Stops syncing on this device. Its library and the files in the folder are kept.
    public func turnOff() {
        retryTask?.cancel()
        bookmark = nil
        folderName = nil
        lastSyncedAt = nil
        otherDevices = []
        statusMessage = nil
        for key in [Keys.bookmark, Keys.folderName, Keys.lastSyncedAt] { defaults.removeObject(forKey: key) }
        // Without it, items removed while sync is off aren't taken for deletions if it's turned on again.
        if let url = Self.baseURL { try? FileManager.default.removeItem(at: url) }
    }

    // MARK: - Sync

    public func sync() {
        retriesLeft = 3
        start(downloadTimeout: 8)
    }

    /// Syncs as the app leaves the foreground, asking iOS for the time to finish.
    public func syncInBackground() {
        guard isEnabled else { return }
        retryTask?.cancel()
        retriesLeft = 0
        let background = BackgroundTask()
        let end: @MainActor @Sendable () -> Void = { background.end() }
        background.id = UIApplication.shared.beginBackgroundTask(withName: "Library sync", expirationHandler: end)
        start(downloadTimeout: 3, completion: end)
    }

    @MainActor
    private final class BackgroundTask {
        var id = UIBackgroundTaskIdentifier.invalid

        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }

    private func start(downloadTimeout: TimeInterval, completion: (() -> Void)? = nil) {
        guard isEnabled else { completion?(); return }
        retryTask?.cancel()
        if isSyncing {
            needsAnotherSync = true
            if let completion {
                Task {
                    while isSyncing { try? await Task.sleep(for: .milliseconds(200)) }
                    completion()
                }
            }
            return
        }
        isSyncing = true
        Task {
            repeat {
                needsAnotherSync = false
                await runOnce(downloadTimeout: downloadTimeout)
            } while needsAnotherSync && isEnabled
            isSyncing = false
            completion?()
        }
    }

    private func runOnce(downloadTimeout: TimeInterval) async {
        guard let activeBookmark = bookmark else { return }
        do {
            let folderURL = try resolveFolder(activeBookmark)
            guard folderURL.startAccessingSecurityScopedResource() else { throw SyncError.folderUnavailable }
            defer { folderURL.stopAccessingSecurityScopedResource() }

            let currentBookmark = bookmark
            let folder = SyncFolder(url: folderURL)
            let contents = try await folder.read(timeout: downloadTimeout)
            let base = await Task.detached(priority: .userInitiated) { Self.loadBase() }.value
            // Sync was turned off or moved to another folder while reading the folder or the base.
            guard bookmark == currentBookmark else { return }

            // From here to saving the base there is no suspension, so the library can't change midway.
            let local = try captureLibrary().recordingDeletions(since: base)
            var merged = contents.documents.reduce(local) { $0.merged(with: $1) }
            try apply(merged, over: local)
            if base.map({ !$0.hasSameRecords(as: merged) }) ?? true { try Self.saveBase(merged) }

            let ownFile = contents.documents.first { $0.deviceId == merged.deviceId }
            if ownFile.map({ !$0.hasSameRecords(as: merged) }) ?? true {
                merged.savedAt = Date()
                let document = merged
                try await Task.detached(priority: .utility) { try folder.write(document) }.value
                guard bookmark == currentBookmark else { return }
            }

            otherDevices = contents.documents.filter { $0.deviceId != merged.deviceId }.map(\.deviceName).sorted()
            lastSyncedAt = Date()
            defaults.set(lastSyncedAt, forKey: Keys.lastSyncedAt)
            report(contents)
            logger.info("Synced \(contents.documents.count) files, \(contents.pendingCount) pending, \(contents.unreadableCount) unreadable")
        } catch {
            logger.error("Sync failed: \(error)")
            if isEnabled { statusMessage = error.localizedDescription }
        }
    }

    private func report(_ contents: SyncFolder.Contents) {
        if contents.unreadableCount > 0 {
            statusMessage = "Some sync files couldn't be read. Update Clair on all your devices."
        } else if contents.pendingCount > 0 {
            statusMessage = "Waiting for iCloud to download changes from another device."
        } else {
            statusMessage = nil
        }
        guard contents.pendingCount > 0, retriesLeft > 0 else { return }
        retriesLeft -= 1
        retryTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(20))
            guard !Task.isCancelled else { return }
            self?.start(downloadTimeout: 8)
        }
    }

    private func resolveFolder(_ data: Data) throws -> URL {
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: data, bookmarkDataIsStale: &isStale) else {
            throw SyncError.folderUnavailable
        }
        if isStale, url.startAccessingSecurityScopedResource() {
            defer { url.stopAccessingSecurityScopedResource() }
            if let fresh = try? url.bookmarkData() {
                bookmark = fresh
                defaults.set(fresh, forKey: Keys.bookmark)
            }
        }
        return url
    }

    private var deviceId: String {
        if let id = defaults.string(forKey: Keys.deviceId) { return id }
        let id = UUID().uuidString
        defaults.set(id, forKey: Keys.deviceId)
        return id
    }

    // MARK: - Last sync result

    /// The library as of this device's last sync. Whatever is missing since then was deleted here.
    private nonisolated static var baseURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("ClairSyncBase.json")
    }

    private nonisolated static func loadBase() -> SyncDocument? {
        guard let url = baseURL, let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SyncDocument.self, from: data)
    }

    private static func saveBase(_ document: SyncDocument) throws {
        guard let url = baseURL else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(document).write(to: url, options: .atomic)
    }

    // MARK: - SwiftData

    private static func key(for playlist: LocalPlaylist) -> String {
        playlist.isSystemWatchLater ? SyncedPlaylist.watchLaterKey : playlist.id.uuidString
    }

    private static func record(for entry: WatchHistoryEntry) -> SyncedHistoryEntry {
        SyncedHistoryEntry(
            videoId: entry.videoId, title: entry.title, channelId: entry.channelId, channelName: entry.channelName,
            thumbnailURL: entry.thumbnailURLString, durationSeconds: entry.durationSeconds,
            watchedSeconds: entry.watchedSeconds, lastWatchedAt: entry.lastWatchedAt
        )
    }

    private static func record(for channel: SubscribedChannel) -> SyncedSubscription {
        SyncedSubscription(
            channelId: channel.channelId, name: channel.name, handle: channel.handle,
            avatarURL: channel.avatarURLString, subscribedAt: channel.subscribedAt
        )
    }

    private static func record(for item: PlaylistItem, playlistKey: String) -> SyncedPlaylistItem {
        SyncedPlaylistItem(
            playlistKey: playlistKey, videoId: item.videoId, title: item.title, channelId: item.channelId,
            channelName: item.channelName, thumbnailURL: item.thumbnailURLString,
            durationSeconds: item.durationSeconds, addedAt: item.addedAt, sortOrder: item.sortOrder
        )
    }

    private func captureLibrary() throws -> SyncDocument {
        let playlists = try context.fetch(FetchDescriptor<LocalPlaylist>())
        return SyncDocument(
            deviceId: deviceId,
            deviceName: UIDevice.current.name,
            history: try context.fetch(FetchDescriptor<WatchHistoryEntry>()).map(Self.record),
            subscriptions: try context.fetch(FetchDescriptor<SubscribedChannel>()).map(Self.record),
            playlists: playlists.map { SyncedPlaylist(key: Self.key(for: $0), name: $0.name, createdAt: $0.createdAt) },
            playlistItems: playlists.flatMap { playlist in
                playlist.items.map { Self.record(for: $0, playlistKey: Self.key(for: playlist)) }
            },
            settings: settings.syncRecords
        )
    }

    /// `local` is the library as just captured: only the parts that differ from it are fetched and updated.
    private func apply(_ document: SyncDocument, over local: SyncDocument) throws {
        do {
            if document.history.live != local.history.live {
                try applyHistory(document.history.live)
            }
            if document.subscriptions.live != local.subscriptions.live {
                try applySubscriptions(document.subscriptions.live)
            }
            // The count differs when a playlist holds the same video twice: applying removes the duplicate.
            let itemCount = try context.fetchCount(FetchDescriptor<PlaylistItem>())
            if document.playlists.live != local.playlists.live
                || document.playlistItems.live != local.playlistItems.live
                || itemCount != local.playlistItems.live.count {
                try applyPlaylists(document.playlists.live, items: document.playlistItems.live)
            }
            if context.hasChanges { try context.save() }
        } catch {
            context.rollback()
            throw error
        }
        if let records = document.settings?.live { settings.apply(records) }
    }

    private func applyHistory(_ records: [String: SyncedHistoryEntry]) throws {
        var remaining = records
        for entry in try context.fetch(FetchDescriptor<WatchHistoryEntry>()) {
            guard let record = remaining.removeValue(forKey: entry.videoId) else {
                context.delete(entry)
                continue
            }
            guard record != Self.record(for: entry) else { continue }
            entry.title = record.title
            entry.channelId = record.channelId
            entry.channelName = record.channelName
            entry.thumbnailURLString = record.thumbnailURL
            entry.durationSeconds = record.durationSeconds
            entry.watchedSeconds = record.watchedSeconds
            entry.lastWatchedAt = record.lastWatchedAt
        }
        for record in remaining.values {
            context.insert(WatchHistoryEntry(
                videoId: record.videoId, title: record.title, channelId: record.channelId,
                channelName: record.channelName, thumbnailURLString: record.thumbnailURL,
                durationSeconds: record.durationSeconds, watchedSeconds: record.watchedSeconds,
                lastWatchedAt: record.lastWatchedAt
            ))
        }
    }

    private func applySubscriptions(_ records: [String: SyncedSubscription]) throws {
        var remaining = records
        for channel in try context.fetch(FetchDescriptor<SubscribedChannel>()) {
            guard let record = remaining.removeValue(forKey: channel.channelId) else {
                context.delete(channel)
                continue
            }
            guard record != Self.record(for: channel) else { continue }
            channel.name = record.name
            channel.handle = record.handle
            channel.avatarURLString = record.avatarURL
            channel.subscribedAt = record.subscribedAt
        }
        for record in remaining.values {
            context.insert(SubscribedChannel(
                channelId: record.channelId, name: record.name, handle: record.handle,
                avatarURLString: record.avatarURL, subscribedAt: record.subscribedAt
            ))
        }
    }

    private func applyPlaylists(_ records: [String: SyncedPlaylist], items: [String: SyncedPlaylistItem]) throws {
        var playlists: [String: LocalPlaylist] = [:]
        for playlist in try context.fetch(FetchDescriptor<LocalPlaylist>()) {
            let key = Self.key(for: playlist)
            guard let record = records[key] else {
                if !playlist.isSystemWatchLater { context.delete(playlist) }
                continue
            }
            if playlist.name != record.name { playlist.name = record.name }
            if playlist.createdAt != record.createdAt { playlist.createdAt = record.createdAt }
            playlists[key] = playlist
        }
        for (key, record) in records where playlists[key] == nil {
            let isWatchLater = key == SyncedPlaylist.watchLaterKey
            guard isWatchLater || UUID(uuidString: key) != nil else { continue }
            let playlist = LocalPlaylist(
                id: UUID(uuidString: key) ?? UUID(), name: record.name,
                isSystemWatchLater: isWatchLater, createdAt: record.createdAt
            )
            context.insert(playlist)
            playlists[key] = playlist
        }

        // Changing `items` rewrites the whole relationship, so each playlist is changed once, not once per item.
        var remaining = items
        for (playlistKey, playlist) in playlists {
            var removed: [PlaylistItem] = []
            for item in playlist.items {
                guard let record = remaining.removeValue(forKey: "\(playlistKey)/\(item.videoId)") else {
                    removed.append(item)
                    continue
                }
                guard record != Self.record(for: item, playlistKey: playlistKey) else { continue }
                item.title = record.title
                item.channelId = record.channelId
                item.channelName = record.channelName
                item.thumbnailURLString = record.thumbnailURL
                item.durationSeconds = record.durationSeconds
                item.addedAt = record.addedAt
                item.sortOrder = record.sortOrder
            }
            if !removed.isEmpty {
                let ids = Set(removed.map(\.id))
                playlist.items.removeAll { ids.contains($0.id) }
                removed.forEach(context.delete)
            }
        }
        // Items whose playlist was deleted on another device have no playlist here and are dropped.
        for (playlistKey, records) in Dictionary(grouping: remaining.values, by: \.playlistKey) {
            guard let playlist = playlists[playlistKey] else { continue }
            playlist.items.append(contentsOf: records.map { record in
                PlaylistItem(
                    videoId: record.videoId, title: record.title, channelId: record.channelId,
                    channelName: record.channelName, thumbnailURLString: record.thumbnailURL,
                    durationSeconds: record.durationSeconds, addedAt: record.addedAt,
                    sortOrder: record.sortOrder
                )
            })
        }
    }
}
