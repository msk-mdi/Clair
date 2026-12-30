import SwiftUI
import SwiftData
import ClairCore

public struct ChannelDetailView: View {
    public let channelId: String
    public let fallbackChannel: ChannelSummary?

    @Environment(PlayerEngine.self) private var engine
    @Environment(AppSettings.self) private var settings
    @Environment(\.modelContext) private var modelContext
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Query private var subscriptions: [SubscribedChannel]

    @State private var channelHeader: ChannelSummary?
    @State private var bannerURL: URL?
    @State private var videos: [VideoSummary] = []
    @State private var continuationToken: String?
    @State private var loadedChannelId: String?
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?

    public init(channelId: String, fallbackChannel: ChannelSummary? = nil) {
        self.channelId = channelId
        self.fallbackChannel = fallbackChannel
    }

    private var activeChannel: ChannelSummary {
        channelHeader ?? fallbackChannel ?? ChannelSummary(id: channelId, name: "Channel")
    }

    private var isSubscribed: Bool {
        subscriptions.contains { $0.channelId == channelId }
    }

    private var displayedVideos: [VideoSummary] {
        settings.hideShorts ? videos.filter { !$0.isShort } : videos
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let bannerURL {
                    // The banner (~6:1) is drawn in an overlay so its aspect-fill size can't
                    // widen the page; the layout size is the full width x a fixed height.
                    Color.secondary.opacity(0.2)
                        .frame(maxWidth: .infinity)
                        .frame(height: horizontalSizeClass == .regular ? 190 : 110)
                        .overlay {
                            CachedAsyncImage(url: bannerURL, targetPixelSize: horizontalSizeClass == .regular ? 2400 : 1200) {
                                Color.clear
                            }
                        }
                        .clipped()
                }

                HStack(spacing: 14) {
                    CachedAsyncImage(url: activeChannel.avatarURL, targetPixelSize: 192) {
                        Circle().fill(.secondary.opacity(0.25))
                    }
                    .frame(width: 64, height: 64)
                    .clipShape(Circle())

                    VStack(alignment: .leading, spacing: 4) {
                        Text(activeChannel.name)
                            .font(.title3.weight(.bold))
                        if let handle = activeChannel.handle {
                            Text(handle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        if let subs = activeChannel.subscriberCountText {
                            Text(subs)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }

                    Spacer()

                    Button(isSubscribed ? "Subscribed" : "Subscribe") {
                        toggleSubscription()
                    }
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(isSubscribed ? Color(.secondarySystemFill) : Color.primary, in: Capsule())
                    .foregroundStyle(isSubscribed ? Color.primary : Color(.systemBackground))
                }
                .padding(.horizontal)

                Divider()

                if isLoading && videos.isEmpty {
                    ProgressView("Loading uploads...")
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                } else if let error = errorMessage, videos.isEmpty {
                    ContentUnavailableView {
                        Label("Couldn't Load Channel", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(error)
                    } actions: {
                        Button("Retry") { Task { await loadChannel() } }
                            .buttonStyle(.borderedProminent)
                    }
                } else {
                    VStack(spacing: 18) {
                        VideoGrid {
                            ForEach(displayedVideos) { video in
                                VideoRowCard(video: video)
                                    .onTapGesture {
                                        engine.play(video: video, expand: true)
                                    }
                            }
                        }

                        if continuationToken != nil {
                            Button("Load More") {
                                Task { await loadMore() }
                            }
                            .buttonStyle(.bordered)
                            .disabled(isLoadingMore)
                            .padding(.vertical, 8)
                        }
                    }
                    .padding(.horizontal)
                    .miniPlayerClearance()
                }
            }
        }
        .navigationTitle(activeChannel.name)
        .playerChannelDestination(shownChannelId: channelId)
        .navigationBarTitleDisplayMode(.inline)
        .task(id: channelId) {
            if loadedChannelId != channelId {
                channelHeader = nil
                bannerURL = nil
                videos = []
                continuationToken = nil
                errorMessage = nil
            }
            if videos.isEmpty {
                await loadChannel()
            }
        }
    }

    private func loadChannel() async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        do {
            let page = try await engine.innerTube.fetchChannelVideos(channelId: channelId)
            loadedChannelId = channelId
            if let header = page.channelHeader {
                channelHeader = ChannelSummary(
                    id: header.id.isEmpty ? (fallbackChannel?.id ?? channelId) : header.id,
                    name: header.name,
                    handle: header.handle ?? fallbackChannel?.handle,
                    avatarURL: header.avatarURL ?? fallbackChannel?.avatarURL,
                    subscriberCountText: header.subscriberCountText ?? fallbackChannel?.subscriberCountText,
                    descriptionSnippet: header.descriptionSnippet ?? fallbackChannel?.descriptionSnippet
                )
            } else {
                channelHeader = fallbackChannel
            }
            bannerURL = page.bannerURL
            videos = page.videos
            continuationToken = page.continuationToken
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { return }
            errorMessage = error.localizedDescription
        }
    }

    private func loadMore() async {
        guard let token = continuationToken, !isLoadingMore else { return }
        isLoadingMore = true
        defer { isLoadingMore = false }
        if let page = try? await engine.innerTube.fetchChannelVideos(channelId: channelId, continuation: token) {
            let known = Set(videos.map(\.id))
            videos.append(contentsOf: page.videos
                .filter { !known.contains($0.id) }
                .map { InnerTubeParsers.fillingChannel(of: $0, from: activeChannel) })
            continuationToken = page.continuationToken
        }
    }

    private func toggleSubscription() {
        if let existing = subscriptions.first(where: { $0.channelId == channelId }) {
            modelContext.delete(existing)
        } else {
            let sub = SubscribedChannel(
                channelId: channelId,
                name: activeChannel.name,
                handle: activeChannel.handle,
                avatarURLString: activeChannel.avatarURL?.absoluteString
            )
            modelContext.insert(sub)
        }
        try? modelContext.save()
    }
}
