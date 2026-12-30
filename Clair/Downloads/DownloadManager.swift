import Foundation
import SwiftData
import AVFoundation
import Network
import OSLog
import os
import ClairCore

private let downloadLogger = Logger(subsystem: "com.clair.Clair", category: "Downloads")

public struct ActiveDownloadProgress: Identifiable, Sendable {
    public var id: String { videoId }
    public let videoId: String
    public let title: String
    public var progress: Double
}

/// The user's download settings, as they were when a download started.
public struct DownloadOptions: Codable, Sendable {
    /// e.g. 1080; nil for the best available.
    public var maxQuality: Int?
    public var subtitleLanguage: String?
    public var allowsCellular = true
    /// Whether to save SponsorBlock segments and votes too. Optional for older `pending.json` compatibility.
    public var includeSponsorBlock: Bool?
    public var includeDislikes: Bool?
}

/// A download that failed, shown in the downloads list until dismissed.
public struct FailedDownload: Identifiable, Codable, Sendable {
    public var id: String { videoId }
    public let videoId: String
    public let title: String
    public let message: String
}

/// Files on disk that no download refers to.
public struct UnlistedFiles: Sendable, Equatable {
    public var urls: [URL] = []
    public var totalBytes: Int64 = 0
}

@MainActor
@Observable
public final class DownloadManager: NSObject {
    public var activeDownloads: [String: ActiveDownloadProgress] = [:]
    public private(set) var failedDownloads: [String: FailedDownload] = [:]

    /// Gets the chapters and segments saved with each download.
    public var detailsFetcher: OfflineDetailsFetcher?

    private var urlSession: URLSession!
    private var hlsSession: AVAssetDownloadURLSession!
    private var modelContext: ModelContext?
    /// Every unfinished download, saved to `pending.json` so it can be picked up after a relaunch.
    private var pending: [String: PendingDownload] = [:]
    private var fileDownloads: [String: FileDownload] = [:]
    private var hlsTasks: [String: URLSessionTask] = [:]
    /// Cancelled or failed HLS downloads (by download ID), whose partial file goes once iOS is done with it.
    private var discardedHLS: [String: URL?] = [:]
    /// What interrupted HLS downloads (by download ID) had saved at the last interruption.
    private var hlsInterruptions: [String: HLSInterruption] = [:]
    /// True until the tasks left by the previous launch are matched with `pending`.
    private var isReconnecting = true
    private var tasksFailedWhileReconnecting: Set<Int> = []
    private var finishing: Set<String> = []
    private var repairing: Set<String> = []
    private var busyCount = 0
    private let networkMonitor = NWPathMonitor()
    private nonisolated let lastReportedProgress = OSAllocatedUnfairLock(initialState: [String: Double]())

    private static weak var current: DownloadManager?
    private static var backgroundCompletionHandlers: [String: () -> Void] = [:]
    private static var sessionsWithDeliveredEvents: Set<String> = []

    private struct PendingDownload: Codable {
        let downloadId: String
        var video: VideoDetails
        let kind: DownloadedMediaKind
        var qualityLabel: String
        let isHLS: Bool
        let url: URL
        let userAgent: String?
        var totalLength: Int64?
        /// Where the media is, or will be, as stored in `DownloadedItem.localRelativePath`.
        var storedPath: String?
        /// The file at `storedPath` is whole; only listing it is left.
        var isComplete = false
        /// Set once M4A duration repair has finished (optional for older `pending.json` compatibility).
        var isRepaired: Bool?
        /// Optional for older `pending.json` compatibility.
        var options: DownloadOptions?
        var sponsorSegments: [SponsorSegment]?
        var dislikeInfo: DislikeInfo?
        /// Chapters and segments are here. Optional for older `pending.json` compatibility.
        var hasDetails: Bool?

        var details: OfflineDetails {
            OfflineDetails(video: video, sponsorSegments: sponsorSegments, dislikeInfo: dislikeInfo)
        }

        var fileURL: URL? { storedPath.flatMap(DownloadedItem.fileURL(forStoredPath:)) }
    }

    private struct HLSInterruption {
        var savedBytes: Int64 = 0
        /// Interruptions in a row that brought nothing new.
        var fruitless = 0
    }

    private struct SavedState: Codable {
        var pending: [PendingDownload]
        var failed: [FailedDownload]
    }

    /// A file downloaded as several `&range=` chunks, joined once all have arrived.
    @MainActor
    private final class FileDownload {
        let id: String
        let chunks: [StreamChunks.Chunk]
        let userAgent: String?
        let allowsCellular: Bool
        let totalLength: Int64
        var tasks: [Int: URLSessionTask] = [:]
        var savedParts: Set<Int> = []
        var receivedBytes: [Int64]
        var retries = 0
        var isAssembling = false

        init(id: String, chunks: [StreamChunks.Chunk], userAgent: String?, allowsCellular: Bool) {
            self.id = id
            self.chunks = chunks
            self.userAgent = userAgent
            self.allowsCellular = allowsCellular
            self.totalLength = chunks.reduce(0) { $0 + $1.length }
            self.receivedBytes = Array(repeating: 0, count: chunks.count)
        }

        var progress: Double {
            min(1, Double(receivedBytes.reduce(0, +)) / Double(totalLength))
        }
    }

    /// Stored in `taskDescription` of chunk tasks. HLS tasks carry an `HLSReference`.
    private struct ChunkReference: Sendable {
        let videoId: String
        let downloadId: String
        let index: Int

        init(videoId: String, downloadId: String, index: Int) {
            self.videoId = videoId
            self.downloadId = downloadId
            self.index = index
        }

