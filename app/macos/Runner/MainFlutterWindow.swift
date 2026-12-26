import AVFoundation
import AudioToolbox
import Cocoa
import CoreAudio
import FlutterMacOS
import MediaPlayer
import Vision

// The "gerdtv/platform" channel on macOS: setLogo(name, png) sets the Dock icon for this run (Dart sends it again at
// every start). The Finder icon stays the bundled one: changing the app bundle would break its code signature.
// setMenuBar(enabled, labels, channels) turns the menu bar mode on or off (Settings → Playback,
// app/lib/platform/menu_bar.dart); its menu calls back "menuBar" with "toggle", "stop" or "play:<key>" (a channel it
// lists). nowPlaying(…) and clearNowPlaying drive the media keys and
// Control Center (NowPlaying below), which call back "mediaCommand" with "play" or "pause". scanQr(title) opens the
// webcam and answers with the first QR code's text, or nil (QrScanner below; Devices & sync on the Mac). takeLink
// answers with the gerdtv:// link gerdTV was opened with (AppDelegate.swift's Links), later ones come as "link".
// systemVolume(change) moves the system's output volume for a remote (SystemVolume below).
class MainFlutterWindow: NSWindow {
  private var channel: FlutterMethodChannel?

  /// Closing (title bar, Cmd-W) only hides the window while the menu bar mode is on: playback goes on.
  override func close() {
    if MenuBar.shared.enabled {
      MenuBar.shared.hide()
    } else {
      super.close()
    }
  }

  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    // Hover also while another app is in front: the mini player floats above it and shows its buttons on hover.
    flutterViewController.mouseTrackingMode = .always

    RegisterGeneratedPlugins(registry: flutterViewController)
    MenuBar.shared.window = self
    channel = FlutterMethodChannel(
      name: "gerdtv/platform", binaryMessenger: flutterViewController.engine.binaryMessenger)
    MenuBar.shared.channel = channel
    NowPlaying.shared.channel = channel
    Links.shared.channel = channel
    // System Settings → Accessibility → Display → Reduce transparency turns the app's glass solid (glass.dart).
    let sendTransparency: () -> Void = { [weak self] in
      self?.channel?.invokeMethod(
        "reduceTransparency", arguments: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
    }
    NSWorkspace.shared.notificationCenter.addObserver(
      forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
    ) { _ in sendTransparency() }
    channel?.setMethodCallHandler { call, result in
      if call.method == "askTransparency" {
        sendTransparency()
        result(nil)
      } else if call.method == "setMenuBar", let args = call.arguments as? [String: Any] {
        MenuBar.shared.configure(
          enabled: args["enabled"] as? Bool ?? false, labels: args["labels"] as? [String: String] ?? [:],
          channels: args["channels"] as? [[String: String]] ?? [])
        result(nil)
      } else if call.method == "setLogo",
        let png = (call.arguments as? [String: Any])?["png"] as? FlutterStandardTypedData
      {
        NSApp.applicationIconImage = NSImage(data: png.data)
        result(nil)
      } else if call.method == "nowPlaying", let args = call.arguments as? [String: Any] {
        NowPlaying.shared.show(args)
        result(nil)
      } else if call.method == "clearNowPlaying" {
        NowPlaying.shared.clear()
        result(nil)
      } else if call.method == "takeLink" {
        result(Links.shared.take())
      } else if call.method == "scanQr" {
        let title = (call.arguments as? [String: Any])?["title"] as? String ?? ""
        QrScanner.scan(title: title) { text in result(text) }
      } else if call.method == "systemVolume" {
        result(SystemVolume.change((call.arguments as? [String: Any])?["change"] as? String ?? ""))
      } else {
        result(FlutterMethodNotImplemented)
      }
    }

    super.awakeFromNib()
  }
}

/// The system's output volume for a remote's buttons (Dart: PlatformBridge.systemVolume): "volUp", "volDown" or "mute"
/// (toggles) on the default output device, through CoreAudio in-process (no osascript process per press, no
/// permission). False when the device has no settable volume or mute (some HDMI and USB outputs): Dart then moves the
/// player's volume. Debugging: Audio MIDI Setup shows the default output and whether it has a volume control.
enum SystemVolume {
  /// One press moves the volume by this much (0...1), as the former AppleScript's 6 of 100.
  private static let step: Float32 = 0.06

