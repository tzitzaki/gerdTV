// gerdTV's AVPlayer engine for live channels on iOS and macOS (owner decision; docs/ARCHITECTURE.md, "AVPlayer
// engine"). Live channels play the core's local HLS (gerdtv_core::hls) here instead of in mpv, so Picture-in-Picture,
// background sound and AirPlay are Apple's own, and nothing reconnects when the app switches between full player,
// mini bar, floating window and background: it is the same AVPlayer throughout.
//
// - Picture: one view whose backing layer is the AVPlayerLayer ([AvPictureView]), shown in Flutter as a platform
//   view (viewType "gerdtv/avplayer/view": UiKitView on iOS, AppKitView on macOS). Every Flutter view of it (player,
//   picture mode, now-playing bar, fullscreen) is an empty [AvSlot]; the picture sits in the newest one on screen.
// - Picture-in-Picture lifts that same visible layer and gives it back, so the video never changes output on the way
//   in or out (a second output for the in-app picture, next to a hidden PiP layer, made every move re-route the
//   video: the picture stood still for the forward buffer, 12-15 s, with sound on). iOS: with
//   canStartPictureInPictureAutomaticallyFromInline (setFloating), swiping to Home floats the channel by itself.
// - Restore: Apple's restore waits until Dart's reopened player has its view on screen ("pipRestored"), so the
//   window animates back onto a picture that is there; after 3 s it finishes anyway.
// - Background (iOS): with PiP neither active nor armed, the layer lets go of the player, or iOS would pause it
//   (QA1668); sound plays on. The PiP window's X ends playback ("pipClosed", owner rule); returning to the app
//   reopens the player.
//
// Channel "gerdtv/avplayer": open(url, bufferSecs, userAgent; a movie also: film = true, start in seconds, audio and
// subtitles = wished languages, best first), play, pause, seek(secs), setVolume(volume 0…1), setRate(rate),
// setBuffer(secs), setFloating(on), selectTrack(kind "audio"/"subtitle", index, -1 = off), startPip → Bool, stopPip,
// pipRestored (the player shows its view again), stop. → "state" every 0.25 s (position, duration, seekStart, seekEnd,
// playing, buffering, completed, width, height, pip, audio, audioIndex, audioLanguages, subtitles, subtitleIndex,
// subtitleLanguages, error); "pipRestore" (the window's restore button, or back in the app while it floats);
// "pipClosed" (the user closed the window).
// Debugging: "GerdtvAvPlayer:" lines in the device log. PiP start, stop and restore log AVPlayer's
// timeControlStatus, rate and reasonForWaitingToPlay, and whether the picture's view is on screen: a still picture
// with status "playing" at rate 1 points at the layer, "waiting" with a reason at the stream. Item errors arrive in
// Dart as the player's error.

#if os(iOS)
  import Flutter
  import UIKit
  typealias NativeView = UIView
#else
  import FlutterMacOS
  import AppKit
  typealias NativeView = NSView
#endif
import AVFoundation
import AVKit

/// The one picture: a view whose backing layer is the AVPlayerLayer, so the layer is laid out, shown and hidden with
/// the view. Flutter sizes its slot to the picture's box (fit, zoom, stretch, forced ratio: media_kit_video's
/// `_surface`), so the layer stretches the video to its bounds (videoGravity .resize).
final class AvPictureView: NativeView {
  #if os(iOS)
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
  #else
    // AppKit asks for the backing layer when wantsLayer is set (GerdtvAvPlayerPlugin.init).
    override func makeBackingLayer() -> CALayer { AVPlayerLayer() }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
    // Mouse events go on to Flutter (the controls' hover, double-click and drag), not to the picture.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  #endif
}

