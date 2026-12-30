import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import ClairCore

public struct LibraryView: View {
    @Environment(PlayerEngine.self) private var engine
    @Environment(\.modelContext) private var modelContext

    @Query(Self.recentHistory) private var history: [WatchHistoryEntry]
    @Query(sort: \DownloadedItem.downloadedAt, order: .reverse) private var downloadedItems: [DownloadedItem]
    @Query(sort: \LocalPlaylist.createdAt) private var playlists: [LocalPlaylist]
    @Query(sort: \SubscribedChannel.name) private var subscriptions: [SubscribedChannel]

    @State private var showImporter = false
    @State private var importAlertMessage: String?
    @State private var showNewPlaylistAlert = false
    @State private var newPlaylistName = ""

    private static var recentHistory: FetchDescriptor<WatchHistoryEntry> {
        var descriptor = FetchDescriptor<WatchHistoryEntry>(sortBy: [SortDescriptor(\.lastWatchedAt, order: .reverse)])
        descriptor.fetchLimit = 10
        return descriptor
    }

    public init() {}

    public var body: some View {
        NavigationStack {
            List {
                // Watch History Carousel
                Section {
                    if history.isEmpty {
                        Text("Videos you watch will appear here.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    } else {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 12) {
                                ForEach(history) { entry in
                                    Button {
                                        engine.play(video: entry.videoSummary, expand: true)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 5) {
                                            ZStack(alignment: .bottom) {
                                                CachedAsyncImage(url: entry.thumbnailURL, targetPixelSize: 468) {
                                                    Color.secondary.opacity(0.2)
                                                }
                                                .frame(width: 156, height: 88)
                                                .clipped()

                                                if entry.progress > 0.02 {
                                                    ZStack(alignment: .leading) {
                                                        Rectangle().fill(.black.opacity(0.45))
                                                        Rectangle()
                                                            .fill(.red)
                                                            .scaleEffect(x: min(1, max(0, entry.progress)), y: 1, anchor: .leading)
                                                    }
                                                    .frame(height: 3)
                                                }
                                            }
                                            .frame(width: 156, height: 88)
                                            .clipShape(RoundedRectangle(cornerRadius: 8))

                                            Text(entry.title)
                                                .font(.caption.weight(.semibold))
                                                .lineLimit(2)
                                                .foregroundStyle(.primary)
                                            Text(entry.channelName)
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                                .lineLimit(1)
                                        }
                                        .frame(width: 156)
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                        .listRowInsets(EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16))
                    }
                } header: {
                    HStack {
                        Text("Watch History")
                        Spacer()
                        if !history.isEmpty {
                            NavigationLink("See All") {
                                WatchHistoryListView()
                            }
                            .font(.caption)
                        }
                    }
                }

                // Offline Downloads
                Section {
                    NavigationLink {
                        DownloadsListView()
                    } label: {
                        HStack {
                            Label("Offline Downloads", systemImage: "arrow.down.circle.fill")
                            Spacer()
                            let totalBytes = DownloadManager.totalStorageBytes(for: downloadedItems)
                            Text("\(downloadedItems.count) • \(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                // Playlists
                Section {
                    ForEach(playlists) { playlist in
                        NavigationLink {
                            PlaylistDetailView(playlist: playlist)
                        } label: {
                            HStack {
                                Label(playlist.name, systemImage: playlist.isSystemWatchLater ? "clock.fill" : "music.note.list")
                                Spacer()
                                Text("\(playlist.items.count)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onDelete { offsets in
                        for idx in offsets {
                            let pl = playlists[idx]
                            if !pl.isSystemWatchLater {
                                modelContext.delete(pl)
                            }
                        }
                        try? modelContext.save()
                    }
                } header: {
                    HStack {
                        Text("Playlists")
                        Spacer()
                        Button {
                            showNewPlaylistAlert = true
                        } label: {
                            Label("New", systemImage: "plus")
                                .font(.caption)
                        }
                    }
                }

                // Subscriptions + Takeout Import
                Section {
                    NavigationLink {
                        SubscriptionsListView(onImportTap: { showImporter = true })
                    } label: {
                        HStack {
                            Label("Subscribed Channels", systemImage: "person.2.fill")
                            Spacer()
                            Text("\(subscriptions.count)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Button {
                        showImporter = true
                    } label: {
                        Label("Import Subscriptions (Takeout CSV / OPML)", systemImage: "square.and.arrow.down")
                    }
                } header: {
                    Text("Subscriptions")
                }
            }
            .navigationTitle("Library")
            .playerChannelDestination()
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.commaSeparatedText, .xml, .plainText],
                allowsMultipleSelection: false
            ) { result in
                handleImport(result)
            }
            .alert("Import Complete", isPresented: Binding(
                get: { importAlertMessage != nil },
                set: { if !$0 { importAlertMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importAlertMessage ?? "")
            }
            .alert("New Playlist", isPresented: $showNewPlaylistAlert) {
                TextField("Playlist name", text: $newPlaylistName)
                Button("Cancel", role: .cancel) { newPlaylistName = "" }
                Button("Create") {
                    let trimmed = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        modelContext.insert(LocalPlaylist(name: trimmed))
                        try? modelContext.save()
                    }
                    newPlaylistName = ""
                }
            }
        }
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let existingIDs = Set(subscriptions.map(\.channelId))
            Task {
                let parsed: [ImportedChannel]? = await Task.detached(priority: .userInitiated) {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    return TakeoutImporter.parse(data: data)
                }.value

                guard let imported = parsed else {
                    importAlertMessage = "Could not read the selected file."
                    return
                }
                var addedCount = 0
                for ch in imported where !existingIDs.contains(ch.id) {
                    modelContext.insert(SubscribedChannel(channelId: ch.id, name: ch.name))
                    addedCount += 1
                }
                try? modelContext.save()
                let skipped = imported.count - addedCount
                importAlertMessage = "Imported \(addedCount) channel\(addedCount == 1 ? "" : "s") (\(skipped) already subscribed)."
            }
        case .failure(let error):
            importAlertMessage = "Import failed: \(error.localizedDescription)"
        }
    }
}

struct WatchHistoryListView: View {
    @Environment(PlayerEngine.self) private var engine
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \WatchHistoryEntry.lastWatchedAt, order: .reverse) private var history: [WatchHistoryEntry]
    @State private var confirmClear = false

    var body: some View {
        List {
            ForEach(history) { entry in
                Button {
                    engine.play(video: entry.videoSummary, expand: true)
                } label: {
                    HStack(spacing: 12) {
                        CachedAsyncImage(url: entry.thumbnailURL, targetPixelSize: 336) {
                            Color.secondary.opacity(0.2)
                        }
                        .frame(width: 112, height: 63)
                        .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 4) {
                            Text(entry.title)
                                .font(.subheadline.weight(.semibold))
                                .lineLimit(2)
                                .foregroundStyle(.primary)
                            Text(entry.channelName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            ProgressView(value: entry.progress)
                                .tint(.red)
                        }
                    }
                }
            }
            .onDelete { offsets in
                for idx in offsets { modelContext.delete(history[idx]) }
                try? modelContext.save()
            }
        }
        .navigationTitle("Watch History")
        .playerChannelDestination()
        .toolbar {
            if !history.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear", role: .destructive) { confirmClear = true }
                        .confirmationDialog("Clear your watch history?", isPresented: $confirmClear, titleVisibility: .visible) {
                            Button("Clear Watch History", role: .destructive) {
                                for entry in history { modelContext.delete(entry) }
                                try? modelContext.save()
                            }
                        } message: {
                            Text("If sync is on, it is cleared on your other devices too.")
                        }
                }
            }
        }
    }
}

/// Reads and decodes the saved image outside of the list's own updates, off the main thread for the decoding.
private struct DownloadThumbnail: View {
    let item: DownloadedItem
    @State private var image: UIImage?

    private static let pixelSize: CGFloat = 288

    var body: some View {
        let key = "dl-\(item.videoId)"
        Group {
            if let shown = image ?? ImageCache.shared.cachedImage(forKey: key, targetPixelSize: Self.pixelSize) {
                Image(uiImage: shown)
                    .resizable()
                    .scaledToFill()
            } else {
                Color.secondary.opacity(0.2)
                    .overlay(Image(systemName: item.mediaKind == .audio ? "headphones" : "film"))
            }
        }
        .frame(width: 96, height: 54)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .task(id: item.videoId) {
            let size = Self.pixelSize
            if let cached = ImageCache.shared.cachedImage(forKey: key, targetPixelSize: size) {
                image = cached
                return
            }
            guard let data = item.thumbnailData else { return }
            image = await Task.detached(priority: .userInitiated) {
                ImageCache.shared.decodedImage(forKey: key, data: data, targetPixelSize: size)
            }.value
        }
    }
}

struct DownloadsListView: View {
    @Environment(PlayerEngine.self) private var engine
    @Environment(DownloadManager.self) private var downloads
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \DownloadedItem.downloadedAt, order: .reverse) private var items: [DownloadedItem]
    @State private var unlistedFiles = UnlistedFiles()
    @State private var showDeleteUnlisted = false

    var body: some View {
        List {
            if !downloads.activeDownloads.isEmpty {
                Section("In Progress") {
                    ForEach(downloads.activeDownloads.values.sorted { ($0.title, $0.videoId) < ($1.title, $1.videoId) }) { active in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(active.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Spacer()
                                Button("Cancel") { downloads.cancelDownload(videoId: active.videoId) }
                                    .font(.caption)
                            }
                            ProgressView(value: active.progress)
                        }
                    }
                }
            }

            if !downloads.failedDownloads.isEmpty {
                Section("Failed") {
                    ForEach(downloads.failedDownloads.values.sorted { $0.title < $1.title }) { failure in
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(failure.title)
                                    .font(.subheadline.weight(.medium))
                                    .lineLimit(1)
                                Label(failure.message, systemImage: "exclamationmark.triangle.fill")
                                    .font(.caption)
                                    .foregroundStyle(.red)
                            }
                            Spacer()
                            Button("Dismiss") { downloads.dismissFailure(videoId: failure.videoId) }
                                .font(.caption)
                        }
                    }
                }
            }

            Section("Saved Offline") {
                if items.isEmpty {
                    ContentUnavailableView(
                        "No Offline Downloads",
                        systemImage: "arrow.down.circle",
                        description: Text("Tap Download on any video to save video or audio for offline playback.")
                    )
                } else {
                    ForEach(items) { item in
                        Button {
                            engine.playOffline(item: item, expand: true)
                        } label: {
                            HStack(spacing: 12) {
                                DownloadThumbnail(item: item)

                                VStack(alignment: .leading, spacing: 3) {
                                    Text(item.title)
                                        .font(.subheadline.weight(.semibold))
                                        .lineLimit(2)
                                        .foregroundStyle(.primary)
                                    Text("\(item.channelName) • \(item.qualityLabel) • \(item.formattedSize)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                    .onDelete { offsets in
                        for idx in offsets {
                            downloads.deleteDownload(items[idx], in: modelContext)
                        }
                    }
                }
            }

            if !unlistedFiles.urls.isEmpty {
                Section {
                    Button("Delete Unlisted Files", role: .destructive) { showDeleteUnlisted = true }
                } footer: {
                    Text("\(unlistedFiles.urls.count) leftover from earlier downloads, using \(ByteCountFormatter.string(fromByteCount: unlistedFiles.totalBytes, countStyle: .file)). Not in the list above.")
                }
            }
        }
        .navigationTitle("Downloads")
        .playerChannelDestination()
        .task(id: downloads.activeDownloads.count) {
            downloads.attach(modelContext)
            unlistedFiles = await downloads.findUnlistedFiles()
        }
        .confirmationDialog("Delete the unlisted files? This can't be undone.", isPresented: $showDeleteUnlisted, titleVisibility: .visible) {
            Button("Delete", role: .destructive) {
                Task {
                    await downloads.deleteUnlistedFiles(unlistedFiles)
                    unlistedFiles = await downloads.findUnlistedFiles()
                }
            }
        }
    }
}

struct PlaylistDetailView: View {
    let playlist: LocalPlaylist
    @Environment(PlayerEngine.self) private var engine
    @Environment(\.modelContext) private var modelContext

    var body: some View {
        // A sync can delete the playlist while it's on screen; its properties can't be read after that.
        if playlist.modelContext == nil || playlist.isDeleted {
            ContentUnavailableView("Playlist Deleted", systemImage: "music.note.list", description: Text("It was deleted on another device."))
        } else {
            content
        }
    }

    private var content: some View {
        let sorted = playlist.sortedItems
        return List {
            if sorted.isEmpty {
                ContentUnavailableView("Empty Playlist", systemImage: "music.note.list", description: Text("Save videos from the player to add them here."))
            } else {
                ForEach(sorted) { item in
                    Button {
                        engine.play(video: item.videoSummary, expand: true)
                    } label: {
                        HStack(spacing: 12) {
                            CachedAsyncImage(url: item.videoSummary.bestThumbnailURL, targetPixelSize: 288) {
                                Color.secondary.opacity(0.2)
                            }
                            .frame(width: 96, height: 54)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.title)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(2)
                                    .foregroundStyle(.primary)
                                Text(item.channelName)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    let sorted = playlist.sortedItems
                    for idx in offsets {
                        let target = sorted[idx]
                        playlist.items.removeAll { $0.id == target.id }
                        modelContext.delete(target)
                    }
                    try? modelContext.save()
                }
            }
        }
        .navigationTitle(playlist.name)
        .playerChannelDestination()
    }
}

struct SubscriptionsListView: View {
    let onImportTap: () -> Void
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \SubscribedChannel.name) private var subscriptions: [SubscribedChannel]

    var body: some View {
        List {
            if subscriptions.isEmpty {
                ContentUnavailableView {
                    Label("No Subscriptions", systemImage: "person.2")
                } description: {
                    Text("Import your Google Takeout CSV or OPML file, or subscribe from any video.")
                } actions: {
                    Button("Import CSV / OPML", action: onImportTap)
                        .buttonStyle(.borderedProminent)
                }
            } else {
                ForEach(subscriptions) { sub in
                    NavigationLink {
                        ChannelDetailView(
                            channelId: sub.channelId,
                            fallbackChannel: ChannelSummary(id: sub.channelId, name: sub.name, handle: sub.handle, avatarURL: sub.avatarURL)
                        )
                    } label: {
                        HStack(spacing: 12) {
                            CachedAsyncImage(url: sub.avatarURL, targetPixelSize: 120) {
                                Circle().fill(.secondary.opacity(0.25))
                            }
                            .frame(width: 40, height: 40)
                            .clipShape(Circle())

                            VStack(alignment: .leading, spacing: 2) {
                                Text(sub.name)
                                    .font(.subheadline.weight(.semibold))
                                if let handle = sub.handle {
                                    Text(handle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                    }
                }
                .onDelete { offsets in
                    for idx in offsets { modelContext.delete(subscriptions[idx]) }
                    try? modelContext.save()
                }
            }
        }
        .navigationTitle("Subscriptions")
        .playerChannelDestination()
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("Import", action: onImportTap)
            }
        }
    }
}