  static func change(_ change: String) -> Bool {
    var device = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    var address = AudioObjectPropertyAddress(
      mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal,
      mElement: kAudioObjectPropertyElementMain)
    guard
      AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &device) == noErr,
      device != kAudioObjectUnknown
    else { return false }
    address.mScope = kAudioDevicePropertyScopeOutput
    if change == "mute" {
      address.mSelector = kAudioDevicePropertyMute
      var muted: UInt32 = 0
      size = UInt32(MemoryLayout<UInt32>.size)
      guard settable(device, &address),
        AudioObjectGetPropertyData(device, &address, 0, nil, &size, &muted) == noErr
      else { return false }
      muted = muted == 0 ? 1 : 0
      return AudioObjectSetPropertyData(device, &address, 0, nil, size, &muted) == noErr
    }
    // The virtual main volume is what the menu bar's slider moves: it scales all channels of the device together.
    address.mSelector = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
    var volume: Float32 = 0
    size = UInt32(MemoryLayout<Float32>.size)
    guard settable(device, &address),
      AudioObjectGetPropertyData(device, &address, 0, nil, &size, &volume) == noErr
    else { return false }
    volume = min(max(volume + (change == "volUp" ? step : -step), 0), 1)
    return AudioObjectSetPropertyData(device, &address, 0, nil, size, &volume) == noErr
  }

  /// The device has the property and lets it be set.
  private static func settable(_ device: AudioObjectID, _ address: inout AudioObjectPropertyAddress) -> Bool {
    var settable: DarwinBoolean = false
    return AudioObjectHasProperty(device, &address)
      && AudioObjectIsPropertySettable(device, &address, &settable) == noErr && settable.boolValue
  }
}

/// The media keys and Control Center's Now Playing: what plays, with play/pause only (owner decision), as on iOS
/// (app/ios/Runner/AppDelegate.swift; Dart: app/lib/services/media_card.dart).
/// Debugging: keys that reach another app mean macOS thinks that one plays; unlike iOS, macOS goes by playbackState.
final class NowPlaying {
  static let shared = NowPlaying()
  var channel: FlutterMethodChannel?
  private var playing = false
  private var registered = false

  func show(_ args: [String: Any]) {
    register()
    playing = args["playing"] as? Bool ?? false
    let live = args["live"] as? Bool ?? false
    var info: [String: Any] = [
      MPMediaItemPropertyTitle: args["title"] as? String ?? "",
      MPMediaItemPropertyArtist: args["subtitle"] as? String ?? "",
      MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
      MPNowPlayingInfoPropertyIsLiveStream: live,
      MPNowPlayingInfoPropertyPlaybackRate: playing ? 1.0 : 0.0,
    ]
    if !live, let duration = args["duration"] as? Double, duration > 0 {
      info[MPMediaItemPropertyPlaybackDuration] = duration
      info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = args["position"] as? Double ?? 0
    }
    if let path = args["artwork"] as? String, let image = NSImage(contentsOfFile: path) {
      info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }
    MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    MPNowPlayingInfoCenter.default().playbackState = playing ? .playing : .paused
  }

  func clear() {
    MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    MPNowPlayingInfoCenter.default().playbackState = .stopped
  }

  /// With the first stream, so gerdTV doesn't take the keys before it plays anything.
  private func register() {
    guard !registered else { return }
    registered = true
    let commands = MPRemoteCommandCenter.shared()
    commands.playCommand.addTarget { [weak self] _ in self?.send("play") ?? .commandFailed }
    commands.pauseCommand.addTarget { [weak self] _ in self?.send("pause") ?? .commandFailed }
    commands.togglePlayPauseCommand.addTarget { [weak self] _ in
      guard let self else { return .commandFailed }
      return self.send(self.playing ? "pause" : "play")
    }
  }

  private func send(_ action: String) -> MPRemoteCommandHandlerStatus {
    DispatchQueue.main.async { self.channel?.invokeMethod("mediaCommand", arguments: action) }
    return .success
  }
}

/// gerdTV's own entries in the app's main menu (MainMenu.xib has the system's): Settings… (Cmd+,) and Find… (Cmd+F),
/// which were there without doing anything, and Playback. Each click goes to Dart as "menuBar" with the entry's name
/// (Session.start). The labels come from Dart, in the system's language.
/// Only Cmd+, and Cmd+F have keys: the player's own (Space, arrows, letters) stay Flutter's, or a menu key would take
/// them from the text fields. Flutter sees Cmd+F first and searches the section shown; the menu gets what it leaves.
/// Debugging: a grey Playback menu means nothing plays (NowPlaying told the system nothing).
final class MainMenu: NSObject, NSMenuItemValidation {
  static let shared = MainMenu()
  private weak var channel: FlutterMethodChannel?
  private let playback = NSMenuItem()

