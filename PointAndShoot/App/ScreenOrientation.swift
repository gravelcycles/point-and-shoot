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

    /// Tells iOS the allowed orientations changed: it then turns to the way the phone is
    /// held, if that's allowed. Going back to upright is also asked for explicitly.
    private static func apply() {
        let mask = allowed
        for scene in scenes {
            for window in scene.windows {
                var vc = window.rootViewController
                while let v = vc {
                    v.setNeedsUpdateOfSupportedInterfaceOrientations()
                    vc = v.presentedViewController
                }
            }
            if mask == .portrait, scene.interfaceOrientation != .portrait {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { error in
                    Diag.error(.ui, "couldn't turn upright", error)
                }
            }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        ScreenOrientation.allowed
    }
}
#endif
