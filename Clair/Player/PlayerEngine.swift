import Foundation
import SwiftUI
import SwiftData
import AVFoundation
import MediaPlayer
import OSLog
import ClairCore

private let playerLogger = Logger(subsystem: "com.clair.Clair", category: "PlayerEngine")

/// A subtitle track of the current video.
public struct SubtitleTrack: Identifiable, Equatable, Sendable {
    public let id: Int
    public let name: String
    public let languageTag: String?
}

public struct SponsorSkipToast: Identifiable, Equatable {
    public let id = UUID()
    public let category: SponsorCategory
    public let originalTime: Double
}

@MainActor
@Observable
public final class PlayerEngine {
    public let player: AVPlayer = AVPlayer()
    public let innerTube: InnerTubeClient
    public let channelRSS: ChannelRSSClient
    public let sponsorBlock: SponsorBlockClient
    public let returnDislike: ReturnDislikeClient

    // Playback state
    public var currentVideo: VideoDetails?
    public var currentStreams: PlaybackStreams?
    public var currentChapter: VideoChapter?
    public var isPlaying: Bool = false
    public var isLoading: Bool = false
    /// True while playback is wanted but AVPlayer is still waiting for data.
    public var isBuffering: Bool = false
    /// True while `/next` (related videos, chapters, comments token) is still on its way for `currentVideo`.
    public var isLoadingNext: Bool = false
    public var isPlayingOffline: Bool = false
    public var errorMessage: String?
    public var currentTime: Double = 0
    public var duration: Double = 0
    public var bufferedTime: Double = 0

    // Player presentation state
    public var isPlayerExpanded: Bool = false
    public var isFullscreen: Bool = false
    public var isPiPActive: Bool = false
    public var activeQuality: VideoQualityPreference = .auto
    public var playbackSpeed: Float = 1.0
    /// Subtitles the current stream or download comes with (HLS only).
    public private(set) var subtitleTracks: [SubtitleTrack] = []
    public private(set) var selectedSubtitle: SubtitleTrack?

    // SponsorBlock & RYD state
    public var sponsorSegments: [SponsorSegment] = []
    public var activeSkipToast: SponsorSkipToast?
    public var manualSkipSegment: SponsorSegment?
    public var dislikeInfo: DislikeInfo?

    // Internal references
    public var settings: AppSettings?
    public var modelContext: ModelContext?

    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var failedToEndObserver: NSObjectProtocol?
    private var stallMonitorTask: Task<Void, Never>?
    /// The user's intent, as opposed to `isPlaying`, which follows what AVPlayer is doing.
    private var wantsToPlay = false
    /// Recoveries since playback last ran well, so a dead stream ends in an error instead of a loop.
    private var recoveryAttempts = 0
    private var recoveringGeneration: Int?
    private var recoveryTask: Task<Void, Never>?
    /// Earliest known position (0...1 of the file) the current streams could not deliver.
    private var unreadableFrom: Double?
    private static let maxRecoveryAttempts = 3
    private static let stallTimeout = 15
    /// Only a safety net against a crash: pausing, leaving the app and changing video all save at once.
    private static let historySaveInterval: Double = 30
    private var resourceLoaders: [YouTubeResourceLoader] = []
    private var playbackGeneration: Int = 0
    private var playbackSetupTask: Task<Void, Never>?
    private let resourceLoaderQueue = DispatchQueue(label: "com.clair.resourceloader", qos: .userInitiated)
    private var skippedSegmentIDs: Set<String> = []
    private var lastHistorySaveTime: Double = 0
    /// False until `currentTime` belongs to `currentVideo`: saving before that would erase its resume position.
    private var canSaveProgress = false
    /// Position the current item still has to seek to. Until it gets there, its own clock (at 0) is ignored.
    private var pendingSeekTime: Double?
    private var cachedHistoryEntry: WatchHistoryEntry?
    private var subtitleGroup: AVMediaSelectionGroup?
    private var subtitleOptions: [AVMediaSelectionOption] = []
    private var loadTask: Task<Void, Never>?
    private var pauseSaveTask: Task<Void, Never>?
    private var toastDismissTask: Task<Void, Never>?
    private var artworkImage: UIImage?
    private var playbackEndObserver: NSObjectProtocol?
    private var systemObservers: [NSObjectProtocol] = []
    /// When AVPlayer last paused without `pause()` being called, e.g. because a phone call came in.
    private var systemPausedAt: Date?
    private var resumesAfterInterruption = false
    private var keepsPlayingInBackground = true

    public init(
        innerTube: InnerTubeClient = InnerTubeClient(streamSession: YouTubeResourceLoader.streamingSession),
        channelRSS: ChannelRSSClient = ChannelRSSClient(),
        sponsorBlock: SponsorBlockClient = SponsorBlockClient(),
        returnDislike: ReturnDislikeClient = ReturnDislikeClient()
    ) {
        self.innerTube = innerTube
        self.channelRSS = channelRSS
        self.sponsorBlock = sponsorBlock
        self.returnDislike = returnDislike
        configureAudioSession()
        configureRemoteCommands()
        installTimeObserver()
        installPlaybackEndObserver()
        installTimeControlObserver()
        installFailedToEndObserver()
        installSystemObservers()
        // Keep the stream's default audio and no subtitles: iOS would otherwise pick HLS tracks by device language.
        player.appliesMediaSelectionCriteriaAutomatically = false
    }

