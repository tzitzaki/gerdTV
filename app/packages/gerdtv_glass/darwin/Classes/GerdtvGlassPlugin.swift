// Apple's Liquid Glass for gerdTV (docs/ARCHITECTURE.md, "Native glass"; Dart: app/lib/native_glass.dart).
//
// Two ways, because glass must lie between what it bends and what stands on it:
// - Panes (the phones' bottom capsule, round buttons over a picture; iOS and macOS): views ABOVE Flutter's own view,
//   not platform views, which make every list on the screen scroll worse while one is shown (flutter#190815). What
//   stands on the pane, an icon or the bar's marks, is drawn by Flutter and arrives as a picture. The panes take no
//   touches: taps, hover, focus and VoiceOver stay with Flutter's widget below.
// - The glass of a sheet or a dialog (iOS): a platform view BELOW its Flutter content (viewType "gerdtv/glass/view"),
//   there only while the sheet is open.
//
// Channel "gerdtv/glass": panes([{id, x, y, w, h, radius, dark, tint, shown, image?, scale}]) → Bool, false when there
// is no window to put them in; remove(id). Lengths are Flutter's logical pixels, which are points here; the image is
// premultiplied RGBA with its width and height in pixels.
// Debugging: a pane in the wrong place means the container isn't where Flutter's view is (container()).

#if os(iOS)
  import Flutter
  import UIKit
  typealias GlassBase = UIView
#else
  import AppKit
  import FlutterMacOS
  typealias GlassBase = NSView
#endif

/// Lies over Flutter's whole view; lets every touch and click through.
final class GlassContainer: GlassBase {
  #if os(iOS)
    override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }
  #else
    override var isFlipped: Bool { true }  // y grows downwards, as in Flutter
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
  #endif
}

/// One pane of glass with Flutter's picture of its content on it.
final class GlassPane: GlassBase {
  private static let fade = 0.15  // native_glass.dart's glassFade: Flutter's own pane goes once this one is there
  private(set) var shown = false
  private var tint: NativeColour?
  private var generation = 0

  #if os(iOS)
    private let glass = UIVisualEffectView(effect: nil)
    private let picture = UIImageView()
  #else
    private let glass = NSGlassEffectView()
    private let picture = NSImageView()
    override var isFlipped: Bool { true }
  #endif

  init() {
    super.init(frame: .zero)
    addSubview(glass)
    #if os(iOS)
      picture.contentMode = .scaleToFill
      glass.contentView.addSubview(picture)
    #else
      wantsLayer = true
      picture.imageScaling = .scaleAxesIndependently
      glass.contentView = picture
      // Clear, Apple's style for controls over a video (all the Mac's panes are): the regular one is nearly black here.
      glass.style = .clear
      alphaValue = 0
    #endif
  }

  required init?(coder: NSCoder) { fatalError("made in code only") }

  func update(_ p: [String: Any]) {
    // Going away says nothing else: it fades where it is.
    guard p["shown"] as? Bool ?? false else { return show(false, tint: self.tint) }
    func number(_ key: String) -> CGFloat { CGFloat((p[key] as? NSNumber)?.doubleValue ?? 0) }
    let size = CGSize(width: number("w"), height: number("h"))
    let box = CGRect(origin: CGPoint(x: number("x"), y: number("y")), size: size)
    if frame != box {
      frame = box
      glass.frame = bounds
      #if os(iOS)
        picture.frame = bounds
      #endif
    }
    let radius = min(number("radius"), min(size.width, size.height) / 2)
    let dark = p["dark"] as? Bool ?? true
    let tint = colour(p["tint"])
    #if os(iOS)
      glass.overrideUserInterfaceStyle = dark ? .dark : .light
      glass.cornerConfiguration = .uniformCorners(radius: .fixed(Double(radius)))
    #else
      glass.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
      glass.cornerRadius = radius
      glass.tintColor = tint
    #endif
    if let data = (p["image"] as? FlutterStandardTypedData)?.data,
      let image = cgImage(data, (p["iw"] as? Int) ?? 0, (p["ih"] as? Int) ?? 0)
    {
      #if os(iOS)
        picture.image = UIImage(cgImage: image)
      #else
        picture.image = NSImage(cgImage: image, size: size)
      #endif
    }
    show(true, tint: tint)
  }

  private func show(_ on: Bool, tint: NativeColour?) {
    // Another theme while it is there: the effect takes its colour only when it is set.
    let recoloured = tint != self.tint
    self.tint = tint
    guard on != shown || (on && recoloured) else { return }
    shown = on
    generation += 1
    let now = generation
    #if os(iOS)
      // Glass comes and goes with its effect, never with its alpha: a see-through effect view loses its glass.
      isHidden = false
      UIView.animate(withDuration: Self.fade) {
        if on {
          let effect = UIGlassEffect(style: .regular)
          effect.tintColor = tint
          self.glass.effect = effect
        } else {
          self.glass.effect = nil
        }
        self.picture.alpha = on ? 1 : 0
      } completion: { _ in
        if self.generation == now { self.isHidden = !on }
      }
    #else
      isHidden = false
      NSAnimationContext.runAnimationGroup { context in
        context.duration = Self.fade
        self.animator().alphaValue = on ? 1 : 0
      } completionHandler: {
        if self.generation == now { self.isHidden = !on }
      }
    #endif
  }
}

