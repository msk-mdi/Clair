import SwiftUI
import AVKit
import AVFoundation

struct VideoPlayerLayerView: UIViewRepresentable {
    let player: AVPlayer
    let autoStartPiP: Bool
    let keepsPlayingInBackground: Bool
    @Binding var isPiPActive: Bool
    @Binding var pipToggleToken: Int
    var onDoubleTapSeek: @MainActor (Double) -> Void
    /// Without `delaysSingleTap`, called on the first tap, so it also precedes `onDoubleTapSeek`.
    var onSingleTap: @MainActor () -> Void
    /// Waits for a possible second tap before `onSingleTap`, so a double tap doesn't flash the controls.
    /// Taps in the center, where the play button appears, never wait.
    var delaysSingleTap: Bool
    /// Zoom the video to fill its view (aspect fill, crops edges) instead of fitting it.
    var fillsView: Bool
    /// Called once per pinch: true when pinching out (zoom in), false when pinching in.
    var onPinchZoom: @MainActor (Bool) -> Void
    var onVerticalPan: @MainActor (PanEvent) -> Void
    /// Mostly-horizontal swipes (x translation); the recognizer only starts when this is set.
    var onHorizontalPan: (@MainActor (PanEvent) -> Void)?
    /// Rounded corners set on the UIKit layer: a SwiftUI clip/mask over AVPlayerLayer renders black.
    var cornerRadius: CGFloat

    enum PanEvent {
        case changed(translation: CGFloat)
        case ended(translation: CGFloat, velocity: CGFloat)
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> PlayerContainerUIView {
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

    func updateUIView(_ uiView: PlayerContainerUIView, context: Context) {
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

    final class PlayerContainerUIView: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    }

    final class Coordinator: NSObject, AVPictureInPictureControllerDelegate, UIGestureRecognizerDelegate {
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
            view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(handleTap(_:))))
            view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:))))

            for pan in [verticalPan, horizontalPan] {
                pan.addTarget(self, action: #selector(handlePan(_:)))
                pan.maximumNumberOfTouches = 1
                pan.delegate = self
                view.addGestureRecognizer(pan)
            }
        }

        private let verticalPan = UIPanGestureRecognizer()
        private let horizontalPan = UIPanGestureRecognizer()

        /// The vertical pan starts for mostly-vertical swipes, the horizontal one for mostly-horizontal
        /// swipes, and only while `onHorizontalPan` is set.
        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard let pan = gestureRecognizer as? UIPanGestureRecognizer else { return true }
            let v = pan.velocity(in: pan.view)
            if pan === horizontalPan {
                return parent.onHorizontalPan != nil && abs(v.x) > abs(v.y)
            }
            return abs(v.y) > abs(v.x)
        }

        @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
            delayedSingleTap?.cancel()
            let isHorizontal = gesture === horizontalPan
            let axis = isHorizontal ? \CGPoint.x : \CGPoint.y
            let handler = isHorizontal ? parent.onHorizontalPan : parent.onVerticalPan
            let window = gesture.view?.window
            let translation = gesture.translation(in: window)[keyPath: axis]
            switch gesture.state {
            case .changed:
                handler?(.changed(translation: translation))
            case .ended:
                handler?(.ended(translation: translation, velocity: gesture.velocity(in: window)[keyPath: axis]))
            case .cancelled, .failed:
                handler?(.ended(translation: 0, velocity: 0))
            default:
                break
            }
        }

        /// Longest gap between the two taps of a double tap.
        private let doubleTapWindow: TimeInterval = 0.35
        /// Around the play button, short of the skip buttons beside it.
        private let centerRadius: CGFloat = 44
        private var firstTap: (time: TimeInterval, location: CGPoint)?
        private var delayedSingleTap: DispatchWorkItem?

        @objc private func handleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let now = CACurrentMediaTime()
            let location = gesture.location(in: view)

            if let first = firstTap,
               now - first.time < doubleTapWindow,
               hypot(location.x - first.location.x, location.y - first.location.y) < 60 {
                firstTap = nil
                delayedSingleTap?.cancel()
                parent.onDoubleTapSeek(location.x < view.bounds.width / 2 ? -10 : 10)
                return
            }

            firstTap = (now, location)
            delayedSingleTap?.cancel()
            let isCentered = hypot(location.x - view.bounds.midX, location.y - view.bounds.midY) < centerRadius
            if parent.delaysSingleTap, !isCentered {
                let work = DispatchWorkItem { [weak self] in
                    self?.firstTap = nil
                    self?.parent.onSingleTap()
                }
                delayedSingleTap = work
                DispatchQueue.main.asyncAfter(deadline: .now() + doubleTapWindow, execute: work)
            } else {
                parent.onSingleTap()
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

        nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            Task { @MainActor in self.parent.isPiPActive = true }
        }

        nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            Task { @MainActor in self.parent.isPiPActive = false }
        }
    }
}
