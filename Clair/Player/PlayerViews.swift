import SwiftUI
import SwiftData
import ClairCore

// MARK: - Custom Scrubber with Chapters & SponsorBlock Segments

struct VideoScrubberBar: View {
    let currentTime: Double
    let bufferedTime: Double
    let duration: Double
    let chapters: [VideoChapter]
    let sponsorSegments: [SponsorSegment]
    @Binding var isScrubbing: Bool
    let onSeek: (Double) -> Void

    /// Position under the finger. Resets by itself, even when the system cancels the drag.
    @GestureState private var dragFraction: Double?

    var body: some View {
        GeometryReader { geo in
            let width = max(1, geo.size.width)
            let isDragging = dragFraction != nil
            let progress = dragFraction ?? fraction(currentTime)
            let barHeight: CGFloat = isDragging ? 7 : 4

            ZStack(alignment: .leading) {
                // Track background
                Capsule()
                    .fill(Color.white.opacity(0.25))
                    .frame(height: barHeight)

                // Buffered bar
                Capsule()
                    .fill(Color.white.opacity(0.45))
                    .frame(width: width * fraction(bufferedTime), height: barHeight)

                // Progress bar
                Capsule()
                    .fill(Color.red)
                    .frame(width: width * progress, height: barHeight)

                // Color-coded SponsorBlock segments
                if duration > 0 {
                    ForEach(sponsorSegments) { seg in
                        let start = fraction(seg.startTime)
                        Rectangle()
                            .fill(seg.category.color)
                            .frame(width: max(3, (fraction(seg.endTime) - start) * width), height: barHeight)
                            .offset(x: start * width)
                    }

                    // Chapter tick marks
                    ForEach(chapters.dropFirst()) { chapter in
                        Rectangle()
                            .fill(Color.black.opacity(0.85))
                            .frame(width: 2, height: isDragging ? 9 : 6)
                            .offset(x: fraction(chapter.startSeconds) * width)
                    }
                }

                // Thumb
                let thumbSize: CGFloat = isDragging ? 16 : 12
                Circle()
                    .fill(Color.red)
                    .frame(width: thumbSize, height: thumbSize)
                    .offset(x: max(0, min(width - thumbSize, width * progress - thumbSize / 2)))
            }
            .frame(height: 28)
            .contentShape(Rectangle())
            .overlay(alignment: .topLeading) {
                if let dragFraction, duration > 0 {
                    scrubPreview(at: dragFraction * duration)
                        // Centered above the thumb, without going past the ends of the bar.
                        .visualEffect { content, preview in
                            let size = preview.size
                            return content.offset(
                                x: max(0, min(width - size.width, width * dragFraction - size.width / 2)),
                                y: -size.height
                            )
                        }
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($dragFraction) { value, fraction, _ in
                        fraction = min(1, max(0, value.location.x / width))
                    }
                    .onEnded { value in
                        if duration > 0 { onSeek(min(1, max(0, value.location.x / width)) * duration) }
                    }
            )
        }
        .frame(height: 28)
        .onChange(of: dragFraction != nil) { _, isDragging in isScrubbing = isDragging }
    }

    /// Time and chapter where the video will resume when the finger lifts.
    private func scrubPreview(at time: Double) -> some View {
        HStack(spacing: 6) {
            Text(TimeFormatter.format(seconds: Int(time)))
                .monospacedDigit()
                .fixedSize()
            if let chapter = chapters.chapter(at: time) {
                Text(chapter.title)
                    .lineLimit(1)
                    .foregroundStyle(.white.opacity(0.85))
            }
        }
        .font(.caption.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(.black.opacity(0.75), in: Capsule())
        .allowsHitTesting(false)
    }

    private func fraction(_ time: Double) -> Double {
        duration > 0 ? min(1, max(0, time / duration)) : 0
    }
}

/// e.g. "1x", "1.25x".
func speedLabel(_ speed: Float) -> String {
    "\(speed.formatted(.number.precision(.fractionLength(0...2))))x"
}

// MARK: - Player Overlay Controls

struct PlayerOverlayView: View {
    @Environment(PlayerEngine.self) private var engine

    @Binding var showControls: Bool
    @Binding var pipToggleToken: Int
    @Binding var showChaptersSheet: Bool
    let onDismiss: () -> Void
    /// Skips by the given number of seconds.
    var onSkip: (Double) -> Void = { _ in }
    /// True in the mini player, where the controls are transparent but still mounted.
    var isHidden = false

    private let speeds: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]

    var body: some View {
        ZStack {
            if showControls {
                // Taps fall through to the video view, which toggles the controls.
                Color.black.opacity(0.45)
                    .ignoresSafeArea(edges: engine.isFullscreen ? .all : [])
                    .allowsHitTesting(false)

                VStack {
                    // Top bar
                    HStack(spacing: 16) {
                        Button(action: onDismiss) {
                            Image(systemName: "chevron.down")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(8)
                        }

                        if engine.isPlayingOffline {
                            Label("Offline", systemImage: "arrow.down.circle.fill")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(.ultraThinMaterial, in: Capsule())
                        }

                        Spacer()

                        Button {
                            pipToggleToken += 1
                        } label: {
                            Image(systemName: engine.isPiPActive ? "pip.exit" : "pip.enter")
                                .font(.title3)
                                .foregroundStyle(.white)
                        }

                        // Quality & Speed Menu
                        Menu {
                            // A downloaded file has a single quality.
                            if !engine.isPlayingOffline {
                                choiceMenu(
                                    "Quality (\(engine.activeQuality.rawValue))", VideoQualityPreference.allCases,
                                    selected: engine.activeQuality, label: \.rawValue, select: engine.selectQuality
                                )
                            }

                            choiceMenu(
                                "Speed (\(speedLabel(engine.playbackSpeed)))", speeds,
                                selected: engine.playbackSpeed, label: speedLabel, select: engine.setPlaybackSpeed
                            )

                            if !engine.subtitleTracks.isEmpty {
                                Picker("Subtitles (\(engine.selectedSubtitle?.name ?? "Off"))", selection: Binding(
                                    get: { engine.selectedSubtitle?.id },
                                    set: { id in engine.selectSubtitle(engine.subtitleTracks.first { $0.id == id }) }
                                )) {
                                    Text("Off").tag(Int?.none)
                                    ForEach(engine.subtitleTracks) { Text($0.name).tag(Int?.some($0.id)) }
                                }
                                .pickerStyle(.menu)
                            }

                            if let chapters = engine.currentVideo?.chapters, !chapters.isEmpty {
                                Button("Chapters (\(chapters.count))", systemImage: "list.bullet") { showChaptersSheet = true }
                            }
                        } label: {
                            Image(systemName: "gearshape.fill")
                                .font(.title3)
                                .foregroundStyle(.white)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 8)

                    Spacer()

                    // Center transport controls
                    HStack(spacing: 42) {
                        SkipButton(isForward: false) { onSkip(-10) }

                        if engine.isLoading {
                            ProgressView()
                                .tint(.white)
                                .scaleEffect(1.4)
                        } else {
                            PlayPauseButton(playIcon: "play.circle.fill", pauseIcon: "pause.circle.fill", font: .system(size: 54))
                        }

                        SkipButton(isForward: true) { onSkip(10) }
                    }

                    Spacer()

                    // Bottom scrubber & time (isolated subview so 4 Hz currentTime ticks don't re-render top/center controls)
                    PlayerTimelineBar(showChaptersSheet: $showChaptersSheet, isActive: !isHidden)
                        .padding(.horizontal, 14)
                        .padding(.bottom, 8)
                }
            }

            // With the controls visible, the pill sits in the timeline row instead, clear of the play button.
            if !showControls {
                SponsorSkipPill()
                    .padding(.trailing, 12)
                    .padding(.bottom, 14)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
    }

    /// A submenu with a checkmark on the current choice.
    private func choiceMenu<Choice: Hashable>(
        _ title: String, _ choices: [Choice], selected: Choice,
        label: @escaping (Choice) -> String, select: @escaping (Choice) -> Void
    ) -> some View {
        Menu(title) {
            ForEach(choices, id: \.self) { choice in
                Button { select(choice) } label: {
                    if choice == selected {
                        Label(label(choice), systemImage: "checkmark")
                    } else {
                        Text(label(choice))
                    }
                }
            }
        }
    }
}

extension View {
    /// The capsule look of the small buttons on the player page.
    func pill(_ background: Color = Color(.secondarySystemFill)) -> some View {
        font(.caption.weight(.semibold))
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(background, in: Capsule())
    }
}

/// SponsorBlock's manual skip button, or the undo toast after an automatic skip.
private struct SponsorSkipPill: View {
    @Environment(PlayerEngine.self) private var engine

    var body: some View {
        if let manual = engine.manualSkipSegment {
            Button(action: engine.performManualSponsorSkip) {
                Label("Skip \(manual.category.displayName)", systemImage: "forward.end.fill")
                    .lineLimit(1)
                    .pill(manual.category.color.opacity(0.9))
                    .foregroundStyle(.black)
            }
        } else if let toast = engine.activeSkipToast {
            HStack(spacing: 10) {
                Text("Skipped \(toast.category.displayName)")
                    .font(.caption.weight(.medium))
                    .lineLimit(1)
                Button("Undo", action: engine.undoSponsorSkip)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.yellow)
                    .fixedSize()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())
        }
    }
}

// MARK: - Isolated 4 Hz Timeline Bar

private struct PlayerTimelineBar: View {
    @Environment(PlayerEngine.self) private var engine
    @Environment(AppSettings.self) private var settings
    @Binding var showChaptersSheet: Bool
    let isActive: Bool

    @State private var isScrubbing = false

    var body: some View {
        // AVPlayer's own clock isn't observed: a hidden timeline keeps its place without updating 4 times a second.
        let time = isActive ? engine.currentTime : frozenTime
        VStack(spacing: 4) {
            HStack {
                Text("\(TimeFormatter.format(seconds: Int(time))) / \(TimeFormatter.format(seconds: Int(engine.duration)))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.white)
                    .fixedSize()

                if let chapter = engine.currentChapter {
                    Button {
                        showChaptersSheet = true
                    } label: {
                        HStack(spacing: 4) {
                            Text("• \(chapter.title)")
                                .lineLimit(1)
                            Image(systemName: "chevron.right")
                                .font(.caption2)
                        }
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.white.opacity(0.9))
                    }
                }

                Spacer()

                // The negative padding keeps the row's height, so the other controls don't move.
                SponsorSkipPill()
                    .padding(.vertical, -8)
                    .padding(.trailing, 6)
                    .layoutPriority(1)

                if engine.isFullscreen {
                    Button {
                        settings.fullscreenZoomToFill.toggle()
                    } label: {
                        Image(systemName: settings.fullscreenZoomToFill
                              ? "rectangle.arrowtriangle.2.inward"
                              : "rectangle.arrowtriangle.2.outward")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .padding(.trailing, 14)
                }

                Button {
                    withAnimation { engine.isFullscreen.toggle() }
                } label: {
                    Image(systemName: engine.isFullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                }
            }
            // The scrubber's preview takes this row's place.
            .opacity(isScrubbing ? 0 : 1)

            VideoScrubberBar(
                currentTime: time,
                bufferedTime: isActive ? engine.bufferedTime : time,
                duration: engine.duration,
                chapters: engine.currentVideo?.chapters ?? [],
                sponsorSegments: engine.sponsorSegments,
                isScrubbing: $isScrubbing,
                onSeek: { engine.seek(to: $0) }
            )
        }
    }

    private var frozenTime: Double {
        let seconds = engine.player.currentTime().seconds
        return seconds.isFinite ? seconds : 0
    }
}

// MARK: - Full Video Detail Sheet

struct VideoDetailView: View {
    @Environment(PlayerEngine.self) private var engine
    @Environment(AppSettings.self) private var settings
    @Environment(AppNavigator.self) private var navigator
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @State private var showControls = true
    /// The last tap opened the mini player: a second quick tap must not seek.
    @State private var lastTapExpandedPlayer = false
    @State private var pipToggleToken = 0
    @State private var showChaptersSheet = false
    @State private var showDescriptionExpanded = false
    @State private var showPlaylistPicker = false
    /// Set while the comments panel is open.
    @State private var openComments: OpenComments?
    /// 0 = full player, 1 = mini video floating in the bottom-right corner. Follows the finger while
    /// dragging, and is animated to 0 or 1 on release.
    @State private var collapse: CGFloat = 0
    /// Slide-in offset for the first appearance (the player comes up from the bottom of the screen).
    @State private var appearOffset: CGFloat = UIScreen.main.bounds.height
    /// Upward drag in portrait (negative, rubber-banded): hints at entering fullscreen.
    @State private var upDrag: CGFloat = 0
    /// Downward drag in fullscreen: hints at leaving fullscreen.
    @State private var fullscreenDrag: CGFloat = 0
    /// Downward drag on the mini video: swiping it away closes the player.
    @State private var miniDismissDrag: CGFloat = 0
    /// Left-to-right drag on the mini video: sliding it off the right edge closes the player.
    @State private var miniSwipeX: CGFloat = 0
    @State private var containerSize: CGSize = UIScreen.main.bounds.size
    @State private var seekFeedback: SeekFeedback?
    @State private var seekFeedbackDismiss: Task<Void, Never>?

    private var isFullscreen: Bool { engine.isFullscreen }

    var body: some View {
        GeometryReader { geo in
        VStack(alignment: .leading, spacing: 0) {
            videoContainer(size: geo.size)

            if !isFullscreen {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        if let error = engine.errorMessage {
                            HStack(spacing: 10) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundStyle(.orange)
                                Text(error)
                                    .font(.subheadline)
                                Spacer()
                                if let vid = engine.currentVideo?.id {
                                    Button("Retry") { engine.load(videoId: vid) }
                                        .buttonStyle(.bordered)
                                }
                            }
                            .padding()
                            .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
                        }

                        if let video = engine.currentVideo {
                            videoPageSections(video, showsRelated: !hasSidebar(geo.size))
                        }
                    }
                    .padding()
                }
                .frame(width: videoSize(geo.size).width)
                .accessibilityHidden(openComments != nil && !hasSidebar(geo.size))
                .overlay {
                    if !hasSidebar(geo.size) { commentsPanel }
                }
                // The page slides down and fades while the video shrinks into the corner.
                .opacity(Double(max(0, 1 - collapse * 2.2)) * (1 - Double(min(0.4, -upDrag / 150))))
                .offset(y: collapse * geo.size.height * 0.35)
                .allowsHitTesting(collapse == 0)
            }
        }
        .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
        .overlay(alignment: .topTrailing) {
            if !isFullscreen, hasSidebar(geo.size) {
                sidebar
                    .accessibilityHidden(openComments != nil)
                    .overlay { commentsPanel }
                    .frame(width: sidebarWidth(geo.size))
                    .opacity(Double(max(0, 1 - collapse * 2.2)))
                    .offset(x: collapse * 80)
                    .allowsHitTesting(collapse == 0)
            }
        }
        .background {
            (isFullscreen ? Color.black : Color(.systemBackground))
                .opacity(Double(1 - collapse))
                .ignoresSafeArea()
                .allowsHitTesting(collapse < 1)
        }
        .onAppear { containerSize = geo.size }
        .onChange(of: geo.size) { _, size in containerSize = size }
        }
        .statusBarHidden(isFullscreen)
        .persistentSystemOverlays(isFullscreen ? .hidden : .automatic)
        .offset(y: appearOffset)
        .onAppear {
            if engine.isPlayerExpanded {
                withAnimation(.spring(response: 0.42, dampingFraction: 0.88)) { appearOffset = 0 }
            } else {
                collapse = 1
                appearOffset = 0
            }
        }
        .onChange(of: engine.isPlayerExpanded) { _, expanded in settle(expanded: expanded) }
        .onChange(of: engine.currentVideo?.id) { _, _ in
            showDescriptionExpanded = false
            openComments = nil
        }
        .onChange(of: isFullscreen) { _, _ in
            withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) {
                upDrag = 0
                fullscreenDrag = 0
            }
        }
        .sheet(isPresented: $showChaptersSheet) {
            if let chapters = engine.currentVideo?.chapters {
                NavigationStack {
                    List(chapters) { chapter in
                        Button {
                            engine.seek(to: chapter.startSeconds)
                            showChaptersSheet = false
                        } label: {
                            HStack {
                                Text(chapter.formattedStart)
                                    .font(.caption.monospacedDigit())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(Color.accentColor.opacity(0.15), in: RoundedRectangle(cornerRadius: 6))
                                Text(chapter.title)
                                    .foregroundStyle(.primary)
                                Spacer()
                                if engine.currentChapter?.id == chapter.id {
                                    Image(systemName: "speaker.wave.2.fill")
                                        .foregroundStyle(.red)
                                }
                            }
                        }
                    }
                    .navigationTitle("Chapters")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("Done") { showChaptersSheet = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
        .sheet(isPresented: $showPlaylistPicker) {
            if let video = engine.currentVideo {
                PlaylistPickerSheet(video: video.summary)
            }
        }
    }

    // MARK: Layout

    @ViewBuilder
    private func videoContainer(size: CGSize) -> some View {
        let cornerRadius = videoCornerRadius(size)
        let frameSize = isFullscreen ? size : videoSize(size)
        let dragScale: CGFloat = isFullscreen
            ? 1 - min(0.12, fullscreenDrag / 1500)
            : 1 + min(0.06, -upDrag / 1000)
        let dragAnchor: UnitPoint = isFullscreen ? .center : .top
        let collapseScale: CGFloat = isFullscreen ? 1 : 1 - (1 - miniScale(size)) * collapse
        let miniPos = miniOrigin(size)
        let offsetX: CGFloat = isFullscreen ? 0 : collapse * miniPos.x + miniSwipeX
        let offsetY: CGFloat = isFullscreen ? fullscreenDrag * 0.5 : collapse * miniPos.y + miniDismissDrag
        let fadeFraction = max(miniDismissDrag / 160, miniSwipeX / miniSwipeFadeDistance(size))
        let containerOpacity = Double(1 - min(1, fadeFraction))

        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(.black)
                .ignoresSafeArea(edges: isFullscreen ? .all : [])

            playerLayer(cornerRadius: cornerRadius)

            if engine.activeQuality == .audioOnly, let thumb = engine.currentVideo?.thumbnailURL {
                CachedAsyncImage(url: thumb, targetPixelSize: 800) { Color.black }
                .overlay(.black.opacity(0.45))
                .overlay(
                    Label("Audio-Only Mode", systemImage: "headphones")
                        .font(.headline)
                        .foregroundStyle(.white)
                )
                .allowsHitTesting(false)
            }

            PlayerOverlayView(
                showControls: $showControls,
                pipToggleToken: $pipToggleToken,
                showChaptersSheet: $showChaptersSheet,
                onDismiss: { settle(expanded: false) },
                onSkip: { engine.skip(by: $0) },
                isHidden: collapse == 1
            )
            .opacity(Double(max(0, 1 - collapse * 4)))
            .allowsHitTesting(collapse == 0)

            if !showControls, engine.isLoading || engine.isBuffering {
                ProgressView()
                    .tint(.white)
                    .scaleEffect(1.4)
                    .opacity(Double(max(0, 1 - collapse * 4)))
                    .allowsHitTesting(false)
            }

            if let seekFeedback {
                SeekFeedbackOverlay(feedback: seekFeedback)
                    .ignoresSafeArea(edges: isFullscreen ? .all : [])
                    .transition(.opacity)
            }

            // Mini player controls. Drawn at full-player size: the whole container is scaled down.
            miniControls
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .opacity(Double(max(0, collapse * 4 - 3)))
                .allowsHitTesting(collapse == 1)
                // The buttons cover part of the mini video: let a sideways drag on them swipe too.
                .simultaneousGesture(
                    DragGesture(minimumDistance: 12, coordinateSpace: .global)
                        .onChanged { value in
                            guard abs(value.translation.width) > abs(value.translation.height) || miniSwipeX != 0 else { return }
                            handleMiniSwipe(.changed(translation: value.translation.width))
                        }
                        .onEnded { value in
                            guard miniSwipeX != 0 else { return }
                            handleMiniSwipe(.ended(translation: value.translation.width, velocity: value.velocity.width))
                        },
                    isEnabled: collapse == 1
                )
        }
        .frame(width: frameSize.width, height: frameSize.height)
        .scaleEffect(dragScale, anchor: dragAnchor)
        .scaleEffect(collapseScale, anchor: .topLeading)
        .shadow(color: .black.opacity(0.35 * Double(collapse)), radius: 10, y: 4)
        .offset(x: offsetX, y: offsetY)
        .opacity(containerOpacity)
        .zIndex(1)
    }

    private func playerLayer(cornerRadius: CGFloat) -> some View {
        var horizontalPan: (@MainActor (VideoPlayerLayerView.PanEvent) -> Void)?
        if !isFullscreen, !engine.isPlayerExpanded { horizontalPan = { handleMiniSwipe($0) } }
        // Always keep the player view mounted: it owns the tap / double-tap / pinch / swipe
        // gestures and the PiP controller, even in audio-only mode.
        return VideoPlayerLayerView(
            player: engine.player,
            autoStartPiP: settings.autoStartPiP,
            keepsPlayingInBackground: settings.backgroundAudioEnabled,
            isPiPActive: Bindable(engine).isPiPActive,
            pipToggleToken: $pipToggleToken,
            onDoubleTapSeek: handleVideoDoubleTap,
            onSingleTap: handleVideoSingleTap,
            delaysSingleTap: engine.isPlayerExpanded && !showControls,
            fillsView: isFullscreen && settings.fullscreenZoomToFill,
            onPinchZoom: { zoomIn in
                if isFullscreen { settings.fullscreenZoomToFill = zoomIn }
            },
            onVerticalPan: handleVerticalPan,
            onHorizontalPan: horizontalPan,
            cornerRadius: cornerRadius
        )
        .ignoresSafeArea(edges: isFullscreen ? .all : [])
    }

    private func handleVideoDoubleTap(by delta: Double) {
        guard engine.isPlayerExpanded, !lastTapExpandedPlayer else { return }
        doubleTapSeek(by: delta)
    }

    private func handleVideoSingleTap() {
        lastTapExpandedPlayer = !engine.isPlayerExpanded
        if engine.isPlayerExpanded {
            withAnimation(.easeOut(duration: showControls ? 0.2 : 0.1)) { showControls.toggle() }
        } else {
            settle(expanded: true)
        }
    }

    /// Wide landscape windows (iPad) show the related videos in a column beside the video.
    private func hasSidebar(_ size: CGSize) -> Bool {
        horizontalSizeClass == .regular && size.width >= 960 && size.width > size.height
    }

    private func sidebarWidth(_ size: CGSize) -> CGFloat {
        min(380, size.width * 0.3)
    }

    /// Size of the video when not in fullscreen. In regular width the height is capped, so a short,
    /// wide window still leaves room for the page (the video is then letterboxed).
    private func videoSize(_ size: CGSize) -> CGSize {
        let width = hasSidebar(size) ? size.width - sidebarWidth(size) : size.width
        let height = width * 9 / 16
        return CGSize(width: width, height: horizontalSizeClass == .regular ? min(height, size.height * 0.7) : height)
    }

    /// Covers the page below the video, or the sidebar in wide windows: the video stays visible.
    @ViewBuilder
    private var commentsPanel: some View {
        if let openComments {
            CommentsPanel(openComments) {
                withAnimation(.easeOut(duration: 0.2)) { self.openComments = nil }
            }
            .id(openComments.token)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    private var sidebar: some View {
        ScrollView {
            Group {
                if let related = engine.currentVideo?.relatedVideos, !related.isEmpty {
                    relatedVideosSection(related)
                } else if engine.isLoadingNext {
                    ProgressView()
                        .padding(.top, 40)
                } else {
                    Text("No related videos")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .padding(.top, 40)
                }
            }
            .frame(maxWidth: .infinity)
            .padding()
        }
    }

    // MARK: Mini player

    /// Mini video width relative to the full player's video width.
    private func miniScale(_ size: CGSize) -> CGFloat {
        guard size.width > 0 else { return 0.45 }
        return min(size.width * 0.46, horizontalSizeClass == .regular ? 320 : 240) / videoSize(size).width
    }

    /// Top-left corner of the mini video: bottom-right of the screen, just above the tab bar.
    private func miniOrigin(_ size: CGSize) -> CGPoint {
        let video = videoSize(size)
        let scale = miniScale(size)
        return CGPoint(
            x: size.width - video.width * scale - 12,
            y: size.height - video.height * scale - (hasBottomTabBar ? 66 : 12)
        )
    }

    /// Since iPadOS 18 the tab bar sits at the top in regular width.
    private var hasBottomTabBar: Bool {
        guard #available(iOS 18, *) else { return true }
        return OrientationManager.isPhone || horizontalSizeClass != .regular
    }

    /// Corner radius in the unscaled container, so the mini video shows ~12 pt corners once scaled down.
    private func videoCornerRadius(_ size: CGSize) -> CGFloat {
        isFullscreen ? 0 : collapse * 12 / miniScale(size)
    }

    /// Distance the video travels between the full player and the mini player.
    private var collapseTravel: CGFloat { max(1, miniOrigin(containerSize).y) }

    /// Play/pause and close, shown on the mini video.
    private var miniControls: some View {
        ZStack {
            LinearGradient(colors: [.black.opacity(0.45), .clear, .black.opacity(0.3)], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)

            PlayPauseButton(playIcon: "play.fill", pauseIcon: "pause.fill", font: .system(size: 52, weight: .semibold), padding: 30)

            VStack {
                HStack {
                    Spacer()
                    Button { closeMiniPlayer() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 34, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(22)
                            .contentShape(Rectangle())
                    }
                }
                Spacer()
            }
        }
    }

    /// Animates to the full player (false: to the mini player) and keeps the engine in step.
    private func settle(expanded: Bool) {
        if engine.isPlayerExpanded != expanded { engine.isPlayerExpanded = expanded }
        withAnimation(.spring(response: 0.4, dampingFraction: 0.86)) {
            collapse = expanded ? 0 : 1
            upDrag = 0
            miniDismissDrag = 0
            miniSwipeX = 0
        }
    }

    /// How far the mini video slides right before it has fully faded: its own width.
    private func miniSwipeFadeDistance(_ size: CGSize) -> CGFloat {
        max(1, videoSize(size).width * miniScale(size))
    }

    /// Mini player: a left-to-right swipe slides the video off the right edge and closes it.
    /// A leftward drag resists and springs back.
    private func handleMiniSwipe(_ event: VideoPlayerLayerView.PanEvent) {
        switch event {
        case .changed(let translation):
            miniSwipeX = translation >= 0 ? translation : -pow(-translation, 0.7)
        case .ended(let translation, let velocity):
            let width = miniSwipeFadeDistance(containerSize)
            if translation > width * 0.35 || (velocity > 600 && translation > 10) {
                withAnimation(.easeOut(duration: 0.2)) {
                    miniSwipeX = width + 24
                } completion: {
                    engine.stopAndClear()
                }
            } else {
                withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) { miniSwipeX = 0 }
            }
        }
    }

    private func closeMiniPlayer() {
        withAnimation(.easeOut(duration: 0.2)) {
            miniDismissDrag = 160
        } completion: {
            engine.stopAndClear()
        }
    }

    /// Full player: swipe down shrinks the video into the corner, swipe up enters fullscreen.
    /// Mini player: swipe up expands it, swipe down closes it. Fullscreen: swipe down exits.
    private func handleVerticalPan(_ event: VideoPlayerLayerView.PanEvent) {
        switch event {
        case .changed(let translation):
            if isFullscreen {
                fullscreenDrag = max(0, translation)
            } else if engine.isPlayerExpanded {
                if translation >= 0 {
                    collapse = min(1, translation / collapseTravel)
                    upDrag = 0
                } else {
                    collapse = 0
                    // Rubber band: the pull resists more the further it goes.
                    upDrag = -pow(-translation, 0.8)
                }
            } else {
                if translation <= 0 {
                    collapse = max(0, 1 + translation / collapseTravel)
                    miniDismissDrag = 0
                } else {
                    collapse = 1
                    miniDismissDrag = translation
                }
            }
        case .ended(let translation, let velocity):
            if isFullscreen {
                if translation > 80 || velocity > 800 {
                    engine.isFullscreen = false
                } else {
                    withAnimation(.spring(response: 0.35, dampingFraction: 0.85)) { fullscreenDrag = 0 }
                }
                return
            }
            if engine.isPlayerExpanded {
                if collapse > 0.25 || (velocity > 800 && translation > 20) {
                    settle(expanded: false)
                } else if translation < -60 || velocity < -900 {
                    settle(expanded: true)
                    engine.isFullscreen = true
                } else {
                    settle(expanded: true)
                }
            } else {
                if miniDismissDrag > 50 || (velocity > 800 && translation > 10) {
                    closeMiniPlayer()
                } else if collapse < 0.75 || (velocity < -800 && translation < -10) {
                    settle(expanded: true)
                } else {
                    settle(expanded: false)
                }
            }
        }
    }

    // MARK: Seek feedback

    /// Double tap: seeks and shows the ripple (controls hide, as on YouTube); repeated double taps on
    /// the same side add up.
    private func doubleTapSeek(by delta: Double) {
        engine.skip(by: delta)
        let forward = delta > 0
        if showControls {
            withAnimation(.easeOut(duration: 0.15)) { showControls = false }
        }
        if var current = seekFeedback, current.isForward == forward {
            current.seconds += Int(abs(delta))
            current.tapCount += 1
            seekFeedback = current
        } else {
            withAnimation(.easeOut(duration: 0.12)) {
                seekFeedback = SeekFeedback(isForward: forward, seconds: Int(abs(delta)))
            }
        }
        seekFeedbackDismiss?.cancel()
        seekFeedbackDismiss = Task { @MainActor in
            // Visible for 1 s in all: 0.8 s, then a 0.2 s fade.
            try? await Task.sleep(for: .milliseconds(800))
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.2)) { seekFeedback = nil }
        }
    }

    @ViewBuilder
    private func videoPageSections(_ video: VideoDetails, showsRelated: Bool) -> some View {
        videoHeaderSection(video)
        VideoActionBar(video: video, showPlaylistPicker: $showPlaylistPicker)
        descriptionCard(video)

        if !video.chapters.isEmpty {
            chaptersPreview(video.chapters)
        }

        if !video.isLive {
            CommentsTeaser(video: video) { comments in
                withAnimation(.easeOut(duration: 0.25)) { openComments = comments }
            }
        }

        if showsRelated, !video.relatedVideos.isEmpty {
            relatedVideosSection(video.relatedVideos)
        }
    }

    @ViewBuilder
    private func videoHeaderSection(_ video: VideoDetails) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(video.title)
                .font(.headline)

            HStack(spacing: 8) {
                if let views = video.viewCountText {
                    Text(views)
                }
                if let published = video.publishedText {
                    Text("• \(published)")
                }
            }
            .font(.caption)
            .foregroundStyle(.secondary)

            // Channel row + Subscribe button
            HStack(spacing: 10) {
                Button { openChannel(of: video) } label: {
                    HStack(spacing: 10) {
                        AvatarImage(url: video.channelAvatarURL, size: 38)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(video.channelName)
                                .font(.subheadline.weight(.semibold))
                            if let subs = video.subscriberCountText {
                                Text(subs)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .multilineTextAlignment(.leading)

                        Spacer(minLength: 0)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(video.channelId.isEmpty)
                .accessibilityHint("Opens the channel")

                SubscribeButton(channel: video.channel)
            }
            .padding(.top, 4)

            // Return YouTube Dislike pill & ratio bar
            if let ryd = engine.dislikeInfo {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 14) {
                        Label(NumberFormatterHelper.compact(ryd.likes), systemImage: "hand.thumbsup.fill")
                        Label(NumberFormatterHelper.compact(ryd.dislikes), systemImage: "hand.thumbsdown.fill")
                        Spacer()
                        Text("\(Int(ryd.likeRatio * 100))% liked")
                            .foregroundStyle(.secondary)
                    }
                    .font(.caption.weight(.medium))

                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(Color.secondary.opacity(0.25))
                            Capsule()
                                .fill(Color.accentColor)
                                .frame(width: geo.size.width * ryd.likeRatio)
                        }
                    }
                    .frame(height: 4)
                }
                .padding(.top, 4)
            }
        }
    }

