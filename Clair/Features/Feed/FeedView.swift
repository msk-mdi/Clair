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
    @State private var discoverVideos: [VideoSummary] = []
    @State private var isLoading = false
    @State private var errorMessage: String?

    private let rssClient = ChannelRSSClient()

    public init(onSwitchToSearch: @escaping () -> Void = {}) {
        self.onSwitchToSearch = onSwitchToSearch
    }

    private var displayedVideos: [VideoSummary] {
        let raw = mode == .subscriptions ? subscriptionVideos : discoverVideos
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
                .padding(.horizontal)
                .padding(.vertical, 8)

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
                        ScrollView {
                            LazyVStack(spacing: 18) {
                                ForEach(displayedVideos) { video in
                                    let progress = history.first(where: { $0.videoId == video.id })?.progress
                                    VideoRowCard(video: video, watchProgress: progress)
                                        .onTapGesture {
                                            engine.play(video: video, expand: true)
                                        }
                                }
                            }
                            .padding(.horizontal)
                            .padding(.top, 8)
                            .padding(.bottom, 80)
                        }
                        .refreshable {
                            await refresh()
                        }
                    }
                }
            }
            .navigationTitle("Clair")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await refresh() }
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(isLoading)
                }
            }
            .task(id: mode) {
                if displayedVideos.isEmpty {
                    await refresh()
                }
            }
            .onChange(of: subscriptions.count) { _, _ in
                if mode == .subscriptions {
                    Task { await loadSubscriptions() }
                }
            }
        }
    }

    private func refresh() async {
        errorMessage = nil
        if mode == .subscriptions {
            await loadSubscriptions()
        } else {
            await loadDiscover()
        }
    }

    private func loadSubscriptions() async {
        let ids = subscriptions.map(\.channelId)
        guard !ids.isEmpty else {
            subscriptionVideos = []
            return
        }
        isLoading = true
        defer { isLoading = false }
        subscriptionVideos = await rssClient.fetchAggregatedFeed(channelIds: ids)
    }

    private func loadDiscover() async {
        isLoading = true
        defer { isLoading = false }
        do {
            let page = try await engine.innerTube.fetchDiscoverFeed()
            discoverVideos = page.videos
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