#if os(iOS)
  typealias NativeColour = UIColor
#else
  typealias NativeColour = NSColor
#endif

/// Flutter's 0xAARRGGBB.
private func colour(_ argb: Any?) -> NativeColour {
  let v = (argb as? NSNumber)?.uint32Value ?? 0
  func part(_ shift: UInt32) -> CGFloat { CGFloat((v >> shift) & 0xff) / 255 }
  return NativeColour(red: part(16), green: part(8), blue: part(0), alpha: part(24))
}

private func cgImage(_ data: Data, _ width: Int, _ height: Int) -> CGImage? {
  guard width > 0, height > 0, data.count >= width * height * 4,
    let provider = CGDataProvider(data: data as CFData),
    let space = CGColorSpace(name: CGColorSpace.sRGB)
  else { return nil }
  return CGImage(
    width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider, decode: nil,
    shouldInterpolate: true, intent: .defaultIntent)
}

#if os(iOS)
  /// The glass under a sheet or a dialog.
  final class GlassSheet: NSObject, FlutterPlatformView {
    private let glass: UIVisualEffectView

    init(_ args: [String: Any]) {
      let effect = UIGlassEffect(style: .regular)
      effect.tintColor = colour(args["tint"])
      glass = UIVisualEffectView(effect: effect)
      glass.overrideUserInterfaceStyle = args["dark"] as? Bool ?? true ? .dark : .light
      let radius = UICornerRadius.fixed((args["radius"] as? NSNumber)?.doubleValue ?? 0)
      glass.cornerConfiguration =
        args["bottom"] as? Bool ?? true
        ? .uniformCorners(radius: radius)
        : .corners(topLeftRadius: radius, topRightRadius: radius, bottomLeftRadius: nil, bottomRightRadius: nil)
      glass.isUserInteractionEnabled = false
      super.init()
    }

    func view() -> UIView { glass }
  }
#endif

public final class GerdtvGlassPlugin: NSObject, FlutterPlugin {
  private let registrar: FlutterPluginRegistrar
  private var panes: [Int: GlassPane] = [:]
  private var holder: GlassContainer?

  public static func register(with registrar: FlutterPluginRegistrar) {
    let plugin = GerdtvGlassPlugin(registrar)
    #if os(iOS)
      let messenger = registrar.messenger()
      registrar.register(plugin, withId: "gerdtv/glass/view")  // glassViewType in lib/gerdtv_glass.dart
    #else
      let messenger = registrar.messenger
    #endif
    let channel = FlutterMethodChannel(name: "gerdtv/glass", binaryMessenger: messenger)
    registrar.addMethodCallDelegate(plugin, channel: channel)
  }

  init(_ registrar: FlutterPluginRegistrar) { self.registrar = registrar }

  /// The panes' parent, exactly over Flutter's view. Beside that view, not in it: Flutter orders its own subviews.
  /// On the Mac within the window's content: a view of ours in the window's frame pushed the title over the buttons.
  private func container() -> GlassContainer? {
    #if os(iOS)
      guard let flutter = registrar.viewController?.view, let parent = flutter.window else { return nil }
    #else
      guard let flutter = registrar.view, let parent = flutter.superview else { return nil }
    #endif
    let view = holder ?? GlassContainer(frame: .zero)
    holder = view
    // With the window between two messages: panes that keep their place in it send none.
    #if os(iOS)
      view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    #else
      view.autoresizingMask = [.width, .height]
    #endif
    if view.superview !== parent {
      #if os(iOS)
        // Above Flutter's view and below what iOS presents over it later (the share sheet).
        parent.insertSubview(view, aboveSubview: parent.subviews.first { flutter.isDescendant(of: $0) } ?? flutter)
      #else
        parent.addSubview(view, positioned: .above, relativeTo: flutter)
      #endif
    }
    let box = flutter.convert(flutter.bounds, to: parent)
    if view.frame != box { view.frame = box }
    return view
  }

  public func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
    switch call.method {
    case "panes":
      guard let container = container() else { return result(false) }
      #if os(macOS)
        CATransaction.begin()
        CATransaction.setDisableActions(true)  // a moved pane jumps with Flutter's frame instead of gliding after it
      #endif
      for p in call.arguments as? [[String: Any]] ?? [] {
        guard let id = p["id"] as? Int else { continue }
        let pane = panes[id] ?? GlassPane()
        if pane.superview !== container { container.addSubview(pane) }
        panes[id] = pane
        pane.update(p)
      }
      #if os(macOS)
        CATransaction.commit()
      #endif
      result(true)
    case "remove":
      if let id = call.arguments as? Int { panes.removeValue(forKey: id)?.removeFromSuperview() }
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }
}

#if os(iOS)
  extension GerdtvGlassPlugin: FlutterPlatformViewFactory {
    public func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?)
      -> FlutterPlatformView
    {
      GlassSheet(args as? [String: Any] ?? [:])
    }

    public func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
      FlutterStandardMessageCodec.sharedInstance()
    }
  }
#endif
