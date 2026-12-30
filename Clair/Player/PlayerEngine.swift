import Foundation
import SwiftUI
import SwiftData
import AVFoundation
import MediaPlayer
import OSLog
import ClairCore

private let playerLogger = Logger(subsystem: "com.clair.Clair", category: "PlayerEngine")

/// A subtitle track of the current video.
struct SubtitleTrack: Identifiable, Equatable, Sendable {
    let id: Int
    let name: String
    let languageTag: String?
}

struct SponsorSkipToast: Identifiable, Equatable {
    let id = UUID()
    let category: SponsorCategory
    let originalTime: Double
}

@MainActor
@Observable
final class PlayerEngine {
    let player: AVPlayer = AVPlayer()
    let innerTube = InnerTubeClient(streamSession: YouTubeResourceLoader.streamingSession)
    let channelRSS = ChannelRSSClient()
    let sponsorBlock = SponsorBlockClient()
    let returnDislike = ReturnDislikeClient()

    // Playback state
    var currentVideo: VideoDetails?
    var currentStreams: PlaybackStreams?
    var currentChapter: VideoChapter?
    var isPlaying = false
    var isLoading = false
    /// True while playback is wanted but AVPlayer is still waiting for data.
    var isBuffering = false
    /// True while `/next` (related videos, chapters, comments token) is still on its way for `currentVideo`.
    var isLoadingNext = false
    var isPlayingOffline = false
    var errorMessage: String?
    var currentTime = 0.0
    var duration = 0.0
    var bufferedTime = 0.0

    // Player presentation state
    var isPlayerExpanded = false
    var isFullscreen = false
    var isPiPActive = false
    var activeQuality: VideoQualityPreference = .auto
    var playbackSpeed: Float = 1.0
    /// Subtitles the current stream or download comes with (HLS only).
    private(set) var subtitleTracks: [SubtitleTrack] = []
    private(set) var selectedSubtitle: SubtitleTrack?

    // SponsorBlock & RYD state
    var sponsorSegments: [SponsorSegment] = []
    var activeSkipToast: SponsorSkipToast?
    var manualSkipSegment: SponsorSegment?
    var dislikeInfo: DislikeInfo?

    // Internal references
    var settings: AppSettings?
    var modelContext: ModelContext?

    private var timeObserver: Any?
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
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
    /// When AVPlayer last paused without `pause()` being called, e.g. because a phone call came in.
    private var systemPausedAt: Date?
    private var resumesAfterInterruption = false
    private var keepsPlayingInBackground = true

    init() {
        configureAudioSession()
        configureRemoteCommands()
        installTimeObserver()
        installTimeControlObserver()
        installSystemObservers()
        // Keep the stream's default audio and no subtitles: iOS would otherwise pick HLS tracks by device language.
        player.appliesMediaSelectionCriteriaAutomatically = false
    }

    private func updateCurrentChapter(at time: Double) {
        let chapters = currentVideo?.chapters ?? []
        let next = chapters.last { $0.startSeconds <= time + 0.5 } ?? chapters.first
        if currentChapter?.id != next?.id {
            currentChapter = next
        }
    }

    func play(video summary: VideoSummary) {
        isPlayerExpanded = true
        load(videoId: summary.id, fallbackSummary: summary)
    }

    /// Persists the outgoing video, then stops it: otherwise its playhead keeps ticking while the new
    /// video loads and gets saved as the new video's watch history (wrong resume position).
    private func unloadCurrentVideo() {
        loadTask?.cancel()
        saveWatchHistory(force: true)
        cancelPendingPlaybackSetup()
        player.replaceCurrentItem(with: nil)
        resetTransientState()
    }

