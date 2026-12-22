// A channel logo or poster from the core's disk cache (gerdtv_core::logos): downloaded once, then read from disk.
// Until the file is there (or when there is none, or the URL fails) a placeholder shows, so rows never jump; the picture
// then fades in (Tokens.motion; at once with reduced motion, or when the file was decoded before). The placeholder of a
// named item ([Logo.item]) is its monogram: initials on the name's colour (monogramColour), or for a poster the title on
// a gradient in that colour; otherwise the kind's icon.
// [fill]: posters fill their whole box, edge to edge (cropped, BoxFit.cover); logos sit whole inside a square.

import 'dart:io';
import 'dart:ui' as ui;

import 'package:material_ui/material_ui.dart';

import '../src/rust/api/library.dart' show ItemInfo;
import '../src/rust/api/logos.dart';
import '../theme.dart';
import 'list_modes.dart' show kindIcon;

/// A channel's initials for its monogram: without a country prefix ("DE | ", "[UK] ") or quality tags (HD, 4K…), an
/// acronym ("ZDF", "3SAT") whole, else the first letters of up to two words ("Das Erste" → "DE").
String monogram(String name) {
  final words = name
      .replaceFirst(RegExp(r'^[\s|\[(]*[A-Z]{2}\s*[|:\])-]+\s*'), '')
      .split(RegExp(r'[\s|:\-_]+'))
      .where(
        (w) =>
            w.isNotEmpty &&
            !RegExp(
              r'^(F|U)?HD\+?$|^4K$|^SD$|^HEVC$|^H\.?26[45]$|^RAW$',
              caseSensitive: false,
            ).hasMatch(w),
      )
      .toList();
  if (words.isEmpty) return '?'; // an empty name, or tags only
  final first = words.first;
  final acronym = first.length <= 4 && first == first.toUpperCase();
  if (words.length == 1 && acronym) return first;
  return words.take(2).map((w) => w.characters.first.toUpperCase()).join();
}

class Logo extends StatelessWidget {
  const Logo({
    super.key,
    required this.url,
    required this.size,
    required this.icon,
    this.fill = false,
    this.placeholder,
  }) : name = null;

  /// An item's picture (logo or poster) with its monogram as the placeholder.
  Logo.item(ItemInfo item, {super.key, required this.size, this.fill = false})
    : url = item.logo,
      icon = kindIcon(item.kind),
      name = item.name,
      placeholder = null;

  final String url;

  /// The item's name, for the monogram placeholder; without one, the [icon] shows.
  final String? name;

  /// The square's side; with [fill], the width the picture is decoded at (the box itself comes from the parent).
  final double size;
  final IconData icon;
  final bool fill;

  /// Shown instead of the icon or monogram while the picture loads or when it fails (a backdrop's own fallback
  /// picture: a big icon in the middle of the screen reads as broken).
  final Widget? placeholder;

  /// One lookup per URL per run: rebuilding a row never asks the core again.
  /// The newest [_kept] of them: a long evening of scrolling and searching passes ten thousands.
  static final Map<String, Future<String?>> _files = {};
  static const _kept = 1000;

  /// The found ones' paths, so a picture scrolled back into view shows in its first frame, without the fallback
  /// flashing before it.
  static final Map<String, String> _paths = {};

  static Future<String?> _file(String url) {
    final known = _files[url];
    if (known != null) return known;
    if (_files.length >= _kept) _forget(_files.keys.first);
    return _files[url] = logoFile(url: url).then((path) {
      if (path != null && _files.containsKey(url)) _paths[url] = path;
      return path;
    });
  }

  static void _forget(String url) {
    _files.remove(url);
    _paths.remove(url);
  }

  @override
  Widget build(BuildContext context) {
    // A poster's monogram fills its box (a Center would loosen the constraints and leave it a half-size block
    // in the middle of the tile); a logo's sits centred in its square.
    final fallback =
        placeholder ??
        (fill ? _placeholder(context) : Center(child: _placeholder(context)));
    Widget box(Widget child) => fill
        ? SizedBox.expand(child: child)
        : SizedBox.square(dimension: size, child: child);
    if (!url.startsWith('http')) return box(fallback);
    final still = MediaQuery.disableAnimationsOf(context);
    return box(
      FutureBuilder<String?>(
        future: _file(url),
        initialData: _paths[url],
        builder: (context, snap) {
          final path = snap.data;
          if (path == null) return fallback;
          return Image.file(
            File(path),
            fit: fill ? BoxFit.cover : BoxFit.contain,
            // Decoded at display size, not the file's (some providers ship 1000 px logos).
            cacheWidth: (size * MediaQuery.devicePixelRatioOf(context)).round(),
            // The file went (the cache's size limit, the OS clearing it): the next build fetches it again.
            errorBuilder: (_, _, _) {
              _forget(url);
              return fallback;
            },
            frameBuilder: (context, child, frame, sync) => sync || still
                ? child
                : AnimatedOpacity(
                    opacity: frame == null ? 0 : 1,
                    duration: Tokens.motion,
                    child: child,
                  ),
          );
        },
      ),
    );
  }

