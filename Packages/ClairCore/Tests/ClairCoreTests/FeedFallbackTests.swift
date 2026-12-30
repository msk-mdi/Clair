import XCTest
@testable import ClairCore

final class FeedFallbackTests: XCTestCase {
    override func tearDown() {
        MockFeedURLProtocol.handler = nil
        super.tearDown()
    }

    func testRefreshKeepsCachedVideosWhenOffline() async throws {
        let client = makeClient()
        MockFeedURLProtocol.handler = { _ in Self.feed("vid1") }
        let online = try await client.fetchAggregatedFeed(channelIds: ["A"])
        XCTAssertEqual(online.map(\.id), ["vid1"])

        MockFeedURLProtocol.handler = nil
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
        MockFeedURLProtocol.handler = { $0.url!.absoluteString.hasSuffix("=B") ? Self.feed("vid2") : nil }
        let videos = try await makeClient().fetchAggregatedFeed(channelIds: ["A", "B"])
        XCTAssertEqual(videos.map(\.id), ["vid2"])
    }

    /// After subscribing to a channel, only its own feed is fetched: `maxAge` accepts the older ones in memory.
    func testMaxAgeOnlyFetchesChannelsWithoutAFeed() async throws {
        MockFeedURLProtocol.handler = { $0.url!.absoluteString.hasSuffix("=A") ? Self.feed("old") : nil }
        let client = makeClient(cacheTTL: 0)
        _ = try await client.fetchAggregatedFeed(channelIds: ["A"])

        MockFeedURLProtocol.handler = { $0.url!.absoluteString.hasSuffix("=A") ? Self.feed("new") : Self.feed("vidB") }
        let afterSubscribing = try await client.fetchAggregatedFeed(channelIds: ["A", "B"], maxAge: 3600)
        XCTAssertEqual(Set(afterSubscribing.map(\.id)), ["old", "vidB"])

        let reloaded = try await client.fetchAggregatedFeed(channelIds: ["A", "B"])
        XCTAssertEqual(Set(reloaded.map(\.id)), ["new", "vidB"])
    }

    func testOnlyForcedRefreshesBypassTheHTTPCache() async throws {
        let client = makeClient(cacheTTL: 0)
        var policies: [URLRequest.CachePolicy] = []
        MockFeedURLProtocol.handler = { policies.append($0.cachePolicy); return Self.feed("vid1") }
        _ = try await client.fetchChannelVideos(channelId: "A")
        _ = try await client.fetchChannelVideos(channelId: "A", forceRefresh: true)
        XCTAssertEqual(policies, [.useProtocolCachePolicy, .reloadIgnoringLocalCacheData])
    }

    private func makeClient(cacheTTL: TimeInterval = 300) -> ChannelRSSClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockFeedURLProtocol.self]
        return ChannelRSSClient(session: URLSession(configuration: config), cacheTTL: cacheTTL)
    }

    private static func feed(_ id: String) -> String {
        "<feed><entry><yt:videoId>\(id)</yt:videoId><title>T</title></entry></feed>"
    }
}

/// Answers with the handler's body, or fails as if offline when there is none.
private final class MockFeedURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> String?)?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let body = Self.handler?(request) else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
