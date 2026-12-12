import Flutter
import UIKit

// gerdtv:// links (CFBundleURLTypes in Info.plist): device pairing (the system camera scanned another device's QR, a
// gerdtv://pair?a=…&c=… link) and a channel to play (gerdtv://play?…). It arrives here, at a cold start in the connection options, otherwise as an open-URL call; both go to
// Dart through the platform channel (GerdtvPlatform.link). super is called first, so plugins still get theirs.
// The app icon's quick actions (Dart sets them, setQuickActions) arrive the same two ways and go to Dart as openItem.
// FlutterSceneDelegate declares performActionFor too (it hands it to scene plugins, none of gerdTV's uses it), so this
// overrides it without calling super: one answer, one completionHandler call.
class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene, willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    super.scene(scene, willConnectTo: session, options: connectionOptions)
    if let url = connectionOptions.urlContexts.first?.url { GerdtvPlatform.link(url) }
    if let shortcut = connectionOptions.shortcutItem { GerdtvPlatform.openItem(shortcut) }
  }

  override func windowScene(
    _ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
    completionHandler: @escaping (Bool) -> Void
  ) {
    GerdtvPlatform.openItem(shortcutItem)
    completionHandler(true)
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    super.scene(scene, openURLContexts: URLContexts)
    if let url = URLContexts.first?.url { GerdtvPlatform.link(url) }
  }
}
