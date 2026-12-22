import SwiftUI
import AVKit
import AVFoundation

public struct VideoPlayerLayerView: UIViewRepresentable {
    /// Longest gap between the two taps of a double tap.
    static let doubleTapWindow: TimeInterval = 0.35

    public let player: AVPlayer
    public let autoStartPiP: Bool
    public let keepsPlayingInBackground: Bool
    @Binding public var isPiPActive: Bool
    @Binding public var pipToggleToken: Int
    public var onDoubleTapSeek: @MainActor (Double) -> Void
    /// Called on the first tap without waiting for a second one, so it also precedes `onDoubleTapSeek`.
    public var onSingleTap: @MainActor () -> Void
    /// Zoom the video to fill its view (aspect fill, crops edges) instead of fitting it.
    public var fillsView: Bool
    /// Called once per pinch: true when pinching out (zoom in), false when pinching in.
    public var onPinchZoom: @MainActor (Bool) -> Void
    public var onVerticalPan: @MainActor (VerticalPanEvent) -> Void
    /// Mostly-horizontal swipes (x translation); the recognizer only starts when this is set.
    public var onHorizontalPan: (@MainActor (VerticalPanEvent) -> Void)?
    /// Rounded corners set on the UIKit layer: a SwiftUI clip/mask over AVPlayerLayer renders black.
    public var cornerRadius: CGFloat

    public enum VerticalPanEvent {
        case changed(translation: CGFloat)
        case ended(translation: CGFloat, velocity: CGFloat)
    }

