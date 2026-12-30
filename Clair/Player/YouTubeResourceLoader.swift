import Foundation
import AVFoundation
import UniformTypeIdentifiers
import OSLog
import ClairCore

private let loaderLogger = Logger(subsystem: "com.clair.Clair", category: "ResourceLoader")

/// Proxies AVPlayer byte-range requests to YouTube's `googlevideo.com` in 2 MB chunks
/// with the exact InnerTube client `User-Agent` header, avoiding 403 rejections on full-file reads.
final class YouTubeResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let customScheme = "clair-stream"

    /// Also used to probe streams, so playback starts on a connection that is already open.
    static let streamingSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 6
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private let originalURL: URL
    private let userAgent: String?
    private let contentUTI: String
    private let initialChunkSize: Int64 = 512 * 1024 // 512 KB fast-start first chunk
    private let chunkSize: Int64 = 2 * 1024 * 1024 // 2 MB steady-state chunk

    /// Called with the position (0...1 of the file) of a chunk that could not be loaded. AVPlayer does not report
    /// this for a composition: it keeps "playing" with a black or frozen picture.
    private let onChunkFailure: (@Sendable (Double) -> Void)?

    private let lock = NSLock()
    private var activeTasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var cachedContentLength: Int64?
    private var inFlightHeadTask: Task<Int64?, Never>?
    /// Start of the file. AVPlayer asks for 2 bytes first, then for everything from 0.
    private var headChunk: Data?

    init(originalURL: URL, userAgent: String?, isAudioOnly: Bool = false, onChunkFailure: (@Sendable (Double) -> Void)? = nil) {
        self.originalURL = originalURL
        self.userAgent = userAgent
        self.onChunkFailure = onChunkFailure
        self.contentUTI = isAudioOnly ? UTType.mpeg4Audio.identifier : UTType.mpeg4Movie.identifier
        self.cachedContentLength = StreamChunks.declaredLength(of: originalURL)
        super.init()
    }

    static func proxiedURL(for url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = customScheme
        return components.url
    }

    func cancelAll() {
        let tasks = lock.withLock {
            defer {
                activeTasks.removeAll()
                inFlightHeadTask = nil
            }
            return (Array(activeTasks.values), inFlightHeadTask)
        }
        tasks.0.forEach { $0.cancel() }
        tasks.1?.cancel()
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let key = ObjectIdentifier(loadingRequest)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.handle(loadingRequest: loadingRequest)
            self.lock.withLock { self.activeTasks[key] = nil }
        }
        lock.withLock { activeTasks[key] = task }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let key = ObjectIdentifier(loadingRequest)
        lock.withLock { activeTasks.removeValue(forKey: key) }?.cancel()
    }

    private func fillContentInformation(of loadingRequest: AVAssetResourceLoadingRequest, totalLength: Int64?) {
        guard let info = loadingRequest.contentInformationRequest else { return }
        info.contentType = contentUTI
        info.isByteRangeAccessSupported = true
        if let totalLength { info.contentLength = totalLength }
    }

    private func handle(loadingRequest: AVAssetResourceLoadingRequest) async {
        var isCancelled: Bool { Task.isCancelled || loadingRequest.isCancelled }
        guard !loadingRequest.isCancelled else { return }

        guard let dataRequest = loadingRequest.dataRequest else {
            // AVPlayer only wants content info.
            do {
                if loadingRequest.contentInformationRequest != nil {
                    fillContentInformation(of: loadingRequest, totalLength: try await fetchRange(start: 0, end: 1).1)
                }
                loadingRequest.finishLoading()
            } catch where !isCancelled {
                loaderLogger.error("ContentInfo request failed: \(error.localizedDescription, privacy: .public)")
                loadingRequest.finishLoading(with: error)
            } catch {}
            return
        }

        var currentOffset = dataRequest.currentOffset
        let requestsAllToEnd = dataRequest.requestsAllDataToEndOfResource
        var targetEnd = requestsAllToEnd ? nil : dataRequest.requestedOffset + Int64(dataRequest.requestedLength) - 1

        do {
            while !isCancelled {
                if let targetEnd, currentOffset > targetEnd { break }

                let activeChunkSize = (requestsAllToEnd && currentOffset == 0) ? initialChunkSize : chunkSize
                let chunkEnd = min(currentOffset + activeChunkSize - 1, targetEnd ?? .max)
                let (data, totalLength) = try await loadChunk(start: currentOffset, end: chunkEnd)

                let total = totalLength ?? knownLength
                fillContentInformation(of: loadingRequest, totalLength: total)
                if let totalLength { targetEnd = min(targetEnd ?? .max, totalLength - 1) }

                guard !isCancelled else { return }
                if data.isEmpty { break }

                dataRequest.respond(with: data)
                currentOffset += Int64(data.count)

                if let total, currentOffset >= total { break }
                // Unknown length: a short reply is the only sign of EOF. Otherwise keep reading, since
                // finishing a request early leaves AVPlayer without the bytes it asked for.
                if targetEnd == nil, Int64(data.count) < activeChunkSize { break }
            }

            if !isCancelled { loadingRequest.finishLoading() }
        } catch where !isCancelled {
            loaderLogger.error("Data chunk request failed at offset \(currentOffset): \(error.localizedDescription, privacy: .public)")
            if let total = knownLength, total > 0 {
                onChunkFailure?(Double(currentOffset) / Double(total))
            }
            loadingRequest.finishLoading(with: error)
        } catch {}
    }

    /// Answers AVPlayer's 2-byte probe with the first chunk's request, then serves that chunk from memory.
    private func loadChunk(start: Int64, end: Int64) async throws -> (Data, Int64?) {
        if start == 0, lock.withLock({ headChunk }) == nil {
            let lastByte = initialChunkSize - 1
            let headEnd = knownLength.map { min(lastByte, $0 - 1) } ?? lastByte
            let (data, total) = try await fetchRange(start: 0, end: headEnd)
            // Without a total, `handle` takes a short reply for the end of the file: don't serve partial ones.
            if total != nil { lock.withLock { headChunk = data } }
            return (data.prefix(Int(min(end + 1, Int64(data.count)))), total)
        }
        if let head = lock.withLock({ headChunk }), start < Int64(head.count), let total = knownLength {
            return (head.subdata(in: Int(start)..<Int(min(end + 1, Int64(head.count)))), total)
        }
        return try await fetchRange(start: start, end: end)
    }

    private func fetchRange(start: Int64, end: Int64) async throws -> (Data, Int64?) {
        let request = URLRequest(
            url: StreamChunks.rangeURL(originalURL, start: start, end: end), userAgent: userAgent, timeout: 15
        )
        if knownLength == nil, !Task.isCancelled {
            // AVPlayer can't start without the size: ask for it while the chunk loads.
            Task { _ = await self.fetchTotalLengthViaHEAD() }
        }
        let (data, http) = try await dataWithRetry(for: request)
        guard http.isSuccess else {
            loaderLogger.error("googlevideo chunk HTTP \(http.statusCode) for range=\(start)-\(end)")
            throw NSError(
                domain: "YouTubeResourceLoader",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Stream HTTP \(http.statusCode)"]
            )
        }

        var totalLength = knownLength ?? parseContentRangeTotal(from: http)
        if totalLength == nil {
            // No `clen` in the URL (seen on ANDROID itag=18) and `&range=` replies carry no Content-Range total:
            // their Content-Length is the chunk size, which AVPlayer would take as the whole file ("Cannot Open").
            totalLength = await fetchTotalLengthViaHEAD()
        }
        if let totalLength { lock.withLock { cachedContentLength = totalLength } }
        return (data, totalLength)
    }

    /// A failed chunk makes the whole AVPlayerItem fail, so brief network and server errors are retried first.
    private func dataWithRetry(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let maxAttempts = 3
        var attempt = 1
        while true {
            do {
                let (data, response) = try await Self.streamingSession.data(for: request)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                guard http.statusCode >= 500 || http.statusCode == 429, attempt < maxAttempts else { return (data, http) }
            } catch {
                guard !Task.isCancelled, error is URLError, attempt < maxAttempts else { throw error }
                loaderLogger.notice("Retrying chunk after: \(error.localizedDescription, privacy: .public)")
            }
            try await Task.sleep(for: .milliseconds(500 * attempt))
            attempt += 1
        }
    }

    private func fetchTotalLengthViaHEAD() async -> Int64? {
        let (known, task) = lock.withLock { () -> (Int64?, Task<Int64?, Never>?) in
            if let cachedContentLength { return (cachedContentLength, nil) }
            let task = inFlightHeadTask ?? makeHeadTask()
            inFlightHeadTask = task
            return (nil, task)
        }
        guard let task else { return known }

        let result = await task.value
        lock.withLock {
            if inFlightHeadTask == task { inFlightHeadTask = nil }
            if let result { cachedContentLength = result }
        }
        return result
    }

    private func makeHeadTask() -> Task<Int64?, Never> {
        Task { [originalURL, userAgent] in
            let length = await StreamChunks.totalLength(of: originalURL, userAgent: userAgent, session: Self.streamingSession)
            if length == nil { loaderLogger.error("Could not determine stream length via HEAD") }
            return length
        }
    }

    private func parseContentRangeTotal(from response: HTTPURLResponse) -> Int64? {
        // Content-Range: bytes 0-1/54130535
        guard let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
              let slashIndex = contentRange.lastIndex(of: "/") else { return nil }
        let totalStr = contentRange[contentRange.index(after: slashIndex)...]
        return Int64(totalStr.trimmingCharacters(in: .whitespaces))
    }

    private var knownLength: Int64? { lock.withLock { cachedContentLength } }
}
