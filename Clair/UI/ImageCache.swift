import SwiftUI
import UIKit
import ImageIO

/// Thread-safe in-memory decoded image cache with ImageIO background downsampling and request coalescing.
public final class ImageCache: @unchecked Sendable {
    public static let shared = ImageCache()

    private let cache: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.totalCostLimit = 60 * 1024 * 1024 // 60 MB decoded pixel budget
        c.countLimit = 250
        return c
    }()

    private let lock = NSLock()
    private var inFlight: [String: Load] = [:]

    private struct Load {
        let task: Task<UIImage?, Never>
        /// Callers still waiting. When the last one is cancelled (card scrolled past), so is the load.
        var waiters: Int
    }

    private init() {}

    public func cachedImage(for url: URL, targetPixelSize: CGFloat? = nil) -> UIImage? {
        cache.object(forKey: cacheKey(for: url, targetPixelSize: targetPixelSize) as NSString)
    }

    /// An image `decodedImage(forKey:data:targetPixelSize:)` has already decoded.
    public func cachedImage(forKey key: String, targetPixelSize: CGFloat) -> UIImage? {
        cache.object(forKey: "\(key)@\(Int(targetPixelSize))" as NSString)
    }

    public func decodedImage(forKey key: String, data: Data, targetPixelSize: CGFloat? = nil) -> UIImage? {
        let fullKey = targetPixelSize.map { "\(key)@\(Int($0))" } ?? key
        if let existing = cache.object(forKey: fullKey as NSString) {
            return existing
        }
        guard let image = Self.decode(data: data, maxPixelSize: targetPixelSize) else {
            return nil
        }
        cache.setObject(image, forKey: fullKey as NSString, cost: Self.estimatedCost(of: image))
        return image
    }

    public func image(for url: URL, targetPixelSize: CGFloat? = nil) async -> UIImage? {
        let key = cacheKey(for: url, targetPixelSize: targetPixelSize)
        if let existing = cache.object(forKey: key as NSString) {
            return existing
        }

        let task = lock.withLock { () -> Task<UIImage?, Never> in
            if let load = inFlight[key] {
                inFlight[key]?.waiters += 1
                return load.task
            }
            let task = makeLoadTask(url: url, key: key, targetPixelSize: targetPixelSize)
            inFlight[key] = Load(task: task, waiters: 1)
            return task
        }
        let result = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            let isLast = lock.withLock { () -> Bool in
                guard let load = inFlight[key], load.task == task else { return false }
                if load.waiters > 1 {
                    inFlight[key]?.waiters -= 1
                    return false
                }
                inFlight[key] = nil
                return true
            }
            if isLast { task.cancel() }
        }
        lock.withLock {
            if inFlight[key]?.task == task { inFlight[key] = nil }
        }
        return result
    }

    private func makeLoadTask(url: URL, key: String, targetPixelSize: CGFloat?) -> Task<UIImage?, Never> {
        Task<UIImage?, Never>(priority: .userInitiated) { [weak self] in
            var request = URLRequest(url: url)
            request.cachePolicy = .returnCacheDataElseLoad
            request.timeoutInterval = 15
            guard let (data, response) = try? await URLSession.shared.data(for: request) else {
                return nil
            }
            if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                return nil
            }
            guard !Task.isCancelled, let decoded = Self.decode(data: data, maxPixelSize: targetPixelSize) else {
                return nil
            }
            self?.cache.setObject(decoded, forKey: key as NSString, cost: Self.estimatedCost(of: decoded))
            return decoded
        }
    }

    private func cacheKey(for url: URL, targetPixelSize: CGFloat?) -> String {
        if let px = targetPixelSize, px > 0 {
            return "\(url.absoluteString)@\(Int(px))"
        }
        return url.absoluteString
    }

    private static func decode(data: Data, maxPixelSize: CGFloat?) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return UIImage(data: data)
        }
        if let maxPixelSize, maxPixelSize > 0 {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize)
            ]
            if let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) {
                return UIImage(cgImage: cgImage)
            }
        }
        let options: [CFString: Any] = [kCGImageSourceShouldCacheImmediately: true]
        if let cgImage = CGImageSourceCreateImageAtIndex(source, 0, options as CFDictionary) {
            return UIImage(cgImage: cgImage)
        }
        return UIImage(data: data)
    }

    private static func estimatedCost(of image: UIImage) -> Int {
        guard let cg = image.cgImage else { return 256 * 1024 }
        return cg.bytesPerRow * cg.height
    }
}

/// Drop-in cached, background-downsampled replacement for `AsyncImage`.
public struct CachedAsyncImage<Placeholder: View>: View {
    public let url: URL?
    public let targetPixelSize: CGFloat?
    public let contentMode: ContentMode
    private let placeholder: () -> Placeholder

    @State private var loadedImage: UIImage?
    @State private var loadedURL: URL?

    public init(
        url: URL?,
        targetPixelSize: CGFloat? = nil,
        contentMode: ContentMode = .fill,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.url = url
        self.targetPixelSize = targetPixelSize
        self.contentMode = contentMode
        self.placeholder = placeholder
        if let url, let cached = ImageCache.shared.cachedImage(for: url, targetPixelSize: targetPixelSize) {
            self._loadedImage = State(initialValue: cached)
            self._loadedURL = State(initialValue: url)
        }
    }

    public var body: some View {
        let displayImage = (loadedURL == url ? loadedImage : nil)
            ?? url.flatMap { ImageCache.shared.cachedImage(for: $0, targetPixelSize: targetPixelSize) }
        Group {
            if let uiImage = displayImage {
                Image(uiImage: uiImage)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                placeholder()
            }
        }
        .task(id: url) {
            guard let url else {
                loadedImage = nil
                loadedURL = nil
                return
            }
            if let cached = ImageCache.shared.cachedImage(for: url, targetPixelSize: targetPixelSize) {
                loadedImage = cached
                loadedURL = url
                return
            }
            loadedImage = nil
            loadedURL = nil
            let fetched = await ImageCache.shared.image(for: url, targetPixelSize: targetPixelSize)
            guard !Task.isCancelled else { return }
            loadedImage = fetched
            loadedURL = fetched != nil ? url : nil
        }
    }
}