    @ViewBuilder
    private func descriptionCard(_ video: VideoDetails) -> some View {
        if !video.description.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Text(video.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(showDescriptionExpanded ? nil : 3)
                Text(showDescriptionExpanded ? "Show less" : "Show more")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
            .onTapGesture {
                withAnimation { showDescriptionExpanded.toggle() }
            }
        }
    }

    @ViewBuilder
    private func chaptersPreview(_ chapters: [VideoChapter]) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Chapters")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                Button("See all") { showChaptersSheet = true }
                    .font(.caption)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(chapters) { ch in
                        Button {
                            engine.seek(to: ch.startSeconds)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(ch.formattedStart)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                Text(ch.title)
                                    .font(.caption.weight(.medium))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                engine.currentChapter?.id == ch.id
                                    ? Color.accentColor.opacity(0.2)
                                    : Color(.secondarySystemBackground),
                                in: RoundedRectangle(cornerRadius: 10)
                            )
                        }
                        .foregroundStyle(.primary)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func relatedVideosSection(_ related: [VideoSummary]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Up Next")
                .font(.subheadline.weight(.semibold))
            VideoGrid {
                ForEach(settings.visible(related)) { VideoRowCard(video: $0) }
            }
        }
    }

    /// Shrinks the player into the corner and shows the channel in the current tab.
    private func openChannel(of video: VideoDetails) {
        navigator.open(video.channel)
        settle(expanded: false)
    }
}

