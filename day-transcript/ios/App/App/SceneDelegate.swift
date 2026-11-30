import UIKit
import Capacitor

/// Scene lifecycle entry point. iOS 27 requires scene adoption; without a
/// scene delegate UIKit traps the app at launch
/// (EvaluateRuntimeIssueForNoSceneLifecycleAdoption).
///
/// The root view controller MUST come from the Main storyboard, the known
/// good Capacitor launch path: instantiating CAPBridgeViewController() by
/// bare init leaves the native bridge uninitialized, so the web layer sees
/// a non-native runtime and the app falls back to Preview mode.
class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.rootViewController = UIStoryboard(name: "Main", bundle: nil).instantiateInitialViewController()
        self.window = window
        window.makeKeyAndVisible()
    }
}
