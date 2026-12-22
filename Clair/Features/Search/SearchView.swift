import SwiftUI
import SwiftData
import ClairCore

public struct SearchView: View {
    @Environment(PlayerEngine.self) private var engine
    @Environment(AppSettings.self) private var settings
    @Query private var history: [WatchHistoryEntry]

    @State private var query = ""
    @State private var selectedFilter: SearchFilter = .all
    @State private var items: [SearchItem] = []
    @State private var continuationToken: String?
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?

    public init() {}

    private var filteredItems: [SearchItem] {
        guard settings.hideShorts else { return items }
        return items.filter { item in
            if case .video(let v) = item { return !v.isShort }
            return true
        }
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !items.isEmpty || isLoading {
                    Picker("Filter", selection: $selectedFilter) {
                        ForEach(SearchFilter.allCases) { f in
                            Text(f.rawValue).tag(f)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 480)
                    .padding(.horizontal)
                    .padding(.vertical, 6)
                    .onChange(of: selectedFilter) { _, _ in
                        Task { await performSearch() }
                    }
                }

                if isLoading && items.isEmpty {
                    ProgressView("Searching YouTube...")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if items.isEmpty && query.isEmpty {
                    recentSearchesView
                } else if let error = errorMessage, items.isEmpty {
                    ContentUnavailableView {
                        Label("Search Failed", systemImage: "exclamationmark.magnifyingglass")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Retry") { Task { await performSearch() } }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    let historyProgress = Dictionary(
                        history.map { ($0.videoId, $0.progress) },
                        uniquingKeysWith: { first, _ in first }
                    )
                    ScrollView {
                        VStack(spacing: 16) {
                            VideoGrid {
                                ForEach(filteredItems) { item in
                                    switch item {
                                    case .video(let video):
                                        VideoRowCard(video: video, watchProgress: historyProgress[video.id])
                                            .onTapGesture {
                                                engine.play(video: video, expand: true)
                                            }
                                    case .channel(let channel):
                                        NavigationLink {
                                            ChannelDetailView(channelId: channel.id, fallbackChannel: channel)
                                        } label: {
                                            ChannelRowCard(channel: channel)
                                        }
                                        .buttonStyle(.plain)
                                    }
                                }
                            }

                            if continuationToken != nil {
                                Button {
                                    Task { await loadMore() }
                                } label: {
                                    if isLoadingMore {
                                        ProgressView()
                                    } else {
                                        Text("Load More")
                                            .font(.subheadline.weight(.semibold))
                                    }
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 12)
                            }
                        }
                        .padding(.horizontal)
                        .padding(.top, 8)
                        .miniPlayerClearance()
                    }
                }
            }
            .navigationTitle("Search")
            .searchable(text: $query, prompt: "Search videos or channels")
            .onSubmit(of: .search) {
                Task { await performSearch() }
            }
        }
    }

    @ViewBuilder
    private var recentSearchesView: some View {
        if settings.recentSearches.isEmpty {
            ContentUnavailableView(
                "Search YouTube Ad-Free",
                systemImage: "magnifyingglass",
                description: Text("Find videos and channels with zero sponsored results.")
            )
        } else {
            List {
                Section {
                    ForEach(settings.recentSearches, id: \.self) { recent in
                        Button {
                            query = recent
                            Task { await performSearch() }
                        } label: {
                            Label(recent, systemImage: "clock.arrow.circlepath")
                                .foregroundStyle(.primary)
                        }
                    }
                } header: {
                    HStack {
                        Text("Recent Searches")
                        Spacer()
                        Button("Clear") { settings.clearRecentSearches() }
                            .font(.caption)
                    }
                }
            }
        }
    }

    private func performSearch() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        settings.recordSearch(trimmed)
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let page = try await engine.innerTube.search(query: trimmed, filter: selectedFilter)
            items = page.items
            continuationToken = page.continuationToken
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadMore() async {
        guard let token = continuationToken, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        if let page = try? await engine.innerTube.search(query: query, filter: selectedFilter, continuation: token) {
            items.append(contentsOf: page.items)
            continuationToken = page.continuationToken
        }
    }
}

struct ChannelRowCard: View {
    let channel: ChannelSummary

    var body: some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: channel.avatarURL, targetPixelSize: 162) {
                Circle().fill(.secondary.opacity(0.25))
            }
            .frame(width: 54, height: 54)
            .clipShape(Circle())

            VStack(alignment: .leading, spacing: 3) {
                Text(channel.name)
                    .font(.headline)
                HStack(spacing: 6) {
                    if let handle = channel.handle { Text(handle) }
                    if let subs = channel.subscriberCountText { Text(subs) }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
                if let snippet = channel.descriptionSnippet, !snippet.isEmpty {
                    Text(snippet)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Image(systemName: "chevron.right")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}
