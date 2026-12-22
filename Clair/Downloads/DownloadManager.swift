import Foundation
import SwiftData
import AVFoundation
import OSLog
import ClairCore

private let downloadLogger = Logger(subsystem: "com.clair.Clair", category: "Downloads")

public struct ActiveDownloadProgress: Identifiable, Sendable {
    public var id: String { videoId }
    public let videoId: String
    public let title: String
    public var progress: Double
}

@MainActor
@Observable
public final class DownloadManager: NSObject {
    public var activeDownloads: [String: ActiveDownloadProgress] = [:]

    private var urlSession: URLSession!
    private var hlsSession: AVAssetDownloadURLSession!
    private var activeTasks: [String: URLSessionTask] = [:]
    private var pendingMeta: [String: PendingMetadata] = [:]
    private var fileDownloads: [String: FileDownload] = [:]
    private let progressLock = NSLock()
    private nonisolated(unsafe) var lastReportedProgress: [String: Double] = [:]

    private struct PendingMetadata {
        let video: VideoDetails
        let kind: DownloadedMediaKind
        let qualityLabel: String
        let modelContext: ModelContext
    }

    /// A file downloaded as several `&range=` chunks, joined once all have arrived.
    @MainActor
    private final class FileDownload {
        let id = UUID().uuidString
        let chunks: [StreamChunks.Chunk]
        let userAgent: String?
        let totalLength: Int64
        var tasks: [Int: URLSessionTask] = [:]
        var parts: [Int: URL] = [:]
        var receivedBytes: [Int64]
        var retries = 0

        init(chunks: [StreamChunks.Chunk], userAgent: String?) {
            self.chunks = chunks
            self.userAgent = userAgent
            self.totalLength = chunks.reduce(0) { $0 + $1.length }
            self.receivedBytes = Array(repeating: 0, count: chunks.count)
        }
    }

    /// Stored in `taskDescription` of chunk tasks. HLS tasks only carry the video ID there.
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

    public override init() {
        super.init()
        let fileConfig = URLSessionConfiguration.background(withIdentifier: "com.clair.downloads.file")
        fileConfig.isDiscretionary = false
        fileConfig.httpMaximumConnectionsPerHost = 4
        fileConfig.sessionSendsLaunchEvents = true
        self.urlSession = URLSession(configuration: fileConfig, delegate: self, delegateQueue: nil)

        let hlsConfig = URLSessionConfiguration.background(withIdentifier: "com.clair.downloads.hls")
        hlsConfig.isDiscretionary = false
        hlsConfig.sessionSendsLaunchEvents = true
        self.hlsSession = AVAssetDownloadURLSession(configuration: hlsConfig, assetDownloadDelegate: self, delegateQueue: nil)
    }

    public func startDownload(
        video: VideoDetails,
        streams: PlaybackStreams,
        kind: DownloadedMediaKind,
        modelContext: ModelContext
    ) {
        guard activeDownloads[video.id] == nil else { return }

        if kind == .audio, let audioStream = streams.bestAudioStream {
            activeDownloads[video.id] = ActiveDownloadProgress(videoId: video.id, title: video.title, progress: 0)
            pendingMeta[video.id] = PendingMetadata(video: video, kind: .audio, qualityLabel: "Audio (M4A)", modelContext: modelContext)
            startFileDownload(videoId: video.id, url: audioStream.url, userAgent: streams.userAgent)
            return
        }

        // Video download: prefer HLS AVAssetDownloadTask for HD, fallback to progressive MP4
        if let hlsURL = streams.hlsManifestURL {
            let asset = AVURLAsset(url: hlsURL)
            if let task = hlsSession.makeAssetDownloadTask(
                asset: asset,
                assetTitle: video.title,
                assetArtworkData: nil,
                options: [AVAssetDownloadTaskMinimumRequiredMediaBitrateKey: 2_500_000]
            ) {
                activeDownloads[video.id] = ActiveDownloadProgress(videoId: video.id, title: video.title, progress: 0)
                pendingMeta[video.id] = PendingMetadata(video: video, kind: .video, qualityLabel: "HD Video", modelContext: modelContext)
                task.taskDescription = video.id
                activeTasks[video.id] = task
                task.resume()
                return
            }
        }

        if let progressive = streams.bestProgressiveStream {
            activeDownloads[video.id] = ActiveDownloadProgress(videoId: video.id, title: video.title, progress: 0)
            pendingMeta[video.id] = PendingMetadata(video: video, kind: .video, qualityLabel: progressive.qualityLabel ?? "MP4", modelContext: modelContext)
            startFileDownload(videoId: video.id, url: progressive.url, userAgent: streams.userAgent)
        }
    }

