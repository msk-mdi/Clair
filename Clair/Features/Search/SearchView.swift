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
    @State private var hasSearched = false
    @State private var errorMessage: String?
    @State private var searchTask: Task<Void, Never>?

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
                if hasSearched || !items.isEmpty || isLoading {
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
                        startSearch()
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
                        Button("Retry") { startSearch() }
                            .buttonStyle(.borderedProminent)
                    }
                } else if hasSearched && filteredItems.isEmpty {
                    ContentUnavailableView.search(text: query)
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
            .playerChannelDestination()
            .searchable(text: $query, prompt: "Search videos or channels")
            .onSubmit(of: .search) {
                startSearch()
            }
            .onChange(of: query) { _, newQuery in
                // Clearing the field brings the recent searches back.
                guard newQuery.isEmpty else { return }
                searchTask?.cancel()
                hasSearched = false
                items = []
                continuationToken = nil
                errorMessage = nil
                isLoading = false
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
                            startSearch()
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

    /// Replaces any search still running, so a slow older one can't overwrite newer results.
    private func startSearch() {
        searchTask?.cancel()
        searchTask = Task { await performSearch() }
    }

    private func performSearch() async {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        hasSearched = true
        settings.recordSearch(trimmed)
        isLoading = true
        errorMessage = nil
        defer { if !Task.isCancelled { isLoading = false } }

        do {
            let page = try await engine.innerTube.search(query: trimmed, filter: selectedFilter)
            guard !Task.isCancelled else { return }
            items = page.items
            continuationToken = page.continuationToken
        } catch {
            guard !Task.isCancelled else { return }
            items = []
            continuationToken = nil
            errorMessage = error.localizedDescription
        }
    }

    private func loadMore() async {
        guard let token = continuationToken, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        if let page = try? await engine.innerTube.search(query: query, filter: selectedFilter, continuation: token) {
            // A new search started meanwhile.
            guard continuationToken == token else { return }
            let known = Set(items.map(\.id))
            items.append(contentsOf: page.items.filter { !known.contains($0.id) })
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
