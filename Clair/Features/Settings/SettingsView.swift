import SwiftUI
import SwiftData
import UniformTypeIdentifiers
import ClairCore

public struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(DownloadManager.self) private var downloads
    @Environment(SyncManager.self) private var syncManager
    @Environment(\.modelContext) private var modelContext

    @Query(sort: \SubscribedChannel.name) private var subscriptions: [SubscribedChannel]
    @Query private var downloadedItems: [DownloadedItem]
    /// Tells when the player adds an entry, so the count below stays right.
    @Query(Self.latestEntryOnly) private var latestHistory: [WatchHistoryEntry]

    /// Counted when needed: a query would keep the whole history loaded.
    @State private var historyCount = 0
    @State private var showImporter = false
    @State private var statusAlert: String?
    @State private var confirmClearHistory = false
    @State private var confirmDeleteDownloads = false

    private let speedOptions: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    public init() {}

    public var body: some View {
        @Bindable var bindableSettings = settings

        NavigationStack {
            Form {
                Section("Playback") {
                    Picker("Default Quality", selection: $bindableSettings.preferredQuality) {
                        ForEach(VideoQualityPreference.allCases) { q in
                            Text(q.rawValue).tag(q)
                        }
                    }

                    Picker("Default Speed", selection: $bindableSettings.defaultPlaybackSpeed) {
                        ForEach(speedOptions, id: \.self) { speed in
                            Text(speedLabel(speed)).tag(speed)
                        }
                    }

                    Toggle("Auto-Start Picture-in-Picture", isOn: $bindableSettings.autoStartPiP)
                    Toggle("Background Audio Playback", isOn: $bindableSettings.backgroundAudioEnabled)
                    Toggle("Fill Screen in Fullscreen", isOn: $bindableSettings.fullscreenZoomToFill)
                }

                Section {
                    Picker("Video Quality", selection: $bindableSettings.downloadQuality) {
                        ForEach(VideoQualityPreference.downloadCases) { q in
                            Text(q.downloadLabel).tag(q)
                        }
                    }

                    Picker("Subtitles", selection: $bindableSettings.downloadSubtitleLanguage) {
                        Text("Off").tag(String?.none)
                        ForEach(SubtitleLanguages.choices(
                            preferred: Locale.preferredLanguages,
                            selected: settings.downloadSubtitleLanguage
                        ), id: \.self) { code in
                            Text(Locale.current.localizedString(forIdentifier: code) ?? code).tag(String?.some(code))
                        }
                    }

                    Toggle("Download over Cellular", isOn: $bindableSettings.downloadOverCellular)
                } header: {
                    Text("Downloads")
                } footer: {
                    Text("Applies to new downloads. If a video doesn't come in this quality, the next one down is saved. Subtitles are saved when the video has them in this language.")
                }

                Section("Content & Interface") {
                    Toggle("Hide YouTube Shorts", isOn: $bindableSettings.hideShorts)
                    Toggle("Return YouTube Dislike Counts", isOn: $bindableSettings.returnYouTubeDislikeEnabled)
                }

                Section {
                    Toggle("Enable SponsorBlock", isOn: $bindableSettings.sponsorBlockEnabled)

                    if settings.sponsorBlockEnabled {
                        ForEach(SponsorCategory.allCases) { category in
                            Picker(selection: Binding(
                                get: { settings.action(for: category) },
                                set: { settings.setAction($0, for: category) }
                            )) {
                                ForEach(SponsorAction.allCases) { action in
                                    Text(action.rawValue).tag(action)
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Circle()
                                        .fill(category.color)
                                        .frame(width: 10, height: 10)
                                    Text(category.displayName)
                                }
                            }
                        }
                    }
                } header: {
                    Text("SponsorBlock")
                } footer: {
                    Text("Uses privacy-preserving SHA-256 prefix lookups to skip sponsored segments, intros, and promos.")
                }

                SyncSettingsSection()

                Section("Subscriptions & Backup") {
                    Button {
                        showImporter = true
                    } label: {
                        Label("Import Subscriptions (CSV / OPML)", systemImage: "square.and.arrow.down")
                    }

                    if !subscriptions.isEmpty {
                        let channels = subscriptions.map { ImportedChannel(id: $0.channelId, name: $0.name) }
                        ShareLink(
                            item: OPMLExportDocument(channels: channels),
                            subject: Text("Clair Subscriptions OPML"),
                            preview: SharePreview("Clair-Subscriptions.opml")
                        ) {
                            Label("Export Subscriptions (OPML)", systemImage: "square.and.arrow.up")
                        }
                    }
                }

                Section {
                    Button("Clear Watch History (\(historyCount))", role: .destructive) {
                        confirmClearHistory = true
                    }
                    .disabled(historyCount == 0)
                    .confirmationDialog("Clear your watch history?", isPresented: $confirmClearHistory, titleVisibility: .visible) {
                        Button("Clear Watch History", role: .destructive) {
                            // One by one: the player checks whether its own entry was deleted.
                            let entries = (try? modelContext.fetch(FetchDescriptor<WatchHistoryEntry>())) ?? []
                            entries.forEach(modelContext.delete)
                            try? modelContext.save()
                            updateHistoryCount()
                            statusAlert = "Watch history cleared."
                        }
                    } message: {
                        Text("If sync is on, it is cleared on your other devices too.")
                    }

                    let totalBytes = DownloadManager.totalStorageBytes(for: downloadedItems)
                    Button("Delete All Downloads (\(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file)))", role: .destructive) {
                        confirmDeleteDownloads = true
                    }
                    .disabled(downloadedItems.isEmpty)
                    .confirmationDialog("Delete all downloads?", isPresented: $confirmDeleteDownloads, titleVisibility: .visible) {
                        Button("Delete All Downloads", role: .destructive) {
                            downloads.deleteAllDownloads(downloadedItems, in: modelContext)
                            statusAlert = "All offline downloads deleted."
                        }
                    }
                } header: {
                    Text("Storage & Data")
                } footer: {
                    Text("Clair — Watch without the noise. Your library stays on your device, and in your sync folder if you choose one.")
                }

                Section("About") {
                    LabeledContent("Version", value: appVersion)
                }
            }
            .onAppear { updateHistoryCount() }
            .onChange(of: syncManager.lastSyncedAt) { updateHistoryCount() }
            .onChange(of: latestHistory.first?.videoId) { updateHistoryCount() }
            .navigationTitle("Settings")
            .playerChannelDestination()
            .fileImporter(
                isPresented: $showImporter,
                allowedContentTypes: [.commaSeparatedText, .xml, .plainText],
                allowsMultipleSelection: false
            ) { result in
                handleImport(result)
            }
            .alert("Clair", isPresented: Binding(
                get: { statusAlert != nil },
                set: { if !$0 { statusAlert = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(statusAlert ?? "")
            }
        }
    }

    private static var latestEntryOnly: FetchDescriptor<WatchHistoryEntry> {
        var descriptor = FetchDescriptor<WatchHistoryEntry>(sortBy: [SortDescriptor(\.lastWatchedAt, order: .reverse)])
        descriptor.fetchLimit = 1
        return descriptor
    }

    private func updateHistoryCount() {
        historyCount = (try? modelContext.fetchCount(FetchDescriptor<WatchHistoryEntry>())) ?? 0
    }

    /// e.g. "1.1.1 (4)", from the bundle's marketing version and build number.
    private var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        guard let build = info?["CFBundleVersion"] as? String else { return version }
        return "\(version) (\(build))"
    }

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let existing = Set(subscriptions.map(\.channelId))
            Task {
                let parsed: [ImportedChannel]? = await Task.detached(priority: .userInitiated) {
                    let accessed = url.startAccessingSecurityScopedResource()
                    defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                    guard let data = try? Data(contentsOf: url) else { return nil }
                    return TakeoutImporter.parse(data: data)
                }.value

                guard let imported = parsed else {
                    statusAlert = "Failed to read file."
                    return
                }
                var added = 0
                for ch in imported where !existing.contains(ch.id) {
                    modelContext.insert(SubscribedChannel(channelId: ch.id, name: ch.name))
                    added += 1
                }
                try? modelContext.save()
                statusAlert = "Imported \(added) new channel\(added == 1 ? "" : "s")."
            }
        case .failure(let error):
            statusAlert = error.localizedDescription
        }
    }
}

private struct OPMLExportDocument: Transferable {
    let channels: [ImportedChannel]

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .xml) { doc in
            Data(TakeoutImporter.exportOPML(channels: doc.channels).utf8)
        }
    }
}
