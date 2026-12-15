import XCTest
@testable import ClairCore

final class CommentsAndCategoriesTests: XCTestCase {

    // MARK: - Comments

    func testParseCommentsResolvesEntityPayloadsHeaderAndContinuation() throws {
        let json = """
        {
          "onResponseReceivedEndpoints": [
            { "reloadContinuationItemsCommand": { "targetId": "comments-section", "continuationItems": [
              { "commentsHeaderRenderer": {
                  "countText": { "runs": [{ "text": "2,463,732" }, { "text": " Comments" }] },
                  "commentsCount": { "runs": [{ "text": "2.4M" }] },
                  "sortMenu": { "sortFilterSubMenuRenderer": { "subMenuItems": [
                    { "title": "Top", "serviceEndpoint": { "continuationCommand": { "token": "TOP_TOKEN" } } },
                    { "title": "Newest", "serviceEndpoint": { "continuationCommand": { "token": "NEW_TOKEN" } } }
                  ] } }
              } }
            ] } },
            { "reloadContinuationItemsCommand": { "targetId": "comments-section", "continuationItems": [
              { "commentThreadRenderer": {
                  "replies": { "commentRepliesRenderer": { "contents": [
                    { "continuationItemRenderer": { "continuationEndpoint": { "continuationCommand": { "token": "REPLIES_TOKEN" } } } }
                  ] } },
                  "commentViewModel": { "commentViewModel": {
                    "commentKey": "KEY1", "toolbarStateKey": "STATE1", "commentId": "c1", "pinnedText": "Pinned by @Creator"
                  } }
              } },
              { "commentThreadRenderer": {
                  "commentViewModel": { "commentViewModel": { "commentKey": "KEY2", "toolbarStateKey": "STATE2", "commentId": "c2" } }
              } },
              { "commentThreadRenderer": {
                  "commentViewModel": { "commentViewModel": { "commentKey": "MISSING", "commentId": "c3" } }
              } },
              { "continuationItemRenderer": { "continuationEndpoint": { "continuationCommand": { "token": "NEXT_PAGE" } } } }
            ] } }
          ],
          "frameworkUpdates": { "entityBatchUpdate": { "mutations": [
            { "entityKey": "KEY1", "payload": { "commentEntityPayload": {
                "key": "KEY1",
                "properties": { "commentId": "c1", "content": { "content": "First!" }, "publishedTime": "2 days ago" },
                "author": { "channelId": "UCcreator", "displayName": "@Creator", "avatarThumbnailUrl": "//yt3.ggpht.com/a.jpg", "isCreator": true, "isVerified": true },
                "toolbar": { "likeCountNotliked": "1.2K", "replyCount": "34" }
            } } },
            { "entityKey": "STATE1", "payload": { "engagementToolbarStateEntityPayload": { "key": "STATE1", "heartState": "TOOLBAR_HEART_STATE_HEARTED" } } },
            { "entityKey": "KEY2", "payload": { "commentEntityPayload": {
                "key": "KEY2",
                "properties": { "commentId": "c2", "content": { "content": "Nice video" }, "publishedTime": "1 hour ago" },
                "author": { "channelId": "UCviewer", "displayName": "@viewer" },
                "toolbar": { "likeCountNotliked": " ", "replyCount": "" }
            } } },
            { "entityKey": "STATE2", "payload": { "engagementToolbarStateEntityPayload": { "key": "STATE2", "heartState": "TOOLBAR_HEART_STATE_UNHEARTED" } } }
          ] } }
        }
        """
        let page = try InnerTubeParsers.parseComments(data: Data(json.utf8))
        XCTAssertEqual(page.totalCountText, "2.4M")
        XCTAssertEqual(page.sortTokens[.top], "TOP_TOKEN")
        XCTAssertEqual(page.sortTokens[.newest], "NEW_TOKEN")
        XCTAssertEqual(page.continuationToken, "NEXT_PAGE")
        XCTAssertEqual(page.comments.map(\.id), ["c1", "c2"], "Comments without a matching entity payload are skipped")

        let first = page.comments[0]
        XCTAssertEqual(first.text, "First!")
        XCTAssertEqual(first.authorName, "@Creator")
        XCTAssertEqual(first.authorChannelId, "UCcreator")
        XCTAssertEqual(first.authorAvatarURL?.absoluteString, "https://yt3.ggpht.com/a.jpg")
        XCTAssertEqual(first.publishedText, "2 days ago")
        XCTAssertEqual(first.likeCountText, "1.2K")
        XCTAssertEqual(first.replyCountText, "34")
        XCTAssertEqual(first.repliesContinuation, "REPLIES_TOKEN")
        XCTAssertTrue(first.isPinned)
        XCTAssertTrue(first.isCreator)
        XCTAssertTrue(first.isVerified)
        XCTAssertTrue(first.isHearted)

        let second = page.comments[1]
        XCTAssertNil(second.likeCountText)
        XCTAssertNil(second.replyCountText)
        XCTAssertNil(second.repliesContinuation)
        XCTAssertFalse(second.isPinned)
        XCTAssertFalse(second.isHearted)
    }

