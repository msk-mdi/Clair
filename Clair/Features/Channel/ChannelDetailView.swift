import SwiftUI
import ClairCore

struct ChannelDetailView: View {
    /// What is known of the channel before its page is loaded.
    let channel: ChannelSummary

    @Environment(PlayerEngine.self) private var engine
    @Environment(AppSettings.self) private var settings
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var channelHeader: ChannelSummary?
    @State private var bannerURL: URL?
    @State private var videos: [VideoSummary] = []
    @State private var continuationToken: String?
    @State private var loadedChannelId: String?
    @State private var isLoading = false
    @State private var isLoadingMore = false
    @State private var errorMessage: String?

    private var channelId: String { channel.id }
    private var activeChannel: ChannelSummary { channelHeader ?? channel }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let bannerURL {
                    // The banner (~6:1) is drawn in an overlay so its aspect-fill size can't
                    // widen the page; the layout size is the full width x a fixed height.
                    Color.secondary.opacity(0.2)
                        .frame(maxWidth: .infinity)
                        .frame(height: horizontalSizeClass == .regular ? 190 : 110)
                        .overlay {
                            CachedAsyncImage(url: bannerURL, targetPixelSize: horizontalSizeClass == .regular ? 2400 : 1200) { Color.clear }
                        }
                        .clipped()
                }

                HStack(spacing: 14) {
                    AvatarImage(url: activeChannel.avatarURL, size: 64)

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

                    SubscribeButton(channel: activeChannel)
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
                            ForEach(settings.visible(videos)) { VideoRowCard(video: $0) }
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
            var header = page.channelHeader ?? channel
            header.id = channelId
            header.handle = header.handle ?? channel.handle
            header.avatarURL = header.avatarURL ?? channel.avatarURL
            header.subscriberCountText = header.subscriberCountText ?? channel.subscriberCountText
            channelHeader = header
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
}
