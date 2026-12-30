import SwiftUI
import ClairCore

/// The selected tab, and the channel the player asks to open.
/// The player floats above the tabs, outside of their navigation stacks.
@MainActor
@Observable
final class AppNavigator {
    var selectedTab = 0
    /// Cleared by the screen that shows it.
    fileprivate var requestedChannel: ChannelSummary?

    func open(_ channel: ChannelSummary) {
        requestedChannel = channel
    }
}

private struct PlayerChannelDestination: ViewModifier {
    let shownChannelId: String?
    @Environment(AppNavigator.self) private var navigator
    @State private var isVisible = false
    @State private var channel: ChannelSummary?

    func body(content: Content) -> some View {
        content
            .onAppear { isVisible = true }
            .onDisappear { isVisible = false }
            .onChange(of: navigator.requestedChannel) { _, requested in
                guard isVisible, let requested else { return }
                navigator.requestedChannel = nil
                if requested.id != shownChannelId { channel = requested }
            }
            .navigationDestination(item: $channel) { channel in
                ChannelDetailView(channelId: channel.id, fallbackChannel: channel)
            }
    }
}

extension View {
    /// Lets the player open a channel on top of this screen. Every screen of a navigation stack needs it:
    /// pushed from the root only, the channel would replace the screens opened since.
    func playerChannelDestination(shownChannelId: String? = nil) -> some View {
        modifier(PlayerChannelDestination(shownChannelId: shownChannelId))
    }
}
