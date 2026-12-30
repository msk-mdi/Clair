import XCTest
@testable import ClairCore

final class ClairCoreTests: XCTestCase {

    // MARK: - InnerTube /player Parsing

    func testParsePlayerExtractsStreamsChaptersAndIgnoresAds() throws {
        let json = """
        {
          "playabilityStatus": { "status": "OK" },
          "adPlacements": [{ "adPlacementRenderer": { "config": {} } }],
          "playerAds": [{ "playerLegacyDesktopWatchAdsRenderer": {} }],
          "videoDetails": {
            "videoId": "dQw4w9WgXcQ",
            "title": "Swift Concurrency Deep Dive",
            "channelId": "UC123456789",
            "author": "Swift Dev",
            "lengthSeconds": "615",
            "viewCount": "125000",
            "shortDescription": "Welcome!\\n0:00 Intro\\n2:30 Structured Concurrency\\n1:01:05 Actors",
            "isLiveContent": false,
            "thumbnail": {
              "thumbnails": [
                { "url": "https://i.ytimg.com/vi/dQw4w9WgXcQ/default.jpg", "width": 120 },
                { "url": "https://i.ytimg.com/vi/dQw4w9WgXcQ/maxresdefault.jpg", "width": 1280 }
              ]
            }
          },
          "streamingData": {
            "hlsManifestUrl": "https://manifest.googlevideo.com/api/manifest/hls_variant/test.m3u8",
            "formats": [
              {
                "itag": 18,
                "url": "https://rr1.googlevideo.com/videoplayback?itag=18",
                "mimeType": "video/mp4; codecs=\\"avc1.42001E, mp4a.40.2\\"",
                "qualityLabel": "360p",
                "height": 360,
                "bitrate": 500000
              }
            ],
            "adaptiveFormats": [
              {
                "itag": 137,
                "url": "https://rr1.googlevideo.com/videoplayback?itag=137",
                "mimeType": "video/mp4; codecs=\\"avc1.640028\\"",
                "qualityLabel": "1080p",
                "height": 1080,
                "bitrate": 4000000
              },
              {
                "itag": 140,
                "url": "https://rr1.googlevideo.com/videoplayback?itag=140",
                "mimeType": "audio/mp4; codecs=\\"mp4a.40.2\\"",
                "bitrate": 128000
              }
            ]
          }
        }
        """

        let (details, streams) = try InnerTubeParsers.parsePlayer(data: Data(json.utf8))
        XCTAssertEqual(details.id, "dQw4w9WgXcQ")
        XCTAssertEqual(details.title, "Swift Concurrency Deep Dive")
        XCTAssertEqual(details.channelId, "UC123456789")
        XCTAssertEqual(details.durationSeconds, 615)
        XCTAssertEqual(details.viewCount, 125_000)
        XCTAssertEqual(details.thumbnailURL?.absoluteString, "https://i.ytimg.com/vi/dQw4w9WgXcQ/maxresdefault.jpg")
        XCTAssertEqual(details.chapters.count, 3)
        XCTAssertEqual(details.chapters[0].title, "Intro")
        XCTAssertEqual(details.chapters[1].startSeconds, 150)
        XCTAssertEqual(details.chapters[2].startSeconds, 3665)

        XCTAssertEqual(streams.hlsManifestURL?.absoluteString, "https://manifest.googlevideo.com/api/manifest/hls_variant/test.m3u8")
        XCTAssertEqual(streams.progressiveFormats.count, 1)
        XCTAssertEqual(streams.adaptiveVideoFormats.count, 1)
        XCTAssertEqual(streams.adaptiveAudioFormats.count, 1)
        XCTAssertEqual(streams.bestAudioStream?.itag, 140)
        XCTAssertEqual(streams.availableHeights, [1080, 360])
    }

