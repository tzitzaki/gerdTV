import AVFoundation
import AVKit
import Flutter
import MediaPlayer
import Network
import UIKit
import UserNotifications
import media_kit_video

// iPhone/iPad side of "playback keeps going" (docs/ARCHITECTURE.md, "Platform channels"):
// - Background sound: the audio session's category is .playback and UIBackgroundModes has "audio", so mpv keeps
//   playing sound with the screen locked or in another app.
// - Picture-in-Picture of mpv's picture (movies, episodes, and channels AVPlayer can't play; live channels normally
//   play in AVPlayer, app/packages/gerdtv_avplayer, with its own PiP): media_kit hands every frame mpv draws to an
//   AVSampleBufferDisplayLayer behind the Flutter view (TextureHW.pipSink), so PiP shows mpv's own picture: no
//   hand-over, nothing reconnects. Swiping to Home floats it by itself; in the background mpv renders it in software
//   at PiP size (TextureHW.useSoftware). The PiP window's play/pause and skip come back to Dart as "pipCommand", its
//   X as "pipClosed" (playback ends, owner rule).
// - The app icon: setLogo(name) picks the alternate icon "AppIcon-<name>" (asset catalog sets rendered by
//   `just logos`, listed in ASSETCATALOG_COMPILER_ALTERNATE_APPICON_NAMES); the default logo is the primary icon.
// Code lives in this file because new Swift files would have to be added to the Xcode project by hand.
// Debug hints: PiP needs the layer in the window hierarchy and a real device (the simulator renders mpv in
// software, which media_kit doesn't feed to PiP); "GerdtvPlatform:" lines in the device log.

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var platform: GerdtvPlatform?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Sound continues in the background (needs UIBackgroundModes/audio in Info.plist).
    try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    // Reminders (flutter_local_notifications): show while the app is open and report taps (its README's setup).
    UNUserNotificationCenter.current().delegate = self as? UNUserNotificationCenterDelegate
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// The system's downloader finished while gerdTV was suspended (or ended): it was started again for a moment.
  override func application(
    _ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
    completionHandler: @escaping () -> Void
  ) {
    if identifier == RangeDownloader.identifier {
      RangeDownloader.shared.settled = completionHandler
    } else {
      super.application(
        application, handleEventsForBackgroundURLSession: identifier, completionHandler: completionHandler)
    }
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "GerdtvPlatform") {
      platform = GerdtvPlatform(messenger: registrar.messenger())
    }
  }
}