/// One Flutter platform view of the picture: empty until the plugin moves the picture in. Tells the plugin whenever
/// it enters or leaves a window (Flutter takes a platform view out of the window in every frame it isn't drawn in,
/// and for good when its widget goes).
final class AvSlot: NativeView {
  var moved: ((AvSlot) -> Void)?
  #if os(iOS)
    override func didMoveToWindow() {
      super.didMoveToWindow()
      moved?(self)
    }
  #else
    override func viewDidMoveToWindow() {
      super.viewDidMoveToWindow()
      moved?(self)
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  #endif
}

#if os(iOS)
  /// Flutter's handle on one slot (an NSObject, as Flutter's own plugins do it, not the UIView itself).
  final class AvPlatformView: NSObject, FlutterPlatformView {
    let slot: AvSlot
    init(_ slot: AvSlot) { self.slot = slot }
    func view() -> UIView { slot }
  }
#endif

public final class GerdtvAvPlayerPlugin: NSObject, FlutterPlugin, FlutterPlatformViewFactory,
  AVPictureInPictureControllerDelegate
{
  private let channel: FlutterMethodChannel
  private var player: AVPlayer?
  private var stateTimer: Timer?
  private let picture: AvPictureView
  /// Slots in a window, oldest first. The picture is in the newest: a new route's view takes it, and a route that
  /// closes on top (fullscreen, the player over the bar) gives it back to the one below.
  private var slots: [AvSlot] = []
  private var pip: AVPictureInPictureController?
  private var audio: AVMediaSelectionGroup?
  private var subtitles: AVMediaSelectionGroup?
  private var groupsLoading = false
  /// What [sendState] says about them, made once: it runs four times a second.
  private var trackNames: [String: Any] = [:]
  /// A movie or episode: it ends, and what is loaded of it is its buffer (a channel's buffer end is the live edge).
  private var film = false
  /// The film's "subtitles off" (the profile's setting), applied once its tracks are known.
  private var subtitlesOff = false
  /// A film that starts part-way waits for AVPlayer to know the file, or the jump is dropped: until then nothing plays,
  /// and Dart hears it is buffering at the place it starts from.
  private var startAt: Double?
  private var playWhenReady = true
  private var ready: NSKeyValueObservation?
  private var ended = false
  private var endObserver: NSObjectProtocol?
  /// The channel's buffer (seconds), handed to AVPlayer once it plays (nil: done). With all of it from the start the
  /// picture waited for it.
  private var fullBuffer: Double?
  private var inBackground = false
  /// Leaving the app floats the channel by itself (setFloating). iOS may report the window's start only after the
  /// background notice: armed, the layer keeps the player there, or the window froze with sound on.
  private var armed = false
  /// Why the window closes, so only the user's X ends playback ("pipClosed"): its restore button, or gerdTV itself.
  private var restoring = false
  private var ownStop = false
  /// Apple's restore, finished once the reopened player shows the picture (finishRestore).
  private var restoreDone: ((Bool) -> Void)?
  /// Dart reported the player's new view before Flutter put it on screen: finish when the picture lands there.
  private var restoreShown = false
  /// Counts restores, so a restore's 3 s fallback can't finish a later restore before its player is shown.
  private var restoreToken = 0
  private var observers: [NSObjectProtocol] = []

  public static func register(with registrar: FlutterPluginRegistrar) {
    #if os(iOS)
      let messenger = registrar.messenger()
    #else
      let messenger = registrar.messenger
    #endif
    let channel = FlutterMethodChannel(name: "gerdtv/avplayer", binaryMessenger: messenger)
    let plugin = GerdtvAvPlayerPlugin(channel: channel)
    registrar.addMethodCallDelegate(plugin, channel: channel)
    registrar.register(plugin, withId: "gerdtv/avplayer/view")  // avPlayerViewType in lib/gerdtv_avplayer.dart
  }

  init(channel: FlutterMethodChannel) {
    self.channel = channel
    picture = AvPictureView(frame: .zero)
    super.init()
    #if os(iOS)
      picture.isUserInteractionEnabled = false
      picture.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    #else
      picture.wantsLayer = true
      picture.autoresizingMask = [.width, .height]
    #endif
    picture.playerLayer.videoGravity = .resize
    #if os(iOS)
      let center = NotificationCenter.default
      observers.append(
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) {
          [weak self] _ in self?.enteredBackground()
        })
      observers.append(
        center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) {
          [weak self] _ in self?.enteringForeground()
        })
    #endif
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    let args = call.arguments as? [String: Any] ?? [:]
    switch call.method {
    case "open":
      guard let s = args["url"] as? String, let url = URL(string: s) else {
        result(FlutterError(code: "url", message: "not a URL", details: nil))
        return
      }
      open(url, buffer: args["bufferSecs"] as? Double ?? 0, userAgent: args["userAgent"] as? String ?? "", film: args)
      result(nil)
    case "play":
      playWhenReady = true
      if ended {
        ended = false
        player?.seek(to: .zero)
      }
      if startAt == nil { player?.play() }
      result(nil)
    case "pause":
      playWhenReady = false
      player?.pause()
      result(nil)
    case "seek":
      guard let player else {
        result(nil)
        return
      }
      ended = false
      let secs = args["secs"] as? Double ?? 0
      if startAt != nil {
        startAt = secs  // not there yet: it starts at the new place
        result(nil)
        return
      }
      let to = CMTime(seconds: secs, preferredTimescale: 1000)
      // Channel replies belong on the main thread; the seek's completion may come on another.
      player.seek(to: to, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
        DispatchQueue.main.async { result(nil) }
      }
    case "setVolume":
      player?.volume = Float(args["volume"] as? Double ?? 1)
      result(nil)
    case "setRate":
      let rate = Float(args["rate"] as? Double ?? 1)
      player?.defaultRate = rate
      if player?.timeControlStatus != .paused { player?.rate = rate }
      result(nil)
    case "setBuffer":
      fullBuffer = nil
      player?.currentItem?.preferredForwardBufferDuration = args["secs"] as? Double ?? 0
      result(nil)
    case "selectTrack":
      selectTrack(kind: args["kind"] as? String ?? "", index: args["index"] as? Int ?? -1)
      result(nil)
    case "setFloating":
      #if os(iOS)
        // Dart decides (lib/player/floating.dart); mpv's picture has a PiP of its own (ios/Runner/AppDelegate.swift).
        armed = args["on"] as? Bool ?? false
        pip?.canStartPictureInPictureAutomaticallyFromInline = armed
      #endif
      result(nil)
    case "startPip":
      guard let pip, pip.isPictureInPicturePossible else {
        log("PiP not possible")
        result(false)
        return
      }
      pip.startPictureInPicture()
      result(true)
    case "stopPip":
      stopPip()
      result(nil)
    case "pipRestored":
      // The reopened player created its view; Flutter puts it in the window with its next frame (slotMoved).
      if picture.window != nil {
        finishRestore("player shown")
      } else {
        restoreShown = restoreDone != nil
      }
      result(nil)
    case "stop":
      stop()
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  // MARK: playback

  /// [film]: the call's arguments; "film" with "start", "audio" and "subtitles" is set for movies and episodes.
  private func open(_ url: URL, buffer: Double, userAgent: String, film args: [String: Any]) {
    stop()
    film = args["film"] as? Bool ?? false
    // The profile's own User-Agent (Settings → Account) counts when the provider's HLS is played directly.
    let options = userAgent.isEmpty ? nil : [AVURLAssetHTTPUserAgentKey: userAgent]
    let item = AVPlayerItem(asset: AVURLAsset(url: url, options: options))
    item.preferredForwardBufferDuration = min(buffer, 1)
    fullBuffer = buffer
    let player = AVPlayer(playerItem: item)
    self.player = player
    picture.playerLayer.player = player
    if pip == nil { makePip() }
    playWhenReady = true
    if film {
      // The profile's languages; without one AVPlayer goes by the device's.
      for (key, kind) in [("audio", AVMediaCharacteristic.audible), ("subtitles", .legible)] {
        guard let languages = args[key] as? [String] else { continue }
        if languages.isEmpty {
          subtitlesOff = true
        } else {
          player.setMediaSelectionCriteria(
            AVPlayerMediaSelectionCriteria(preferredLanguages: languages, preferredMediaCharacteristics: nil),
            forMediaCharacteristic: kind)
        }
      }
      endObserver = NotificationCenter.default.addObserver(
        forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
      ) { [weak self] _ in
        self?.ended = true
        self?.sendState()
      }
      if let start = args["start"] as? Double, start > 0 {
        startAt = start
        // .initial: a downloaded file may be ready before this line.
        ready = item.observe(\.status, options: [.initial]) { [weak self] item, _ in
          guard item.status == .readyToPlay else { return }
          DispatchQueue.main.async { self?.jumpToStart(item) }
        }
      }
    }
    stateTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
      self?.sendState()
    }
    if startAt == nil { player.play() }
    NSLog("GerdtvAvPlayer: open (\(film ? "film" : "live"), buffer \(buffer) s, from \(startAt ?? 0) s)")
  }