  func fill(_ labels: [String: String], channel: FlutterMethodChannel?) {
    self.channel = channel
    guard let main = NSApp.mainMenu else { return }
    // By their keys, which a menu entry of the system never shares.
    for (key, name) in [(",", "settings"), ("f", "find")] {
      let entry = main.items.compactMap(\.submenu).flatMap(\.items).first {
        $0.keyEquivalent == key && $0.keyEquivalentModifierMask == .command
      }
      if let entry { set(entry, name, labels) }
    }
    let menu = NSMenu(title: labels["playback"] ?? "Playback")
    for group in [["toggle", "stop"], ["back10", "fwd10"], ["prev", "next"]] {
      if menu.numberOfItems > 0 { menu.addItem(.separator()) }
      for name in group {
        let entry = NSMenuItem()
        set(entry, name, labels)
        menu.addItem(entry)
      }
    }
    playback.submenu = menu
    // Before Window and Help, where Mac apps keep their own menus.
    if playback.menu == nil { main.insertItem(playback, at: max(main.numberOfItems - 2, 0)) }
  }

  private func set(_ entry: NSMenuItem, _ name: String, _ labels: [String: String]) {
    entry.title = labels[name] ?? name
    entry.representedObject = name
    entry.target = self
    entry.action = #selector(send(_:))
  }

  @objc private func send(_ sender: NSMenuItem) {
    channel?.invokeMethod("menuBar", arguments: sender.representedObject)
  }

  func validateMenuItem(_ entry: NSMenuItem) -> Bool {
    entry.menu !== playback.submenu || MPNowPlayingInfoCenter.default().nowPlayingInfo != nil
  }
}

/// The menu bar mode (owner request): with it on, closing the window or quitting from the Dock or with Cmd-Q hides
/// gerdTV into the menu bar (no Dock icon) and playback goes on; the menu bar item opens it again, pauses, stops or
/// really quits. Logging out, restarting and shutting down still quit at once. Above Open: channels Dart picks
/// (favourites, then recently watched) with what's on; a click opens the window and sends "play:<key>".
/// Debugging: no item in the menu bar means Dart never sent setMenuBar(enabled: true) (the setting is off, or the
/// call failed before the first frame).
final class MenuBar: NSObject {
  static let shared = MenuBar()
  private(set) var enabled = false
  weak var window: NSWindow?
  var channel: FlutterMethodChannel?
  private var item: NSStatusItem?
  private var quitting = false

