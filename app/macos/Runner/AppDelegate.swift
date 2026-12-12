import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  // With the menu bar mode on the window only hides (MainFlutterWindow.close), so this never fires then.
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return true
  }

  override func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
    return MenuBar.shared.shouldTerminate()
  }

  // A click on the Dock icon (while it shows) brings the hidden window back.
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { MenuBar.shared.open() }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }

  // A gerdtv:// link from a browser or another app (CFBundleURLTypes in Info.plist): the window comes to the front
  // (also out of the menu bar mode's hiding) and Dart gets the link.
  override func application(_ application: NSApplication, open urls: [URL]) {
    MenuBar.shared.open()
    urls.forEach { Links.shared.open($0) }
  }
}

/// gerdtv:// links to Dart over "gerdtv/platform" ("link"); one that comes before Dart asked (a cold start: macOS
/// opens the link before the Flutter view exists) is kept for its takeLink. Dart sorts them (devices.dart).
final class Links {
  static let shared = Links()
  var channel: FlutterMethodChannel?
  private var pending: String?
  private var dartAsked = false

  func open(_ url: URL) {
    guard url.scheme == "gerdtv" else { return }
    if dartAsked, let channel {
      channel.invokeMethod("link", arguments: url.absoluteString)
    } else {
      pending = url.absoluteString
    }
  }

  /// The link that started gerdTV, once; later ones go to Dart at once.
  func take() -> String? {
    dartAsked = true
    defer { pending = nil }
    return pending
  }
}