// MARK: - Library-Dependent Parts of the Player Page

// Separate views, so that dragging the player doesn't search the library on every frame. Don't pass them
// closures: they would never compare as equal, and SwiftUI would update these views each time.

struct SubscribeButton: View {
    let channel: ChannelSummary

    @Environment(\.modelContext) private var modelContext
    @Query private var subscriptions: [SubscribedChannel]

    var body: some View {
        let subscription = subscriptions.first { $0.channelId == channel.id }
        Button(subscription == nil ? "Subscribe" : "Subscribed") {
            if let subscription {
                modelContext.delete(subscription)
            } else {
                modelContext.insert(SubscribedChannel(
                    channelId: channel.id,
                    name: channel.name,
                    handle: channel.handle,
                    avatarURLString: channel.avatarURL?.absoluteString
                ))
            }
            try? modelContext.save()
        }
        .font(.subheadline.weight(.semibold))
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(subscription == nil ? Color.primary : Color(.secondarySystemFill), in: Capsule())
        .foregroundStyle(subscription == nil ? Color(.systemBackground) : Color.primary)
        .disabled(channel.id.isEmpty)
    }
}

private extension VideoDetails {
    var channel: ChannelSummary {
        ChannelSummary(id: channelId, name: channelName, avatarURL: channelAvatarURL, subscriberCountText: subscriberCountText)
    }
}