  /// The film's file is known: to the place it starts from (the key frame before it, which is there at once), and on.
  private func jumpToStart(_ item: AVPlayerItem) {
    guard let start = startAt, ready != nil, player?.currentItem === item else { return }
    ready = nil
    item.seek(
      to: CMTime(seconds: start, preferredTimescale: 1000),
      toleranceBefore: CMTime(seconds: 5, preferredTimescale: 1000), toleranceAfter: .zero
    ) { [weak self] _ in
      DispatchQueue.main.async {
        guard let self, self.player?.currentItem === item else { return }
        // A seek of the user while this one ran: there instead.
        if let now = self.startAt, now != start {
          self.player?.seek(to: CMTime(seconds: now, preferredTimescale: 1000))
        }
        self.startAt = nil
        if self.playWhenReady { self.player?.play() }
      }
    }
  }

  private func stop() {
    stateTimer?.invalidate()
    stateTimer = nil
    ready = nil
    startAt = nil
    ended = false
    film = false
    subtitlesOff = false
    trackNames = [:]
    if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
    endObserver = nil
    stopPip()
    #if os(iOS)
      armed = false
      pip?.canStartPictureInPictureAutomaticallyFromInline = false
    #endif
    player?.pause()
    player?.replaceCurrentItem(with: nil)
    player = nil
    picture.playerLayer.player = nil
    audio = nil
    subtitles = nil
    groupsLoading = false
  }

