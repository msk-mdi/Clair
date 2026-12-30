import Foundation

/// What the player shows around a downloaded video: chapters, description, SponsorBlock segments and votes.
public struct OfflineDetails: Codable, Sendable, Equatable {
    public var video: VideoDetails
    /// Every category, so changing the SponsorBlock settings also applies to downloads. nil if never fetched.
    public var sponsorSegments: [SponsorSegment]?
    public var dislikeInfo: DislikeInfo?

    public init(video: VideoDetails, sponsorSegments: [SponsorSegment]? = nil, dislikeInfo: DislikeInfo? = nil) {
        self.video = video
        self.sponsorSegments = sponsorSegments
        self.dislikeInfo = dislikeInfo
    }

    public var forSaving: OfflineDetails {
        OfflineDetails(video: video.forOfflineUse, sponsorSegments: sponsorSegments, dislikeInfo: dislikeInfo)
    }
}

/// Completes the details of a download with whatever can be reached, and keeps the rest as it was.
public struct OfflineDetailsFetcher: Sendable {
    private let innerTube: InnerTubeClient
    private let sponsorBlock: SponsorBlockClient
    private let returnDislike: ReturnDislikeClient

    public init(innerTube: InnerTubeClient, sponsorBlock: SponsorBlockClient, returnDislike: ReturnDislikeClient) {
        self.innerTube = innerTube
        self.sponsorBlock = sponsorBlock
        self.returnDislike = returnDislike
    }

    /// `isComplete` is false if chapters or segments could not be fetched. Votes are optional.
    public func fetch(
        updating saved: OfflineDetails,
        includeSponsorBlock: Bool,
        includeDislikes: Bool
    ) async -> (details: OfflineDetails, isComplete: Bool) {
        let videoId = saved.video.id
        async let nextTask = try? innerTube.fetchNext(videoId: videoId)
        async let segmentsTask = includeSponsorBlock ? sponsorBlock.loadSegments(videoId: videoId) : nil
        async let votesTask = includeDislikes ? returnDislike.fetchVotes(videoId: videoId) : nil
        let (next, segments, votes) = await (nextTask, segmentsTask, votesTask)

        var details = saved
        if let next { details.video = saved.video.merging(next: next) }
        if let segments { details.sponsorSegments = segments }
        if let votes { details.dislikeInfo = votes }
        return (details, next != nil && (segments != nil || !includeSponsorBlock))
    }
}
