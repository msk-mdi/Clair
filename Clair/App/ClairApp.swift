import SwiftUI
import SwiftData

@main
struct ClairApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var settings = AppSettings()
    @State private var playerEngine = PlayerEngine()
    @State private var downloadManager = DownloadManager()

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
    }

    var body: some Scene {
        WindowGroup {
            MainTabView()
                .environment(settings)
                .environment(playerEngine)
                .environment(downloadManager)
                .onAppear {
                    playerEngine.settings = settings
                    playerEngine.modelContext = modelContainer.mainContext
                    ensureWatchLaterPlaylist(in: modelContainer.mainContext)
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
    @State private var selectedTab: Int = 0
    @State private var preferredLandscape: UIInterfaceOrientationMask = .landscapeRight

    var body: some View {
        ZStack(alignment: .bottom) {
            TabView(selection: $selectedTab) {
                FeedView(onSwitchToSearch: { selectedTab = 1 })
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

            if engine.currentVideo != nil && !engine.isPlayerExpanded {
                MiniPlayerBar()
                    .padding(.bottom, 52)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .overlay {
            // In-hierarchy overlay (instead of fullScreenCover) so the player can be dragged down
            // interactively to reveal the app underneath and collapse into the mini player.
            if engine.isPlayerExpanded {
                VideoDetailView()
                    .transition(.move(edge: .bottom))
            }
        }
        .animation(.spring(response: 0.35, dampingFraction: 0.9), value: engine.isPlayerExpanded)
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