  private func selectTrack(kind: String, index: Int) {
    guard let item = player?.currentItem, let group = kind == "audio" ? audio : subtitles else { return }
    let option = index >= 0 && index < group.options.count ? group.options[index] : nil
    item.select(option, in: group)
  }

  // MARK: picture (platform views)

  #if os(iOS)
    public func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?)
      -> FlutterPlatformView
    {
      AvPlatformView(newSlot(frame))
    }
  #else
    public func create(withViewIdentifier viewId: Int64, arguments args: Any?) -> NSView {
      newSlot(.zero)
    }
  #endif

  private func newSlot(_ frame: CGRect) -> AvSlot {
    let slot = AvSlot(frame: frame)
    #if os(iOS)
      slot.isUserInteractionEnabled = false
    #endif
    slot.moved = { [weak self] in self?.slotMoved($0) }
    return slot
  }

  /// A slot entered or left a window: the picture goes to the newest slot on screen. With none on screen (the
  /// window floats, the bar shows the logo) it stays where it was; PiP shows the video meanwhile.
  private func slotMoved(_ slot: AvSlot) {
    slots.removeAll { $0 === slot }
    if slot.window != nil { slots.append(slot) }
    guard let newest = slots.last else { return }
    if picture.superview !== newest {
      picture.frame = newest.bounds
      newest.addSubview(picture)  // takes it out of the slot it was in
    }
    // Only once the picture really is in a window: a slot leaving (the fullscreen route closing) is no restore.
    if restoreShown, picture.window != nil { finishRestore("player shown") }
  }

  // MARK: state

  private func sendState() {
    guard let player, let item = player.currentItem else { return }
    func finite(_ v: Double) -> Double { v.isFinite ? v : 0 }
    if let secs = fullBuffer, player.timeControlStatus == .playing {
      fullBuffer = nil
      item.preferredForwardBufferDuration = secs
    }
    let now = player.currentTime()
    // A film's buffer: the loaded part around the position. A channel's: how far the playlist reaches.
    let range =
      film
      ? item.loadedTimeRanges.map(\.timeRangeValue).first { $0.containsTime(now) }
      : item.seekableTimeRanges.last?.timeRangeValue
    var state: [String: Any] = [
      "position": startAt ?? finite(now.seconds),
      "duration": item.duration.isIndefinite ? 0.0 : finite(item.duration.seconds),
      "seekStart": finite(range?.start.seconds ?? 0),
      "seekEnd": finite(range.map { CMTimeRangeGetEnd($0).seconds } ?? 0),
      // media_kit's "playing" means not paused (mpv stays playing while it buffers); buffering is separate.
      "playing": startAt == nil ? player.timeControlStatus != .paused : playWhenReady,
      "buffering": startAt != nil || player.timeControlStatus == .waitingToPlayAtSpecifiedRate,
      "completed": ended,
      "width": Double(item.presentationSize.width),
      "height": Double(item.presentationSize.height),
      "pip": pip?.isPictureInPictureActive ?? false,
    ]
    if item.status == .failed {
      state["error"] = item.error?.localizedDescription ?? "AVPlayer could not play the stream."
    }
    if item.status == .readyToPlay && audio == nil && subtitles == nil && !groupsLoading {
      loadGroups(item)
    }
    state.merge(trackNames) { $1 }
    if let audio {
      state["audioIndex"] = item.currentMediaSelection.selectedMediaOption(in: audio).flatMap {
        audio.options.firstIndex(of: $0)
      } ?? -1
    }
    if let subtitles {
      state["subtitleIndex"] = item.currentMediaSelection.selectedMediaOption(in: subtitles).flatMap {
        subtitles.options.firstIndex(of: $0)
      } ?? -1
    }
    channel.invokeMethod("state", arguments: state)
  }

  /// The audio and subtitle choices of the stream (loaded once it is ready).
  private func loadGroups(_ item: AVPlayerItem) {
    groupsLoading = true
    let asset = item.asset
    Task { @MainActor [weak self] in
      let audio = try? await asset.loadMediaSelectionGroup(for: .audible)
      let subtitles = try? await asset.loadMediaSelectionGroup(for: .legible)
      guard let self, self.player?.currentItem === item else { return }
      self.audio = audio
      self.subtitles = subtitles
      for (key, group) in [("audio", audio), ("subtitle", subtitles)] {
        guard let options = group?.options else { continue }
        self.trackNames[key == "audio" ? "audio" : "subtitles"] = options.map(\.displayName)
        self.trackNames[key + "Languages"] = options.map { $0.extendedLanguageTag ?? "" }
      }
      if self.subtitlesOff, let subtitles { item.select(nil, in: subtitles) }
    }
  }

  // MARK: Picture-in-Picture

  /// PiP on the shown layer, made once at the first open (the layer stays the same for every channel).
  private func makePip() {
    guard AVPictureInPictureController.isPictureInPictureSupported(),
      let pip = AVPictureInPictureController(playerLayer: picture.playerLayer)
    else {
      NSLog("GerdtvAvPlayer: Picture-in-Picture not supported")
      return
    }
    pip.delegate = self
    #if os(iOS)
      pip.canStartPictureInPictureAutomaticallyFromInline = armed
    #endif
    self.pip = pip
  }

  /// One device-log line with what AVPlayer is doing: a picture that stands still while the status is "playing" at
  /// rate 1 is the layer's problem; "waiting" names AVPlayer's reason (e.g. the stream's buffer).
  private func log(_ what: String) {
    let status: String
    switch player?.timeControlStatus {
    case .paused?: status = "paused"
    case .waitingToPlayAtSpecifiedRate?: status = "waiting"
    case .playing?: status = "playing"
    default: status = "no player"
    }
    let reason = player?.reasonForWaitingToPlay?.rawValue ?? "-"
    NSLog(
      "GerdtvAvPlayer: \(what) (status \(status), rate \(player?.rate ?? 0), waiting \(reason), "
        + "PiP \(pip?.isPictureInPictureActive == true), view on screen \(picture.window != nil))")
  }

  public func pictureInPictureControllerWillStartPictureInPicture(_ controller: AVPictureInPictureController) {
    log("PiP will start")
  }

  public func pictureInPictureControllerDidStartPictureInPicture(_ controller: AVPictureInPictureController) {
    log("PiP started")
    sendState()
  }

  /// The window closes itself; [ownStop] marks gerdTV's own closing (player opened, back in the app, Stop).
  private func stopPip() {
    guard pip?.isPictureInPictureActive == true else { return }
    ownStop = true
    pip?.stopPictureInPicture()
  }

  public func pictureInPictureControllerWillStopPictureInPicture(_ controller: AVPictureInPictureController) {
    log("PiP will stop")
  }

  public func pictureInPictureControllerDidStopPictureInPicture(_ controller: AVPictureInPictureController) {
    log("PiP stopped (restore \(restoring), own \(ownStop))")
    // Neither restore nor gerdTV closed it: the user's X, which ends playback everywhere (Dart stops the stream).
    if !restoring && !ownStop { channel.invokeMethod("pipClosed", arguments: nil) }
    restoring = false
    ownStop = false
    sendState()
  }

  public func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    failedToStartPictureInPictureWithError error: Error
  ) {
    log("PiP failed: \(error.localizedDescription)")
    #if os(iOS)
      // Kept for an armed start that didn't come: let go now so iOS doesn't pause the sound (as without PiP).
      if inBackground, let player {
        picture.playerLayer.player = nil
        player.play()
      }
    #endif
  }

  /// The window's restore button. Apple: call the handler once the app shows the player again. Dart reopens it
  /// ("pipRestore") and reports its new view ("pipRestored"); a player that stayed open already shows the picture.
  public func pictureInPictureController(
    _ controller: AVPictureInPictureController,
    restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
  ) {
    restoring = true
    restoreDone = completionHandler
    restoreShown = false
    log("PiP restore")
    channel.invokeMethod("pipRestore", arguments: nil)
    if picture.window != nil {
      finishRestore("already shown")
      return
    }
    // Dart not answering (no player opened) must not hold the window: Apple's animation then ends anyway.
    // Tied to this restore: a restore that finished early and a new one started within 3 s keeps waiting for its view.
    restoreToken += 1
    let token = restoreToken
    DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
      guard let self, self.restoreToken == token else { return }
      self.finishRestore("timeout")
    }
  }

  private func finishRestore(_ why: String) {
    restoreShown = false
    guard let done = restoreDone else { return }
    restoreDone = nil
    log("PiP restore done (\(why))")
    done(true)
  }

  // MARK: background (iOS)

  private func enteredBackground() {
    inBackground = true
    // Without PiP, a player still shown by a layer is paused by iOS in the background: let go of it. Not while armed:
    // the window may start just after this notice and needs the player in its layer.
    log("background (armed \(armed))")
    if pip?.isPictureInPictureActive != true && !armed {
      picture.playerLayer.player = nil
    }
  }

  private func enteringForeground() {
    inBackground = false
    log("foreground")
    // Only when it was let go: setting the player again would re-route the video for nothing.
    if let player, picture.playerLayer.player !== player {
      picture.playerLayer.player = player
    }
    // Back in the app the player shows the picture (Dart opens it, as for the restore button): the window would
    // show it a second time.
    // Not when iOS restores by itself (restoring): Dart would open the player twice.
    if pip?.isPictureInPictureActive == true, !restoring {
      channel.invokeMethod("pipRestore", arguments: nil)
      stopPip()
    }
  }
}