/// The "gerdtv/platform" channel on iOS: setPlaying (audio session), nowPlaying(…), clearNowPlaying (→ mediaCommand), preparePip(on), setFloating(on), pipState(playing, position,
/// duration, live), startPip → Bool, stopPip, setLogo(name), openUrl(url) → Bool, brightness → Double,
/// setBrightness(value), resetBrightness, askTransparency, takeLink → String?, setQuickActions(profile, items), takeOpenItem →
/// {profile, key}?, freeBytes(path) → Int, metered → Bool, downloadTime(Bool), fetchRanges(ranges, folder, userAgent,
/// mobile), rangesLeft → Int, cancelRanges (RangeDownloader); → openItem({profile, key}: a quick action on the app icon), pipCommand(action "play"/"pause"/"skip", secs),
/// pip(Bool: the window shows), pipRestore (its restore button, or back in the app while it floats), pipClosed (the
/// user closed it: playback ends), link(String).
final class GerdtvPlatform: NSObject, AVPictureInPictureControllerDelegate,
  AVPictureInPictureSampleBufferPlaybackDelegate
{
  private let channel: FlutterMethodChannel
  private var host: UIView?
  private let display = AVSampleBufferDisplayLayer()
  private var pip: AVPictureInPictureController?
  private var format: CMVideoFormatDescription?
  // What the PiP window shows, from Dart's pipState (once a second).
  private var playing = false
  /// The Now Playing card says playing (what a headset's toggle turns around).
  private var cardPlaying = false
  private var duration = 0.0
  private var live = false
  /// Leaving the app floats the picture (Dart decides: lib/player/floating.dart).
  private var floating = false
  /// Why the window closes, so only the user's X ends playback ("pipClosed"): its restore button, or gerdTV itself.
  private var restoring = false
  private var ownStop = false
  /// The screen's brightness before the player's swipe changed it (nil: unchanged).
  private var ownBrightness: CGFloat?

  /// The one instance (SceneDelegate reaches it for gerdtv:// links).
  private static weak var shared: GerdtvPlatform?
  /// A gerdtv:// link that came before Dart asked (cold start).
  private static var pendingLink: String?
  /// Dart asked once (takeLink), so its handler is set: later links go to it at once. Until then a link is kept,
  /// even if the channel already exists (at a cold start it does, long before Dart listens).
  private static var dartAsked = false

  /// A quick action that came before Dart asked (cold start), and whether it asked (takeOpenItem), as for links.
  private static var pendingItem: [String: String]?
  private static var dartAskedItem = false

  /// The app icon's quick action (SceneDelegate): its item to Dart now if it listens, else kept for takeOpenItem.
  static func openItem(_ shortcut: UIApplicationShortcutItem) {
    guard let profile = shortcut.userInfo?["profile"] as? String, let key = shortcut.userInfo?["key"] as? String
    else { return }
    let item = ["profile": profile, "key": key]
    if dartAskedItem, let p = shared {
      p.channel.invokeMethod("openItem", arguments: item)
    } else {
      pendingItem = item
    }
  }

  /// A gerdtv://pair or gerdtv://play link from SceneDelegate: to Dart now if it listens, else kept for takeLink.
  static func link(_ url: URL) {
    guard url.scheme == "gerdtv", url.host == "pair" || url.host == "play" else { return }
    if dartAsked, let p = shared {
      p.channel.invokeMethod("link", arguments: url.absoluteString)
    } else {
      pendingLink = url.absoluteString
    }
  }

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "gerdtv/platform", binaryMessenger: messenger)
    super.init()
    GerdtvPlatform.shared = self
    // Leaving the app gives the screen its own brightness back (the swipe's is for watching in gerdTV).
    NotificationCenter.default.addObserver(
      forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.restoreBrightness() }
    // Back in the app the player shows the picture (Dart opens it, as for the restore button): the window would show
    // it a second time.
    NotificationCenter.default.addObserver(
      forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
    ) { [weak self] _ in
      // Not when iOS restores by itself (restoring): Dart would open the player twice.
      guard let self, self.pip?.isPictureInPictureActive == true, !self.restoring else { return }
      self.channel.invokeMethod("pipRestore", arguments: nil)
      self.stopPip()
    }
    // The Now Playing card's only control is play/pause (owner decision); a command without a target stays off.
    let commands = MPRemoteCommandCenter.shared()
    commands.playCommand.addTarget { [weak self] _ in self?.media("play") ?? .commandFailed }
    commands.pauseCommand.addTarget { [weak self] _ in self?.media("pause") ?? .commandFailed }
    commands.togglePlayPauseCommand.addTarget { [weak self] _ in
      self?.media(self?.cardPlaying == true ? "pause" : "play") ?? .commandFailed
    }
    // Settings → Accessibility → Reduce Transparency turns the app's glass solid (glass.dart).
    NotificationCenter.default.addObserver(
      forName: UIAccessibility.reduceTransparencyStatusDidChangeNotification, object: nil, queue: .main
    ) { [weak self] _ in self?.sendTransparency() }
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return }
      let args = call.arguments as? [String: Any] ?? [:]
      switch call.method {
      case "askTransparency":
        self.sendTransparency()
        result(nil)
      case "takeLink":
        GerdtvPlatform.dartAsked = true
        result(GerdtvPlatform.pendingLink)
        GerdtvPlatform.pendingLink = nil
      case "takeOpenItem":
        GerdtvPlatform.dartAskedItem = true
        result(GerdtvPlatform.pendingItem)
        GerdtvPlatform.pendingItem = nil
      case "setQuickActions":
        // A long press on the app icon: each plays one item of the profile (Dart picks them, services/tv_home.dart).
        let profile = args["profile"] as? String ?? ""
        let items = args["items"] as? [[String: String]] ?? []
        UIApplication.shared.shortcutItems = items.compactMap { item in
          guard let key = item["key"] else { return nil }
          return UIApplicationShortcutItem(
            type: "world.zakis.gerdtv.item", localizedTitle: item["title"] ?? key,
            localizedSubtitle: item["subtitle"], icon: UIApplicationShortcutIcon(systemImageName: "play.fill"),
            userInfo: ["profile": profile as NSString, "key": key as NSString])
        }
        result(nil)
      case "setPlaying":
        let playing = args["playing"] as? Bool ?? false
        try? AVAudioSession.sharedInstance().setActive(playing)
        result(nil)
      case "nowPlaying":
        self.showNowPlaying(args)
        result(nil)
      case "clearNowPlaying":
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        result(nil)
      case "preparePip":
        self.prepare(args["on"] as? Bool ?? false)
        result(nil)
      case "setFloating":
        self.floating = args["on"] as? Bool ?? false
        self.arm(self.pip != nil && self.floating)
        result(nil)
      case "pipState":
        let wasPlaying = self.playing
        self.playing = args["playing"] as? Bool ?? false
        self.duration = args["duration"] as? Double ?? 0
        self.live = args["live"] as? Bool ?? false
        if wasPlaying != self.playing { self.pip?.invalidatePlaybackState() }
        result(nil)
      case "startPip":
        guard let pip = self.pip, pip.isPictureInPicturePossible else {
          result(false)
          return
        }
        pip.startPictureInPicture()
        result(true)
      case "setLogo":
        // iOS shows its own "You have changed the icon" alert; that can't be turned off.
        let name = args["name"] as? String ?? "gtv"
        guard UIApplication.shared.supportsAlternateIcons else {
          result(nil)
          return
        }
        UIApplication.shared.setAlternateIconName(name == "gtv" ? nil : "AppIcon-\(name)") { _ in result(nil) }
      case "brightness":
        result(Double(UIScreen.main.brightness))
      case "setBrightness":
        // iOS's brightness is the screen's and stays after the app: remember the user's own to put it back.
        if let value = args["value"] as? Double {
          if self.ownBrightness == nil { self.ownBrightness = UIScreen.main.brightness }
          UIScreen.main.brightness = CGFloat(min(max(value, 0), 1))
        }
        result(nil)
      case "resetBrightness":
        self.restoreBrightness()
        result(nil)
      case "openUrl":
        guard let url = args["url"] as? String, let u = URL(string: url) else {
          result(false)
          return
        }
        UIApplication.shared.open(u) { opened in result(opened) }
      case "stopPip":
        self.stopPip()
        result(nil)
      case "freeBytes":
        let folder = URL(fileURLWithPath: args["path"] as? String ?? "/")
        // What the system would make room for, as Apple advises for something the user asked for.
        let values = try? folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
        result(values?.volumeAvailableCapacityForImportantUsage.map { NSNumber(value: $0) })
      case "metered":
        result(RangeDownloader.shared.metered)
      case "downloadTime":
        RangeDownloader.shared.takeTime(call.arguments as? Bool ?? false)
        result(nil)
      case "fetchRanges":
        RangeDownloader.shared.fetch(
          args["ranges"] as? [[String: Any]] ?? [],
          userAgent: args["userAgent"] as? String ?? "", mobile: args["mobile"] as? Bool ?? false)
        result(nil)
      case "rangesLeft":
        RangeDownloader.shared.left { result($0) }
      case "cancelRanges":
        RangeDownloader.shared.cancel { result(nil) }
      case "castDevices":
        CastBrowser.shared.find(seconds: args["seconds"] as? Double ?? 3) { result($0) }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private func sendTransparency() {
    channel.invokeMethod("reduceTransparency", arguments: UIAccessibility.isReduceTransparencyEnabled)
  }

  private func media(_ action: String) -> MPRemoteCommandHandlerStatus {
    DispatchQueue.main.async { self.channel.invokeMethod("mediaCommand", arguments: action) }
    return .success
  }

  /// The lock screen's and Control Center's card (Dart: lib/services/media_card.dart).
  private func showNowPlaying(_ args: [String: Any]) {
    cardPlaying = args["playing"] as? Bool ?? false
    let live = args["live"] as? Bool ?? false
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: args["title"] as? String ?? "",
      MPMediaItemPropertyArtist: args["subtitle"] as? String ?? "",
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
      MPNowPlayingInfoPropertyIsLiveStream: live,
      MPNowPlayingInfoPropertyPlaybackRate: cardPlaying ? 1.0 : 0.0,
    ]
    if !live, let duration = args["duration"] as? Double, duration > 0 {
      info[MPMediaItemPropertyPlaybackDuration] = duration
      info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = args["position"] as? Double ?? 0
    }
    if let path = args["artwork"] as? String, let image = UIImage(contentsOfFile: path) {
      info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
  }

  private func restoreBrightness() {
    if let own = ownBrightness { UIScreen.main.brightness = own }
    ownBrightness = nil
  }

  /// mpv's stream is open (on): its frames go to the PiP layer; Home floats it while [floating]. Off (Stop, or
  /// AVPlayer takes over): the window closes and nothing of it stays, or iOS may still offer the last picture.
  private func prepare(_ on: Bool) {
    if on && host == nil {
      guard
        let window = UIApplication.shared.connectedScenes.compactMap({ ($0 as? UIWindowScene)?.keyWindow }).first
      else { return }
      // Behind the Flutter view, at window size: PiP never became possible from a 2×2 layer, and iOS starts it on
      // its own only from a layer that counts as shown.
      let host = UIView(frame: window.bounds)
      host.isUserInteractionEnabled = false
      host.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      display.frame = host.bounds
      display.videoGravity = .resizeAspect
      host.layer.addSublayer(display)
      window.insertSubview(host, at: 0)
      self.host = host
      let pip = AVPictureInPictureController(
        contentSource: .init(sampleBufferDisplayLayer: display, playbackDelegate: self))
      pip.delegate = self
      self.pip = pip
    }
    arm(on && floating)
    TextureHW.pipSink = on ? { [weak self] buffer in self?.enqueue(buffer) } : nil
    if !on {
      stopPip()
      pip = nil
      playing = false
      TextureHW.pipActive = false  // the released controller no longer reports the end
      ownStop = false  // nor clears this
      channel.invokeMethod("pip", arguments: false)
      display.sampleBufferRenderer.flush(removingDisplayedImage: true, completionHandler: nil)
      display.removeFromSuperlayer()
      host?.removeFromSuperview()
      host = nil
    }
  }

  /// The window closes itself; [ownStop] marks gerdTV's own closing (player opened, back in the app, Stop).
  private func stopPip() {
    guard pip?.isPictureInPictureActive == true else { return }
    ownStop = true
    pip?.stopPictureInPicture()
  }

  /// Leaving the app starts the window by itself; media_kit knows it beforehand (TextureHW.pipArmed: the renderer
  /// switch has to happen at the background notice, which may come before iOS reports the window's start).
  private func arm(_ on: Bool) {
    pip?.canStartPictureInPictureAutomaticallyFromInline = on
    TextureHW.pipArmed = on
  }

  /// One of mpv's frames into the PiP layer, shown at once (called on media_kit's render thread).
  private func enqueue(_ buffer: CVPixelBuffer) {
    if format == nil || !CMVideoFormatDescriptionMatchesImageBuffer(format!, imageBuffer: buffer) {
      format = nil
      CMVideoFormatDescriptionCreateForImageBuffer(
        allocator: nil, imageBuffer: buffer, formatDescriptionOut: &format)
    }
    guard let format else { return }
    var timing = CMSampleTimingInfo(
      duration: .invalid, presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()), decodeTimeStamp: .invalid)
    var sample: CMSampleBuffer?
    CMSampleBufferCreateReadyWithImageBuffer(
      allocator: nil, imageBuffer: buffer, formatDescription: format, sampleTiming: &timing,
      sampleBufferOut: &sample)
    guard let sample else { return }
    if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true),
      CFArrayGetCount(attachments) > 0
    {
      let dict = unsafeBitCast(CFArrayGetValueAtIndex(attachments, 0), to: CFMutableDictionary.self)
      CFDictionarySetValue(
        dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
        Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
    }
    let renderer = display.sampleBufferRenderer
    if renderer.status == .failed {
      renderer.flush()
    }
    renderer.enqueue(sample)
  }

  // MARK: AVPictureInPictureSampleBufferPlaybackDelegate: the PiP window's buttons and seek range.

  func pictureInPictureController(_ controller: AVPictureInPictureController, setPlaying playing: Bool) {
    self.playing = playing
    channel.invokeMethod("pipCommand", arguments: ["action": playing ? "play" : "pause"])
  }

  func pictureInPictureControllerTimeRangeForPlayback(_ controller: AVPictureInPictureController) -> CMTimeRange {
    live || duration <= 0
      ? CMTimeRange(start: .negativeInfinity, duration: .positiveInfinity)
      : CMTimeRange(start: .zero, duration: CMTime(seconds: duration, preferredTimescale: 1000))
  }

  func pictureInPictureControllerIsPlaybackPaused(_ controller: AVPictureInPictureController) -> Bool {
    !playing
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions
  ) {}

  func pictureInPictureController(
    _ controller: AVPictureInPictureController, skipByInterval skipInterval: CMTime,
    completion completionHandler: @escaping () -> Void
  ) {
    channel.invokeMethod("pipCommand", arguments: ["action": "skip", "secs": skipInterval.seconds])
    completionHandler()
  }

  // MARK: AVPictureInPictureControllerDelegate

  /// Before the start, not after: the app's background notice may come first, and media_kit then picks the renderer.
  func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    TextureHW.pipActive = true
  }

  func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    channel.invokeMethod("pip", arguments: true)
  }

  func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    TextureHW.pipActive = false
    channel.invokeMethod("pip", arguments: false)
    // Neither restore nor gerdTV closed it: the user's X, which ends playback everywhere (Dart stops the stream).
    if !restoring && !ownStop { channel.invokeMethod("pipClosed", arguments: nil) }
    restoring = false
    ownStop = false
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    TextureHW.pipActive = false
    NSLog("GerdtvPlatform: PiP failed: \(error.localizedDescription)")
  }

  func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    restoring = true
    channel.invokeMethod("pipRestore", arguments: nil)
    completionHandler(true)
  }
}

