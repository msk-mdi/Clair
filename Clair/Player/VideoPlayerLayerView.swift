import SwiftUI
import AVKit
import AVFoundation

public struct VideoPlayerLayerView: UIViewRepresentable {
    public let player: AVPlayer
    public let autoStartPiP: Bool
    @Binding public var isPiPActive: Bool
    @Binding public var pipToggleToken: Int
    public var onDoubleTapSeek: (Double) -> Void

    public init(
        player: AVPlayer,
        autoStartPiP: Bool,
        isPiPActive: Binding<Bool>,
        pipToggleToken: Binding<Int>,
        onDoubleTapSeek: @escaping (Double) -> Void = { _ in }
    ) {
        self.player = player
        self.autoStartPiP = autoStartPiP
        self._isPiPActive = isPiPActive
        self._pipToggleToken = pipToggleToken
        self.onDoubleTapSeek = onDoubleTapSeek
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    public func makeUIView(context: Context) -> PlayerContainerUIView {
        let view = PlayerContainerUIView()
        view.backgroundColor = .black
        view.playerLayer.player = player
        view.playerLayer.videoGravity = .resizeAspect
        context.coordinator.setupPiP(for: view.playerLayer)
        context.coordinator.attachGestures(to: view)
        context.coordinator.observeAppLifecycle(for: view)
        return view
    }

    public func updateUIView(_ uiView: PlayerContainerUIView, context: Context) {
        if uiView.playerLayer.player !== player && !context.coordinator.isDetachedForBackground {
            uiView.playerLayer.player = player
        }
        context.coordinator.parent = self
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

    public final class Coordinator: NSObject, AVPictureInPictureControllerDelegate {
        var parent: VideoPlayerLayerView
        var pipController: AVPictureInPictureController?
        var lastPiPToggleToken: Int
        var isDetachedForBackground = false
        private weak var containerView: PlayerContainerUIView?
        private var observers: [NSObjectProtocol] = []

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
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(handleDoubleTap(_:)))
            doubleTap.numberOfTapsRequired = 2
            view.addGestureRecognizer(doubleTap)

            let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
            view.addGestureRecognizer(pinch)
        }

        func observeAppLifecycle(for view: PlayerContainerUIView) {
            let bg = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, let container = self.containerView else { return }
                let pipActive = self.pipController?.isPictureInPictureActive ?? false
                if !pipActive && !self.parent.autoStartPiP {
                    // Detach player from layer so background audio continues uninterrupted
                    self.isDetachedForBackground = true
                    container.playerLayer.player = nil
                }
            }
            let fg = NotificationCenter.default.addObserver(
                forName: UIApplication.willEnterForegroundNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, let container = self.containerView else { return }
                if self.isDetachedForBackground {
                    self.isDetachedForBackground = false
                    container.playerLayer.player = self.parent.player
                }
            }
            observers.append(contentsOf: [bg, fg])
        }

        @objc private func handleDoubleTap(_ gesture: UITapGestureRecognizer) {
            guard let view = gesture.view else { return }
            let x = gesture.location(in: view).x
            let delta: Double = x < view.bounds.width / 2 ? -10 : 10
            parent.onDoubleTapSeek(delta)
        }

        @objc private func handlePinch(_ gesture: UIPinchGestureRecognizer) {
            guard let view = containerView, gesture.state == .changed else { return }
            view.playerLayer.videoGravity = gesture.scale > 1.05 ? .resizeAspectFill : .resizeAspect
        }

        // MARK: - AVPictureInPictureControllerDelegate

        public func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            Task { @MainActor in self.parent.isPiPActive = true }
        }

        public func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
            Task { @MainActor in self.parent.isPiPActive = false }
        }
    }
}