private struct VideoActionBar: View {
    let video: VideoDetails
    @Binding var showPlaylistPicker: Bool

    @Environment(PlayerEngine.self) private var engine
    @Environment(AppSettings.self) private var settings
    @Environment(DownloadManager.self) private var downloads
    @Environment(\.modelContext) private var modelContext
    @Query private var playlists: [LocalPlaylist]
    @Query private var downloadedItems: [DownloadedItem]
    @State private var confirmDeleteDownload = false

    var body: some View {
        let download = downloadedItems.first { $0.videoId == video.id }
        let activeProgress = downloads.activeDownloads[video.id]
        let isInWatchLater = playlists.first(where: \.isSystemWatchLater)?.contains(videoId: video.id) ?? false

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                Button(action: toggleWatchLater) {
                    Label(isInWatchLater ? "Saved" : "Watch Later", systemImage: isInWatchLater ? "checkmark" : "clock")
                        .pill(isInWatchLater ? Color.accentColor.opacity(0.2) : Color(.secondarySystemFill))
                        .foregroundStyle(isInWatchLater ? Color.accentColor : .primary)
                }

                Button { showPlaylistPicker = true } label: {
                    Label("Save", systemImage: "text.badge.plus").pill()
                }

                // Download menu (Video or Audio Only)
                if !video.isLive {
                    if let progress = activeProgress {
                        Button { downloads.cancelDownload(videoId: video.id) } label: {
                            Label("\(Int(progress.progress * 100))% • Cancel", systemImage: "xmark.circle")
                                .pill(Color.accentColor.opacity(0.2))
                        }
                    } else if let download {
                        Button { confirmDeleteDownload = true } label: {
                            Label("Downloaded", systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                                .pill(Color.green.opacity(0.15))
                        }
                        .accessibilityHint("Deletes the download")
                        .confirmationDialog("Delete this download?", isPresented: $confirmDeleteDownload, titleVisibility: .visible) {
                            Button("Delete Download", role: .destructive) { delete(download) }
                        } message: {
                            Text("This frees up \(download.formattedSize). You can still stream the video.")
                        }
                    } else if let failure = downloads.failedDownloads[video.id] {
                        Menu {
                            Text(failure.message)
                            downloadButton("Retry Video Download", .video)
                            downloadButton("Retry Audio Download (M4A)", .audio)
                            Button("Dismiss Error", role: .destructive) { downloads.dismissFailure(videoId: video.id) }
                        } label: {
                            Label("Download Failed", systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                                .pill(Color.red.opacity(0.15))
                        }
                    } else {
                        Menu {
                            downloadButton("Download Video (\(settings.downloadQuality.downloadLabel))", .video)
                            downloadButton("Download Audio Only (M4A)", .audio)
                        } label: {
                            Label("Download", systemImage: "arrow.down.circle").pill()
                        }
                        .disabled(engine.currentStreams == nil)
                    }
                }

                ShareLink(item: video.summary.watchURL) {
                    Label("Share", systemImage: "square.and.arrow.up").pill()
                }
            }
            .foregroundStyle(.primary)
        }
        .onChange(of: video.id) { confirmDeleteDownload = false }
    }

