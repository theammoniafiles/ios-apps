import UIKit

/// Scene lifecycle entry point. iOS 27 requires scene adoption; without
/// a scene delegate UIKit traps the app at launch
/// (EvaluateRuntimeIssueForNoSceneLifecycleAdoption).
///
/// The scene's window and root view controller come from the Main
/// storyboard via the UISceneStoryboardFile key in the scene manifest
/// (Info.plist): UIKit creates the window and instantiates the
/// storyboard's CAPBridgeViewController itself, which is the standard
/// template launch path Capacitor expects.
///
/// Builds 2 and 3 instead created the window and root VC by hand in
/// this delegate (bare CAPBridgeViewController() init in build 2,
/// storyboard instantiateInitialViewController() in build 3) and the
/// installed app came up with the native bridge dead: the web layer
/// saw a non-native runtime and fell back to Preview mode, so Start
/// Recording never reached the recorder. Keep this delegate empty.
/// Do not create a window or a root view controller here.
class SceneDelegate: UIResponder, UIWindowSceneDelegate {

    var window: UIWindow?
}
