import XCTest
@testable import ClairCore

final class FeedFallbackTests: XCTestCase {
    override func tearDown() {
        MockURLProtocol.reset()
        super.tearDown()
    }

    func testRefreshKeepsCachedVideosWhenOffline() async throws {
        let client = makeClient()
        MockURLProtocol.handler = { _ in Self.feed("vid1") }
        let online = try await client.fetchAggregatedFeed(channelIds: ["A"])
        XCTAssertEqual(online.map(\.id), ["vid1"])

        MockURLProtocol.handler = nil
        let offline = try await client.fetchAggregatedFeed(channelIds: ["A"], forceRefresh: true)
        XCTAssertEqual(offline.map(\.id), ["vid1"])
    }

    func testThrowsWhenEveryChannelFails() async {
        do {
            _ = try await makeClient().fetchAggregatedFeed(channelIds: ["A", "B"])
            XCTFail("Expected an error")
        } catch {}
    }

    func testOneFailingChannelDoesNotHideTheOthers() async throws {
        MockURLProtocol.handler = { $0.url!.absoluteString.hasSuffix("=B") ? Self.feed("vid2") : nil }
        let videos = try await makeClient().fetchAggregatedFeed(channelIds: ["A", "B"])
        XCTAssertEqual(videos.map(\.id), ["vid2"])
    }

    /// After subscribing to a channel, only its own feed is fetched: `maxAge` accepts the older ones in memory.
    func testMaxAgeOnlyFetchesChannelsWithoutAFeed() async throws {
        MockURLProtocol.handler = { $0.url!.absoluteString.hasSuffix("=A") ? Self.feed("old") : nil }
        let client = makeClient(cacheTTL: 0)
        _ = try await client.fetchAggregatedFeed(channelIds: ["A"])

        MockURLProtocol.handler = { $0.url!.absoluteString.hasSuffix("=A") ? Self.feed("new") : Self.feed("vidB") }
        let afterSubscribing = try await client.fetchAggregatedFeed(channelIds: ["A", "B"], maxAge: 3600)
        XCTAssertEqual(Set(afterSubscribing.map(\.id)), ["old", "vidB"])

        let reloaded = try await client.fetchAggregatedFeed(channelIds: ["A", "B"])
        XCTAssertEqual(Set(reloaded.map(\.id)), ["new", "vidB"])
    }

    func testOnlyForcedRefreshesBypassTheHTTPCache() async throws {
        let client = makeClient(cacheTTL: 0)
        var policies: [URLRequest.CachePolicy] = []
        MockURLProtocol.handler = { policies.append($0.cachePolicy); return Self.feed("vid1") }
        _ = try await client.fetchChannelVideos(channelId: "A")
        _ = try await client.fetchChannelVideos(channelId: "A", forceRefresh: true)
        XCTAssertEqual(policies, [.useProtocolCachePolicy, .reloadIgnoringLocalCacheData])
    }

    private func makeClient(cacheTTL: TimeInterval = 300) -> ChannelRSSClient {
        return ChannelRSSClient(session: MockURLProtocol.makeSession(), cacheTTL: cacheTTL)
    }

    private static func feed(_ id: String) -> (Int, String) {
        (200, "<feed><entry><yt:videoId>\(id)</yt:videoId><title>T</title></entry></feed>")
    }
}