    private func downloadButton(_ title: String, _ kind: DownloadedMediaKind) -> some View {
        Button(title, systemImage: kind == .video ? "film" : "headphones") {
            guard let streams = engine.currentStreams else { return }
            downloads.startDownload(video: video, streams: streams, kind: kind, options: settings.downloadOptions, modelContext: modelContext)
        }
        .disabled(engine.currentStreams == nil)
    }

    private func delete(_ download: DownloadedItem) {
        let videoId = download.videoId
        let isPlayingIt = engine.isPlayingOffline && engine.currentVideo?.id == videoId
        let wasPlaying = engine.isPlaying
        downloads.deleteDownload(download, in: modelContext)
        // Its file is gone: carry on from the same position with the stream.
        if isPlayingIt { engine.load(videoId: videoId, autoPlay: wasPlaying) }
    }

    private func toggleWatchLater() {
        let watchLater = playlists.first(where: \.isSystemWatchLater) ?? LocalPlaylist(name: "Watch Later", isSystemWatchLater: true)
        if watchLater.modelContext == nil { modelContext.insert(watchLater) }
        watchLater.toggle(video.summary, in: modelContext)
    }
}

// MARK: - Playlist Picker Sheet

struct PlaylistPickerSheet: View {
    let video: VideoSummary
    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @Query(sort: \LocalPlaylist.createdAt) private var playlists: [LocalPlaylist]
    @State private var newPlaylistName = ""