        init?(_ description: String?) {
            guard let fields = description?.split(separator: "|"), fields.count == 3, let index = Int(fields[2]) else { return nil }
            self.init(videoId: String(fields[0]), downloadId: String(fields[1]), index: index)
        }

        var description: String { "\(videoId)|\(downloadId)|\(index)" }
    }

    /// Stored in `taskDescription` of HLS tasks.
    private struct HLSReference: Sendable {
        let videoId: String
        let downloadId: String

        init(videoId: String, downloadId: String) {
            self.videoId = videoId
            self.downloadId = downloadId
        }

        init?(_ description: String?) {
            guard let fields = description?.split(separator: "|"), fields.count == 3, fields[0] == "hls" else { return nil }
            self.init(videoId: String(fields[1]), downloadId: String(fields[2]))
        }

        var description: String { "hls|\(videoId)|\(downloadId)" }
    }

    public override init() {
        super.init()
        Self.current = self
        networkMonitor.start(queue: .global(qos: .utility))
        // Before the sessions exist: they report what happened while the app was away as soon as they do.
        restoreState()

        let fileConfig = URLSessionConfiguration.background(withIdentifier: "com.clair.downloads.file")
        fileConfig.isDiscretionary = false
        fileConfig.httpMaximumConnectionsPerHost = 4
        fileConfig.sessionSendsLaunchEvents = true
        self.urlSession = URLSession(configuration: fileConfig, delegate: self, delegateQueue: nil)

        let hlsConfig = URLSessionConfiguration.background(withIdentifier: "com.clair.downloads.hls")
        hlsConfig.isDiscretionary = false
        hlsConfig.sessionSendsLaunchEvents = true
        self.hlsSession = AVAssetDownloadURLSession(configuration: hlsConfig, assetDownloadDelegate: self, delegateQueue: nil)

        Task { await reconnectTasks() }
    }

    /// Gives access to the library, and lists the downloads that finished before it was available.
    public func attach(_ context: ModelContext) {
        modelContext = context
        for (videoId, record) in pending where record.isComplete {
            finishFile(videoId: videoId)
        }
    }

    // MARK: - Starting

    public func startDownload(
        video: VideoDetails,
        streams: PlaybackStreams,
        kind: DownloadedMediaKind,
        options: DownloadOptions,
        modelContext: ModelContext
    ) {
        guard activeDownloads[video.id] == nil else { return }
        attach(modelContext)
        failedDownloads.removeValue(forKey: video.id)
        if !options.allowsCellular, networkMonitor.currentPath.usesInterfaceType(.cellular) {
            // Otherwise it would sit at 0% without a reason.
            reportFailure(video: video, message: "Connect to Wi-Fi, or allow downloads over cellular in Settings.")
            return
        }

        if kind == .audio {
            guard let audioStream = streams.bestAudioStream else {
                reportFailure(video: video, message: "This video has no separate audio to download.")
                return
            }
            let record = makeRecord(video: video, kind: .audio, qualityLabel: "Audio (M4A)", url: audioStream.url, userAgent: streams.userAgent, options: options)
            register(record)
            startFileDownload(record)
            return
        }

        // Video download: prefer HLS AVAssetDownloadTask (every quality, subtitles), fallback to progressive MP4
        if let hlsURL = streams.hlsManifestURL {
            let record = makeRecord(video: video, kind: .video, qualityLabel: "Video", url: hlsURL, userAgent: streams.userAgent, options: options, isHLS: true)
            register(record)
            startHLSDownload(record)
            return
        }

        if let progressive = streams.bestProgressiveStream {
            let record = makeRecord(video: video, kind: .video, qualityLabel: progressive.qualityLabel ?? "MP4", url: progressive.url, userAgent: streams.userAgent, options: options)
            register(record)
            startFileDownload(record)
            return
        }
        reportFailure(video: video, message: "This video has no downloadable format.")
    }

    private func makeRecord(
        video: VideoDetails,
        kind: DownloadedMediaKind,
        qualityLabel: String,
        url: URL,
        userAgent: String?,
        options: DownloadOptions,
        isHLS: Bool = false
    ) -> PendingDownload {
        return PendingDownload(
            downloadId: UUID().uuidString,
            video: video.forOfflineUse,
            kind: kind,
            qualityLabel: qualityLabel,
            isHLS: isHLS,
            url: url,
            userAgent: userAgent,
            options: options
        )
    }

    private func register(_ record: PendingDownload) {
        pending[record.video.id] = record
        activeDownloads[record.video.id] = ActiveDownloadProgress(videoId: record.video.id, title: record.video.title, progress: 0)
        saveState()
        // Now, while there is a network; tried again when the download ends if this fails.
        Task { await fetchDetails(of: record) }
    }

    private func fetchDetails(of record: PendingDownload) async {
        guard let detailsFetcher, record.hasDetails != true else { return }
        let (details, isComplete) = await detailsFetcher.fetch(
            updating: record.details,
            includeSponsorBlock: record.options?.includeSponsorBlock ?? false,
            includeDislikes: record.options?.includeDislikes ?? false
        )
        let videoId = record.video.id
        // Cancelled, or the other attempt got everything, meanwhile.
        guard let current = pending[videoId], current.downloadId == record.downloadId, current.hasDetails != true else { return }
        pending[videoId]?.video = details.video.forOfflineUse
        pending[videoId]?.sponsorSegments = details.sponsorSegments
        pending[videoId]?.dislikeInfo = details.dislikeInfo
        pending[videoId]?.hasDetails = isComplete
        saveState()
    }