  func configure(enabled: Bool, labels: [String: String], channels: [[String: String]]) {
    MainMenu.shared.fill(labels, channel: channel)
    self.enabled = enabled
    guard enabled else {
      if let item { NSStatusBar.system.removeStatusItem(item) }
      item = nil
      open()
      return
    }
    let item = self.item ?? NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    item.button?.image = NSImage(systemSymbolName: "tv", accessibilityDescription: "gerdTV")
    item.button?.image?.isTemplate = true
    let menu = NSMenu()
    for channel in channels {
      guard let key = channel["key"] else { continue }
      let entry = NSMenuItem(title: channel["title"] ?? key, action: #selector(play(_:)), keyEquivalent: "")
      entry.target = self
      entry.representedObject = key
      // What's on below the name (macOS 14.4+), else as the tooltip.
      if let on = channel["subtitle"], !on.isEmpty {
        if #available(macOS 14.4, *) { entry.subtitle = on } else { entry.toolTip = on }
      }
      menu.addItem(entry)
    }
    if !channels.isEmpty { menu.addItem(.separator()) }
    for (key, action) in [("open", #selector(open)), ("toggle", #selector(toggle)), ("stop", #selector(stop))] {
      let entry = NSMenuItem(title: labels[key] ?? key, action: action, keyEquivalent: "")
      entry.target = self
      menu.addItem(entry)
    }
    menu.addItem(.separator())
    let quit = NSMenuItem(title: labels["quit"] ?? "Quit", action: #selector(quit), keyEquivalent: "q")
    quit.target = self
    menu.addItem(quit)
    item.menu = menu
    self.item = item
  }

  /// Into the menu bar: no window, no Dock icon.
  func hide() {
    window?.orderOut(nil)
    NSApp.setActivationPolicy(.accessory)
  }

  @objc func open() {
    NSApp.setActivationPolicy(.regular)
    window?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }

  @objc private func toggle() { channel?.invokeMethod("menuBar", arguments: "toggle") }
  @objc private func stop() { channel?.invokeMethod("menuBar", arguments: "stop") }

  @objc private func play(_ sender: NSMenuItem) {
    guard let key = sender.representedObject as? String else { return }
    open()
    channel?.invokeMethod("menuBar", arguments: "play:\(key)")
  }

  @objc private func quit() {
    quitting = true
    NSApp.terminate(nil)
  }

  /// The Dock's Quit and Cmd-Q hide while the mode is on; the menu's Quit and the system's logout really quit.
  func shouldTerminate() -> NSApplication.TerminateReply {
    if !enabled || quitting || systemQuits() { return .terminateNow }
    hide()
    return .terminateCancel
  }

  /// Logout, restart and shutdown send the quit event with a reason; the Dock and Cmd-Q send none.
  private func systemQuits() -> Bool {
    guard let event = NSAppleEventManager.shared().currentAppleEvent,
      let reason = event.attributeDescriptor(forKeyword: AEKeyword(kAEQuitReason))?.enumCodeValue
    else { return false }
    return [kAELogOut, kAEReallyLogOut, kAERestart, kAEShutDown, kAEShowRestartDialog, kAEShowShutdownDialog]
      .map { OSType($0) }.contains(reason)
  }
}

/// Pairing by the webcam (Devices & sync → Scan with the camera): a small window shows the camera, Vision looks for a QR
/// code in every frame, and the first one's text goes back to Dart; nil when the window is closed, there's no camera or
/// the camera is refused. Only one scan at a time.
/// Debugging: no picture or nil at once = camera access refused (System Settings → Privacy & Security → Camera), or
/// NSCameraUsageDescription missing in Info.plist (then macOS ends the app on the first access).
final class QrScanner: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, NSWindowDelegate {
  private static var current: QrScanner?
  private let session = AVCaptureSession()
  private let queue = DispatchQueue(label: "gerdtv.qr")
  private var panel: NSPanel?
  private var done: ((String?) -> Void)?

  static func scan(title: String, completion: @escaping (String?) -> Void) {
    guard current == nil else { return completion(nil) }
    let scanner = QrScanner()
    current = scanner
    scanner.done = completion
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      scanner.start(title: title)
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { granted in
        DispatchQueue.main.async { granted ? scanner.start(title: title) : scanner.finish(nil) }
      }
    default:
      scanner.finish(nil)
    }
  }

  private func start(title: String) {
    guard let camera = AVCaptureDevice.default(for: .video),
      let input = try? AVCaptureDeviceInput(device: camera), session.canAddInput(input)
    else { return finish(nil) }
    session.addInput(input)
    let output = AVCaptureVideoDataOutput()
    output.alwaysDiscardsLateVideoFrames = true
    output.setSampleBufferDelegate(self, queue: queue)
    guard session.canAddOutput(output) else { return finish(nil) }
    session.addOutput(output)
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 480, height: 360), styleMask: [.titled, .closable],
      backing: .buffered, defer: false)
    panel.title = title
    panel.isReleasedWhenClosed = false
    panel.delegate = self
    let view = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 360))
    view.wantsLayer = true
    let preview = AVCaptureVideoPreviewLayer(session: session)
    preview.videoGravity = .resizeAspectFill
    preview.frame = view.bounds
    preview.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
    view.layer?.addSublayer(preview)
    panel.contentView = view
    panel.center()
    panel.makeKeyAndOrderFront(nil)
    self.panel = panel
    queue.async { self.session.startRunning() }
  }

  func captureOutput(
    _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection
  ) {
    guard let pixels = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
    let request = VNDetectBarcodesRequest()
    request.symbologies = [.qr]
    try? VNImageRequestHandler(cvPixelBuffer: pixels, options: [:]).perform([request])
    guard let text = request.results?.first?.payloadStringValue else { return }
    DispatchQueue.main.async { self.finish(text) }
  }

  func windowWillClose(_ notification: Notification) { finish(nil) }

  /// Answers once: the first QR code, a closed window and a refusal all end here.
  private func finish(_ text: String?) {
    guard let done else { return }
    self.done = nil
    queue.async { self.session.stopRunning() }
    panel?.delegate = nil
    panel?.close()
    QrScanner.current = nil
    done(text)
  }
}