    var body: some View {
        NavigationStack {
            List {
                Section("Add to Playlist") {
                    ForEach(playlists) { playlist in
                        Button { playlist.toggle(video, in: modelContext) } label: {
                            HStack {
                                Label(playlist.name, systemImage: playlist.isSystemWatchLater ? "clock" : "music.note.list")
                                Spacer()
                                if playlist.contains(videoId: video.id) {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                        .foregroundStyle(.primary)
                    }
                }

                Section("Create New Playlist") {
                    HStack {
                        TextField("Playlist name", text: $newPlaylistName)
                        Button("Create") {
                            let trimmed = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !trimmed.isEmpty else { return }
                            let pl = LocalPlaylist(name: trimmed)
                            modelContext.insert(pl)
                            pl.toggle(video, in: modelContext)
                            newPlaylistName = ""
                        }
                        .disabled(newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            }
            .navigationTitle("Save to Playlist")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
        .presentationDetents([.medium])
    }
}

// MARK: - Play/pause button

/// Its own view, so a tap redraws only the icon and not the whole player.
struct PlayPauseButton: View {
    let playIcon: String
    let pauseIcon: String
    let font: Font
    var padding: CGFloat = 0

    @Environment(PlayerEngine.self) private var engine

    var body: some View {
        Button { engine.togglePlayPause() } label: {
            Image(systemName: engine.isPlaying ? pauseIcon : playIcon)
                .font(font)
                .foregroundStyle(.white)
                .contentTransition(.identity)
                .animation(nil, value: engine.isPlaying)
                .padding(padding)
        }
        .buttonStyle(PressScaleButtonStyle())
        .accessibilityLabel(engine.isPlaying ? "Pause" : "Play")
    }
}

/// Shrinks as soon as the finger lands. The default style fades back in after the tap, which looks like a delay.
private struct PressScaleButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .contentShape(Rectangle())
            .scaleEffect(configuration.isPressed ? 0.88 : 1)
            .animation(.easeOut(duration: 0.08), value: configuration.isPressed)
    }
}

// MARK: - Skip buttons

/// A button that draws its label as is: no dimming while pressed (the label animates itself).
private struct NoDimButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.contentShape(Rectangle())
    }
}

/// The ±10 s button. On each tap the arrow kicks a quarter turn in its direction and snaps back,
/// with a small press, while a "+10" / "-10" slides out to the side and fades.
private struct SkipButton: View {
    let isForward: Bool
    let action: () -> Void

    /// Bumped on each tap: replays the animation.
    @State private var taps = 0

    @State private var floatOffset: CGFloat = 28
    @State private var floatOpacity: Double = 0

    private struct Kick {
        var angle = 0.0
        var scale = 1.0
    }

    var body: some View {
        Button {
            taps += 1
            action()
        } label: { label }
            .buttonStyle(NoDimButtonStyle())
    }

    @ViewBuilder
    private var label: some View {
        let direction: CGFloat = isForward ? 1 : -1
        Image(systemName: isForward ? "goforward.10" : "gobackward.10")
            .font(.system(size: 28, weight: .semibold))
            .foregroundStyle(.white)
            .keyframeAnimator(initialValue: Kick(), trigger: taps) { view, kick in
                view
                    .rotationEffect(.degrees(kick.angle * Double(direction)))
                    .scaleEffect(kick.scale)
            } keyframes: { _ in
                KeyframeTrack(\.angle) {
                    CubicKeyframe(35, duration: 0.12)
                    SpringKeyframe(0, duration: 0.4, spring: .bouncy)
                }
                KeyframeTrack(\.scale) {
                    CubicKeyframe(0.82, duration: 0.1)
                    SpringKeyframe(1, duration: 0.35, spring: .bouncy)
                }
            }
            .overlay {
                Text(isForward ? "+10" : "-10")
                    .font(.system(size: 15, weight: .bold).monospacedDigit())
                    .foregroundStyle(.white)
                    .fixedSize()
                    .offset(x: floatOffset * direction)
                    .opacity(floatOpacity)
                    .allowsHitTesting(false)
            }
            .padding(6)
            .onChange(of: taps) {
                // Restart from the icon, pop in, slide out and fade.
                var reset = Transaction()
                reset.disablesAnimations = true
                withTransaction(reset) {
                    floatOffset = 28
                    floatOpacity = 0
                }
                withAnimation(.easeOut(duration: 0.12)) { floatOpacity = 1 }
                withAnimation(.easeOut(duration: 0.55)) { floatOffset = 52 }
                withAnimation(.easeIn(duration: 0.25).delay(0.35)) { floatOpacity = 0 }
            }
    }
}

// MARK: - Seek Feedback (double tap / ±10 s)

struct SeekFeedback: Equatable {
    var isForward: Bool
    var seconds: Int
    var tapCount = 1
}

/// A ripple on the tapped half of the video, with chevrons that light up in sequence and the
/// total skipped so far.
struct SeekFeedbackOverlay: View {
    let feedback: SeekFeedback

    var body: some View {
        GeometryReader { geo in
            let side = geo.size.width / 2
            ZStack {
                // Half-ellipse bulging in from the tapped edge.
                Ellipse()
                    .fill(.white.opacity(0.14))
                    .frame(width: side * 1.5, height: geo.size.height * 1.6)
                    .offset(x: feedback.isForward ? side * 0.45 : -side * 0.45)
                    .frame(width: side, height: geo.size.height)
                    .clipped()

                // A pulse on every tap.
                Circle()
                    .fill(.white.opacity(0.25))
                    .frame(width: geo.size.height * 0.7, height: geo.size.height * 0.7)
                    .keyframeAnimator(initialValue: RipplePhase(), trigger: feedback.tapCount) { view, phase in
                        view.scaleEffect(phase.scale).opacity(phase.opacity)
                    } keyframes: { _ in
                        KeyframeTrack(\.scale) {
                            LinearKeyframe(0.3, duration: 0)
                            CubicKeyframe(1.3, duration: 0.45)
                        }
                        KeyframeTrack(\.opacity) {
                            LinearKeyframe(0.9, duration: 0)
                            CubicKeyframe(0, duration: 0.45)
                        }
                    }

                VStack(spacing: 6) {
                    PhaseAnimator([0, 1, 2, 3], trigger: feedback.tapCount) { phase in
                        HStack(spacing: 0) {
                            ForEach(0..<3, id: \.self) { i in
                                let lit = feedback.isForward ? i : 2 - i
                                Image(systemName: feedback.isForward ? "arrowtriangle.right.fill" : "arrowtriangle.left.fill")
                                    .font(.system(size: 13, weight: .bold))
                                    .opacity(phase == lit + 1 ? 1 : 0.35)
                            }
                        }
                    } animation: { _ in .easeInOut(duration: 0.12) }

                    Text("\(feedback.seconds) seconds")
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .contentTransition(.numericText(value: Double(feedback.seconds)))
                        .animation(.snappy, value: feedback.seconds)
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.4), radius: 3)
            }
            .frame(width: side, height: geo.size.height)
            .clipped()
            .frame(maxWidth: .infinity, alignment: feedback.isForward ? .trailing : .leading)
        }
        .allowsHitTesting(false)
    }

    private struct RipplePhase {
        var scale: CGFloat = 0.3
        var opacity: Double = 0
    }
}

// MARK: - Reusable Video Card

/// Lays out video cards in as many columns as fit: one on iPhone, two to four on iPad.
struct VideoGrid<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 280), spacing: 20, alignment: .top)],
            alignment: .leading,
            spacing: 18
        ) {
            content
        }
    }
}