    func testAdaptiveMP4VideoStreamSelectionRespectsMaxHeight() {
        func video(_ itag: Int, _ height: Int, _ mime: String = "video/mp4; codecs=\"avc1.640028\"") -> MediaStream {
            MediaStream(itag: itag, url: URL(string: "https://rr1.googlevideo.com/videoplayback?itag=\(itag)")!,
                        mimeType: mime, height: height, bitrate: height * 1000)
        }
        let streams = PlaybackStreams(adaptiveVideoFormats: [
            video(137, 1080), video(136, 720), video(135, 480),
            video(248, 1080, "video/webm; codecs=\"vp9\""),
            video(399, 1080, "video/mp4; codecs=\"av01.0.08M.08\"")
        ])
        XCTAssertEqual(streams.adaptiveMP4VideoStream(maxHeight: nil)?.itag, 137)
        XCTAssertEqual(streams.adaptiveMP4VideoStream(maxHeight: 720)?.itag, 136)
        XCTAssertEqual(streams.adaptiveMP4VideoStream(maxHeight: 600)?.itag, 135)
        XCTAssertEqual(streams.adaptiveMP4VideoStream(maxHeight: 240)?.itag, 135)
        XCTAssertNil(PlaybackStreams().adaptiveMP4VideoStream(maxHeight: nil))
    }

    func testParsePlayerThrowsOnUnplayableStatus() {
        let json = """
        {
          "playabilityStatus": {
            "status": "LOGIN_REQUIRED",
            "reason": "Sign in to confirm your age"
          }
        }
        """
        XCTAssertThrowsError(try InnerTubeParsers.parsePlayer(data: Data(json.utf8))) { error in
            guard case InnerTubeError.unplayable(let status, let reason) = error else {
                return XCTFail("Expected unplayable error, got \(error)")
            }
            XCTAssertEqual(status, "LOGIN_REQUIRED")
            XCTAssertEqual(reason, "Sign in to confirm your age")
            XCTAssertEqual(error.localizedDescription, "Sign in to confirm your age")
        }
    }

    // MARK: - InnerTube /search Ad Stripping & Shorts Detection

    func testParseSearchStripsAdsAndTagsShorts() throws {
        let json = """
        {
          "contents": {
            "twoColumnSearchResultsRenderer": {
              "primaryContents": {
                "sectionListRenderer": {
                  "contents": [
                    {
                      "itemSectionRenderer": {
                        "contents": [
                          {
                            "adSlotRenderer": {
                              "fulfillmentContent": {
                                "videoRenderer": { "videoId": "AD_SHOULD_BE_STRIPPED", "title": { "simpleText": "Buy Now!" } }
                              }
                            }
                          },
                          {
                            "promotedSparklesWebRenderer": { "title": { "simpleText": "Sponsored" } }
                          },
                          {
                            "videoRenderer": {
                              "videoId": "vid001",
                              "title": { "runs": [{ "text": "Normal Long Video" }] },
                              "ownerText": {
                                "runs": [{
                                  "text": "Tech Channel",
                                  "navigationEndpoint": { "browseEndpoint": { "browseId": "UCtech01" } }
                                }]
                              },
                              "lengthText": { "simpleText": "12:34" },
                              "shortViewCountText": { "simpleText": "42K views" },
                              "publishedTimeText": { "simpleText": "2 days ago" }
                            }
                          },
                          {
                            "reelItemRenderer": {
                              "videoId": "short001",
                              "headline": { "simpleText": "Quick Tip #shorts" },
                              "viewCountText": { "simpleText": "1.2M views" }
                            }
                          },
                          {
                            "channelRenderer": {
                              "channelId": "UCchan99",
                              "title": { "simpleText": "Awesome Creator" },
                              "subscriberCountText": { "simpleText": "@awesome" },
                              "videoCountText": { "simpleText": "500K subscribers" }
                            }
                          }
                        ]
                      }
                    },
                    {
                      "continuationItemRenderer": {
                        "continuationEndpoint": {
                          "continuationCommand": { "token": "CONT_TOKEN_123" }
                        }
                      }
                    }
                  ]
                }
              }
            }
          }
        }
        """

        let page = try InnerTubeParsers.parseSearch(data: Data(json.utf8))
        XCTAssertEqual(page.continuationToken, "CONT_TOKEN_123")
        XCTAssertEqual(page.items.count, 3)

        guard case .video(let normal) = page.items[0] else { return XCTFail("Expected normal video") }
        XCTAssertEqual(normal.id, "vid001")
        XCTAssertFalse(normal.isShort)
        XCTAssertEqual(normal.durationSeconds, 754)
        XCTAssertEqual(normal.channelId, "UCtech01")

        guard case .video(let short) = page.items[1] else { return XCTFail("Expected short video") }
        XCTAssertEqual(short.id, "short001")
        XCTAssertTrue(short.isShort)

        guard case .channel(let channel) = page.items[2] else { return XCTFail("Expected channel") }
        XCTAssertEqual(channel.id, "UCchan99")
        XCTAssertEqual(channel.name, "Awesome Creator")
        XCTAssertEqual(channel.handle, "@awesome")
    }