    func testParseRepliesPageWithShowMoreButtonAndLegacyRenderer() throws {
        let json = """
        {
          "onResponseReceivedEndpoints": [
            { "appendContinuationItemsAction": { "continuationItems": [
              { "commentViewModel": { "commentKey": "R1", "commentId": "r1" } },
              { "commentRenderer": {
                  "commentId": "legacy1",
                  "authorText": { "simpleText": "@old" },
                  "contentText": { "runs": [{ "text": "Hello " }, { "text": "world" }] },
                  "publishedTimeText": { "runs": [{ "text": "3 years ago" }] },
                  "voteCount": { "simpleText": "12" },
                  "replyCount": 0,
                  "authorIsChannelOwner": true,
                  "creatorHeart": {}
              } },
              { "continuationItemRenderer": { "button": { "buttonRenderer": {
                  "text": { "runs": [{ "text": "Show more replies" }] },
                  "command": { "continuationCommand": { "token": "MORE_REPLIES" } }
              } } } }
            ] } }
          ],
          "frameworkUpdates": { "entityBatchUpdate": { "mutations": [
            { "entityKey": "R1", "payload": { "commentEntityPayload": {
                "properties": { "commentId": "r1", "content": { "content": "A reply" }, "replyLevel": 1 },
                "author": { "displayName": "@replier" },
                "toolbar": { "likeCountNotliked": "5" }
            } } }
          ] } }
        }
        """
        let page = try InnerTubeParsers.parseComments(data: Data(json.utf8))
        XCTAssertEqual(page.comments.map(\.id), ["r1", "legacy1"])
        XCTAssertEqual(page.comments[0].text, "A reply")
        XCTAssertEqual(page.comments[1].text, "Hello world")
        XCTAssertEqual(page.comments[1].likeCountText, "12")
        XCTAssertNil(page.comments[1].replyCountText)
        XCTAssertTrue(page.comments[1].isCreator)
        XCTAssertTrue(page.comments[1].isHearted)
        XCTAssertEqual(page.continuationToken, "MORE_REPLIES")
        XCTAssertNil(page.totalCountText)
        XCTAssertTrue(page.sortTokens.isEmpty)
    }

    func testParseNextExtractsCommentsContinuationAndCount() throws {
        let json = """
        {
          "contents": { "twoColumnWatchNextResults": { "results": { "results": { "contents": [
            { "itemSectionRenderer": { "sectionIdentifier": "comment-item-section", "contents": [
              { "continuationItemRenderer": { "continuationEndpoint": { "continuationCommand": { "token": "COMMENTS_TOKEN" } } } }
            ] } }
          ] } } } },
          "engagementPanels": [
            { "engagementPanelSectionListRenderer": {
                "panelIdentifier": "engagement-panel-comments-section",
                "header": { "engagementPanelTitleHeaderRenderer": {
                  "title": { "runs": [{ "text": "Comments" }] },
                  "contextualInfo": { "runs": [{ "text": "2.4M" }] }
                } }
            } }
          ]
        }
        """
        let next = try InnerTubeParsers.parseNext(data: Data(json.utf8))
        XCTAssertEqual(next.commentsContinuation, "COMMENTS_TOKEN")
        XCTAssertEqual(next.commentCountText, "2.4M")

        let merged = VideoDetails(id: "v", title: "t", channelId: "c", channelName: "n").merging(next: next)
        XCTAssertEqual(merged.commentsContinuation, "COMMENTS_TOKEN")
        XCTAssertEqual(merged.commentCountText, "2.4M")
    }

    func testParseNextWithCommentsTurnedOffHasNoToken() throws {
        let json = """
        {
          "contents": { "twoColumnWatchNextResults": { "results": { "results": { "contents": [
            { "itemSectionRenderer": { "sectionIdentifier": "comment-item-section", "contents": [
              { "messageRenderer": { "text": { "runs": [{ "text": "Comments are turned off." }] } } }
            ] } }
          ] } } } }
        }
        """
        let next = try InnerTubeParsers.parseNext(data: Data(json.utf8))
        XCTAssertNil(next.commentsContinuation)
    }

    // MARK: - Discover categories

    func testParseBrowseSupportsVideoCardRenderer() throws {
        let json = """
        {
          "contents": { "richGridRenderer": { "contents": [
            { "videoCardRenderer": {
                "videoId": "rz1B4B2yBZY",
                "thumbnail": { "thumbnails": [{ "url": "https://i.ytimg.com/vi/rz1B4B2yBZY/hqdefault.jpg" }] },
                "title": { "runs": [{ "text": "Launch Trailer" }] },
                "bylineText": { "runs": [{ "text": "Rockstar Games", "navigationEndpoint": { "browseEndpoint": { "browseId": "UC6VcWc1rAoWdBCM0JxrRQ3A" } } }] },
                "metadataText": { "simpleText": "90M views · 1 month ago" },
                "lengthText": { "simpleText": "1:31" }
            } },
            { "adSlotRenderer": { "videoCardRenderer": { "videoId": "AD" } } }
          ] } }
        }
        """
        let page = try InnerTubeParsers.parseBrowse(data: Data(json.utf8))
        XCTAssertEqual(page.videos.count, 1)
        let video = try XCTUnwrap(page.videos.first)
        XCTAssertEqual(video.id, "rz1B4B2yBZY")
        XCTAssertEqual(video.title, "Launch Trailer")
        XCTAssertEqual(video.channelName, "Rockstar Games")
        XCTAssertEqual(video.channelId, "UC6VcWc1rAoWdBCM0JxrRQ3A")
        XCTAssertEqual(video.viewCountText, "90M views")
        XCTAssertEqual(video.publishedText, "1 month ago")
        XCTAssertEqual(video.durationSeconds, 91)
    }

    func testDiscoverCategoriesHaveUniqueBrowseIds() {
        XCTAssertNil(DiscoverCategory.home.browseId)
        let ids = DiscoverCategory.allCases.compactMap(\.browseId)
        XCTAssertEqual(ids.count, DiscoverCategory.allCases.count - 1)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertTrue(ids.allSatisfy { $0.hasPrefix("UC") && $0.count == 24 })
    }
}