/// Bottom space that lets the last cards scroll clear of the mini player, which is larger on iPad.
private struct MiniPlayerClearance: ViewModifier {
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    func body(content: Content) -> some View {
        content.padding(.bottom, horizontalSizeClass == .regular ? 210 : 80)
    }
}

extension View {
    func miniPlayerClearance() -> some View { modifier(MiniPlayerClearance()) }
}

/// Has its own query, so saving the progress of one video doesn't reload the whole history.
private struct WatchProgressBar: View {
    @Query private var entries: [WatchHistoryEntry]

    init(videoId: String) {
        var descriptor = FetchDescriptor<WatchHistoryEntry>(predicate: #Predicate { $0.videoId == videoId })
        descriptor.fetchLimit = 1
        _entries = Query(descriptor)
    }

    var body: some View {
        if let progress = entries.first?.progress {
            ProgressStrip(progress: progress).clipShape(RoundedRectangle(cornerRadius: 12))
        }
    }
}

/// How much of a video was watched, over the bottom of its thumbnail.
struct ProgressStrip: View {
    let progress: Double

    var body: some View {
        if progress > 0.02 {
            ZStack(alignment: .leading) {
                Rectangle().fill(.black.opacity(0.4))
                Rectangle().fill(.red).scaleEffect(x: progress, anchor: .leading)
            }
            .frame(height: 3)
        }
    }
}

/// Plays the video when tapped.
struct VideoRowCard: View {
    let video: VideoSummary
    var showsWatchProgress = false
    /// For videos that come without their channel's image, such as those from RSS.
    var fallbackAvatarURL: URL?