    // MARK: - InnerTube /next Chapters & Related Videos

    func testParseNextExtractsMacroChaptersAndRelated() throws {
        let json = """
        {
          "contents": {
            "twoColumnWatchNextResults": {
              "secondaryResults": {
                "secondaryResults": {
                  "results": [
                    { "adSlotRenderer": {} },
                    {
                      "compactVideoRenderer": {
                        "videoId": "rel01",
                        "title": { "simpleText": "Related Video 1" },
                        "shortBylineText": { "runs": [{ "text": "Creator A" }] },
                        "lengthText": { "simpleText": "8:05" }
                      }
                    }
                  ]
                }
              }
            }
          },
          "engagementPanels": [
            {
              "engagementPanelSectionListRenderer": {
                "content": {
                  "macroMarkersListRenderer": {
                    "contents": [
                      {
                        "macroMarkersListItemRenderer": {
                          "title": { "simpleText": "Opening" },
                          "timeDescription": { "simpleText": "0:00" }
                        }
                      },
                      {
                        "macroMarkersListItemRenderer": {
                          "title": { "simpleText": "Benchmarks" },
                          "timeDescription": { "simpleText": "4:20" }
                        }
                      }
                    ]
                  }
                }
              }
            }
          ]
        }
        """

        let next = try InnerTubeParsers.parseNext(data: Data(json.utf8))
        XCTAssertEqual(next.chapters.count, 2)
        XCTAssertEqual(next.chapters[1].title, "Benchmarks")
        XCTAssertEqual(next.chapters[1].startSeconds, 260)
        XCTAssertEqual(next.relatedVideos.count, 1)
        XCTAssertEqual(next.relatedVideos[0].id, "rel01")
    }

    // MARK: - SponsorBlock SHA-256 Prefix & Segment Parsing

    func testSponsorBlockPrefixAndSegmentFiltering() throws {
        let prefix = SponsorBlockClient.sha256Prefix(for: "dQw4w9WgXcQ")
        XCTAssertEqual(prefix.count, 4)
        XCTAssertEqual(prefix, "5f6b")

        let json = """
        [
          {
            "videoID": "otherVideoId",
            "segments": [
              { "UUID": "u0", "category": "sponsor", "segment": [10.0, 40.0], "actionType": "skip" }
            ]
          },
          {
            "videoID": "dQw4w9WgXcQ",
            "segments": [
              { "UUID": "u2", "category": "outro", "segment": [200.0, 215.0], "actionType": "skip" },
              { "UUID": "u1", "category": "sponsor", "segment": [30.5, 65.2], "actionType": "skip" }
            ]
          }
        ]
        """

        let segments = try SponsorBlockClient.parseSegments(data: Data(json.utf8), matchingVideoId: "dQw4w9WgXcQ")
        XCTAssertEqual(segments.count, 2)
        XCTAssertEqual(segments[0].category, .sponsor)
        XCTAssertEqual(segments[0].startTime, 30.5)
        XCTAssertTrue(segments[0].contains(45.0))
        XCTAssertFalse(segments[0].contains(70.0))
        XCTAssertEqual(segments[1].category, .outro)
    }

