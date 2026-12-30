import SwiftUI
import SwiftData
import ClairCore

public struct FeedView: View {
    public enum FeedMode: String, CaseIterable, Identifiable {
        case subscriptions = "Subscriptions"
        case discover = "Discover"
        public var id: String { rawValue }
    }

    @Environment(PlayerEngine.self) private var engine
    @Environment(AppSettings.self) private var settings
    @Query(sort: \SubscribedChannel.name) private var subscriptions: [SubscribedChannel]
    @Query private var history: [WatchHistoryEntry]

    public var onSwitchToSearch: () -> Void

    @State private var mode: FeedMode = .subscriptions
    @State private var subscriptionVideos: [VideoSummary] = []
    @State private var loadedSubscriptionIDs: [String] = []
    @State private var subscriptionsTask: Task<Void, Never>?
    @State private var discoverCategory: DiscoverCategory = .home
    @State private var discoverVideos: [DiscoverCategory: [VideoSummary]] = [:]
    @State private var isLoading = false
    @State private var errorMessage: String?

    private var subscriptionIDs: [String] { subscriptions.map(\.channelId) }

    public init(onSwitchToSearch: @escaping () -> Void = {}) {
        self.onSwitchToSearch = onSwitchToSearch
    }

    private var displayedVideos: [VideoSummary] {
        let raw = mode == .subscriptions ? subscriptionVideos : (discoverVideos[discoverCategory] ?? [])
        return settings.hideShorts ? raw.filter { !$0.isShort } : raw
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Picker("Feed", selection: $mode) {
                    ForEach(FeedMode.allCases) { m in
                        Text(m.rawValue).tag(m)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 480)
                .padding(.horizontal)
                .padding(.vertical, 8)

                if mode == .discover {
                    categoryChips
                }

                Group {
                    if isLoading && displayedVideos.isEmpty {
                        ProgressView("Loading feed...")
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else if mode == .subscriptions && subscriptions.isEmpty {
                        ContentUnavailableView {
                            Label("No Subscriptions Yet", systemImage: "tv")
                        } description: {
                            Text("Subscribe to channels via Search, or import your YouTube Takeout CSV/OPML in Library.")
                        } actions: {
                            Button("Search Channels") { onSwitchToSearch() }
                                .buttonStyle(.borderedProminent)
                            Button("Browse Discover") { mode = .discover }
                                .buttonStyle(.bordered)
                        }
                    } else if let error = errorMessage, displayedVideos.isEmpty {
                        ContentUnavailableView {
                            Label("Couldn't Load Feed", systemImage: "wifi.exclamationmark")
                        } description: {
                            Text(error)
                        } actions: {
                            Button("Retry") { Task { await refresh() } }
                                .buttonStyle(.borderedProminent)
                        }
                    } else {
                        let historyProgress = Dictionary(
                            history.map { ($0.videoId, $0.progress) },
                            uniquingKeysWith: { first, _ in first }
                        )
                        let avatars = Dictionary(
                            subscriptions.map { ($0.channelId, $0.avatarURL) },
                            uniquingKeysWith: { first, _ in first }
                        )
                        ScrollView {
                            VideoGrid {
                                ForEach(displayedVideos) { video in
                                    VideoRowCard(
                                        video: video,
                                        watchProgress: historyProgress[video.id],
                                        fallbackAvatarURL: avatars[video.channelId] ?? nil
                                    )
                                        .onTapGesture {
                                            engine.play(video: video, expand: true)
                                        }
                                }
                            }
                            .padding(.horizontal)
                            .padding(.top, 8)
                            .miniPlayerClearance()
                        }
                        // New identity per feed/category, so switching starts at the top.
                        .id(mode == .discover ? discoverCategory.rawValue : mode.rawValue)
                        .refreshable {
                            await refresh(force: true)
                        }
                    }
                }
            }
            .navigationTitle("Clair")
            .playerChannelDestination()
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await refresh(force: true) }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoading)
                }
            }
            .task(id: "\(mode.rawValue)-\(discoverCategory.rawValue)") {
                if mode == .subscriptions {
                    if displayedVideos.isEmpty || subscriptionIDs != loadedSubscriptionIDs {
                        await loadSubscriptions()
                    }
                } else if displayedVideos.isEmpty {
                    await loadDiscover()
                }
            }
            .onChange(of: subscriptionIDs) { _, newIDs in
                if mode == .subscriptions && newIDs != loadedSubscriptionIDs {
                    subscriptionsTask?.cancel()
                    subscriptionsTask = Task { await loadSubscriptions() }
                }
            }
        }
    }

    private var categoryChips: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(DiscoverCategory.allCases) { category in
                    let selected = category == discoverCategory
                    Button {
                        discoverCategory = category
                    } label: {
                        Label(category.title, systemImage: category.systemImage)
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .foregroundStyle(selected ? Color(.systemBackground) : .primary)
                            .background(
                                selected ? Color.primary : Color(.secondarySystemBackground),
                                in: Capsule()
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(.horizontal)
        }
        .padding(.bottom, 6)
    }

    private func refresh(force: Bool = false) async {
        errorMessage = nil
        if mode == .subscriptions {
            await loadSubscriptions(force: force)
        } else {
            await loadDiscover()
        }
    }

    private func loadSubscriptions(force: Bool = false) async {
        let ids = subscriptionIDs
        guard !ids.isEmpty else {
            subscriptionVideos = []
            loadedSubscriptionIDs = []
            return
        }
        isLoading = true
        defer { if mode == .subscriptions && !Task.isCancelled { isLoading = false } }
        do {
            subscriptionVideos = try await engine.channelRSS.fetchAggregatedFeed(channelIds: ids, forceRefresh: force)
            loadedSubscriptionIDs = ids
            errorMessage = nil
        } catch {
            // Keep whatever is on screen; the error only shows when the feed is empty.
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            if mode == .subscriptions { errorMessage = error.localizedDescription }
        }
    }

    private func loadDiscover() async {
        let category = discoverCategory
        isLoading = true
        // A cancelled load for a category the user already left must not clear the newer load's spinner.
        defer { if category == discoverCategory { isLoading = false } }
        do {
            let page = try await engine.innerTube.fetchDiscoverCategory(category)
            discoverVideos[category] = page.videos
        } catch is CancellationError {
            // Switched category mid-load.
        } catch {
            if (error as? URLError)?.code == .cancelled { return }
            if category == discoverCategory { errorMessage = error.localizedDescription }
        }
    }
}