/// Cast devices on the network through Apple's Bonjour browser (iOS: a plain mDNS socket would need Apple's multicast
/// entitlement, which a re-signed build can't have). Each found service is resolved to its IPv4 address and port;
/// Dart gets [{name, host, port}] and casts through the core like every other platform (lib/services/casting.dart).
/// Debugging: nothing found and no prompt shown: NSLocalNetworkUsageDescription or NSBonjourServices is missing in
/// Info.plist; a refused prompt is in Settings → Privacy → Local Network.
final class CastBrowser: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
  static let shared = CastBrowser()
  private var browser: NetServiceBrowser?
  private var services: [NetService] = []
  private var found: [[String: Any]] = []

  func find(seconds: Double, done: @escaping ([[String: Any]]) -> Void) {
    browser?.stop()
    services = []
    found = []
    let b = NetServiceBrowser()
    b.delegate = self
    browser = b
    b.searchForServices(ofType: "_googlecast._tcp.", inDomain: "local.")
    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
      b.stop()
      done(self.found)
    }
  }

  func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
    services.append(service)
    service.delegate = self
    service.resolve(withTimeout: 3)
  }

  func netServiceDidResolveAddress(_ sender: NetService) {
    // The friendly name is the TXT record's "fn"; the service name is an id.
    var name = sender.name
    if let txt = sender.txtRecordData(),
      let fn = NetService.dictionary(fromTXTRecord: txt)["fn"],
      let s = String(data: fn, encoding: .utf8)
    {
      name = s
    }
    for data in sender.addresses ?? [] {
      var storage = sockaddr_storage()
      (data as NSData).getBytes(&storage, length: MemoryLayout<sockaddr_storage>.size)
      guard storage.ss_family == sa_family_t(AF_INET) else { continue }
      var addr = withUnsafePointer(to: &storage) {
        $0.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr }
      }
      var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
      inet_ntop(AF_INET, &addr, &buf, socklen_t(INET_ADDRSTRLEN))
      let host = String(cString: buf)
      if !found.contains(where: { $0["host"] as? String == host }) {
        found.append(["name": name, "host": host, "port": sender.port])
      }
    }
  }
}