    private func startFileDownload(videoId: String, url: URL, userAgent: String?) {
        Task {
            let length = await StreamChunks.totalLength(of: url, userAgent: userAgent)
            // Cancelled, or already restarted, while the size was being fetched.
            guard activeDownloads[videoId] != nil, fileDownloads[videoId] == nil else { return }
            let chunks = StreamChunks.chunks(for: url, totalLength: length ?? 0)
            guard !chunks.isEmpty else {
                downloadLogger.error("Could not determine the size of the file to download")
                cancelDownload(videoId: videoId)
                return
            }
            let download = FileDownload(chunks: chunks, userAgent: userAgent)
            fileDownloads[videoId] = download
            // Queue every chunk now: the background session keeps going while the app is suspended.
            for index in chunks.indices {
                startChunk(ChunkReference(videoId: videoId, downloadId: download.id, index: index), of: download)
            }
        }
    }

    private func startChunk(_ ref: ChunkReference, of download: FileDownload) {
        var request = URLRequest(url: download.chunks[ref.index].url)
        if let userAgent = download.userAgent {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        let task = urlSession.downloadTask(with: request)
        task.taskDescription = ref.description
        download.tasks[ref.index] = task
        task.resume()
    }

    private func retryChunk(_ ref: ChunkReference, of download: FileDownload) {
        guard download.retries < 5 else {
            cancelDownload(videoId: ref.videoId)
            return
        }
        download.retries += 1
        download.receivedBytes[ref.index] = 0
        startChunk(ref, of: download)
    }

    private func fileDownload(for ref: ChunkReference) -> FileDownload? {
        guard let download = fileDownloads[ref.videoId], download.id == ref.downloadId else { return nil }
        return download
    }

    private func assemble(_ download: FileDownload, videoId: String) {
        let parts = download.chunks.indices.compactMap { download.parts[$0] }
        let isAudio = pendingMeta[videoId]?.kind == .audio
        let ext = isAudio ? "m4a" : "mp4"
        let durationSeconds = pendingMeta[videoId]?.video.durationSeconds ?? 0
        Task {
            do {
                let dest = try downloadsDirectory().appendingPathComponent("\(videoId).\(ext)")
                try await Task.detached(priority: .utility) { try Self.join(parts, into: dest) }.value
                if isAudio { await Self.repairDuration(of: dest, expectedSeconds: durationSeconds) }
                guard fileDownloads[videoId]?.id == download.id else {
                    // Cancelled while joining.
                    if fileDownloads[videoId] == nil { try? FileManager.default.removeItem(at: dest) }
                    return
                }
                fileDownloads.removeValue(forKey: videoId)
                persistFinishedDownload(videoId: videoId, localURL: dest)
            } catch {
                downloadLogger.error("Joining chunks failed: \(error.localizedDescription, privacy: .public)")
                if fileDownloads[videoId]?.id == download.id { cancelDownload(videoId: videoId) }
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

    /// Appends the parts to the first one, deleting each as it goes, so the file never takes twice its size on disk.
    private nonisolated static func join(_ parts: [URL], into destination: URL) throws {
        let fm = FileManager.default
        guard let first = parts.first else { return }
        let output = try FileHandle(forWritingTo: first)
        defer { try? output.close() }
        try output.seekToEnd()
        for part in parts.dropFirst() {
            try autoreleasepool { try output.write(contentsOf: Data(contentsOf: part)) }
            try? fm.removeItem(at: part)
        }
        if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
        try fm.moveItem(at: first, to: destination)
    }

    public func cancelDownload(videoId: String) {
        if let download = fileDownloads.removeValue(forKey: videoId) {
            download.tasks.values.forEach { $0.cancel() }
            download.parts.values.forEach { try? FileManager.default.removeItem(at: $0) }
        }
        activeTasks[videoId]?.cancel()
        activeTasks.removeValue(forKey: videoId)
        activeDownloads.removeValue(forKey: videoId)
        pendingMeta.removeValue(forKey: videoId)
        clearReportedProgress(for: videoId)
    }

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

    private func downloadsDirectory() throws -> URL {
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let dir = appSupport.appendingPathComponent("ClairDownloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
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
        progressLock.lock()
        defer { progressLock.unlock() }
        let last = lastReportedProgress[videoId] ?? -1
        if progress >= 1.0 || abs(progress - last) >= 0.01 {
            lastReportedProgress[videoId] = progress
            return true
        }
        return false
    }

    private nonisolated func clearReportedProgress(for videoId: String) {
        progressLock.lock()
        lastReportedProgress.removeValue(forKey: videoId)
        progressLock.unlock()
    }

    private func persistFinishedDownload(videoId: String, localURL: URL) {
        guard let meta = pendingMeta.removeValue(forKey: videoId) else { return }
        activeTasks.removeValue(forKey: videoId)
        activeDownloads.removeValue(forKey: videoId)
        clearReportedProgress(for: videoId)

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let relativePath: String
        if let base = appSupport, localURL.path.hasPrefix(base.path) {
            relativePath = String(localURL.path.dropFirst(base.path.count + 1))
        } else {
            relativePath = "ClairDownloads/\(localURL.lastPathComponent)"
        }

        Task {
            async let sizeTask = Task.detached(priority: .utility) {
                Self.directorySize(at: localURL)
            }.value
            var thumbData: Data?
            if let thumbURL = meta.video.thumbnailURL ?? meta.video.summary.bestThumbnailURL {
                thumbData = try? await URLSession.shared.data(from: thumbURL).0
            }
            let sizeBytes = await sizeTask
            let item = DownloadedItem(
                videoId: meta.video.id,
                title: meta.video.title,
                channelId: meta.video.channelId,
                channelName: meta.video.channelName,
                durationSeconds: meta.video.durationSeconds,
                localRelativePath: relativePath,
                mediaKind: meta.kind,
                qualityLabel: meta.qualityLabel,
                fileSizeBytes: sizeBytes,
                thumbnailData: thumbData
            )
            meta.modelContext.insert(item)
            try? meta.modelContext.save()
        }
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
            guard let download = self.fileDownload(for: ref) else { return }
            download.receivedBytes[ref.index] = totalBytesWritten
            let progress = min(1, Double(download.receivedBytes.reduce(0, +)) / Double(download.totalLength))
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
        let part = fm.temporaryDirectory.appendingPathComponent("\(ref.downloadId)-\(ref.index).part")
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        var isSaved = false
        if (200...299).contains(status) {
            try? fm.removeItem(at: part)
            isSaved = (try? fm.moveItem(at: location, to: part)) != nil
        }
        let size = isSaved ? Self.directorySize(at: part) : 0

        Task { @MainActor in
            guard let download = self.fileDownload(for: ref) else {
                try? fm.removeItem(at: part)
                return
            }
            guard isSaved, size == download.chunks[ref.index].length else {
                downloadLogger.error("Chunk \(ref.index) failed: HTTP \(status), \(size) bytes")
                try? fm.removeItem(at: part)
                self.retryChunk(ref, of: download)
                return
            }
            download.parts[ref.index] = part
            if download.parts.count == download.chunks.count {
                self.assemble(download, videoId: ref.videoId)
            }
        }
    }

    nonisolated public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if let ref = ChunkReference(task.taskDescription) {
            Task { @MainActor in
                // Nil once cancelled or restarted.
                guard let download = self.fileDownload(for: ref) else { return }
                downloadLogger.error("Chunk \(ref.index) failed: \(error.localizedDescription, privacy: .public)")
                self.retryChunk(ref, of: download)
            }
        } else if let videoId = task.taskDescription {
            Task { @MainActor in self.cancelDownload(videoId: videoId) }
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
        guard let videoId = assetDownloadTask.taskDescription else { return }
        let expected = timeRangeExpectedToLoad.duration.seconds
        guard expected.isFinite && expected > 0 else { return }
        let loaded = loadedTimeRanges.reduce(0.0) { $0 + $1.timeRangeValue.duration.seconds }
        let progress = min(1.0, max(0.0, loaded / expected))
        guard shouldPublishProgress(progress, for: videoId) else { return }
        Task { @MainActor in
            self.activeDownloads[videoId]?.progress = progress
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        assetDownloadTask: AVAssetDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let videoId = assetDownloadTask.taskDescription else { return }
        Task { @MainActor in
            let fm = FileManager.default
            do {
                let dir = try self.downloadsDirectory()
                let dest = dir.appendingPathComponent("\(videoId).movpkg")
                if fm.fileExists(atPath: dest.path) {
                    try fm.removeItem(at: dest)
                }
                try fm.moveItem(at: location, to: dest)
                self.persistFinishedDownload(videoId: videoId, localURL: dest)
            } catch {
                self.persistFinishedDownload(videoId: videoId, localURL: location)
            }
        }
    }
}