    /// `partial` is the unfinished `.movpkg` to complete, if any.
    private func startHLSDownload(_ record: PendingDownload, resuming partial: URL? = nil, after delay: Duration = .zero) {
        let videoId = record.video.id
        // Between two rounds in the background, iOS must not suspend the app before the next one starts.
        beginWork()
        Task {
            defer { endWork() }
            do {
                try await Task.sleep(for: delay)
                let configuration = try await Self.hlsConfiguration(for: record, source: partial ?? record.url)
                // Cancelled, or already restarted, while the manifest was being read.
                guard pending[videoId]?.downloadId == record.downloadId, hlsTasks[videoId] == nil else { return }
                let task = hlsSession.makeAssetDownloadTask(downloadConfiguration: configuration)
                task.taskDescription = HLSReference(videoId: videoId, downloadId: record.downloadId).description
                hlsTasks[videoId] = task
                task.resume()
            } catch {
                guard pending[videoId]?.downloadId == record.downloadId, hlsTasks[videoId] == nil else { return }
                fail(videoId: videoId, message: error.localizedDescription)
            }
        }
    }

    /// Picks the variant, the original audio and the subtitles to download.
    private static func hlsConfiguration(for record: PendingDownload, source: URL) async throws -> AVAssetDownloadConfiguration {
        let options = record.options ?? DownloadOptions(maxQuality: 1080)
        let asset = AVURLAsset(url: source, options: [AVURLAssetAllowsCellularAccessKey: options.allowsCellular])
        let (variants, preferredSelection) = try await asset.load(.variants, .preferredMediaSelection)
        let sizes = VideoQuality.downloadOrder(variants.compactMap { $0.videoAttributes?.presentationSize }, maxQuality: options.maxQuality)

        let configuration = AVAssetDownloadConfiguration(asset: asset, title: record.video.title)
        let content = configuration.primaryContentConfiguration
        // Predicates rather than the variants themselves: iOS then skips those this device can't play (VP9),
        // and moves on to the next one. Each matches a single variant, so a resumed download keeps the same one.
        content.variantQualifiers = sizes.flatMap { size in
            variants
                .filter { $0.videoAttributes?.presentationSize == size }
                .sorted { (Self.isH264($0) ? 1 : 0, $0.peakBitRate ?? 0) > (Self.isH264($1) ? 1 : 0, $1.peakBitRate ?? 0) }
                .map { variant in
                    var conditions = [
                        AVAssetVariantQualifier.predicate(forPresentationWidth: size.width, operatorType: .equalTo),
                        AVAssetVariantQualifier.predicate(forPresentationHeight: size.height, operatorType: .equalTo)
                    ]
                    if let bitRate = variant.peakBitRate {
                        conditions.append(NSPredicate(format: "peakBitRate BETWEEN {%f, %f}", bitRate - 1, bitRate + 1))
                    }
                    return AVAssetVariantQualifier(predicate: NSCompoundPredicate(andPredicateWithSubpredicates: conditions))
                }
        }

        if let selection = preferredSelection.mutableCopy() as? AVMutableMediaSelection {
            // Not the device's language: the player uses the default track, which has to be in the file.
            if let audio = try await asset.loadMediaSelectionGroup(for: .audible), let original = audio.defaultOption {
                selection.select(original, in: audio)
            }
            if let subtitles = try await asset.loadMediaSelectionGroup(for: .legible) {
                let match = options.subtitleLanguage.flatMap { language in
                    SubtitleLanguages.bestMatch(for: language, in: subtitles.options.map { $0.extendedLanguageTag ?? "" })
                }
                selection.select(match.map { subtitles.options[$0] }, in: subtitles)
            }
            content.mediaSelections = [selection]
        }
        configuration.auxiliaryContentConfigurations = []
        return configuration
    }

    private static func isH264(_ variant: AVAssetVariant) -> Bool {
        variant.videoAttributes?.codecTypes.contains(kCMVideoCodecType_H264) ?? false
    }

    private func startFileDownload(_ record: PendingDownload) {
        let videoId = record.video.id
        Task {
            let length = await StreamChunks.totalLength(of: record.url, userAgent: record.userAgent)
            // Cancelled, or already restarted, while the size was being fetched.
            guard pending[videoId]?.downloadId == record.downloadId, fileDownloads[videoId] == nil else { return }
            guard let length, let download = makeFileDownload(record, totalLength: length) else {
                fail(videoId: videoId, message: "The file size could not be read.")
                return
            }
            pending[videoId]?.totalLength = length
            saveState()
            // Queue every chunk now: the background session keeps going while the app is suspended.
            for index in download.chunks.indices {
                startChunk(ChunkReference(videoId: videoId, downloadId: download.id, index: index), of: download)
            }
        }
    }

    private func makeFileDownload(_ record: PendingDownload, totalLength: Int64) -> FileDownload? {
        let chunks = StreamChunks.chunks(for: record.url, totalLength: totalLength)
        guard !chunks.isEmpty else { return nil }
        let download = FileDownload(id: record.downloadId, chunks: chunks, userAgent: record.userAgent, allowsCellular: record.options?.allowsCellular ?? true)
        fileDownloads[record.video.id] = download
        return download
    }