    private var avatarURL: URL? { video.channelAvatarURL ?? fallbackAvatarURL }

    @Environment(AppNavigator.self) private var navigator
    @Environment(PlayerEngine.self) private var engine

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ZStack(alignment: .bottomTrailing) {
                Color.secondary.opacity(0.2)
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .overlay {
                        CachedAsyncImage(url: video.bestThumbnailURL, targetPixelSize: 720) { Color.clear }
                    }
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 12))

                if let duration = video.formattedDuration {
                    Text(duration)
                        .font(.caption2.weight(.semibold).monospacedDigit())
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(video.isLive ? Color.red : Color.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 5))
                        .foregroundStyle(.white)
                        .padding(8)
                }

                if showsWatchProgress { WatchProgressBar(videoId: video.id) }
            }

            HStack(alignment: .top, spacing: 10) {
                if avatarURL != nil || !video.channelId.isEmpty {
                    Button(action: openChannel) {
                        channelImage
                            // Easier to hit than the image alone.
                            .contentShape(Circle().inset(by: -5))
                    }
                    .buttonStyle(.plain)
                    // Without a channel to open, taps play the video like the rest of the card.
                    .allowsHitTesting(!video.channelId.isEmpty)
                    .accessibilityLabel("Open \(video.channelName)")
                }

                VStack(alignment: .leading, spacing: 3) {
                    Text(video.title)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                        .foregroundStyle(.primary)

                    HStack(spacing: 4) {
                        Text(video.channelName)
                        if let views = video.viewCountText {
                            Text("• \(views)")
                        }
                        if let pub = video.publishedText {
                            Text("• \(pub)")
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                }
            }
        }
        .onTapGesture { engine.play(video: video) }
    }

    @ViewBuilder
    private var channelImage: some View {
        if let avatarURL {
            AvatarImage(url: avatarURL, size: 34)
        } else {
            Image(systemName: "person.crop.circle.fill")
                .resizable()
                .foregroundStyle(.secondary)
                .frame(width: 34, height: 34)
        }
    }

    private func openChannel() {
        navigator.open(ChannelSummary(id: video.channelId, name: video.channelName, avatarURL: avatarURL))
        // The card may be in the player's Up Next list, which would hide the channel.
        engine.isPlayerExpanded = false
    }
}
