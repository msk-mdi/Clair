import Foundation
import AVFoundation
import UniformTypeIdentifiers
import OSLog

private let loaderLogger = Logger(subsystem: "com.clair.Clair", category: "ResourceLoader")

/// Proxies AVPlayer byte-range requests to YouTube's `googlevideo.com` in 2 MB chunks
/// with the exact InnerTube client `User-Agent` header, avoiding 403 rejections on full-file reads.
public final class YouTubeResourceLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    public static let customScheme = "clair-stream"

    /// Also used to probe streams, so playback starts on a connection that is already open.
    public static let streamingSession: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpMaximumConnectionsPerHost = 6
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    private let originalURL: URL
    private let baseComponents: URLComponents?
    private let baseQueryItems: [URLQueryItem]
    private let userAgent: String?
    private let contentUTI: String
    private let session: URLSession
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

    public init(originalURL: URL, userAgent: String?, isAudioOnly: Bool = false, onChunkFailure: (@Sendable (Double) -> Void)? = nil) {
        self.originalURL = originalURL
        self.userAgent = userAgent
        self.onChunkFailure = onChunkFailure
        self.contentUTI = isAudioOnly ? UTType.mpeg4Audio.identifier : UTType.mpeg4Movie.identifier
        self.session = Self.streamingSession
        let components = URLComponents(url: originalURL, resolvingAgainstBaseURL: false)
        self.baseComponents = components
        let queryItems = components?.queryItems ?? []
        self.baseQueryItems = queryItems.filter { $0.name != "range" }
        if let clenStr = queryItems.first(where: { $0.name == "clen" })?.value,
           let clen = Int64(clenStr) {
            self.cachedContentLength = clen
        }
        super.init()
    }

    public static func proxiedURL(for url: URL) -> URL? {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return nil }
        components.scheme = customScheme
        return components.url
    }

    public func cancelAll() {
        lock.lock()
        let tasks = Array(activeTasks.values)
        activeTasks.removeAll()
        let headTask = inFlightHeadTask
        inFlightHeadTask = nil
        lock.unlock()
        tasks.forEach { $0.cancel() }
        headTask?.cancel()
    }

    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        let key = ObjectIdentifier(loadingRequest)
        let task = Task { [weak self] in
            guard let self else { return }
            await self.handle(loadingRequest: loadingRequest)
            self.removeTask(for: key)
        }
        storeTask(task, for: key)
        return true
    }

    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        let key = ObjectIdentifier(loadingRequest)
        lock.lock()
        let task = activeTasks.removeValue(forKey: key)
        lock.unlock()
        task?.cancel()
    }

    private func handle(loadingRequest: AVAssetResourceLoadingRequest) async {
        guard !loadingRequest.isCancelled else { return }

        // If AVPlayer only wants content info (or wants content info + data)
        if let infoRequest = loadingRequest.contentInformationRequest, loadingRequest.dataRequest == nil {
            do {
                let (_, totalLength) = try await fetchRange(start: 0, end: 1)
                infoRequest.contentType = contentUTI
                infoRequest.isByteRangeAccessSupported = true
                if let total = totalLength {
                    infoRequest.contentLength = total
                }
                loadingRequest.finishLoading()
            } catch {
                if !Task.isCancelled && !loadingRequest.isCancelled {
                    loaderLogger.error("ContentInfo request failed: \(error.localizedDescription, privacy: .public)")
                    loadingRequest.finishLoading(with: error)
                }
            }
            return
        }

        guard let dataRequest = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return
        }

        var currentOffset = dataRequest.currentOffset
        let requestedLength = Int64(dataRequest.requestedLength)
        let requestsAllToEnd = dataRequest.requestsAllDataToEndOfResource
        var targetEnd: Int64? = requestsAllToEnd ? nil : (dataRequest.requestedOffset + requestedLength - 1)

        do {
            while !Task.isCancelled && !loadingRequest.isCancelled {
                if let end = targetEnd, currentOffset > end {
                    break
                }

                let activeChunkSize = (requestsAllToEnd && currentOffset == 0) ? initialChunkSize : chunkSize
                let chunkEnd: Int64
                if let end = targetEnd {
                    chunkEnd = min(currentOffset + activeChunkSize - 1, end)
                } else {
                    chunkEnd = currentOffset + activeChunkSize - 1
                }

                let (data, totalLength) = try await loadChunk(start: currentOffset, end: chunkEnd)

                if let total = totalLength {
                    setCachedContentLength(total)
                    if let infoRequest = loadingRequest.contentInformationRequest {
                        infoRequest.contentType = contentUTI
                        infoRequest.isByteRangeAccessSupported = true
                        infoRequest.contentLength = total
                    }
                    if targetEnd == nil {
                        targetEnd = total - 1
                    } else if let end = targetEnd {
                        targetEnd = min(end, total - 1)
                    }
                } else if let infoRequest = loadingRequest.contentInformationRequest {
                    infoRequest.contentType = contentUTI
                    infoRequest.isByteRangeAccessSupported = true
                    if let cached = getCachedContentLength() {
                        infoRequest.contentLength = cached
                    }
                }

                guard !Task.isCancelled && !loadingRequest.isCancelled else { return }

                if data.isEmpty {
                    break
                }

                dataRequest.respond(with: data)
                currentOffset += Int64(data.count)

                if let total = totalLength ?? getCachedContentLength(), currentOffset >= total {
                    break
                }
                if targetEnd == nil, Int64(data.count) < activeChunkSize {
                    // Unknown length: a short reply is the only sign of EOF. Otherwise keep reading, since
                    // finishing a request early leaves AVPlayer without the bytes it asked for.
                    break
                }
            }

            if !Task.isCancelled && !loadingRequest.isCancelled {
                loadingRequest.finishLoading()
            }
        } catch {
            if !Task.isCancelled && !loadingRequest.isCancelled {
                loaderLogger.error("Data chunk request failed at offset \(currentOffset): \(error.localizedDescription, privacy: .public)")
                if let total = getCachedContentLength(), total > 0 {
                    onChunkFailure?(Double(currentOffset) / Double(total))
                }
                loadingRequest.finishLoading(with: error)
            }
        }
    }

    /// Answers AVPlayer's 2-byte probe with the first chunk's request, then serves that chunk from memory.
    private func loadChunk(start: Int64, end: Int64) async throws -> (Data, Int64?) {
        if start == 0, lock.withLock({ headChunk }) == nil {
            let lastByte = initialChunkSize - 1
            let headEnd = getCachedContentLength().map { min(lastByte, $0 - 1) } ?? lastByte
            let (data, total) = try await fetchRange(start: 0, end: headEnd)
            // Without a total, `handle` takes a short reply for the end of the file: don't serve partial ones.
            if total != nil { lock.withLock { headChunk = data } }
            return (data.prefix(Int(min(end + 1, Int64(data.count)))), total)
        }
        if let head = lock.withLock({ headChunk }), start < Int64(head.count), let total = getCachedContentLength() {
            return (head.subdata(in: Int(start)..<Int(min(end + 1, Int64(head.count)))), total)
        }
        return try await fetchRange(start: start, end: end)
    }

    private func fetchRange(start: Int64, end: Int64) async throws -> (Data, Int64?) {
        // googlevideo.com prefers the `range=start-end` query parameter over the HTTP Range header
        let requestURL: URL
        if var components = baseComponents {
            var items = baseQueryItems
            items.append(URLQueryItem(name: "range", value: "\(start)-\(end)"))
            components.queryItems = items
            requestURL = components.url ?? originalURL
        } else {
            requestURL = originalURL
        }

        var request = URLRequest(url: requestURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        if let userAgent, !userAgent.isEmpty {
            request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }

        if getCachedContentLength() == nil, !Task.isCancelled {
            // AVPlayer can't start without the size: ask for it while the chunk loads.
            Task { _ = await self.fetchTotalLengthViaHEAD() }
        }
        let (data, http) = try await dataWithRetry(for: request)
        guard (200...299).contains(http.statusCode) else {
            loaderLogger.error("googlevideo chunk HTTP \(http.statusCode) for range=\(start)-\(end)")
            throw NSError(
                domain: "YouTubeResourceLoader",
                code: http.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Stream HTTP \(http.statusCode)"]
            )
        }

        var totalLength = getCachedContentLength() ?? parseContentRangeTotal(from: http)
        if totalLength == nil {
            // No `clen` in the URL (seen on ANDROID itag=18) and `&range=` replies carry no Content-Range total:
            // their Content-Length is the chunk size, which AVPlayer would take as the whole file ("Cannot Open").
            totalLength = await fetchTotalLengthViaHEAD()
        }
        if let totalLength { setCachedContentLength(totalLength) }
        return (data, totalLength)
    }

    /// A failed chunk makes the whole AVPlayerItem fail, so brief network and server errors are retried first.
    private func dataWithRetry(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let maxAttempts = 3
        var attempt = 1
        while true {
            do {
                let (data, response) = try await session.data(for: request)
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
        Task { [originalURL, userAgent, session] in
            var request = URLRequest(url: originalURL)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 15
            if let userAgent, !userAgent.isEmpty {
                request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
            }
            guard let (_, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode),
                  http.expectedContentLength > 0 else {
                loaderLogger.error("Could not determine stream length via HEAD")
                return nil
            }
            return http.expectedContentLength
        }
    }

    private func parseContentRangeTotal(from response: HTTPURLResponse) -> Int64? {
        // Content-Range: bytes 0-1/54130535
        guard let contentRange = response.value(forHTTPHeaderField: "Content-Range"),
              let slashIndex = contentRange.lastIndex(of: "/") else { return nil }
        let totalStr = contentRange[contentRange.index(after: slashIndex)...]
        return Int64(totalStr.trimmingCharacters(in: .whitespaces))
    }

    private func storeTask(_ task: Task<Void, Never>, for key: ObjectIdentifier) {
        lock.lock()
        activeTasks[key] = task
        lock.unlock()
    }

    private func removeTask(for key: ObjectIdentifier) {
        lock.lock()
        activeTasks.removeValue(forKey: key)
        lock.unlock()
    }

    private func setCachedContentLength(_ value: Int64) {
        lock.lock()
        cachedContentLength = value
        lock.unlock()
    }

    private func getCachedContentLength() -> Int64? {
        lock.lock()
        defer { lock.unlock() }
        return cachedContentLength
    }
}