    // MARK: - Return YouTube Dislike

    func testReturnDislikeParsing() throws {
        let json = """
        {
          "id": "abc123",
          "likes": 9000,
          "dislikes": 1000,
          "rating": 4.6,
          "viewCount": 250000
        }
        """
        let info = try ReturnDislikeClient.parseVotes(data: Data(json.utf8))
        XCTAssertEqual(info.likes, 9000)
        XCTAssertEqual(info.dislikes, 1000)
        XCTAssertEqual(info.likeRatio, 0.9, accuracy: 0.001)
    }

    // MARK: - Channel Atom RSS Feed

    func testChannelRSSParser() {
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns:media="http://search.yahoo.com/mrss/" xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <yt:videoId>rssVid1</yt:videoId>
            <yt:channelId>UCtest123</yt:channelId>
            <title>Latest Episode</title>
            <link rel="alternate" href="https://www.youtube.com/watch?v=rssVid1"/>
            <author><name>My Favorite Channel</name></author>
            <published>2026-12-01T14:00:00+00:00</published>
            <media:group>
              <media:thumbnail url="https://i.ytimg.com/vi/rssVid1/hqdefault.jpg"/>
              <media:community><media:statistics views="54321"/></media:community>
            </media:group>
          </entry>
          <entry>
            <yt:videoId>rssShort1</yt:videoId>
            <yt:channelId>UCtest123</yt:channelId>
            <title>Quick Short</title>
            <link rel="alternate" href="https://www.youtube.com/shorts/rssShort1"/>
            <author><name>My Favorite Channel</name></author>
            <published>2026-12-02T10:00:00+00:00</published>
          </entry>
        </feed>
        """

        let videos = ChannelRSSClient.parseAtomFeed(data: Data(xml.utf8))
        XCTAssertEqual(videos.count, 2)
        XCTAssertEqual(videos[0].id, "rssVid1")
        XCTAssertEqual(videos[0].channelName, "My Favorite Channel")
        XCTAssertFalse(videos[0].isShort)
        XCTAssertEqual(videos[0].viewCountText, "54.3K views")
        XCTAssertTrue(videos[1].isShort)
    }

    // MARK: - Takeout CSV & OPML Round-Trip

    func testTakeoutCSVAndOPMLRoundTrip() {
        let csv = """
        Channel Id,Channel Url,Channel Title
        UC_x5XG1OV2P6uZZ5FSM9Ttw,http://www.youtube.com/channel/UC_x5XG1OV2P6uZZ5FSM9Ttw,Google for Developers
        UCBJycsmduvYEL83R_U4JriQ,http://www.youtube.com/channel/UCBJycsmduvYEL83R_U4JriQ,"Marques Brownlee, MKBHD"
        UC_x5XG1OV2P6uZZ5FSM9Ttw,http://www.youtube.com/channel/UC_x5XG1OV2P6uZZ5FSM9Ttw,Duplicate Channel
        """

        let imported = TakeoutImporter.parse(data: Data(csv.utf8))
        XCTAssertEqual(imported.count, 2)
        XCTAssertEqual(imported[0].id, "UC_x5XG1OV2P6uZZ5FSM9Ttw")
        XCTAssertEqual(imported[1].name, "Marques Brownlee, MKBHD")

        let opml = TakeoutImporter.exportOPML(channels: imported)
        let reimported = TakeoutImporter.parse(data: Data(opml.utf8))
        XCTAssertEqual(reimported, imported)
    }

    func testParseBrowseSupportsLockupViewModel() throws {
        let json = """
        {
          "contents": {
            "twoColumnBrowseResultsRenderer": {
              "tabs": [{
                "tabRenderer": {
                  "content": {
                    "richGridRenderer": {
                      "contents": [{
                        "richItemRenderer": {
                          "content": {
                            "lockupViewModel": {
                              "contentId": "lkVid99",
                              "contentType": "LOCKUP_CONTENT_TYPE_VIDEO",
                              "contentImage": {
                                "thumbnailViewModel": {
                                  "image": { "sources": [{ "url": "https://i.ytimg.com/vi/lkVid99/hqdefault.jpg" }] },
                                  "overlays": [{
                                    "thumbnailBottomOverlayViewModel": {
                                      "badges": [{ "thumbnailBadgeViewModel": { "text": "14:22" } }]
                                    }
                                  }]
                                }
                              },
                              "metadata": {
                                "lockupMetadataViewModel": {
                                  "title": { "content": "Modern Lockup Video" },
                                  "metadata": {
                                    "contentMetadataViewModel": {
                                      "metadataRows": [
                                        { "metadataParts": [{ "text": { "content": "Lockup Creator" } }] },
                                        { "metadataParts": [{ "text": { "content": "98K views" } }, { "text": { "content": "1 day ago" } }] }
                                      ]
                                    }
                                  }
                                }
                              }
                            }
                          }
                        }
                      }]
                    }
                  }
                }
              }]
            }
          }
        }
        """

        let page = try InnerTubeParsers.parseBrowse(data: Data(json.utf8))
        XCTAssertEqual(page.videos.count, 1)
        XCTAssertEqual(page.videos[0].id, "lkVid99")
        XCTAssertEqual(page.videos[0].title, "Modern Lockup Video")
        XCTAssertEqual(page.videos[0].channelName, "Lockup Creator")
        XCTAssertEqual(page.videos[0].durationSeconds, 862)
        XCTAssertEqual(page.videos[0].viewCountText, "98K views")
    }

    // MARK: - Performance Audit Additions

    func testInnerTubeParsersSkipsNonContentSubtreesAndExtractsVisitorData() throws {
        let json = """
        {
          "responseContext": {
            "visitorData": "CgtWT19URVNUX1ZECg%3D%3D",
            "videoRenderer": { "videoId": "SHOULD_BE_SKIPPED", "title": { "simpleText": "Noise" } }
          },
          "topbar": {
            "videoRenderer": { "videoId": "TOPBAR_NOISE", "title": { "simpleText": "Noise" } }
          },
          "contents": {
            "videoRenderer": {
              "videoId": "realVid1",
              "title": { "simpleText": "Real Content" }
            }
          }
        }
        """
        let root = try InnerTubeParsers.parseJSONRoot(from: Data(json.utf8))
        XCTAssertEqual(InnerTubeParsers.extractVisitorData(from: root), "CgtWT19URVNUX1ZECg%3D%3D")
        let page = try InnerTubeParsers.parseBrowse(root: root)
        XCTAssertEqual(page.videos.map(\.id), ["realVid1"])
    }

    func testChannelRSSConcurrentParsingIsThreadSafe() async {
        let xml = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <yt:videoId>vidConcurrent</yt:videoId>
            <yt:channelId>UCconcurrent</yt:channelId>
            <title>Concurrent Entry</title>
            <author><name>Channel</name></author>
            <published>2026-12-01T14:00:00+00:00</published>
          </entry>
        </feed>
        """.utf8)

