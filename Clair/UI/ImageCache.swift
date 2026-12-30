import SwiftUI
import UIKit
import ImageIO
import ClairCore

/// Thread-safe in-memory decoded image cache with ImageIO background downsampling and request coalescing.
final class ImageCache: @unchecked Sendable {
    static let shared = ImageCache()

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

    func cachedImage(forKey key: String, targetPixelSize: CGFloat) -> UIImage? {
        cache.object(forKey: Self.fullKey(key, targetPixelSize) as NSString)
    }

    func decodedImage(forKey key: String, data: Data, targetPixelSize: CGFloat) -> UIImage? {
        if let existing = cachedImage(forKey: key, targetPixelSize: targetPixelSize) { return existing }
        guard let image = Self.decode(data: data, maxPixelSize: targetPixelSize) else { return nil }
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 256 * 1024
        cache.setObject(image, forKey: Self.fullKey(key, targetPixelSize) as NSString, cost: cost)
        return image
    }

    private static func fullKey(_ key: String, _ targetPixelSize: CGFloat) -> String { "\(key)@\(Int(targetPixelSize))" }

    func image(for url: URL, targetPixelSize: CGFloat) async -> UIImage? {
        if let existing = cachedImage(forKey: url.absoluteString, targetPixelSize: targetPixelSize) { return existing }

        let key = Self.fullKey(url.absoluteString, targetPixelSize)
        let task = lock.withLock { () -> Task<UIImage?, Never> in
            if let load = inFlight[key] {
                inFlight[key]?.waiters += 1
                return load.task
            }
            let task = makeLoadTask(url: url, targetPixelSize: targetPixelSize)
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

    private func makeLoadTask(url: URL, targetPixelSize: CGFloat) -> Task<UIImage?, Never> {
        Task(priority: .userInitiated) { [weak self] in
            let request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 15)
            guard let (data, response) = try? await URLSession.shared.data(for: request),
                  response.isSuccess, !Task.isCancelled else { return nil }
            return self?.decodedImage(forKey: url.absoluteString, data: data, targetPixelSize: targetPixelSize)
        }
    }

    private static func decode(data: Data, maxPixelSize: CGFloat) -> UIImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxPixelSize)
        ]
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else { return UIImage(data: data) }
        return UIImage(cgImage: image)
    }
}

/// Drop-in cached, background-downsampled replacement for `AsyncImage`.
struct CachedAsyncImage<Placeholder: View>: View {
    let url: URL?
    let targetPixelSize: CGFloat
    @ViewBuilder let placeholder: Placeholder

    @State private var loaded: (url: URL, image: UIImage)?

    private var cached: UIImage? {
        url.flatMap { ImageCache.shared.cachedImage(forKey: $0.absoluteString, targetPixelSize: targetPixelSize) }
    }

    var body: some View {
        Group {
            if let image = loaded.flatMap({ $0.url == url ? $0.image : nil }) ?? cached {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                placeholder
            }
        }
        .task(id: url) {
            guard let url else { loaded = nil; return }
            // Kept in the view too, since the cache may drop it.
            if let cached { loaded = (url, cached); return }
            loaded = nil
            let image = await ImageCache.shared.image(for: url, targetPixelSize: targetPixelSize)
            guard !Task.isCancelled else { return }
            loaded = image.map { (url, $0) }
        }
    }
}

/// A round channel or author image.
struct AvatarImage: View {
    let url: URL?
    let size: CGFloat

    var body: some View {
        CachedAsyncImage(url: url, targetPixelSize: size * 3) {
            Circle().fill(.secondary.opacity(0.25))
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
    }
}