    private func startChunk(_ ref: ChunkReference, of download: FileDownload) {
        var request = URLRequest(url: download.chunks[ref.index].url)
        if let userAgent = download.userAgent {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        request.allowsCellularAccess = download.allowsCellular
        let task = urlSession.downloadTask(with: request)
        task.taskDescription = ref.description
        download.tasks[ref.index] = task
        task.resume()
    }

    // MARK: - Relaunch

    private func restoreState() {
        guard let file = try? Self.downloadsDirectory().appendingPathComponent(Self.stateFileName),
              let data = try? Data(contentsOf: file) else { return }
        do {
            let state = try JSONDecoder().decode(SavedState.self, from: data)
            for failure in state.failed { failedDownloads[failure.videoId] = failure }
            for record in state.pending {
                let videoId = record.video.id
                pending[videoId] = record
                activeDownloads[videoId] = ActiveDownloadProgress(
                    videoId: videoId,
                    title: record.video.title,
                    progress: record.isComplete ? 1 : 0
                )
                if !record.isHLS, !record.isComplete, let length = record.totalLength {
                    _ = makeFileDownload(record, totalLength: length)
                }
            }
        } catch {
            downloadLogger.error("Could not read the pending downloads: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func saveState() {
        do {
            let state = SavedState(pending: Array(pending.values), failed: Array(failedDownloads.values))
            let file = try Self.downloadsDirectory().appendingPathComponent(Self.stateFileName)
            // Readable while the device is locked, when iOS relaunches the app in the background.
            try JSONEncoder().encode(state).write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            downloadLogger.error("Could not save the pending downloads: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func reconnectTasks() async {
        beginWork()
        defer { endWork() }
        let restored = pending
        let fileTasks = await urlSession.allTasks
        let assetTasks = await hlsSession.allTasks
        if !restored.isEmpty {
            // Lets the sessions report tasks that ended while the app was away, rather than repeating them.
            try? await Task.sleep(for: .seconds(2))
        }

        for task in fileTasks where task.state == .running || task.state == .suspended {
            guard let ref = ChunkReference(task.taskDescription), let download = fileDownload(for: ref),
                  download.chunks.indices.contains(ref.index) else {
                task.cancel()
                continue
            }
            guard download.tasks[ref.index] == nil, !tasksFailedWhileReconnecting.contains(task.taskIdentifier) else { continue }
            download.tasks[ref.index] = task
            if !download.savedParts.contains(ref.index) {
                download.receivedBytes[ref.index] = max(download.receivedBytes[ref.index], task.countOfBytesReceived)
            }
        }
        for task in assetTasks where task.state == .running || task.state == .suspended {
            guard let ref = HLSReference(task.taskDescription), pending[ref.videoId]?.downloadId == ref.downloadId else {
                task.cancel()
                continue
            }
            if hlsTasks[ref.videoId] == nil { hlsTasks[ref.videoId] = task }
        }
        isReconnecting = false
        tasksFailedWhileReconnecting = []

        for (videoId, old) in restored {
            guard let record = pending[videoId], record.downloadId == old.downloadId else { continue }
            if record.isComplete {
                finishFile(videoId: videoId)
            } else if record.isHLS {
                if hlsTasks[videoId] == nil { restartHLS(record) }
            } else if let download = fileDownloads[videoId] {
                resume(download, videoId: videoId)
            } else {
                startFileDownload(record)
            }
        }
        if !restored.isEmpty {
            downloadLogger.info("Reconnected \(restored.count) downloads to \(fileTasks.count + assetTasks.count) tasks")
        }
    }

    /// Finds the parts already on disk, then starts the chunks that have neither a part nor a task.
    private func resume(_ download: FileDownload, videoId: String) {
        guard !download.isAssembling else { return }
        let lengths = download.chunks.map(\.length)
        let joined = Self.joinedCount(size: Self.fileSize(at: Self.partURL(download.id, 0)), lengths: lengths)
        for index in download.chunks.indices where !download.savedParts.contains(index) {
            if index < joined || Self.fileSize(at: Self.partURL(download.id, index)) == lengths[index] {
                download.savedParts.insert(index)
                download.receivedBytes[index] = lengths[index]
                download.tasks[index]?.cancel()
            } else if download.tasks[index] == nil {
                startChunk(ChunkReference(videoId: videoId, downloadId: download.id, index: index), of: download)
            }
        }
        downloadLogger.info("Resumed a download with \(download.savedParts.count) of \(download.chunks.count) chunks saved")
        activeDownloads[videoId]?.progress = download.progress
        assembleIfReady(download, videoId: videoId)
    }

    /// iOS cancels background tasks when the user swipes the app away.
    private func restartHLS(_ record: PendingDownload) {
        let videoId = record.video.id
        if let partial = record.fileURL { Self.removeInBackground([partial]) }
        pending[videoId]?.storedPath = nil
        hlsInterruptions.removeValue(forKey: record.downloadId)
        activeDownloads[videoId]?.progress = 0
        saveState()
        startHLSDownload(record)
    }

    // MARK: - Chunks

    private func fileDownload(for ref: ChunkReference) -> FileDownload? {
        guard let download = fileDownloads[ref.videoId], download.id == ref.downloadId else { return nil }
        return download
    }

    private func chunkFailed(_ ref: ChunkReference, taskId: Int, reason: String) {
        // Nil once cancelled or restarted.
        guard let download = fileDownload(for: ref), !download.savedParts.contains(ref.index) else { return }
        downloadLogger.error("Chunk \(ref.index) failed: \(reason, privacy: .public)")
        if isReconnecting {
            // `resume` starts it again.
            tasksFailedWhileReconnecting.insert(taskId)
            return
        }
        if let task = download.tasks[ref.index], task.taskIdentifier != taskId { return }
        guard download.retries < 5 else {
            fail(videoId: ref.videoId, message: reason)
            return
        }
        download.retries += 1
        download.receivedBytes[ref.index] = 0
        startChunk(ref, of: download)
    }

    private func chunkArrived(_ ref: ChunkReference, taskId: Int, file: URL, status: Int) {
        let fm = FileManager.default
        guard let download = fileDownload(for: ref), download.chunks.indices.contains(ref.index),
              !download.savedParts.contains(ref.index) else {
            try? fm.removeItem(at: file)
            return
        }
        let size = Self.fileSize(at: file)
        guard size == download.chunks[ref.index].length else {
            try? fm.removeItem(at: file)
            let reason = (200...299).contains(status) ? "The download was incomplete." : "YouTube refused the download (HTTP \(status))."
            chunkFailed(ref, taskId: taskId, reason: reason)
            return
        }
        let part = Self.partURL(download.id, ref.index)
        do {
            try? fm.removeItem(at: part)
            try fm.moveItem(at: file, to: part)
        } catch {
            try? fm.removeItem(at: file)
            chunkFailed(ref, taskId: taskId, reason: error.localizedDescription)
            return
        }
        download.savedParts.insert(ref.index)
        download.receivedBytes[ref.index] = size
        // While reconnecting, `resume` does it once every part is accounted for.
        if !isReconnecting { assembleIfReady(download, videoId: ref.videoId) }
    }

    private func assembleIfReady(_ download: FileDownload, videoId: String) {
        guard download.savedParts.count == download.chunks.count, !download.isAssembling, let record = pending[videoId] else { return }
        download.isAssembling = true
        let parts = download.chunks.indices.map { Self.partURL(download.id, $0) }
        let lengths = download.chunks.map(\.length)
        let ext = record.kind == .audio ? "m4a" : "mp4"
        beginWork()
        Task {
            defer { endWork() }
            do {
                try await Task.detached(priority: .utility) { try Self.join(parts, lengths: lengths) }.value
                // Cancelled while joining.
                guard fileDownloads[videoId]?.id == download.id else { return }
                let dest = try Self.downloadsDirectory().appendingPathComponent("\(videoId)-\(download.id.prefix(8)).\(ext)")
                try FileManager.default.moveItem(at: parts[0], to: dest)
                fileDownloads.removeValue(forKey: videoId)
                pending[videoId]?.storedPath = DownloadedItem.storedPath(for: dest)
                pending[videoId]?.isComplete = true
                saveState()
                finishFile(videoId: videoId)
            } catch {
                guard fileDownloads[videoId]?.id == download.id else { return }
                fail(videoId: videoId, message: error.localizedDescription)
            }
        }
    }

    /// YouTube's M4A files read as twice their real length, the second half being silence.
    /// Re-wraps the audio without re-encoding it. Keeps the file as it is if that fails.
    private nonisolated static func repairDuration(of file: URL, expectedSeconds: Int) async {
        let asset = AVURLAsset(url: file)
        guard expectedSeconds > 0,
              let duration = try? await asset.load(.duration),
              duration.seconds > Double(expectedSeconds) * 1.5,
              let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetPassthrough) else { return }
        let fm = FileManager.default
        let repaired = fm.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        export.outputURL = repaired
        export.outputFileType = .m4a
        // `expectedSeconds` is rounded: one more second keeps the ending.
        export.timeRange = CMTimeRange(start: .zero, duration: CMTime(value: CMTimeValue(expectedSeconds + 1), timescale: 1))
        await export.export()
        if export.status == .completed, (try? fm.replaceItemAt(file, withItemAt: repaired)) != nil { return }
        downloadLogger.error("Could not repair the audio duration: \(export.error?.localizedDescription ?? "unknown", privacy: .public)")
        try? fm.removeItem(at: repaired)
    }

    /// Number of leading chunks held whole by a first part of `size` bytes: `join` appends the others to it.
    private nonisolated static func joinedCount(size: Int64, lengths: [Int64]) -> Int {
        var total: Int64 = 0
        return lengths.prefix { length in
            total += length
            return total <= size
        }.count
    }

    /// Appends the parts to the first one, deleting each as it goes, so the file never takes twice its size on disk.
    /// Picks up where it left off if the app was killed halfway.
    private nonisolated static func join(_ parts: [URL], lengths: [Int64]) throws {
        let fm = FileManager.default
        guard let first = parts.first else { return }
        let output = try FileHandle(forWritingTo: first)
        defer { try? output.close() }
        let joined = joinedCount(size: Int64(try output.seekToEnd()), lengths: lengths)
        // Drops a part that was only half appended.
        try output.truncate(atOffset: UInt64(lengths.prefix(joined).reduce(0, +)))
        for (index, part) in parts.enumerated().dropFirst() {
            if index >= joined {
                try autoreleasepool { try output.write(contentsOf: Data(contentsOf: part)) }
            }
            try? fm.removeItem(at: part)
        }
    }

    // MARK: - Finishing

    private func finishFile(videoId: String) {
        guard let record = pending[videoId], record.isComplete else { return }
        guard record.kind == .audio, record.isRepaired != true, let file = record.fileURL else {
            listFinishedDownload(videoId: videoId)
            return
        }
        guard !finishing.contains(record.downloadId), repairing.insert(record.downloadId).inserted else { return }
        beginWork()
        Task {
            defer {
                repairing.remove(record.downloadId)
                endWork()
            }
            await Self.repairDuration(of: file, expectedSeconds: record.video.durationSeconds)
            guard pending[videoId]?.downloadId == record.downloadId else {
                // Cancelled meanwhile.
                Self.removeInBackground([file])
                return
            }
            pending[videoId]?.isRepaired = true
            saveState()
            listFinishedDownload(videoId: videoId)
        }
    }

    /// Adds a complete file to the library. Without a `modelContext`, it waits for `attach`.
    private func listFinishedDownload(videoId: String) {
        guard let modelContext, let record = pending[videoId], record.isComplete,
              finishing.insert(record.downloadId).inserted else { return }
        beginWork()
        Task {
            defer {
                finishing.remove(record.downloadId)
                endWork()
            }
            guard let storedPath = record.storedPath, let file = record.fileURL else {
                fail(videoId: videoId, message: "The downloaded file could not be found.")
                return
            }
            async let sizeTask = Task.detached(priority: .utility) { Self.directorySize(at: file) }.value
            async let detailsTask: Void = fetchDetails(of: record)
            var thumbData: Data?
            if let thumbURL = record.video.thumbnailURL {
                thumbData = try? await URLSession.shared.data(for: URLRequest(url: thumbURL, timeoutInterval: 10)).0
            }
            let sizeBytes = await sizeTask
            await detailsTask
            guard let details = pending[videoId]?.details, pending[videoId]?.downloadId == record.downloadId else { return }
            guard sizeBytes > 0 else {
                fail(videoId: videoId, message: "The downloaded file could not be found.")
                return
            }
            let item = DownloadedItem(
                videoId: record.video.id,
                title: record.video.title,
                channelId: record.video.channelId,
                channelName: record.video.channelName,
                durationSeconds: record.video.durationSeconds,
                localRelativePath: storedPath,
                mediaKind: record.kind,
                qualityLabel: record.qualityLabel,
                fileSizeBytes: sizeBytes,
                thumbnailData: thumbData,
                details: details
            )
            modelContext.insert(item)
            do {
                try modelContext.save()
            } catch {
                modelContext.delete(item)
                fail(videoId: videoId, message: error.localizedDescription)
                return
            }
            forget(videoId: videoId)
            saveState()
        }
    }

    private func forget(videoId: String) {
        let record = pending.removeValue(forKey: videoId)
        fileDownloads.removeValue(forKey: videoId)
        hlsTasks.removeValue(forKey: videoId)
        if let record { hlsInterruptions.removeValue(forKey: record.downloadId) }
        activeDownloads.removeValue(forKey: videoId)
        clearReportedProgress(for: videoId)
    }

    public func cancelDownload(videoId: String) {
        discard(videoId: videoId)
        saveState()
    }

    private func fail(videoId: String, message: String) {
        guard let video = pending[videoId]?.video else { return }
        discard(videoId: videoId)
        reportFailure(video: video, message: message)
    }

    private func reportFailure(video: VideoDetails, message: String) {
        downloadLogger.error("Download failed: \(message, privacy: .public)")
        failedDownloads[video.id] = FailedDownload(videoId: video.id, title: video.title, message: message)
        saveState()
    }

    public func dismissFailure(videoId: String) {
        failedDownloads.removeValue(forKey: videoId)
        saveState()
    }

    /// Stops a download and deletes what it left on disk.
    private func discard(videoId: String) {
        guard let record = pending[videoId] else { return }
        var files = [record.fileURL].compactMap { $0 }
        if let download = fileDownloads[videoId] {
            download.tasks.values.forEach { $0.cancel() }
            files += download.chunks.indices.map { Self.partURL(download.id, $0) }
        }
        if let task = hlsTasks[videoId], !record.isComplete {
            // iOS may still be writing: `hlsEnded` deletes the file.
            discardedHLS[record.downloadId] = .some(record.fileURL)
            task.cancel()
        } else {
            Self.removeInBackground(files)
        }
        forget(videoId: videoId)
    }

    // MARK: - HLS

    private func hlsLocated(_ ref: HLSReference, at location: URL) {
        if discardedHLS[ref.downloadId] != nil {
            discardedHLS[ref.downloadId] = .some(location)
        } else if pending[ref.videoId]?.downloadId == ref.downloadId {
            pending[ref.videoId]?.storedPath = DownloadedItem.storedPath(for: location)
            saveState()
        }
    }

    private func hlsVariantChosen(_ ref: HLSReference, quality: Int) {
        guard pending[ref.videoId]?.downloadId == ref.downloadId else { return }
        pending[ref.videoId]?.qualityLabel = "\(quality)p"
        saveState()
    }

    private func hlsEnded(_ ref: HLSReference, taskId: Int, error: Error?) {
        if let partial = discardedHLS.removeValue(forKey: ref.downloadId) {
            if let partial { Self.removeInBackground([partial]) }
            return
        }
        guard let record = pending[ref.videoId], record.downloadId == ref.downloadId else { return }
        if let task = hlsTasks[ref.videoId], task.taskIdentifier != taskId { return }
        hlsTasks.removeValue(forKey: ref.videoId)
        if let error {
            if (error as NSError).userInfo[NSURLErrorBackgroundTaskCancelledReasonKey] != nil {
                // `reconnectTasks` restarts it when it is still running.
                if !isReconnecting { restartHLS(record) }
                return
            }
            resumeHLS(record, after: error)
            return
        }
        guard record.storedPath != nil else {
            fail(videoId: ref.videoId, message: "The downloaded file could not be found.")
            return
        }
        pending[ref.videoId]?.isComplete = true
        saveState()
        listFinishedDownload(videoId: ref.videoId)
    }

    /// YouTube refuses a stream (HTTP 401) after about 100 segments in quick succession, and iOS fetches them as
    /// fast as it can: anything over a few minutes gets interrupted, often several times. The limit lifts right
    /// away, so this completes the partial file for as long as each round adds to it.
    private func resumeHLS(_ record: PendingDownload, after error: Error) {
        let videoId = record.video.id
        let isCancellation = [NSURLErrorCancelled, NSUserCancelledError].contains((error as NSError).code)
        guard !isCancellation, let partial = record.fileURL else {
            fail(videoId: videoId, message: error.localizedDescription)
            return
        }
        beginWork()
        Task {
            defer { endWork() }
            let savedBytes = await Task.detached(priority: .utility) { Self.directorySize(at: partial) }.value
            guard pending[videoId]?.downloadId == record.downloadId, hlsTasks[videoId] == nil else { return }
            var interruption = hlsInterruptions[record.downloadId] ?? HLSInterruption()
            interruption.fruitless = savedBytes > interruption.savedBytes ? 0 : interruption.fruitless + 1
            interruption.savedBytes = max(savedBytes, interruption.savedBytes)
            hlsInterruptions[record.downloadId] = interruption
            guard interruption.fruitless < 3 else {
                fail(videoId: videoId, message: error.localizedDescription)
                return
            }
            downloadLogger.notice("Resuming a download with \(savedBytes) bytes saved: \(error.localizedDescription, privacy: .public)")
            startHLSDownload(record, resuming: partial, after: .seconds(1 + 4 * interruption.fruitless))
        }
    }

    // MARK: - Background launches

    /// Called by the app delegate when iOS wakes the app up for one of the sessions.
    static func handleBackgroundEvents(identifier: String, completionHandler: @escaping () -> Void) {
        backgroundCompletionHandlers[identifier] = completionHandler
        current?.callBackgroundCompletionHandlers()
    }

    private func beginWork() { busyCount += 1 }

    private func endWork() {
        busyCount -= 1
        callBackgroundCompletionHandlers()
    }

    /// iOS may suspend the app as soon as these are called, so they wait for files being joined or listed.
    private func callBackgroundCompletionHandlers() {
        guard busyCount == 0 else { return }
        for identifier in Self.sessionsWithDeliveredEvents {
            guard let handler = Self.backgroundCompletionHandlers.removeValue(forKey: identifier) else { continue }
            Self.sessionsWithDeliveredEvents.remove(identifier)
            handler()
        }
    }

    // MARK: - Library

    public func deleteDownload(_ item: DownloadedItem, in context: ModelContext) {
        let fileURL = item.localFileURL
        context.delete(item)
        try? context.save()
        if let fileURL {
            Task.detached(priority: .utility) {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    public func deleteAllDownloads(_ items: [DownloadedItem], in context: ModelContext) {
        let urls = items.compactMap(\.localFileURL)
        for item in items {
            context.delete(item)
        }
        try? context.save()
        if !urls.isEmpty {
            Task.detached(priority: .utility) {
                let fm = FileManager.default
                for url in urls {
                    try? fm.removeItem(at: url)
                }
            }
        }
    }

    public static func totalStorageBytes(for items: [DownloadedItem]) -> Int64 {
        items.reduce(0) { $0 + $1.fileSizeBytes }
    }

    // MARK: - Unlisted files

    /// Finds downloads left on disk by earlier versions or interrupted runs. Deletes nothing.
    public func findUnlistedFiles() async -> UnlistedFiles {
        guard let modelContext, !isReconnecting,
              let items = try? modelContext.fetch(FetchDescriptor<DownloadedItem>()) else { return UnlistedFiles() }
        var known = Set((items.compactMap(\.localFileURL) + pending.values.compactMap(\.fileURL)).map(Self.comparablePath))
        if let state = try? Self.downloadsDirectory().appendingPathComponent(Self.stateFileName) {
            known.insert(Self.comparablePath(state))
        }
        let activeIds = Set(pending.values.map(\.downloadId))
        // An HLS download whose location isn't known yet would look unlisted.
        let canCheckHLS = discardedHLS.isEmpty && !pending.values.contains { $0.isHLS && $0.storedPath == nil }
        return await Task.detached(priority: .utility) { [known] in
            let fm = FileManager.default
            func contents(_ directory: URL) -> [URL] {
                (try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
            }
            var candidates: [URL] = []
            if let directory = try? Self.downloadsDirectory() {
                candidates += contents(directory).filter { $0.lastPathComponent != Self.partsDirectoryName }
            }
            candidates += contents(Self.partsDirectory).filter { part in
                !activeIds.contains { part.lastPathComponent.hasPrefix($0) }
            }
            // Where chunks were kept up to version 1.3.1.
            candidates += contents(fm.temporaryDirectory).filter { $0.pathExtension == "part" }
            if canCheckHLS {
                // iOS picks this folder for HLS downloads.
                let library = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library")
                for folder in contents(library) where folder.lastPathComponent.hasPrefix("com.apple.UserManagedAssets") {
                    candidates += contents(folder).filter { $0.pathExtension == "movpkg" }
                }
            }
            let urls = candidates.filter { !known.contains(Self.comparablePath($0)) }
            return UnlistedFiles(urls: urls, totalBytes: urls.reduce(0) { $0 + Self.directorySize(at: $1) })
        }.value
    }

    /// Only call this once the user has agreed to it.
    public func deleteUnlistedFiles(_ files: UnlistedFiles) async {
        // A file may have been listed since the user was asked.
        let stillUnlisted = Set(await findUnlistedFiles().urls.map(Self.comparablePath))
        let urls = files.urls.filter { stillUnlisted.contains(Self.comparablePath($0)) }
        await Task.detached(priority: .utility) {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }.value
    }

    // MARK: - Files

    private nonisolated static let stateFileName = "pending.json"
    private nonisolated static let partsDirectoryName = "Parts"

    private nonisolated static func downloadsDirectory() throws -> URL {
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        var dir = appSupport.appendingPathComponent("ClairDownloads", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        // Downloads can be fetched again: keep them out of iCloud and computer backups.
        if (try? dir.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup) != true {
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? dir.setResourceValues(values)
        }
        return dir
    }

    private nonisolated static var partsDirectory: URL {
        URL.applicationSupportDirectory.appending(path: "ClairDownloads/\(partsDirectoryName)", directoryHint: .isDirectory)
    }

    private nonisolated static func partURL(_ downloadId: String, _ index: Int) -> URL {
        partsDirectory.appendingPathComponent("\(downloadId)-\(index).part")
    }

    private nonisolated static func comparablePath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().path
    }

    private nonisolated static func fileSize(at url: URL) -> Int64 {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        return (attributes?[.size] as? Int64) ?? 0
    }

    private nonisolated static func removeInBackground(_ urls: [URL]) {
        Task.detached(priority: .utility) {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    private nonisolated static func directorySize(at url: URL) -> Int64 {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: url.path) else { return 0 }
        if let type = attrs[.type] as? FileAttributeType, type == .typeRegular {
            return (attrs[.size] as? Int64) ?? 0
        }
        guard let enumerator = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let size = try? fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize {
                total += Int64(size)
            }
        }
        return total
    }

    private nonisolated func shouldPublishProgress(_ progress: Double, for videoId: String) -> Bool {
        lastReportedProgress.withLock { reported in
            guard progress >= 1.0 || abs(progress - (reported[videoId] ?? -1)) >= 0.01 else { return false }
            reported[videoId] = progress
            return true
        }
    }

    private nonisolated func clearReportedProgress(for videoId: String) {
        lastReportedProgress.withLock { _ = $0.removeValue(forKey: videoId) }
    }
}

extension DownloadManager: URLSessionDownloadDelegate {
    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard let ref = ChunkReference(downloadTask.taskDescription) else { return }
        Task { @MainActor in
            guard let download = self.fileDownload(for: ref), download.chunks.indices.contains(ref.index),
                  !download.savedParts.contains(ref.index) else { return }
            download.receivedBytes[ref.index] = totalBytesWritten
            let progress = download.progress
            guard self.shouldPublishProgress(progress, for: ref.videoId) else { return }
            self.activeDownloads[ref.videoId]?.progress = progress
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let ref = ChunkReference(downloadTask.taskDescription) else { return }
        // `location` is deleted when this method returns.
        let fm = FileManager.default
        let taskId = downloadTask.taskIdentifier
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        let file = Self.partsDirectory.appendingPathComponent("\(ref.downloadId)-\(ref.index)-\(UUID().uuidString).tmp")
        if (200...299).contains(status) {
            do {
                _ = try Self.downloadsDirectory()
                try fm.createDirectory(at: Self.partsDirectory, withIntermediateDirectories: true)
                try fm.moveItem(at: location, to: file)
            } catch {
                let reason = error.localizedDescription
                Task { @MainActor in self.chunkFailed(ref, taskId: taskId, reason: reason) }
                return
            }
        }
        Task { @MainActor in self.chunkArrived(ref, taskId: taskId, file: file, status: status) }
    }

    nonisolated public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let taskId = task.taskIdentifier
        if let ref = HLSReference(task.taskDescription) {
            Task { @MainActor in self.hlsEnded(ref, taskId: taskId, error: error) }
        } else if let error, let ref = ChunkReference(task.taskDescription) {
            let reason = error.localizedDescription
            Task { @MainActor in self.chunkFailed(ref, taskId: taskId, reason: reason) }
        }
    }

    nonisolated public func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        guard let identifier = session.configuration.identifier else { return }
        Task { @MainActor in
            Self.sessionsWithDeliveredEvents.insert(identifier)
            self.callBackgroundCompletionHandlers()
        }
    }
}

extension DownloadManager: AVAssetDownloadDelegate {
    nonisolated public func urlSession(
        _ session: URLSession,
        assetDownloadTask: AVAssetDownloadTask,
        didLoad timeRange: CMTimeRange,
        totalTimeRangesLoaded loadedTimeRanges: [NSValue],
        timeRangeExpectedToLoad: CMTimeRange
    ) {
        guard let ref = HLSReference(assetDownloadTask.taskDescription) else { return }
        let expected = timeRangeExpectedToLoad.duration.seconds
        guard expected.isFinite && expected > 0 else { return }
        let loaded = loadedTimeRanges.reduce(0.0) { $0 + $1.timeRangeValue.duration.seconds }
        let progress = min(1.0, max(0.0, loaded / expected))
        guard shouldPublishProgress(progress, for: ref.videoId) else { return }
        Task { @MainActor in
            guard self.pending[ref.videoId]?.downloadId == ref.downloadId else { return }
            // A resumed download may first report less than what it already has.
            let shown = self.activeDownloads[ref.videoId]?.progress ?? 0
            self.activeDownloads[ref.videoId]?.progress = max(shown, progress)
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        assetDownloadTask: AVAssetDownloadTask,
        willDownloadVariants variants: [AVAssetVariant]
    ) {
        guard let ref = HLSReference(assetDownloadTask.taskDescription),
              let quality = variants.compactMap({ $0.videoAttributes?.presentationSize }).map(VideoQuality.quality(of:)).max() else { return }
        Task { @MainActor in self.hlsVariantChosen(ref, quality: quality) }
    }

    /// The asset must stay at `location`: iOS manages it there.
    @available(iOS 18.0, *)
    nonisolated public func urlSession(_ session: URLSession, assetDownloadTask: AVAssetDownloadTask, willDownloadTo location: URL) {
        guard let ref = HLSReference(assetDownloadTask.taskDescription) else { return }
        Task { @MainActor in self.hlsLocated(ref, at: location) }
    }

    /// Also called for a download that failed or was cancelled: `didCompleteWithError` tells which.
    nonisolated public func urlSession(
        _ session: URLSession,
        assetDownloadTask: AVAssetDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let ref = HLSReference(assetDownloadTask.taskDescription) else { return }
        Task { @MainActor in self.hlsLocated(ref, at: location) }
    }
}