        let counts = await withTaskGroup(of: Int.self) { group in
            for _ in 0..<16 {
                group.addTask {
                    ChannelRSSClient.parseAtomFeed(data: xml).count
                }
            }
            var total = 0
            for await c in group { total += c }
            return total
        }
        XCTAssertEqual(counts, 16)
    }

    func testChannelRSSCacheTTLAndETag304() async throws {
        let xml = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <feed xmlns:yt="http://www.youtube.com/xml/schemas/2015" xmlns="http://www.w3.org/2005/Atom">
          <entry>
            <yt:videoId>cachedVid1</yt:videoId>
            <yt:channelId>UCcacheTest</yt:channelId>
            <title>Cached Entry</title>
            <author><name>Cache Channel</name></author>
            <published>2026-12-01T14:00:00+00:00</published>
          </entry>
        </feed>
        """.utf8)

        let state = MockURLProtocolState()
        MockRSSURLProtocol.handler = { request in
            state.recordCachePolicy(request.cachePolicy)
            let count = state.increment()
            if count == 1 {
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 200,
                    httpVersion: nil,
                    headerFields: ["ETag": "\"v1-etag\""]
                )!
                return (response, xml)
            } else {
                state.recordIfNoneMatch(request.value(forHTTPHeaderField: "If-None-Match"))
                let response = HTTPURLResponse(
                    url: request.url!,
                    statusCode: 304,
                    httpVersion: nil,
                    headerFields: ["ETag": "\"v1-etag\""]
                )!
                return (response, Data())
            }
        }
        defer { MockRSSURLProtocol.handler = nil }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockRSSURLProtocol.self]
        let client = ChannelRSSClient(session: URLSession(configuration: config), cacheTTL: 300)

        // 1st call hits network
        let first = try await client.fetchChannelVideos(channelId: "UCcacheTest")
        XCTAssertEqual(first.map(\.id), ["cachedVid1"])
        XCTAssertEqual(state.requestCount, 1)

        // 2nd call within TTL serves from cache without hitting network
        let second = try await client.fetchChannelVideos(channelId: "UCcacheTest")
        XCTAssertEqual(second.map(\.id), ["cachedVid1"])
        XCTAssertEqual(state.requestCount, 1)

        // Forced refresh sends If-None-Match and reuses cached videos on 304
        let third = try await client.fetchChannelVideos(channelId: "UCcacheTest", forceRefresh: true)
        XCTAssertEqual(third.map(\.id), ["cachedVid1"])
        XCTAssertEqual(state.requestCount, 2)
        XCTAssertEqual(state.lastIfNoneMatch, "\"v1-etag\"")
        XCTAssertEqual(state.lastCachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testSponsorBlockPrefixLengths() {
        XCTAssertEqual(SponsorBlockClient.sha256Prefix(for: "dQw4w9WgXcQ", length: 4), "5f6b")
        XCTAssertEqual(SponsorBlockClient.sha256Prefix(for: "dQw4w9WgXcQ", length: 5), "5f6b0")
        XCTAssertEqual(SponsorBlockClient.sha256Prefix(for: "dQw4w9WgXcQ", length: 0), "")
    }
}

private final class MockURLProtocolState: @unchecked Sendable {
    private let lock = NSLock()
    private var _requestCount = 0
    private var _lastIfNoneMatch: String?
    private var _lastCachePolicy: URLRequest.CachePolicy?

    var requestCount: Int {
        lock.lock(); defer { lock.unlock() }
        return _requestCount
    }

    var lastIfNoneMatch: String? {
        lock.lock(); defer { lock.unlock() }
        return _lastIfNoneMatch
    }

    var lastCachePolicy: URLRequest.CachePolicy? {
        lock.lock(); defer { lock.unlock() }
        return _lastCachePolicy
    }

    func increment() -> Int {
        lock.lock(); defer { lock.unlock() }
        _requestCount += 1
        return _requestCount
    }

    func recordIfNoneMatch(_ value: String?) {
        lock.lock(); defer { lock.unlock() }
        _lastIfNoneMatch = value
    }

    func recordCachePolicy(_ value: URLRequest.CachePolicy) {
        lock.lock(); defer { lock.unlock() }
        _lastCachePolicy = value
    }
}

private final class MockRSSURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            if !data.isEmpty {
                client?.urlProtocol(self, didLoad: data)
            }
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
