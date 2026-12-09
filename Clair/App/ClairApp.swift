import SwiftUI
import SwiftData

@main
struct ClairApp: App {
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
        .fullScreenCover(isPresented: Bindable(engine).isPlayerExpanded) {
            VideoDetailView()
        }
    }
}
