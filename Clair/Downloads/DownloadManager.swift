import Foundation
import SwiftData
import AVFoundation
import ClairCore

public struct ActiveDownloadProgress: Identifiable, Sendable {
    public var id: String { videoId }
    public let videoId: String
    public let title: String
    public let kind: DownloadedMediaKind
    public var progress: Double
    public var error: String?
}

@MainActor
@Observable
public final class DownloadManager: NSObject {
    public var activeDownloads: [String: ActiveDownloadProgress] = [:]

    private var urlSession: URLSession!
    private var hlsSession: AVAssetDownloadURLSession!
    private var activeTasks: [String: URLSessionTask] = [:]
    private var pendingMeta: [String: PendingMetadata] = [:]

    private struct PendingMetadata {
        let video: VideoDetails
        let kind: DownloadedMediaKind
        let qualityLabel: String
        let modelContext: ModelContext
    }

    public override init() {
        super.init()
        let fileConfig = URLSessionConfiguration.background(withIdentifier: "com.clair.downloads.file")
        fileConfig.isDiscretionary = false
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
            activeDownloads[video.id] = ActiveDownloadProgress(videoId: video.id, title: video.title, kind: .audio, progress: 0)
            pendingMeta[video.id] = PendingMetadata(video: video, kind: .audio, qualityLabel: "Audio (M4A)", modelContext: modelContext)
            let task = urlSession.downloadTask(with: audioStream.url)
            task.taskDescription = video.id
            activeTasks[video.id] = task
            task.resume()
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
                activeDownloads[video.id] = ActiveDownloadProgress(videoId: video.id, title: video.title, kind: .video, progress: 0)
                pendingMeta[video.id] = PendingMetadata(video: video, kind: .video, qualityLabel: "HD Video", modelContext: modelContext)
                task.taskDescription = video.id
                activeTasks[video.id] = task
                task.resume()
                return
            }
        }

        if let progressive = streams.bestProgressiveStream {
            activeDownloads[video.id] = ActiveDownloadProgress(videoId: video.id, title: video.title, kind: .video, progress: 0)
            pendingMeta[video.id] = PendingMetadata(video: video, kind: .video, qualityLabel: progressive.qualityLabel ?? "MP4", modelContext: modelContext)
            let task = urlSession.downloadTask(with: progressive.url)
            task.taskDescription = video.id
            activeTasks[video.id] = task
            task.resume()
        }
    }

    public func cancelDownload(videoId: String) {
        activeTasks[videoId]?.cancel()
        activeTasks.removeValue(forKey: videoId)
        activeDownloads.removeValue(forKey: videoId)
        pendingMeta.removeValue(forKey: videoId)
    }

    public func deleteDownload(_ item: DownloadedItem, in context: ModelContext) {
        if let url = item.localFileURL {
            try? FileManager.default.removeItem(at: url)
        }
        context.delete(item)
        try? context.save()
    }

    public func deleteAllDownloads(_ items: [DownloadedItem], in context: ModelContext) {
        for item in items {
            if let url = item.localFileURL {
                try? FileManager.default.removeItem(at: url)
            }
            context.delete(item)
        }
        try? context.save()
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

    private func directorySize(at url: URL) -> Int64 {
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

    private func persistFinishedDownload(videoId: String, localURL: URL) {
        guard let meta = pendingMeta.removeValue(forKey: videoId) else { return }
        activeTasks.removeValue(forKey: videoId)
        activeDownloads.removeValue(forKey: videoId)

        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
        let relativePath: String
        if let base = appSupport, localURL.path.hasPrefix(base.path) {
            relativePath = String(localURL.path.dropFirst(base.path.count + 1))
        } else {
            relativePath = "ClairDownloads/\(localURL.lastPathComponent)"
        }
        let sizeBytes = directorySize(at: localURL)

        Task {
            var thumbData: Data?
            if let thumbURL = meta.video.thumbnailURL ?? meta.video.summary.bestThumbnailURL {
                thumbData = try? await URLSession.shared.data(from: thumbURL).0
            }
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
        guard let videoId = downloadTask.taskDescription, totalBytesExpectedToWrite > 0 else { return }
        let progress = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        Task { @MainActor in
            self.activeDownloads[videoId]?.progress = min(1.0, max(0.0, progress))
        }
    }

    nonisolated public func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        guard let videoId = downloadTask.taskDescription else { return }
        let fm = FileManager.default
        let tempCopy = fm.temporaryDirectory.appendingPathComponent("\(videoId)-\(UUID().uuidString)")
        try? fm.copyItem(at: location, to: tempCopy)

        Task { @MainActor in
            guard let meta = self.pendingMeta[videoId] else {
                try? fm.removeItem(at: tempCopy)
                return
            }
            let ext = meta.kind == .audio ? "m4a" : "mp4"
            do {
                let dir = try self.downloadsDirectory()
                let dest = dir.appendingPathComponent("\(videoId).\(ext)")
                if fm.fileExists(atPath: dest.path) {
                    try fm.removeItem(at: dest)
                }
                try fm.moveItem(at: tempCopy, to: dest)
                self.persistFinishedDownload(videoId: videoId, localURL: dest)
            } catch {
                try? fm.removeItem(at: tempCopy)
                self.activeDownloads[videoId]?.error = error.localizedDescription
            }
        }
    }

    nonisolated public func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error, let videoId = task.taskDescription else { return }
        Task { @MainActor in
            self.activeTasks.removeValue(forKey: videoId)
            self.pendingMeta.removeValue(forKey: videoId)
            self.activeDownloads.removeValue(forKey: videoId)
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
