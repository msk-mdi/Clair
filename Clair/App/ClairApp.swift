import SwiftUI
import SwiftData

@main
struct ClairApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var settings: AppSettings
    @State private var playerEngine = PlayerEngine()
    @State private var downloadManager = DownloadManager()
    @State private var navigator = AppNavigator()

    @State private var syncManager: SyncManager

    let modelContainer: ModelContainer

    init() {
        URLCache.shared = URLCache(
            memoryCapacity: 50 * 1024 * 1024,
            diskCapacity: 200 * 1024 * 1024
        )
        do {
            modelContainer = try ModelContainer(
                for: SubscribedChannel.self,
                WatchHistoryEntry.self,
                LocalPlaylist.self,
                PlaylistItem.self,
                DownloadedItem.self
            )
        } catch {
            fatalError("Failed to initialize SwiftData ModelContainer: \(error)")
        }
        let settings = AppSettings()
        _settings = State(initialValue: settings)
        _syncManager = State(initialValue: SyncManager(context: modelContainer.mainContext, settings: settings))
    }

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environment(settings)
                .environment(playerEngine)
                .environment(downloadManager)
                .environment(syncManager)
                .environment(navigator)
                .onAppear {
                    playerEngine.settings = settings
                    playerEngine.modelContext = modelContainer.mainContext
                    downloadManager.detailsFetcher = playerEngine.offlineDetailsFetcher
                    downloadManager.attach(modelContainer.mainContext)
                    ensureWatchLaterPlaylist(in: modelContainer.mainContext)
                    Task(priority: .utility) { await playerEngine.innerTube.prepare() }
                }
        }
        .modelContainer(modelContainer)
    }

    @MainActor
    private func ensureWatchLaterPlaylist(in context: ModelContext) {
        let descriptor = FetchDescriptor<LocalPlaylist>(predicate: #Predicate { $0.isSystemWatchLater == true })
        if (try? context.fetch(descriptor).isEmpty) ?? true {
            context.insert(LocalPlaylist(name: "Watch Later", isSystemWatchLater: true))
            try? context.save()
        }
    }
}

struct MainTabView: View {
    @Environment(PlayerEngine.self) private var engine
    @Environment(SyncManager.self) private var syncManager
    @Environment(AppSettings.self) private var settings
    @Environment(\.scenePhase) private var scenePhase
    @Environment(AppNavigator.self) private var navigator
    @State private var preferredLandscape: UIInterfaceOrientationMask = .landscapeRight
    /// False after a sync, until the app has really been in the background: Control Center or an alert
    /// also makes the scene inactive, then active again.
    @State private var syncsWhenActive = true

    var body: some View {
        @Bindable var navigator = navigator
        ZStack(alignment: .bottom) {
            TabView(selection: $navigator.selectedTab) {
                FeedView(onSwitchToSearch: { navigator.selectedTab = 1 })
                    .tabItem { Label("Feed", systemImage: "play.rectangle.on.rectangle") }
                    .tag(0)

                SearchView()
                    .tabItem { Label("Search", systemImage: "magnifyingglass") }
                    .tag(1)

                LibraryView()
                    .tabItem { Label("Library", systemImage: "books.vertical") }
                    .tag(2)

                SettingsView()
                    .tabItem { Label("Settings", systemImage: "gearshape") }
                    .tag(3)
            }
        }
        .overlay {
            // In-hierarchy overlay (instead of fullScreenCover) so the player can be dragged down
            // interactively. It stays mounted while a video is loaded: minimized, it shrinks into a
            // floating mini video in the bottom-right corner (VideoDetailView animates this itself).
            if engine.currentVideo != nil {
                VideoDetailView()
                    .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.2), value: engine.currentVideo == nil)
        .onChange(of: scenePhase, initial: true) { _, phase in
            switch phase {
            case .active:
                guard syncsWhenActive else { break }
                syncsWhenActive = false
                syncManager.sync()
            case .background:
                syncsWhenActive = true
                syncManager.syncInBackground()
            default: break
            }
        }
        .onChange(of: settings.backgroundAudioEnabled, initial: true) { _, enabled in
            engine.setKeepsPlayingInBackground(enabled)
        }
        .onChange(of: engine.isPlayerExpanded) { _, expanded in
            if !expanded { engine.isFullscreen = false }
        }
        .onChange(of: engine.isFullscreen) { _, fullscreen in
            OrientationManager.apply(fullscreen: fullscreen, preferred: preferredLandscape)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIDevice.orientationDidChangeNotification)) { _ in
            handleDeviceRotation()
        }
    }

    /// Rotating the phone to landscape while the player is open enters fullscreen;
    /// rotating back to portrait leaves it.
    private func handleDeviceRotation() {
        guard OrientationManager.isPhone, engine.isPlayerExpanded, !engine.isPiPActive else { return }
        let device = UIDevice.current.orientation
        if let side = OrientationManager.landscapeMask(for: device) {
            preferredLandscape = side
            if !engine.isFullscreen { engine.isFullscreen = true }
        } else if device == .portrait, engine.isFullscreen {
            engine.isFullscreen = false
        }
    }
}
