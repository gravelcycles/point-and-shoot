#if !APP_EXTENSION
import UIKit

/// Which way the screen may turn. The camera and the editor stay upright (the camera turns
/// its icons with the phone instead); the photo viewer and its grid turn with the phone,
/// like Photos. The Info.plist says portrait, so the app always launches upright;
/// `AppDelegate` answers iOS with `allowed` from then on.
@MainActor
enum ScreenOrientation {
    enum Screen {
        case camera, viewer, editor
    }

    /// What's on screen. `CameraView` opens and closes the viewer; `PhotoViewer` opens and
    /// closes the editor.
    static var screen: Screen = .camera {
        didSet { if screen != oldValue { apply() } }
    }

    static var allowed: UIInterfaceOrientationMask {
        switch screen {
        case .camera, .editor: .portrait
        case .viewer: .allButUpsideDown
        }
    }

    /// How long the viewer's slide-up takes: it turns sideways only after that, so the
    /// camera underneath never turns with it.
    static let viewerSettle: Duration = .milliseconds(450)

    /// How long iOS takes to turn the screen upright (before the editor opens over it).
    static let turnUpright: Double = 0.45

    /// The screen is wider than it is tall right now.
    static var isSideways: Bool {
        scenes.contains { $0.interfaceOrientation.isLandscape }
    }

    private static var scenes: [UIWindowScene] {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    }

    /// The screen orientation matching the way the phone is held, when that's sideways.
    /// iOS stops reporting the phone's turns under Rotation Lock, so then it's nil.
    private static var heldSideways: UIInterfaceOrientationMask? {
        switch UIDevice.current.orientation {
        case .landscapeLeft: .landscapeRight   // the phone's left is the screen's right
        case .landscapeRight: .landscapeLeft
        default: nil
        }
    }

    /// Tells iOS the allowed orientations changed. iOS turns by itself only when the way
    /// the screen is now stops being allowed, so the other cases are asked for: upright for
    /// the camera and editor, and sideways when the viewer opens (or the editor closes)
    /// with the phone already held sideways. iOS drops a sideways turn asked for while a
    /// screen is still sliding in (the viewer's 450 ms settle can end mid-slide), so that
    /// one waits for the slide to finish.
    private static func apply() {
        for scene in scenes {
            var sliding: UIViewControllerTransitionCoordinator?
            for window in scene.windows {
                var vc = window.rootViewController
                while let v = vc {
                    v.setNeedsUpdateOfSupportedInterfaceOrientations()
                    sliding = sliding ?? v.transitionCoordinator
                    vc = v.presentedViewController
                }
            }
            if allowed == .portrait {
                if scene.interfaceOrientation != .portrait { turn(scene, to: .portrait) }
            } else {
                // `animate` is false when it can't queue (the slide just ended): turn now.
                let waits = sliding?.animate(alongsideTransition: nil) { _ in turnSidewaysIfHeld(scene) } ?? false
                if !waits { turnSidewaysIfHeld(scene) }
            }
        }
    }

    /// Checked when it runs, so a deferred turn skips if the viewer closed meanwhile.
    private static func turnSidewaysIfHeld(_ scene: UIWindowScene) {
        guard scene.interfaceOrientation == .portrait, let held = heldSideways,
              allowed.contains(held) else { return }
        turn(scene, to: held)
    }

    private static func turn(_ scene: UIWindowScene, to mask: UIInterfaceOrientationMask) {
        scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { error in
            Diag.error(.ui, "couldn't turn the screen", error)
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // `UIDevice.orientation` stays .unknown without this (`ScreenOrientation.heldSideways`).
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        return true
    }

    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ScreenOrientation.allowed
    }
}
#endif