    private func updateCurrentChapter(at time: Double) {
        let next: VideoChapter?
        if let chapters = currentVideo?.chapters, !chapters.isEmpty {
            next = chapters.last { $0.startSeconds <= time + 0.5 } ?? chapters.first
        } else {
            next = nil
        }
        if currentChapter?.id != next?.id {
            currentChapter = next
        }
    }

    public func play(video summary: VideoSummary, expand: Bool = true) {
        if expand {
            isPlayerExpanded = true
        }
        load(videoId: summary.id, fallbackSummary: summary)
    }

    public func playOffline(item: DownloadedItem, expand: Bool = true) {
        if expand {
            isPlayerExpanded = true
        }
        loadTask?.cancel()
        saveWatchHistory(force: true)
        cancelPendingPlaybackSetup()
        player.replaceCurrentItem(with: nil)
        resetTransientState()
        isPlayingOffline = true
        activeQuality = item.mediaKind == .audio ? .audioOnly : .auto
        let details = item.details
        show(details)
        duration = Double(item.durationSeconds)
        if let thumbData = item.thumbnailData {
            artworkImage = UIImage(data: thumbData)
        }

        guard let localURL = item.localFileURL, FileManager.default.fileExists(atPath: localURL.path) else {
            errorMessage = "The downloaded file is missing."
            return
        }
        let playerItem = AVPlayerItem(url: localURL)
        playerItem.audioTimePitchAlgorithm = .timeDomain
        observePlayerItemStatus(playerItem, generation: playbackGeneration, isLastCandidate: true, onFailure: {})
        player.replaceCurrentItem(with: playerItem)
        let speed = settings?.defaultPlaybackSpeed ?? 1.0
        playbackSpeed = speed
        player.defaultRate = speed
        if let time = historyResumeTime(videoId: item.videoId) {
            pendingSeekTime = time
            seek(to: time)
        }
        canSaveProgress = true
        play()
        updateNowPlayingInfo()
        refreshDetails(details, of: item)
    }

    /// Shows what was saved with a download, following the current settings.
    private func show(_ details: OfflineDetails) {
        currentVideo = details.video
        let categories = settings?.enabledSponsorCategories ?? []
        sponsorSegments = details.sponsorSegments?.filter { categories.contains($0.category) } ?? []
        dislikeInfo = settings?.returnYouTubeDislikeEnabled ?? true ? details.dislikeInfo : nil
        updateCurrentChapter(at: currentTime)
    }

    /// With a network, adds related videos and comments, and updates what was saved. This also completes
    /// downloads made before chapters and segments were saved.
    private func refreshDetails(_ saved: OfflineDetails, of item: DownloadedItem) {
        isLoadingNext = true
        let fetcher = offlineDetailsFetcher
        let includeSponsorBlock = settings?.sponsorBlockEnabled ?? false
        let includeDislikes = settings?.returnYouTubeDislikeEnabled ?? true
        loadTask = Task { [weak self] in
            let (details, _) = await fetcher.fetch(
                updating: saved, includeSponsorBlock: includeSponsorBlock, includeDislikes: includeDislikes
            )
            guard !Task.isCancelled, let self else { return }
            self.isLoadingNext = false
            guard details != saved else { return }
            self.show(details)
            // It may have been deleted meanwhile.
            if item.modelContext != nil, !item.isDeleted, details.forSaving != saved.forSaving {
                item.details = details
                try? self.modelContext?.save()
            }
        }
    }

    public var offlineDetailsFetcher: OfflineDetailsFetcher {
        OfflineDetailsFetcher(innerTube: innerTube, sponsorBlock: sponsorBlock, returnDislike: returnDislike)
    }

