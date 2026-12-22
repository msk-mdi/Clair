import UIKit
import os

/// Holds the interface-orientation lock for the app. The app stays in portrait, except while the
/// expanded player is in fullscreen, where it is locked to landscape.
final class AppDelegate: NSObject, UIApplicationDelegate {
    static var orientationLock: UIInterfaceOrientationMask = defaultMask

    static var defaultMask: UIInterfaceOrientationMask {
        UIDevice.current.userInterfaceIdiom == .pad ? .all : .portrait
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        return true
    }

    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        DownloadManager.handleBackgroundEvents(identifier: identifier, completionHandler: completionHandler)
    }

    func application(
        _ application: UIApplication,
        supportedInterfaceOrientationsFor window: UIWindow?
    ) -> UIInterfaceOrientationMask {
        Self.orientationLock
    }
}

@MainActor
enum OrientationManager {
    private static let logger = Logger(subsystem: "com.clair.Clair", category: "Orientation")

    static var isPhone: Bool { UIDevice.current.userInterfaceIdiom == .phone }

    /// Rotates the interface into (or out of) landscape for fullscreen playback.
    /// - Parameter preferred: the landscape side to rotate to when entering fullscreen.
    static func apply(fullscreen: Bool, preferred: UIInterfaceOrientationMask = .landscapeRight) {
        guard isPhone else { return }
        AppDelegate.orientationLock = fullscreen ? .landscape : AppDelegate.defaultMask

        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        guard let scene = scenes.first(where: { $0.activationState == .foregroundActive }) ?? scenes.first else { return }

        for window in scene.windows {
            window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
        }
        let target: UIInterfaceOrientationMask = fullscreen ? preferred : .portrait
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: target)) { error in
            logger.error("Orientation update failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    /// Maps a physical device orientation to the matching interface landscape side
    /// (they are mirrored: device landscapeLeft == interface landscapeRight).
    static func landscapeMask(for device: UIDeviceOrientation) -> UIInterfaceOrientationMask? {
        switch device {
        case .landscapeLeft: return .landscapeRight
        case .landscapeRight: return .landscapeLeft
        default: return nil
        }
    }
}