    public init(
        player: AVPlayer,
        autoStartPiP: Bool,
        keepsPlayingInBackground: Bool,
        isPiPActive: Binding<Bool>,
        pipToggleToken: Binding<Int>,
        onDoubleTapSeek: @escaping @MainActor (Double) -> Void = { _ in },
        onSingleTap: @escaping @MainActor () -> Void = {},
        fillsView: Bool = false,
        onPinchZoom: @escaping @MainActor (Bool) -> Void = { _ in },
        onVerticalPan: @escaping @MainActor (VerticalPanEvent) -> Void = { _ in },
        onHorizontalPan: (@MainActor (VerticalPanEvent) -> Void)? = nil,
        cornerRadius: CGFloat = 0
    ) {
        self.player = player
        self.autoStartPiP = autoStartPiP
        self.keepsPlayingInBackground = keepsPlayingInBackground
        self._isPiPActive = isPiPActive
        self._pipToggleToken = pipToggleToken
        self.onDoubleTapSeek = onDoubleTapSeek
        self.onSingleTap = onSingleTap
        self.fillsView = fillsView
        self.onPinchZoom = onPinchZoom
        self.onVerticalPan = onVerticalPan
        self.onHorizontalPan = onHorizontalPan
        self.cornerRadius = cornerRadius
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeUIView(context: Context) -> PlayerContainerUIView {
        let view = PlayerContainerUIView()
        view.backgroundColor = .black
        view.clipsToBounds = true
        view.playerLayer.player = player
        view.playerLayer.videoGravity = fillsView ? .resizeAspectFill : .resizeAspect
        context.coordinator.setupPiP(for: view.playerLayer)
        context.coordinator.attachGestures(to: view)
        context.coordinator.observeAppLifecycle()
        return view
    }

    public func updateUIView(_ uiView: PlayerContainerUIView, context: Context) {
        if uiView.playerLayer.player !== player && !context.coordinator.isDetachedForBackground {
            uiView.playerLayer.player = player
        }
        context.coordinator.parent = self
        if uiView.layer.cornerRadius != cornerRadius {
            uiView.layer.cornerRadius = cornerRadius
            uiView.layer.cornerCurve = .continuous
        }
        let gravity: AVLayerVideoGravity = fillsView ? .resizeAspectFill : .resizeAspect
        if uiView.playerLayer.videoGravity != gravity {
            CATransaction.begin()
            CATransaction.setAnimationDuration(0.25)
            uiView.playerLayer.videoGravity = gravity
            CATransaction.commit()
        }
        context.coordinator.pipController?.canStartPictureInPictureAutomaticallyFromInline = autoStartPiP
        if context.coordinator.lastPiPToggleToken != pipToggleToken {
            context.coordinator.lastPiPToggleToken = pipToggleToken
            context.coordinator.togglePiP()
        }
    }

    public final class PlayerContainerUIView: UIView {
        public override class var layerClass: AnyClass { AVPlayerLayer.self }
        public var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    public final class Coordinator: NSObject, AVPictureInPictureControllerDelegate, UIGestureRecognizerDelegate {
        var parent: VideoPlayerLayerView
        var pipController: AVPictureInPictureController?
        var lastPiPToggleToken: Int
        var isDetachedForBackground = false
        private weak var containerView: PlayerContainerUIView?
        private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

        init(_ parent: VideoPlayerLayerView) {
            self.parent = parent
            self.lastPiPToggleToken = parent.pipToggleToken
        }

        deinit {
            observers.forEach { NotificationCenter.default.removeObserver($0) }
        }

        func setupPiP(for layer: AVPlayerLayer) {
            guard AVPictureInPictureController.isPictureInPictureSupported() else { return }
            let controller = AVPictureInPictureController(playerLayer: layer)
            controller?.delegate = self
            controller?.canStartPictureInPictureAutomaticallyFromInline = parent.autoStartPiP
            self.pipController = controller
        }

        func togglePiP() {
            guard let pip = pipController else { return }
            if pip.isPictureInPictureActive {
                pip.stopPictureInPicture()
            } else {
                pip.startPictureInPicture()
            }
        }

        func attachGestures(to view: PlayerContainerUIView) {
            self.containerView = view
            // One recognizer for both: a separate double-tap recognizer would hold back every single tap.
            let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
            view.addGestureRecognizer(tap)

            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            view.addGestureRecognizer(pinch)

            let pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
            pan.maximumNumberOfTouches = 1
            pan.delegate = self
            view.addGestureRecognizer(pan)

            let hPan = UIPanGestureRecognizer(target: self, action: #selector(handleHorizontalPan(_:)))
            hPan.maximumNumberOfTouches = 1
            hPan.delegate = self
            view.addGestureRecognizer(hPan)
            horizontalPan = hPan
        }

        private weak var horizontalPan: UIPanGestureRecognizer?

        /// The vertical pan starts for mostly-vertical swipes, the horizontal one for mostly-horizontal
        /// swipes, and only while `onHorizontalPan` is set.
        public func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            if pan === horizontalPan {
                return parent.onHorizontalPan != nil && abs(v.x) > abs(v.y)
            }
            return abs(v.y) > abs(v.x)
        }

        @objc private func handleHorizontalPan(_ gesture: UIPanGestureRecognizer) {
            guard let handler = parent.onHorizontalPan else { return }
            let tx = gesture.translation(in: gesture.view?.window).x
            switch gesture.state {
            case .changed:
                handler(.changed(translation: tx))
            case .ended:
                handler(.ended(translation: tx, velocity: gesture.velocity(in: gesture.view?.window).x))
            case .cancelled, .failed:
                handler(.ended(translation: 0, velocity: 0))
            default:
                break
            }
        }

        private var firstTap: (time: TimeInterval, location: CGPoint)?
        private var lastDoubleTapTime: TimeInterval = -.infinity
        private var delayedSingleTap: DispatchWorkItem?

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let now = CACurrentMediaTime()
            let location = gesture.location(in: view)
            let window = VideoPlayerLayerView.doubleTapWindow

            if let first = firstTap,
               now - first.time < window,
               hypot(location.x - first.location.x, location.y - first.location.y) < 60 {
                firstTap = nil
                lastDoubleTapTime = now
                delayedSingleTap?.cancel()
                parent.onDoubleTapSeek(location.x < view.bounds.width / 2 ? -10 : 10)
                return
            }

            firstTap = (now, location)
            delayedSingleTap?.cancel()
            if now - lastDoubleTapTime < window * 2 {
                // Probably another double tap: wait, so the controls don't flash between seeks.
                let work = DispatchWorkItem { [weak self] in self?.parent.onSingleTap() }
                delayedSingleTap = work
                DispatchQueue.main.asyncAfter(deadline: .now() + window, execute: work)
            } else {
                parent.onSingleTap()
            }
        }

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            let ty = gesture.translation(in: gesture.view?.window).y
            switch gesture.state {
            case .changed:
                parent.onVerticalPan(.changed(translation: ty))
            case .ended:
                parent.onVerticalPan(.ended(translation: ty, velocity: gesture.velocity(in: gesture.view?.window).y))
            case .cancelled, .failed:
                parent.onVerticalPan(.ended(translation: 0, velocity: 0))
            default:
                break
            }
        }

        func observeAppLifecycle() {
            let bg = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let container = self.containerView else { return }
                    let pipActive = self.pipController?.isPictureInPictureActive ?? false
                    if !pipActive && !self.parent.autoStartPiP && self.parent.keepsPlayingInBackground {
                        // Detach player from layer so background audio continues uninterrupted
                        self.isDetachedForBackground = true
                        container.playerLayer.player = nil
                    }
                }
            }
            let fg = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self, let container = self.containerView else { return }
                    if self.isDetachedForBackground {
                        self.isDetachedForBackground = false
                        container.playerLayer.player = self.parent.player
                    }
                }
            }
            observers.append(contentsOf: [bg, fg])
        }

        @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard gesture.state == .ended else { return }
            if gesture.scale > 1.05 {
                parent.onPinchZoom(true)
            } else if gesture.scale < 0.95 {
                parent.onPinchZoom(false)
            }
        }

        // MARK: - AVPictureInPictureControllerDelegate

        nonisolated public func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            Task { @MainActor in self.parent.isPiPActive = true }
        }

        nonisolated public func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            Task { @MainActor in self.parent.isPiPActive = false }
        }
    }
}