    public func load(videoId: String, fallbackSummary: VideoSummary? = nil, autoPlay: Bool = true) {
        loadTask?.cancel()
        // Persist the outgoing video, then stop it: otherwise its playhead keeps ticking while the new
        // video loads and gets saved as the new video's watch history (wrong resume position).
        saveWatchHistory(force: true)
        cancelPendingPlaybackSetup()
        player.replaceCurrentItem(with: nil)
        resetTransientState()
        isLoading = true

        // Check offline download first. An audio-only one would look like a black screen, so it only plays from Downloads.
        if let context = modelContext,
           let downloaded = fetchDownloadedItem(videoId: videoId, in: context),
           downloaded.mediaKind == .video,
           let localURL = downloaded.localFileURL,
           FileManager.default.fileExists(atPath: localURL.path) {
            playOffline(item: downloaded, expand: isPlayerExpanded)
            return
        }

        if let fallback = fallbackSummary {
            currentVideo = VideoDetails(
                id: fallback.id,
                title: fallback.title,
                channelId: fallback.channelId,
                channelName: fallback.channelName,
                channelAvatarURL: fallback.channelAvatarURL,
                thumbnailURL: fallback.bestThumbnailURL,
                durationSeconds: fallback.durationSeconds ?? 0
            )
        }

        isLoadingNext = true
        loadTask = Task { [weak self] in
            guard let self else { return }
            let sbEnabled = self.settings?.sponsorBlockEnabled ?? false
            let sbCategories = self.settings?.enabledSponsorCategories ?? []
            let rydEnabled = self.settings?.returnYouTubeDislikeEnabled ?? true
            let innerTubeClient = self.innerTube

            // Kick off /next, SponsorBlock, and Return YouTube Dislike immediately alongside /player.
            // Each result is shown as soon as it arrives: a slow server must not hold back the others.
            async let nextTask: NextMetadata? = try? await innerTubeClient.fetchNext(videoId: videoId)
            async let segmentsDone: Void = self.loadSegments(videoId: videoId, enabled: sbEnabled, categories: sbCategories)
            async let votesDone: Void = self.loadVotes(videoId: videoId, enabled: rydEnabled)

            do {
                let (details, streams) = try await innerTubeClient.fetchPlayer(videoId: videoId)
                guard !Task.isCancelled else { return }

                self.currentVideo = details
                self.currentStreams = streams
                self.duration = Double(details.durationSeconds)
                self.activeQuality = self.settings?.preferredQuality ?? .auto
                self.playbackSpeed = self.settings?.defaultPlaybackSpeed ?? 1.0

                // A live stream restarts at the live edge.
                let resumeTime = details.isLive ? nil : self.historyResumeTime(videoId: videoId)
                if let resumeTime { self.currentTime = resumeTime }
                self.canSaveProgress = true
                self.updateCurrentChapter(at: self.currentTime)
                self.startPlayback(streams: streams, quality: self.activeQuality, seekTo: resumeTime, autoPlay: autoPlay)
                self.isLoading = false
                self.saveWatchHistory(force: true)

                let artworkURL = details.thumbnailURL ?? details.summary.bestThumbnailURL
                async let artworkDone: Void = self.loadArtwork(url: artworkURL)

                let nextMeta = await nextTask
                guard !Task.isCancelled else { return }

                if let nextMeta, let existing = self.currentVideo {
                    self.currentVideo = existing.merging(next: nextMeta)
                    self.updateCurrentChapter(at: self.currentTime)
                }
                self.isLoadingNext = false
                _ = await (segmentsDone, votesDone, artworkDone)
            } catch {
                guard !Task.isCancelled else { return }
                self.isLoading = false
                self.isLoadingNext = false
                self.errorMessage = error.localizedDescription
            }
        }
    }

    private func loadSegments(videoId: String, enabled: Bool, categories: [SponsorCategory]) async {
        guard enabled else { return }
        let segments = await sponsorBlock.fetchSegments(videoId: videoId, categories: categories)
        guard !Task.isCancelled else { return }
        sponsorSegments = segments
    }

    private func loadVotes(videoId: String, enabled: Bool) async {
        guard enabled else { return }
        let votes = await returnDislike.fetchVotes(videoId: videoId)
        guard !Task.isCancelled else { return }
        dislikeInfo = votes
    }

    private func loadArtwork(url: URL?) async {
        let image = await fetchArtwork(url: url)
        guard !Task.isCancelled else { return }
        artworkImage = image
        updateNowPlayingInfo()
    }

    public func selectQuality(_ quality: VideoQualityPreference) {
        guard activeQuality != quality, let streams = currentStreams else { return }
        let savedTime = currentTime
        let wasPlaying = isPlaying
        activeQuality = quality
        startPlayback(streams: streams, quality: quality, seekTo: savedTime, autoPlay: wasPlaying)
    }

    /// nil turns subtitles off.
    public func selectSubtitle(_ track: SubtitleTrack?) {
        guard let subtitleGroup, let item = player.currentItem else { return }
        item.select(track.map { subtitleOptions[$0.id] }, in: subtitleGroup)
        selectedSubtitle = track
    }

