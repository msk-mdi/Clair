import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import ClairCore

struct LibraryView: View {
    @Environment(PlayerEngine.self) private var engine
    @Environment(\.modelContext) private var modelContext

    @Query(Self.recentHistory) private var history: [WatchHistoryEntry]
    @Query(sort: \DownloadedItem.downloadedAt, order: .reverse) private var downloadedItems: [DownloadedItem]
    @Query(sort: \LocalPlaylist.createdAt) private var playlists: [LocalPlaylist]
    @Query(sort: \SubscribedChannel.name) private var subscriptions: [SubscribedChannel]

    @State private var showImporter = false
    @State private var showNewPlaylistAlert = false
    @State private var newPlaylistName = ""

    private static var recentHistory: FetchDescriptor<WatchHistoryEntry> {
        var descriptor = FetchDescriptor<WatchHistoryEntry>(sortBy: [SortDescriptor(\.lastWatchedAt, order: .reverse)])
        descriptor.fetchLimit = 10
        return descriptor
    }

    var body: some View {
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
                                        engine.play(video: entry.videoSummary)
                                    } label: {
                                        VStack(alignment: .leading, spacing: 5) {
                                            Thumbnail(url: entry.thumbnailURL, width: 156, height: 88) {
                                                ProgressStrip(progress: entry.progress)
                                            }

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
                        CountedLabel(
                            title: "Offline Downloads", systemImage: "arrow.down.circle.fill",
                            count: "\(downloadedItems.count) • \(DownloadManager.formattedStorage(for: downloadedItems))"
                        )
                    }
                }

                // Playlists
                Section {
                    ForEach(playlists) { playlist in
                        NavigationLink {
                            PlaylistDetailView(playlist: playlist)
                        } label: {
                            CountedLabel(
                                title: playlist.name, systemImage: playlist.isSystemWatchLater ? "clock.fill" : "music.note.list",
                                count: "\(playlist.items.count)"
                            )
                        }
                    }
                    .onDelete { offsets in
                        offsets.map { playlists[$0] }.filter { !$0.isSystemWatchLater }.forEach(modelContext.delete)
                        try? modelContext.save()
                    }
                } header: {
                    HStack {
                        Text("Playlists")
                        Spacer()
                        Button("New", systemImage: "plus") { showNewPlaylistAlert = true }
                            .font(.caption)
                    }
                }

                // Subscriptions + Takeout Import
                Section {
                    NavigationLink {
                        SubscriptionsListView(onImportTap: { showImporter = true })
                    } label: {
                        CountedLabel(title: "Subscribed Channels", systemImage: "person.2.fill", count: "\(subscriptions.count)")
                    }

                    Button("Import Subscriptions (Takeout CSV / OPML)", systemImage: "square.and.arrow.down") { showImporter = true }
                } header: {
                    Text("Subscriptions")
                }
            }
            .navigationTitle("Library")
            .playerChannelDestination()
            .subscriptionImporter(isPresented: $showImporter)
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

}

/// A row of the library with a count on the right.
private struct CountedLabel: View {
    let title: String
    let systemImage: String
    let count: String