  /// The monogram: initials on the name's colour, a rounded square for a logo, a gradient filling the box for a
  /// poster. A poster shows initials too, not the title: its caption already sits beneath it.
  Widget _placeholder(BuildContext context) {
    final name = this.name;
    if (name == null) return Icon(icon, size: (fill ? 48.0 : size) * 0.6);
    final colour = monogramColour(name);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: fill ? null : colour,
        gradient: fill
            ? LinearGradient(
                begin: Alignment.topLeft,
                end: Alignment.bottomRight,
                colors: [colour, Color.lerp(colour, Colors.black, 0.45)!],
              )
            : null,
        borderRadius: fill ? null : BorderRadius.circular(size / 4),
      ),
      child: FractionallySizedBox(
        // Scaled down to fit, never past the box (three letters at 24 px); a poster's initials take half its width.
        widthFactor: fill ? 0.5 : 0.75,
        heightFactor: fill ? 0.5 : 0.75,
        child: FittedBox(
          child: Text(
            monogram(name),
            // White on every monogram colour reads at AA (theme_test.dart); the poster's darker end only adds to that.
            style: const TextStyle(
              color: Colors.white,
              fontWeight: FontWeight.w800,
            ),
          ),
        ),
      ),
    );
  }
}

/// A picture blurred into a soft field of its colours: Home's and the TV hero's backdrop, a series' header and, on the
/// TV, a movie's page without a backdrop. Nothing shows while it loads or without one (a blurred icon or monogram
/// reads as a smudge).
///
/// Blurred once, at an eighth of its size, and then only stretched over the box: a live blur filter had the GPU blur
/// up to a whole screen again in every frame anything on it moved, a scrolled row or a trailer. At that size nothing
/// of the difference is left to see. Debugging: [scale] 1 paints it at full size.
class BlurredPicture extends StatefulWidget {
  const BlurredPicture({super.key, required this.url});
  final String url;

  static const _sigma = 24.0;
  static const scale = 1 / 8;

  /// How far the blur runs out over the box's edges.
  static const edge = 3 * _sigma;

  /// [picture] covering a box of [size], blurred, with [edge] around it.
  static Future<ui.Image> blur(ui.Image picture, Size size) {
    final recorder = ui.PictureRecorder();
    final box = Offset.zero & size;
    final canvas = Canvas(recorder)
      ..scale(scale)
      ..translate(edge, edge)
      ..saveLayer(
        null,
        Paint()
          ..imageFilter = ui.ImageFilter.blur(sigmaX: _sigma, sigmaY: _sigma),
      )
      ..clipRect(box);
    paintImage(canvas: canvas, rect: box, image: picture, fit: BoxFit.cover);
    canvas.restore();
    final drawn = recorder.endRecording();
    final full = _BlurPainter.stretched(size);
    return drawn
        .toImage((full.width * scale).round(), (full.height * scale).round())
        .whenComplete(drawn.dispose);
  }

  @override
  State<BlurredPicture> createState() => _BlurredPictureState();
}

class _BlurredPictureState extends State<BlurredPicture> {
  /// The decoded file, kept for another size of the box (a turned phone, a resized window).
  ImageInfo? _picture;
  ui.Image? _blurred;

  /// The box [_blurred] is made for, or is being made for.
  Size? _size;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didUpdateWidget(BlurredPicture old) {
    super.didUpdateWidget(old);
    if (old.url != widget.url) _load();
  }

  @override
  void dispose() {
    _picture?.dispose();
    _blurred?.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final url = widget.url;
    _picture?.dispose();
    _picture = null;
    final path = url.startsWith('http') ? await Logo._file(url) : null;
    if (!mounted || url != widget.url) return;
    if (path == null) return _none();
    // Decoded small: no detail survives the blur.
    final stream = ResizeImage(
      FileImage(File(path)),
      width: 160,
    ).resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (picture, _) {
        stream.removeListener(listener);
        if (!mounted || url != widget.url) return picture.dispose();
        _picture?.dispose();
        _picture = picture;
        setState(() => _size = null);
      },
      onError: (_, _) {
        stream.removeListener(listener);
        Logo._forget(url); // the file went: the next page fetches it again
        if (mounted && url == widget.url) _none();
      },
    );
    stream.addListener(listener);
  }

  /// No picture for this address: the last one's doesn't stay.
  void _none() => setState(() {
    _blurred?.dispose();
    _blurred = null;
  });

  Future<void> _blur(Size size) async {
    final picture = _picture;
    if (picture == null || size == _size || size.isEmpty) return;
    _size = size;
    final blurred = await BlurredPicture.blur(picture.image, size);
    if (!mounted || size != _size || picture != _picture) {
      return blurred.dispose();
    }
    setState(() {
      _blurred?.dispose();
      _blurred = blurred;
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final size = box.biggest;
      _blur(size);
      return AnimatedOpacity(
        opacity: _blurred == null ? 0 : 1,
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : Tokens.motion,
        child: CustomPaint(painter: _BlurPainter(_blurred), size: size),
      );
    },
  );
}

class _BlurPainter extends CustomPainter {
  const _BlurPainter(this.blurred);
  final ui.Image? blurred;

  static Size stretched(Size box) => Size(
    box.width + 2 * BlurredPicture.edge,
    box.height + 2 * BlurredPicture.edge,
  );

  @override
  void paint(Canvas canvas, Size size) {
    final blurred = this.blurred;
    if (blurred == null) return;
    canvas.drawImageRect(
      blurred,
      Offset.zero & Size(blurred.width + 0.0, blurred.height + 0.0),
      const Offset(-BlurredPicture.edge, -BlurredPicture.edge) &
          stretched(size),
      Paint()..filterQuality = FilterQuality.low,
    );
  }

  @override
  bool shouldRepaint(_BlurPainter old) => old.blurred != blurred;
}