    /// Lists the subtitles of an item that just became ready. A download shows its own straight away; a new
    /// stream of the same video (other quality, recovery) keeps the ones chosen.
    private func loadSubtitles(of item: AVPlayerItem, generation: Int) async {
        let group = try? await item.asset.loadMediaSelectionGroup(for: .legible)
        guard playbackGeneration == generation, item === player.currentItem else { return }
        var options = group?.options.filter { !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles) } ?? []
        if isPlayingOffline, let group {
            // The others are listed in the manifest but were not downloaded.
            let saved = (item.asset as? AVURLAsset)?.assetCache?.mediaSelectionOptions(in: group) ?? []
            options = options.filter(saved.contains)
        }
        let previous = selectedSubtitle
        subtitleGroup = group
        subtitleOptions = options
        subtitleTracks = options.enumerated().map { index, option in
            SubtitleTrack(id: index, name: option.displayName, languageTag: option.extendedLanguageTag)
        }
        if let previous {
            selectSubtitle(subtitleTracks.first { $0.name == previous.name && $0.languageTag == previous.languageTag })
        } else if isPlayingOffline {
            selectSubtitle(subtitleTracks.first)
        }
    }

    public func setPlaybackSpeed(_ speed: Float) {
        playbackSpeed = speed
        player.defaultRate = speed
        if isPlaying {
            player.rate = speed
        }
        updateNowPlayingInfo()
    }

    public func play() {
        // First, so the button changes at once.
        wantsToPlay = true
        isPlaying = true
        pauseSaveTask?.cancel()
        if let item = player.currentItem, let end = playableDuration(of: item),
           item.currentTime().seconds >= end - 0.25 {
            // Finished: playing from the end would do nothing.
            skippedSegmentIDs = []
            seek(to: 0)
        }
        activateAudioSession()
        player.defaultRate = playbackSpeed
        player.play()
        player.rate = playbackSpeed
        updateNowPlayingInfo()
    }

    public func pause() {
        wantsToPlay = false
        resumesAfterInterruption = false
        isPlaying = false
        player.pause()
        updateNowPlayingInfo()
        // Saving refreshes every list that shows the history, on the main thread: doing it now would hold
        // back the button's change.
        pauseSaveTask?.cancel()
        pauseSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.saveWatchHistory(force: true)
        }
    }

    public func togglePlayPause() {
        if errorMessage != nil, !isPlayingOffline, let videoId = currentVideo?.id {
            // The current item is dead: playing it again would do nothing.
            load(videoId: videoId)
        } else if isPlaying {
            pause()
        } else {
            play()
        }
    }

    public func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        if pendingSeekTime != nil || player.currentItem?.status != .readyToPlay { pendingSeekTime = clamped }
        let cmTime = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = clamped
        updateCurrentChapter(at: clamped)
        updateNowPlayingInfo()
    }

    public func skip(by delta: Double) {
        seek(to: currentTime + delta)
    }

    public func undoSponsorSkip() {
        guard let toast = activeSkipToast else { return }
        activeSkipToast = nil
        seek(to: toast.originalTime)
    }

    public func performManualSponsorSkip() {
        guard let segment = manualSkipSegment else { return }
        skippedSegmentIDs.insert(segment.uuid)
        manualSkipSegment = nil
        seek(to: segment.endTime)
    }

    public func stopAndClear() {
        loadTask?.cancel()
        cancelPendingPlaybackSetup()
        saveWatchHistory(force: true)
        player.pause()
        player.replaceCurrentItem(with: nil)
        isPlaying = false
        isPlayerExpanded = false
        isFullscreen = false
        currentVideo = nil
        resetTransientState()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    // MARK: - Private Playback Helpers

    private func resetTransientState() {
        currentStreams = nil
        errorMessage = nil
        isLoading = false
        isLoadingNext = false
        canSaveProgress = false
        pendingSeekTime = nil
        currentTime = 0
        duration = 0
        bufferedTime = 0
        currentChapter = nil
        isPlayingOffline = false
        sponsorSegments = []
        skippedSegmentIDs = []
        activeSkipToast = nil
        manualSkipSegment = nil
        dislikeInfo = nil
        artworkImage = nil
        lastHistorySaveTime = 0
        cachedHistoryEntry = nil
        clearSubtitles()
        selectedSubtitle = nil
        wantsToPlay = false
        isBuffering = false
        recoveryAttempts = 0
    }

    private func clearSubtitles() {
        subtitleTracks = []
        subtitleOptions = []
        subtitleGroup = nil
    }

    /// One way of feeding a video to AVPlayer, tried in order until one reaches `readyToPlay`.
    private enum PlaybackCandidate {
        case hls(URL)
        /// Adaptive video-only H.264 MP4 + M4A audio, merged into one AVMutableComposition.
        case merged(video: URL, audio: URL)
        case single(URL, isAudioOnly: Bool)

        var logDescription: String {
            switch self {
            case .hls: return "hls"
            case .merged: return "adaptive video+audio"
            case .single(_, let audioOnly): return audioOnly ? "audio-only" : "single file"
            }
        }
    }

    private func playbackCandidates(streams: PlaybackStreams, quality: VideoQualityPreference) -> [PlaybackCandidate] {
        let audioURL = streams.bestAudioStream?.url
        var videoCandidates: [PlaybackCandidate] = []
        if let hls = streams.hlsManifestURL {
            videoCandidates.append(.hls(hls))
        }
        if let video = streams.adaptiveMP4VideoStream(maxHeight: quality.maxHeight), let audioURL {
            videoCandidates.append(.merged(video: video.url, audio: audioURL))
        }
        // The video-only file is silent: use it alone only when there is no audio to merge with it.
        let videoOnlyURL = audioURL == nil ? nil : streams.bestAdaptiveMP4VideoStream?.url
        for url in streams.playableVideoURLs where url != streams.hlsManifestURL && url != videoOnlyURL {
            videoCandidates.append(.single(url, isAudioOnly: false))
        }
        let audioCandidates: [PlaybackCandidate] = audioURL.map { [.single($0, isAudioOnly: true)] } ?? []
        // Never fall back from video to audio-only: it looks like a black, broken video.
        return quality == .audioOnly ? audioCandidates + videoCandidates : videoCandidates
    }

    private func cancelPendingPlaybackSetup() {
        playbackGeneration += 1
        playbackSetupTask?.cancel()
        playbackSetupTask = nil
        stallMonitorTask?.cancel()
        stallMonitorTask = nil
        recoveryTask?.cancel()
        recoveryTask = nil
        unreadableFrom = nil
        statusObservation?.invalidate()
        statusObservation = nil
        resourceLoaders.forEach { $0.cancelAll() }
        resourceLoaders = []
    }

    private func startPlayback(
        streams: PlaybackStreams,
        quality: VideoQualityPreference,
        seekTo: Double? = nil,
        autoPlay: Bool = true,
        candidateIndex: Int = 0
    ) {
        let candidates = playbackCandidates(streams: streams, quality: quality)
        guard candidateIndex < candidates.count else {
            errorMessage = "No playable stream found for this video."
            isPlaying = false
            return
        }
        let candidate = candidates[candidateIndex]
        playerLogger.notice("Starting playback candidate[\(candidateIndex)] kind=\(candidate.logDescription, privacy: .public) ua=\(streams.userAgent ?? "default", privacy: .public)")

        cancelPendingPlaybackSetup()
        let generation = playbackGeneration
        wantsToPlay = autoPlay
        pendingSeekTime = seekTo.flatMap { $0 > 1 ? $0 : nil }
        clearSubtitles()
        startStallMonitor(generation: generation)

        let tryNext: @MainActor @Sendable () -> Void = { [weak self] in
            guard let self, self.playbackGeneration == generation else { return }
            self.startPlayback(
                streams: streams,
                quality: quality,
                seekTo: self.currentTime > 1 ? self.currentTime : seekTo,
                autoPlay: self.wantsToPlay,
                candidateIndex: candidateIndex + 1
            )
        }

        let install: (AVPlayerItem) -> Void = { [weak self] item in
            guard let self, self.playbackGeneration == generation else { return }
            item.audioTimePitchAlgorithm = .timeDomain
            if case .hls = candidate, quality != .auto, quality != .audioOnly {
                // A square box: vertical videos count their quality on the width.
                if let height = quality.maxHeight {
                    let longSide = CGFloat(height) * 16 / 9
                    item.preferredMaximumResolution = CGSize(width: longSide, height: longSide)
                }
            }
            self.observePlayerItemStatus(item, generation: generation, isLastCandidate: candidateIndex + 1 >= candidates.count, onFailure: tryNext)
            self.player.replaceCurrentItem(with: item)
            if let target = self.pendingSeekTime {
                self.player.seek(to: CMTime(seconds: target, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
            }
            if self.wantsToPlay {
                self.play()
            }
        }

        switch candidate {
        case .hls(let url):
            install(AVPlayerItem(asset: makeAsset(url: url, isHLS: true, isAudioOnly: false, userAgent: streams.userAgent)))
        case .single(let url, let audioOnly):
            install(AVPlayerItem(asset: makeAsset(url: url, isHLS: false, isAudioOnly: audioOnly, userAgent: streams.userAgent)))
        case .merged(let videoURL, let audioURL):
            let videoAsset = makeAsset(url: videoURL, isHLS: false, isAudioOnly: false, userAgent: streams.userAgent)
            let audioAsset = makeAsset(url: audioURL, isHLS: false, isAudioOnly: true, userAgent: streams.userAgent)
            playbackSetupTask = Task { [weak self] in
                do {
                    let composition = try await Self.makeMergedComposition(video: videoAsset, audio: audioAsset)
                    guard !Task.isCancelled else { return }
                    install(AVPlayerItem(asset: composition))
                } catch {
                    guard !Task.isCancelled, let self, self.playbackGeneration == generation else { return }
                    playerLogger.error("Merging adaptive streams failed (candidate \(candidateIndex)): \(error.localizedDescription, privacy: .public)")
                    tryNext()
                }
            }
        }
    }

    /// Builds an AVAsset for one stream. Non-HLS googlevideo URLs go through YouTubeResourceLoader (chunked `&range=` reads).
    private func makeAsset(url: URL, isHLS: Bool, isAudioOnly: Bool, userAgent: String?) -> AVURLAsset {
        if !isHLS, let proxied = YouTubeResourceLoader.proxiedURL(for: url) {
            let generation = playbackGeneration
            let loader = YouTubeResourceLoader(originalURL: url, userAgent: userAgent, isAudioOnly: isAudioOnly) { [weak self] position in
                Task { @MainActor [weak self] in
                    guard let self, self.playbackGeneration == generation else { return }
                    self.unreadableFrom = min(self.unreadableFrom ?? 1, position)
                }
            }
            resourceLoaders.append(loader)
            let asset = AVURLAsset(url: proxied)
            asset.resourceLoader.setDelegate(loader, queue: resourceLoaderQueue)
            return asset
        }
        var options: [String: Any] = [:]
        if let userAgent, !userAgent.isEmpty {
            options[AVURLAssetHTTPUserAgentKey] = userAgent
        }
        return AVURLAsset(url: url, options: options.isEmpty ? nil : options)
    }

    private static func makeMergedComposition(video: AVURLAsset, audio: AVURLAsset) async throws -> AVMutableComposition {
        async let videoMeta = video.load(.tracks, .duration)
        async let audioMeta = audio.load(.tracks, .duration)
        let ((videoTracks, videoDuration), (audioTracks, audioDuration)) = try await (videoMeta, audioMeta)

        guard let videoTrack = videoTracks.first(where: { $0.mediaType == .video }),
              let audioTrack = audioTracks.first(where: { $0.mediaType == .audio }) else {
            throw NSError(domain: "PlayerEngine", code: -1, userInfo: [NSLocalizedDescriptionKey: "Adaptive stream is missing a video or audio track."])
        }
        let transform = try await videoTrack.load(.preferredTransform)

        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid),
              let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw NSError(domain: "PlayerEngine", code: -2, userInfo: [NSLocalizedDescriptionKey: "Could not create composition tracks."])
        }
        try compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: videoDuration), of: videoTrack, at: .zero)
        try compAudio.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(audioDuration, videoDuration)), of: audioTrack, at: .zero)
        compVideo.preferredTransform = transform
        return composition
    }

    private func observePlayerItemStatus(
        _ item: AVPlayerItem,
        generation: Int,
        isLastCandidate: Bool,
        onFailure: @escaping @MainActor @Sendable () -> Void
    ) {
        statusObservation?.invalidate()
        var wasReady = false
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observedItem, _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                if observedItem.status == .failed {
                    let errDesc = observedItem.error?.localizedDescription ?? "Unknown error"
                    let logComment = observedItem.errorLog()?.events.last?.errorComment ?? ""
                    let logStatus = observedItem.errorLog()?.events.last?.errorStatusCode ?? 0
                    playerLogger.error("AVPlayerItem failed: \(errDesc, privacy: .public) status=\(logStatus) comment=\(logComment, privacy: .public)")
                    if wasReady || isLastCandidate {
                        // Broke mid-video, or nothing left to try: these URLs are dead, so ask for new ones.
                        self.recoverPlayback(reason: errDesc)
                    } else {
                        onFailure()
                    }
                } else if observedItem.status == .readyToPlay {
                    playerLogger.notice("AVPlayerItem readyToPlay")
                    if !wasReady { Task { await self.loadSubtitles(of: observedItem, generation: generation) } }
                    wasReady = true
                    self.errorMessage = nil
                    if let end = self.playableDuration(of: observedItem), end < observedItem.duration.seconds {
                        // Otherwise the player would go on in silence until the declared end.
                        observedItem.forwardPlaybackEndTime = CMTime(seconds: end, preferredTimescale: 600)
                    }
                    self.finishPendingSeek(generation: generation)
                }
            }
        }
    }

    /// Real length of an item that is ready; nil for live streams.
    private func playableDuration(of item: AVPlayerItem) -> Double? {
        let declared = item.duration.seconds
        guard declared.isFinite, declared > 0 else { return nil }
        guard activeQuality == .audioOnly else { return declared }
        return AudioDuration.corrected(declared: declared, videoSeconds: currentVideo?.durationSeconds ?? 0)
    }

    /// Seeks again now that the item is ready (a completion handler isn't allowed before), then trusts its clock.
    private func finishPendingSeek(generation: Int) {
        guard let target = pendingSeekTime else { return }
        player.seek(
            to: CMTime(seconds: target, preferredTimescale: 600),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        ) { [weak self] finished in
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                if finished && self.pendingSeekTime == target {
                    self.pendingSeekTime = nil
                } else if let latest = self.pendingSeekTime, latest != target {
                    self.finishPendingSeek(generation: generation)
                } else if !finished {
                    self.pendingSeekTime = nil
                }
            }
        }
    }

    // MARK: - Recovery

    /// Fetches new stream URLs and resumes at the current position.
    private func recoverPlayback(reason: String) {
        guard let videoId = currentVideo?.id, !videoId.isEmpty else { return }
        let generation = playbackGeneration
        guard recoveringGeneration != generation else { return }
        guard !isPlayingOffline, recoveryAttempts < Self.maxRecoveryAttempts else {
            failPlayback(message: reason)
            return
        }
        recoveryAttempts += 1
        recoveringGeneration = generation
        playerLogger.notice("Recovering playback (attempt \(self.recoveryAttempts)): \(reason, privacy: .public)")

        recoveryTask = Task { [weak self] in
            guard let self else { return }
            let result: Result<PlaybackStreams, Error>
            do {
                result = .success(try await self.innerTube.fetchPlayer(videoId: videoId).1)
            } catch {
                result = .failure(error)
            }
            // Another video, quality change or stop happened meanwhile.
            guard self.playbackGeneration == generation else { return }
            self.recoveringGeneration = nil
            // Done: `startPlayback` and `failPlayback` below must not cancel the task they run in.
            self.recoveryTask = nil

            switch result {
            case .success(let streams):
                self.currentStreams = streams
                let isLiveStream = self.player.currentItem?.duration.isIndefinite ?? false
                self.startPlayback(
                    streams: streams,
                    quality: self.activeQuality,
                    seekTo: isLiveStream ? nil : self.currentTime,
                    autoPlay: self.wantsToPlay
                )
            case .failure(let error):
                // While the item is only stalled (e.g. no network), leave it: AVPlayer resumes by itself,
                // and the stall monitor asks again.
                if self.player.currentItem == nil || self.player.currentItem?.status == .failed {
                    self.failPlayback(message: error.localizedDescription)
                }
            }
        }
    }

    private func failPlayback(message: String) {
        cancelPendingPlaybackSetup()
        player.pause()
        wantsToPlay = false
        isPlaying = false
        isBuffering = false
        errorMessage = message
    }

    /// Ticks every second. Counts ticks instead of comparing dates, so time spent suspended is not a stall.
    private func startStallMonitor(generation: Int) {
        stallMonitorTask = Task { [weak self] in
            var stalledTicks = 0
            var healthyTicks = 0
            var lastTime = -1.0
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let self, self.playbackGeneration == generation else { return }
                let time = self.player.currentTime().seconds
                let isStalled = self.wantsToPlay
                    && (self.player.currentItem == nil || self.player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
                    && (!time.isFinite || time == lastTime)
                lastTime = time
                if self.wantsToPlay, self.isNearUnreadablePart(at: time) {
                    self.recoverPlayback(reason: "The video stopped loading.")
                    continue
                }
                if isStalled {
                    healthyTicks = 0
                    stalledTicks += 1
                    if stalledTicks >= Self.stallTimeout {
                        stalledTicks = 0
                        self.recoverPlayback(reason: "The video stopped loading.")
                    }
                } else {
                    stalledTicks = 0
                    if self.player.timeControlStatus == .playing {
                        healthyTicks += 1
                        if healthyTicks >= 30 { self.recoveryAttempts = 0 }
                    }
                }
            }
        }
    }

    /// AVPlayer reads far ahead, so a failed chunk only matters once the playhead gets close. File position maps
    /// to time only roughly (variable bitrate), hence the margin.
    private func isNearUnreadablePart(at time: Double) -> Bool {
        guard let unreadableFrom, duration > 0, time.isFinite else { return false }
        return time >= unreadableFrom * duration - max(10, duration * 0.05)
    }

    private func installTimeControlObserver() {
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let status = self.player.timeControlStatus
                self.isBuffering = status == .waitingToPlayAtSpecifiedRate && self.player.currentItem != nil
                // Picture in Picture and system interruptions pause AVPlayer without going through `pause()`.
                if status == .paused, let item = self.player.currentItem, item.status == .readyToPlay {
                    let pausedBySystem = self.wantsToPlay
                    if pausedBySystem { self.systemPausedAt = Date() }
                    self.wantsToPlay = false
                    self.isPlaying = false
                    // `pause()` saves by itself, but Picture in Picture and interruptions don't go through it.
                    if pausedBySystem { self.saveWatchHistory(force: true) }
                } else if status == .playing {
                    self.wantsToPlay = true
                    self.isPlaying = true
                }
                self.updateNowPlayingInfo()
            }
        }
    }

    private func installFailedToEndObserver() {
        failedToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            let reason = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, let item, item === self.player.currentItem else { return }
                self.wantsToPlay = true
                self.recoverPlayback(reason: reason ?? "The video stopped loading.")
            }
        }
    }

    private func configureAudioSession() {
        DispatchQueue.global(qos: .userInitiated).async {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .moviePlayback, options: [])
        }
    }

    /// Only when playback starts: activating the session stops other apps' audio.
    private func activateAudioSession() {
        DispatchQueue.global(qos: .userInitiated).async {
            try? AVAudioSession.sharedInstance().setActive(true)
        }
    }

    public func setKeepsPlayingInBackground(_ enabled: Bool) {
        keepsPlayingInBackground = enabled
        // `.pauses` would also be a risk for Picture in Picture; `.automatic` pauses video without it.
        player.audiovisualBackgroundPlaybackPolicy = enabled ? .continuesIfPossible : .automatic
    }

    private func installSystemObservers() {
        let center = NotificationCenter.default
        systemObservers.append(center.addObserver(
            forName: AVAudioSession.interruptionNotification, object: nil, queue: .main
        ) { [weak self] note in
            let type = (note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt)
                .flatMap(AVAudioSession.InterruptionType.init(rawValue:))
            let options = AVAudioSession.InterruptionOptions(
                rawValue: note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
            )
            Task { @MainActor [weak self] in
                guard let self else { return }
                if type == .began {
                    // AVPlayer may have reported its pause just before this notification.
                    let justPaused = self.systemPausedAt.map { Date().timeIntervalSince($0) < 2 } ?? false
                    self.resumesAfterInterruption = self.wantsToPlay || justPaused
                } else if type == .ended, self.resumesAfterInterruption {
                    self.resumesAfterInterruption = false
                    if options.contains(.shouldResume), self.player.currentItem != nil { self.play() }
                }
            }
        })
        systemObservers.append(center.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // `pause()` may still be waiting to save, and iOS is about to suspend the app.
                self.saveWatchHistory(force: true)
                // iOS pauses videos by itself, but not files or streams with sound only.
                guard !self.keepsPlayingInBackground, self.activeQuality == .audioOnly, self.isPlaying else { return }
                self.pause()
            }
        })
    }

    private func configureRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.play() }
            return .success
        }
        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause() }
            return .success
        }
        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlayPause() }
            return .success
        }
        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(by: 15) }
            return .success
        }
        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.skip(by: -15) }
            return .success
        }
        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let posEvent = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            Task { @MainActor in self?.seek(to: posEvent.positionTime) }
            return .success
        }
    }

    private func installTimeObserver() {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserver = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] cmTime in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let secs = cmTime.seconds
                guard secs.isFinite, self.pendingSeekTime == nil else { return }
                if abs(self.currentTime - secs) >= 0.05 {
                    self.currentTime = secs
                }
                // Waiting for data still counts as playing, so the button stays on "pause".
                let playingNow = self.player.timeControlStatus != .paused
                if self.isPlaying != playingNow {
                    self.isPlaying = playingNow
                }

                if let item = self.player.currentItem {
                    if let dur = self.playableDuration(of: item), abs(self.duration - dur) >= 0.5 {
                        self.duration = dur
                    }
                    if let range = item.loadedTimeRanges.first?.timeRangeValue {
                        let end = (range.start + range.duration).seconds
                        if end.isFinite && abs(self.bufferedTime - end) >= 0.5 {
                            self.bufferedTime = end
                        }
                    }
                }

                self.updateCurrentChapter(at: secs)
                self.evaluateSponsorBlock(at: secs)
                if abs(secs - self.lastHistorySaveTime) >= Self.historySaveInterval {
                    self.saveWatchHistory(force: false)
                }
            }
        }
    }

    private func installPlaybackEndObserver() {
        playbackEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let item = note.object as? AVPlayerItem
            Task { @MainActor [weak self] in
                guard let self, let item, item === self.player.currentItem else { return }
                self.wantsToPlay = false
                self.isPlaying = false
                self.saveWatchHistory(force: true)
            }
        }
    }

    private func evaluateSponsorBlock(at time: Double) {
        // Segments can arrive before the video: skipping then would be lost when playback starts.
        guard player.currentItem != nil, let settings, settings.sponsorBlockEnabled, !sponsorSegments.isEmpty else {
            if manualSkipSegment != nil { manualSkipSegment = nil }
            return
        }

        if let active = sponsorSegments.first(where: { $0.contains(time) }) {
            let action = settings.action(for: active.category)
            switch action {
            case .autoSkip:
                if !skippedSegmentIDs.contains(active.uuid) {
                    skippedSegmentIDs.insert(active.uuid)
                    let original = time
                    seek(to: active.endTime)
                    showSkipToast(category: active.category, originalTime: original)
                }
                if manualSkipSegment != nil { manualSkipSegment = nil }
            case .manualButton:
                let nextManual = skippedSegmentIDs.contains(active.uuid) ? nil : active
                if manualSkipSegment != nextManual { manualSkipSegment = nextManual }
            case .disabled:
                if manualSkipSegment != nil { manualSkipSegment = nil }
            }
        } else {
            if manualSkipSegment != nil { manualSkipSegment = nil }
        }
    }

    private func showSkipToast(category: SponsorCategory, originalTime: Double) {
        toastDismissTask?.cancel()
        activeSkipToast = SponsorSkipToast(category: category, originalTime: originalTime)
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_000_000_000)
            guard !Task.isCancelled else { return }
            self?.activeSkipToast = nil
        }
    }

    private func updateNowPlayingInfo() {
        guard let video = currentVideo else { return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: video.title,
            MPMediaItemPropertyArtist: video.channelName,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: currentTime,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? Double(playbackSpeed) : 0.0
        ]
        if let artworkImage {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: artworkImage.size) { _ in artworkImage }
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func fetchArtwork(url: URL?) async -> UIImage? {
        guard let url else { return nil }
        return await ImageCache.shared.image(for: url, targetPixelSize: 640)
    }

    // MARK: - SwiftData Persistence Helpers

    private func fetchDownloadedItem(videoId: String, in context: ModelContext) -> DownloadedItem? {
        let descriptor = FetchDescriptor<DownloadedItem>(predicate: #Predicate { $0.videoId == videoId })
        return try? context.fetch(descriptor).first
    }

    private func historyResumeTime(videoId: String) -> Double? {
        guard let context = modelContext else { return nil }
        let descriptor = FetchDescriptor<WatchHistoryEntry>(predicate: #Predicate { $0.videoId == videoId })
        guard let entry = try? context.fetch(descriptor).first else { return nil }
        return (entry.watchedSeconds > 5 && entry.progress < 0.95) ? entry.watchedSeconds : nil
    }

    private func saveWatchHistory(force: Bool) {
        guard canSaveProgress, let context = modelContext, let video = currentVideo, !video.id.isEmpty else { return }
        lastHistorySaveTime = currentTime
        let videoId = video.id

        let existing: WatchHistoryEntry?
        // The cached entry has no context once the user or a sync has deleted it.
        if let cached = cachedHistoryEntry, cached.modelContext != nil, cached.videoId == videoId {
            existing = cached
        } else {
            let descriptor = FetchDescriptor<WatchHistoryEntry>(predicate: #Predicate { $0.videoId == videoId })
            existing = try? context.fetch(descriptor).first
            cachedHistoryEntry = existing
        }

        if let existing {
            existing.watchedSeconds = currentTime
            // Replaced rather than kept at its highest: older versions saved twice the length of audio-only streams.
            if duration >= 1 { existing.durationSeconds = Int(duration) }
            existing.lastWatchedAt = Date()
        } else {
            let entry = WatchHistoryEntry(
                videoId: video.id,
                title: video.title,
                channelId: video.channelId,
                channelName: video.channelName,
                thumbnailURLString: video.thumbnailURL?.absoluteString ?? video.summary.bestThumbnailURL?.absoluteString,
                durationSeconds: max(video.durationSeconds, Int(duration)),
                watchedSeconds: currentTime,
                lastWatchedAt: Date()
            )
            context.insert(entry)
            cachedHistoryEntry = entry
        }
        if force {
            try? context.save()
        }
    }
}