/// Downloads while gerdTV is suspended (Dart: lib/services/downloads.dart): iOS stops an app's own connections in the
/// background, but its background URLSession goes on, even after the app was ended by the system. It fetches byte
/// ranges, one after the other (the account allows one connection), and leaves each as `<file>.<from>.segment` in the
/// downloads folder, where the core takes it in at gerdTV's next look. Ranges rather than whole files: the provider
/// sends no ETag, so iOS couldn't resume a broken-off file and would start it over.
/// Debugging: "RangeDownloader:" lines in the device log; the addresses carry the login and are never logged. A swipe
/// away in the app switcher ends background downloads: that is iOS's rule, and gerdTV goes on when it is opened.
final class RangeDownloader: NSObject, URLSessionDownloadDelegate {
  static let shared = RangeDownloader()
  static let identifier = "world.zakis.gerdtv.downloads"

  /// iOS waits for this call once everything has been delivered.
  var settled: (() -> Void)? {
    didSet { _ = session }
  }
  private var time = UIBackgroundTaskIdentifier.invalid
  private let network = NWPathMonitor()

  /// Mobile data or a hotspot; also as long as the network isn't known (right after the start), so nothing begins.
  var metered: Bool { network.currentPath.status != .satisfied || network.currentPath.isExpensive }