    var body: some View {
        HStack {
            Label(title, systemImage: systemImage)
            Spacer()
            Text(count)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct Thumbnail<Overlay: View>: View {
    let url: URL?
    let width: CGFloat
    let height: CGFloat
    @ViewBuilder let overlay: Overlay

    var body: some View {
        CachedAsyncImage(url: url, targetPixelSize: width * 3) { Color.secondary.opacity(0.2) }
            .frame(width: width, height: height)
            .overlay(alignment: .bottom) { overlay }
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

extension Thumbnail where Overlay == EmptyView {
    init(url: URL?, width: CGFloat, height: CGFloat) {
        self.init(url: url, width: width, height: height) {}
    }
}

/// An image with a title and a line of details, for the lists of videos and channels.
private struct MediaRow<Leading: View>: View {
    let title: String
    let subtitle: String?
    @ViewBuilder let leading: Leading

    var body: some View {
        HStack(spacing: 12) {
            leading
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                    .foregroundStyle(.primary)
                if let subtitle {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

/// Picks a Takeout CSV or OPML file, adds its channels, then tells how many were new.
private struct SubscriptionImporter: ViewModifier {
    @Binding var isPresented: Bool
    @Environment(\.modelContext) private var modelContext
    @State private var message: String?

    func body(content: Content) -> some View {
        content
            .fileImporter(isPresented: $isPresented, allowedContentTypes: [.commaSeparatedText, .xml, .plainText]) { result in
                switch result {
                case .success(let url): Task { message = await importChannels(from: url) }
                case .failure(let error): message = "Import failed: \(error.localizedDescription)"
                }
            }
            .messageAlert("Import Subscriptions", message: $message)
    }

    private func importChannels(from url: URL) async -> String {
        let parsed = await Task.detached(priority: .userInitiated) { () -> [ImportedChannel]? in
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            return (try? Data(contentsOf: url)).map(TakeoutImporter.parse)
        }.value
        guard let parsed else { return "Could not read the selected file." }

        let subscriptions = (try? modelContext.fetch(FetchDescriptor<SubscribedChannel>())) ?? []
        let existing = Set(subscriptions.map(\.channelId))
        let added = parsed.filter { !existing.contains($0.id) }
        added.forEach { modelContext.insert(SubscribedChannel(channelId: $0.id, name: $0.name)) }
        try? modelContext.save()
        return "Imported \(added.count) channel\(added.count == 1 ? "" : "s") (\(parsed.count - added.count) already subscribed)."
    }
}

private struct ClearHistoryDialog: ViewModifier {
    @Binding var isPresented: Bool
    let onCleared: () -> Void
    @Environment(\.modelContext) private var modelContext

    func body(content: Content) -> some View {
        content.confirmationDialog("Clear your watch history?", isPresented: $isPresented, titleVisibility: .visible) {
            Button("Clear Watch History", role: .destructive) {
                // One by one: the player checks whether its own entry was deleted.
                let entries = (try? modelContext.fetch(FetchDescriptor<WatchHistoryEntry>())) ?? []
                entries.forEach(modelContext.delete)
                try? modelContext.save()
                onCleared()
            }
        } message: {
            Text("If sync is on, it is cleared on your other devices too.")
        }
    }
}

extension View {
    func subscriptionImporter(isPresented: Binding<Bool>) -> some View {
        modifier(SubscriptionImporter(isPresented: isPresented))
    }

    func clearHistoryDialog(isPresented: Binding<Bool>, onCleared: @escaping () -> Void = {}) -> some View {
        modifier(ClearHistoryDialog(isPresented: isPresented, onCleared: onCleared))
    }

    /// Shows `message` until it is dismissed.
    func messageAlert(_ title: String, message: Binding<String?>) -> some View {
        alert(title, isPresented: Binding(get: { message.wrappedValue != nil }, set: { if !$0 { message.wrappedValue = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(message.wrappedValue ?? "")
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
                    engine.play(video: entry.videoSummary)
                } label: {
                    HStack(spacing: 12) {
                        Thumbnail(url: entry.thumbnailURL, width: 112, height: 63)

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
                offsets.map { history[$0] }.forEach(modelContext.delete)
                try? modelContext.save()
            }
        }
        .navigationTitle("Watch History")
        .playerChannelDestination()
        .toolbar {
            if !history.isEmpty {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Clear", role: .destructive) { confirmClear = true }
                        .clearHistoryDialog(isPresented: $confirmClear)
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
                        Button { engine.playOffline(item: item) } label: {
                            MediaRow(title: item.title, subtitle: "\(item.channelName) • \(item.qualityLabel) • \(item.formattedSize)") {
                                DownloadThumbnail(item: item)
                            }
                        }
                    }
                    .onDelete { offsets in
                        downloads.deleteAllDownloads(offsets.map { items[$0] }, in: modelContext)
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
                    Button { engine.play(video: item.videoSummary) } label: {
                        MediaRow(title: item.title, subtitle: item.channelName) {
                            Thumbnail(url: item.videoSummary.bestThumbnailURL, width: 96, height: 54)
                        }
                    }
                }
                .onDelete { offsets in
                    let removed = offsets.map { sorted[$0] }
                    playlist.items.removeAll { removed.contains($0) }
                    removed.forEach(modelContext.delete)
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
                        ChannelDetailView(channel: ChannelSummary(id: sub.channelId, name: sub.name, handle: sub.handle, avatarURL: sub.avatarURL))
                    } label: {
                        MediaRow(title: sub.name, subtitle: sub.handle) { AvatarImage(url: sub.avatarURL, size: 40) }
                    }
                }
                .onDelete { offsets in
                    offsets.map { subscriptions[$0] }.forEach(modelContext.delete)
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