    func playOffline(item: DownloadedItem, expand: Bool = true) {
        if expand { isPlayerExpanded = true }
        unloadCurrentVideo()
        isPlayingOffline = true
        activeQuality = item.mediaKind == .audio ? .audioOnly : .auto
        let details = item.details
        show(details)
        duration = Double(item.durationSeconds)
        artworkImage = item.thumbnailData.flatMap(UIImage.init(data:))

        guard FileManager.default.fileExists(atPath: item.localFileURL.path) else {
            errorMessage = "The downloaded file is missing."
            return
        }
        let playerItem = AVPlayerItem(url: item.localFileURL)
        playerItem.audioTimePitchAlgorithm = .timeDomain
        observePlayerItemStatus(playerItem, generation: playbackGeneration, isLastCandidate: true, onFailure: {})
        player.replaceCurrentItem(with: playerItem)
        playbackSpeed = settings?.defaultPlaybackSpeed ?? 1.0
        if let time = historyResumeTime(videoId: item.videoId) {
            pendingSeekTime = time
            seek(to: time)
        }
        canSaveProgress = true
        play()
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

    var offlineDetailsFetcher: OfflineDetailsFetcher {
        OfflineDetailsFetcher(innerTube: innerTube, sponsorBlock: sponsorBlock, returnDislike: returnDislike)
    }

    func load(videoId: String, fallbackSummary: VideoSummary? = nil, autoPlay: Bool = true) {
        unloadCurrentVideo()
        isLoading = true

        // Check offline download first. An audio-only one would look like a black screen, so it only plays from Downloads.
        let downloads = FetchDescriptor<DownloadedItem>(predicate: #Predicate { $0.videoId == videoId })
        if let downloaded = try? modelContext?.fetch(downloads).first,
           downloaded.mediaKind == .video,
           FileManager.default.fileExists(atPath: downloaded.localFileURL.path) {
            playOffline(item: downloaded, expand: false)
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

            // Kick off /next, SponsorBlock, and Return YouTube Dislike immediately alongside /player.
            // Each result is shown as soon as it arrives: a slow server must not hold back the others.
            async let nextTask = try? await self.innerTube.fetchNext(videoId: videoId)
            async let segmentsDone: Void = self.loadSegments(videoId: videoId)
            async let votesDone: Void = self.loadVotes(videoId: videoId)

            do {
                let (details, streams) = try await self.innerTube.fetchPlayer(videoId: videoId)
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

                async let artworkDone: Void = self.loadArtwork(url: details.summary.bestThumbnailURL)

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

    private func loadSegments(videoId: String) async {
        guard let categories = settings?.enabledSponsorCategories, !categories.isEmpty else { return }
        let segments = await sponsorBlock.loadSegments(videoId: videoId, categories: categories) ?? []
        if !Task.isCancelled { sponsorSegments = segments }
    }

    private func loadVotes(videoId: String) async {
        guard settings?.returnYouTubeDislikeEnabled ?? true else { return }
        let votes = await returnDislike.fetchVotes(videoId: videoId)
        if !Task.isCancelled { dislikeInfo = votes }
    }

    private func loadArtwork(url: URL?) async {
        guard let url else { return }
        let image = await ImageCache.shared.image(for: url, targetPixelSize: 640)
        guard !Task.isCancelled else { return }
        artworkImage = image
        updateNowPlayingInfo()
    }

    func selectQuality(_ quality: VideoQualityPreference) {
        guard activeQuality != quality, let streams = currentStreams else { return }
        activeQuality = quality
        startPlayback(streams: streams, quality: quality, seekTo: currentTime, autoPlay: isPlaying)
    }

    /// nil turns subtitles off.
    func selectSubtitle(_ track: SubtitleTrack?) {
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

    func setPlaybackSpeed(_ speed: Float) {
        playbackSpeed = speed
        player.defaultRate = speed
        if isPlaying {
            player.rate = speed
        }
        updateNowPlayingInfo()
    }

    func play() {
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

    func pause() {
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

    func togglePlayPause() {
        if errorMessage != nil, !isPlayingOffline, let videoId = currentVideo?.id {
            // The current item is dead: playing it again would do nothing.
            load(videoId: videoId)
        } else if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        if pendingSeekTime != nil || player.currentItem?.status != .readyToPlay { pendingSeekTime = clamped }
        seekPlayer(to: clamped)
        currentTime = clamped
        updateCurrentChapter(at: clamped)
        updateNowPlayingInfo()
    }

    private func seekPlayer(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func skip(by delta: Double) {
        seek(to: currentTime + delta)
    }

    func undoSponsorSkip() {
        guard let toast = activeSkipToast else { return }
        activeSkipToast = nil
        seek(to: toast.originalTime)
    }

    func performManualSponsorSkip() {
        guard let segment = manualSkipSegment else { return }
        skippedSegmentIDs.insert(segment.uuid)
        manualSkipSegment = nil
        seek(to: segment.endTime)
    }

    func stopAndClear() {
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
            if case .hls = candidate, let height = quality.maxHeight {
                // A square box: vertical videos count their quality on the width.
                let longSide = CGFloat(height) * 16 / 9
                item.preferredMaximumResolution = CGSize(width: longSide, height: longSide)
            }
            self.observePlayerItemStatus(item, generation: generation, isLastCandidate: candidateIndex + 1 >= candidates.count, onFailure: tryNext)
            self.player.replaceCurrentItem(with: item)
            if let target = self.pendingSeekTime { self.seekPlayer(to: target) }
            if self.wantsToPlay { self.play() }
        }

        switch candidate {
        case .hls(let url):
            install(AVPlayerItem(asset: makeAsset(url: url, isHLS: true, isAudioOnly: false, userAgent: streams.userAgent)))
        case .single(let url, let audioOnly):
            install(AVPlayerItem(asset: makeAsset(url: url, isHLS: false, isAudioOnly: audioOnly, userAgent: streams.userAgent)))
        case .merged(let videoURL, let audioURL):
            let videoAsset = makeAsset(url: videoURL, isHLS: false, isAudioOnly: false, userAgent: streams.userAgent)
            let audioAsset = makeAsset(url: audioURL, isHLS: false, isAudioOnly: true, userAgent: streams.userAgent)
            let videoSeconds = currentVideo?.durationSeconds ?? 0
            playbackSetupTask = Task { [weak self] in
                do {
                    let composition = try await Self.makeMergedComposition(video: videoAsset, audio: audioAsset, videoSeconds: videoSeconds)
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
        return AVURLAsset(url: url, options: userAgent.map { [AVURLAssetHTTPUserAgentKey: $0] })
    }

    private static func makeMergedComposition(video: AVURLAsset, audio: AVURLAsset, videoSeconds: Int) async throws -> AVMutableComposition {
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
        // Both files can declare twice their real length.
        let seconds = AudioDuration.corrected(declared: videoDuration.seconds, videoSeconds: videoSeconds)
        let length = CMTimeMinimum(videoDuration, CMTime(seconds: seconds, preferredTimescale: 600))
        try compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: length), of: videoTrack, at: .zero)
        try compAudio.insertTimeRange(CMTimeRange(start: .zero, duration: CMTimeMinimum(audioDuration, length)), of: audioTrack, at: .zero)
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
        let time = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: time, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == generation else { return }
                if let latest = self.pendingSeekTime, latest != target {
                    self.finishPendingSeek(generation: generation)
                } else {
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

    func setKeepsPlayingInBackground(_ enabled: Bool) {
        keepsPlayingInBackground = enabled
        // `.pauses` would also be a risk for Picture in Picture; `.automatic` pauses video without it.
        player.audiovisualBackgroundPlaybackPolicy = enabled ? .continuesIfPossible : .automatic
    }

    /// `extract` reads what is needed from the notification before moving to the main actor.
    private func observe<Info: Sendable>(
        _ name: Notification.Name,
        extract: @escaping @Sendable (Notification) -> Info,
        handler: @escaping @MainActor @Sendable (PlayerEngine, Info) -> Void
    ) {
        _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
            let info = extract(note)
            Task { @MainActor [weak self] in
                if let self { handler(self, info) }
            }
        }
    }

    private func installSystemObservers() {
        observe(.AVPlayerItemDidPlayToEndTime, extract: { $0.object as? AVPlayerItem }) { engine, item in
            guard let item, item === engine.player.currentItem else { return }
            engine.wantsToPlay = false
            engine.isPlaying = false
            engine.saveWatchHistory(force: true)
        }
        observe(.AVPlayerItemFailedToPlayToEndTime, extract: { note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            return (note.object as? AVPlayerItem, error?.localizedDescription)
        }) { engine, info in
            guard let item = info.0, item === engine.player.currentItem else { return }
            engine.wantsToPlay = true
            engine.recoverPlayback(reason: info.1 ?? "The video stopped loading.")
        }
        observe(AVAudioSession.interruptionNotification, extract: { note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let options = note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            return (type.flatMap(AVAudioSession.InterruptionType.init), AVAudioSession.InterruptionOptions(rawValue: options ?? 0))
        }) { engine, info in
            let (type, options) = info
            if type == .began {
                // AVPlayer may have reported its pause just before this notification.
                let justPaused = engine.systemPausedAt.map { Date().timeIntervalSince($0) < 2 } ?? false
                engine.resumesAfterInterruption = engine.wantsToPlay || justPaused
            } else if type == .ended, engine.resumesAfterInterruption {
                engine.resumesAfterInterruption = false
                if options.contains(.shouldResume), engine.player.currentItem != nil { engine.play() }
            }
        }
        observe(UIApplication.didEnterBackgroundNotification, extract: { _ in }) { engine, _ in
            // `pause()` may still be waiting to save, and iOS is about to suspend the app.
            engine.saveWatchHistory(force: true)
            // iOS pauses videos by itself, but not files or streams with sound only.
            guard !engine.keepsPlayingInBackground, engine.activeQuality == .audioOnly, engine.isPlaying else { return }
            engine.pause()
        }
    }

    private func configureRemoteCommands() {
        func handle(_ command: MPRemoteCommand, _ action: @escaping @MainActor @Sendable (PlayerEngine) -> Void) {
            command.isEnabled = true
            command.addTarget { [weak self] _ in
                Task { @MainActor in self.map(action) }
                return .success
            }
        }
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.preferredIntervals = [15]
        handle(center.playCommand) { $0.play() }
        handle(center.pauseCommand) { $0.pause() }
        handle(center.togglePlayPauseCommand) { $0.togglePlayPause() }
        handle(center.skipForwardCommand) { $0.skip(by: 15) }
        handle(center.skipBackwardCommand) { $0.skip(by: -15) }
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

    private func evaluateSponsorBlock(at time: Double) {
        var manual: SponsorSegment?
        defer { if manualSkipSegment != manual { manualSkipSegment = manual } }
        // Segments can arrive before the video: skipping then would be lost when playback starts.
        guard player.currentItem != nil, let settings, settings.sponsorBlockEnabled,
              let active = sponsorSegments.first(where: { $0.contains(time) }),
              !skippedSegmentIDs.contains(active.uuid) else { return }

        switch settings.action(for: active.category) {
        case .autoSkip:
            skippedSegmentIDs.insert(active.uuid)
            seek(to: active.endTime)
            showSkipToast(category: active.category, originalTime: time)
        case .manualButton:
            manual = active
        case .disabled:
            break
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

    // MARK: - SwiftData Persistence Helpers

    private func historyEntry(videoId: String) -> WatchHistoryEntry? {
        let descriptor = FetchDescriptor<WatchHistoryEntry>(predicate: #Predicate { $0.videoId == videoId })
        return try? modelContext?.fetch(descriptor).first
    }

    private func historyResumeTime(videoId: String) -> Double? {
        guard let entry = historyEntry(videoId: videoId) else { return nil }
        return (entry.watchedSeconds > 5 && entry.progress < 0.95) ? entry.watchedSeconds : nil
    }

    private func saveWatchHistory(force: Bool) {
        guard canSaveProgress, let context = modelContext, let video = currentVideo, !video.id.isEmpty else { return }
        lastHistorySaveTime = currentTime

        // The cached entry has no context once the user or a sync has deleted it.
        if cachedHistoryEntry?.modelContext == nil || cachedHistoryEntry?.videoId != video.id {
            cachedHistoryEntry = historyEntry(videoId: video.id)
        }

        if let existing = cachedHistoryEntry {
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
                thumbnailURLString: video.summary.bestThumbnailURL?.absoluteString,
                durationSeconds: max(video.durationSeconds, Int(duration)),
                watchedSeconds: currentTime,
                lastWatchedAt: Date()
            )
            context.insert(entry)
            cachedHistoryEntry = entry
        }
        if force { try? context.save() }
    }
}