  private lazy var session: URLSession = {
    let config = URLSessionConfiguration.background(withIdentifier: Self.identifier)
    // All ranges are handed in at once, as iOS wants it (it wakes the app only when all are through); the provider's
    // account may allow a single connection, so they go one after the other.
    config.httpMaximumConnectionsPerHost = 1
    config.isDiscretionary = false
    config.sessionSendsLaunchEvents = true
    return URLSession(configuration: config, delegate: self, delegateQueue: .main)
  }()

  /// The same folder as Dart's: the app's support folder moves with every update, so it is asked for each time.
  private var folder: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
      .appendingPathComponent("Downloads", isDirectory: true)
  }

  override init() {
    super.init()
    network.start(queue: .main)
    // Gigabytes that can be fetched again don't belong into the iCloud backup.
    var own = folder
    try? FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? own.setResourceValues(values)
  }

  /// The seconds iOS gives a left app to finish something: here to ask for the films' sizes.
  func takeTime(_ on: Bool) {
    if on, time == .invalid {
      time = UIApplication.shared.beginBackgroundTask { [weak self] in self?.takeTime(false) }
    } else if !on, time != .invalid {
      UIApplication.shared.endBackgroundTask(time)
      time = .invalid
    }
  }

  func fetch(_ ranges: [[String: Any]], userAgent: String, mobile: Bool) {
    for r in ranges {
      guard let address = r["url"] as? String, let url = URL(string: address), let file = r["file"] as? String,
        let from = r["from"] as? Int, let to = r["to"] as? Int
      else { continue }
      var request = URLRequest(url: url)
      request.setValue("bytes=\(from)-\(to - 1)", forHTTPHeaderField: "Range")
      request.setValue(userAgent.isEmpty ? "libmpv" : userAgent, forHTTPHeaderField: "User-Agent")
      request.allowsCellularAccess = mobile
      request.allowsExpensiveNetworkAccess = mobile
      let task = session.downloadTask(with: request)
      // All the delegate knows of it after a restart.
      task.taskDescription = "\(file).\(from).segment"
      task.countOfBytesClientExpectsToReceive = Int64(to - from)
      task.resume()
    }
  }

  func left(_ done: @escaping (Int) -> Void) {
    session.getAllTasks { tasks in
      let open = tasks.filter { $0.state == .running || $0.state == .suspended }.count
      DispatchQueue.main.async { done(open) }
    }
  }

  /// Done once the provider's connection is free: a cancelled task still ends (2 s at most, playback waits for it).
  func cancel(tries: Int = 40, _ done: @escaping () -> Void) {
    session.getAllTasks { tasks in
      tasks.filter { $0.state != .canceling }.forEach { $0.cancel() }
      let wait = !tasks.isEmpty && tries > 0
      DispatchQueue.main.asyncAfter(deadline: .now() + (wait ? 0.05 : 0)) {
        if wait { self.cancel(tries: tries - 1, done) } else { done() }
      }
    }
  }

  /// The file is gone once this returns: moved at once. Anything but the asked range (a refusal's page, a server that
  /// sent the whole film) is left out; the core fetches it again and tells why.
  func urlSession(
    _ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL
  ) {
    let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
    guard status == 206, let name = downloadTask.taskDescription else {
      NSLog("RangeDownloader: the provider answered \(status)")
      return
    }
    do {
      let target = folder.appendingPathComponent(name)
      try? FileManager.default.removeItem(at: target)
      try FileManager.default.moveItem(at: location, to: target)
    } catch {
      NSLog("RangeDownloader: \(error.localizedDescription)")
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    if let error { NSLog("RangeDownloader: \((error as NSError).code)") }
  }

  func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
    settled?()
    settled = nil
  }
}
