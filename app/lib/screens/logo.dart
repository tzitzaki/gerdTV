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

  /// The decode width for a picture shown blurred (Home's and a series' backdrop): no detail survives the blur.
  static const blurred = 160.0;

  /// One lookup per URL per run: rebuilding a row never asks the core again.
  static final Map<String, Future<String?>> _files = {};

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
        future: _files.putIfAbsent(url, () => logoFile(url: url)),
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
              _files.remove(url);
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
/// TV, a movie's page without a backdrop. Decoded small ([Logo.blurred]): no detail survives the blur. Nothing shows
/// while it loads or without one (a blurred icon or monogram reads as a smudge).
class BlurredPicture extends StatelessWidget {
  const BlurredPicture({super.key, required this.url});
  final String url;

  @override
  Widget build(BuildContext context) => ImageFiltered(
    imageFilter: ui.ImageFilter.blur(sigmaX: 24, sigmaY: 24),
    child: Logo(
      url: url,
      size: Logo.blurred,
      icon: Icons.image,
      fill: true,
      placeholder: const SizedBox.expand(),
    ),
  );
}
