import Foundation

/// Reads and writes the per-device sync files in a folder, usually in iCloud Drive.
/// Each device only writes its own file, so devices never overwrite each other.
public struct SyncFolder: Sendable {
    public struct Contents: Sendable {
        public var documents: [SyncDocument] = []
        /// Files iCloud hasn't downloaded to this device yet.
        public var pendingCount = 0
        /// Files that are damaged or written by a newer version of the app.
        public var unreadableCount = 0
    }

    private static let prefix = "clair-sync-"
    private let url: URL

    public init(url: URL) {
        self.url = url
    }

    /// Reads every device's file, giving iCloud up to `timeout` seconds to deliver the latest copies.
    public func read(timeout: TimeInterval) async throws -> Contents {
        let deadline = Date().addingTimeInterval(timeout)
        var files = try syncFiles()
        var downloadRequested = Set<URL>()
        for file in files where Self.status(of: file) != .current {
            if downloadRequested.insert(file).inserted {
                try? FileManager.default.startDownloadingUbiquitousItem(at: file)
            }
        }
        while files.contains(where: { Self.status(of: $0) != .current }), Date() < deadline {
            try await Task.sleep(for: .milliseconds(400))
            files = try syncFiles()
            for file in files where Self.status(of: file) != .current {
                if downloadRequested.insert(file).inserted {
                    try? FileManager.default.startDownloadingUbiquitousItem(at: file)
                }
            }
        }

        var contents = Contents()
        for file in files {
            // Reading a file that isn't downloaded would block until the network delivers it.
            guard Self.status(of: file) != .notDownloaded else {
                contents.pendingCount += 1
                continue
            }
            if let data = try? Self.coordinatedRead(file),
               let document = try? JSONDecoder().decode(SyncDocument.self, from: data),
               document.version <= SyncDocument.currentVersion {
                contents.documents.append(document)
            } else {
                contents.unreadableCount += 1
            }
        }
        return contents
    }

    public func write(_ document: SyncDocument) throws {
        let data = try JSONEncoder().encode(document)
        let file = url.appendingPathComponent("\(Self.prefix)\(document.deviceId).json")
        var coordinationError: NSError?
        var result: Result<Void, Error> = .success(())
        NSFileCoordinator().coordinate(writingItemAt: file, options: .forReplacing, error: &coordinationError) { target in
            result = Result { try data.write(to: target, options: .atomic) }
        }
        if let coordinationError { throw coordinationError }
        try result.get()
    }

    private func syncFiles() throws -> [URL] {
        let names = try FileManager.default.contentsOfDirectory(atPath: url.path).map(Self.resolvedName)
        return Set(names)
            .filter { $0.hasPrefix(Self.prefix) && $0.hasSuffix(".json") }
            .sorted()
            .map { url.appendingPathComponent($0) }
    }

    /// iCloud can list a file it hasn't downloaded as ".name.icloud".
    static func resolvedName(_ name: String) -> String {
        guard name.hasPrefix("."), name.hasSuffix(".icloud") else { return name }
        return String(name.dropFirst().dropLast(".icloud".count))
    }

    private static func status(of file: URL) -> URLUbiquitousItemDownloadingStatus {
        var file = file
        file.removeAllCachedResourceValues()
        if let status = try? file.resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey]).ubiquitousItemDownloadingStatus {
            return status
        }
        // Not an iCloud file, or only its placeholder exists.
        return FileManager.default.fileExists(atPath: file.path) ? .current : .notDownloaded
    }

    private static func coordinatedRead(_ file: URL) throws -> Data {
        var coordinationError: NSError?
        var result: Result<Data, Error> = .failure(CocoaError(.fileReadUnknown))
        NSFileCoordinator().coordinate(readingItemAt: file, options: .withoutChanges, error: &coordinationError) { source in
            result = Result { try Data(contentsOf: source) }
        }
        if let coordinationError { throw coordinationError }
        return try result.get()
    }
}
