// Everything the Licences screen (screens/licences_screen.dart, Settings → About) shows, in groups:
// - gerdTV itself: its notice (assets/licences/native.txt, block "gerdTV") and the full GPL-3.0 (assets/licences/
//   gerdTV.txt, a copy of the repo's LICENSE);
// - the native libmpv/FFmpeg builds per platform (native.txt, by hand from docs/ARCHITECTURE.md "Native libraries");
// - the bundled font (assets/fonts/OFL.txt);
// - every Rust crate in the core with its own licence files (assets/licences/rust.txt and rust-texts.txt);
// - the Dart and Flutter packages, from Flutter's LicenseRegistry (Flutter collects their texts at build time).
// The generated files are written and checked by scripts/licences.sh (`--write` after a dependency change).

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'l10n/gen/app_localizations.dart';

/// One licensed thing: its [name], a short [detail] (version and licence) and its full text, loaded when opened.
class Licence {
  const Licence(this.name, this.detail, this.text);
  final String name;
  final String detail;
  final Future<String> Function() text;
}

/// A group on the screen; one with a single licence opens its text at once.
class LicenceGroup {
  const LicenceGroup(this.title, this.items);
  final String title;
  final List<Licence> items;
}

/// Reads every group; the Dart packages come from LicenseRegistry, so this waits for Flutter's collected texts.
Future<List<LicenceGroup>> loadLicences(AppLocalizations l10n) async {
  // "## name" starts a native.txt block; the lines after it are its notice.
  final native = <Licence>[];
  String ownNotice = '';
  final nativeText = await rootBundle.loadString('assets/licences/native.txt');
  for (final block in nativeText.split('\n## ')) {
    final lines = block.replaceFirst('## ', '').trim().split('\n');
    if (lines.first.isEmpty) continue;
    final notice = lines.skip(1).join('\n').trim();
    if (lines.first == 'gerdTV') {
      ownNotice = notice;
    } else {
      native.add(Licence(lines.first, '', () async => notice));
    }
  }

  // rust.txt: "name version licence" (an SPDX expression, may hold spaces); rust-texts.txt: per crate its repository
  // and text ids, then the texts (format in scripts/licence-texts.py).
  final spdx = <String, String>{};
  for (final line in (await rootBundle.loadString(
    'assets/licences/rust.txt',
  )).split('\n').where((l) => l.trim().isNotEmpty)) {
    final p = line.split(' ');
    spdx['${p[0]} ${p[1]}'] = p.skip(2).join(' ');
  }
  final crates = <(String, String, String, List<String>)>[];
  final texts = <String, (String, String)>{}; // id → (file name, text)
  final sections = (await rootBundle.loadString(
    'assets/licences/rust-texts.txt',
  )).split('\n@@ ');
  for (final s in sections) {
    final head = s.replaceFirst('@@ ', '').split('\n').first.split(' ');
    if (head.first == 'crate') {
      crates.add((head[1], head[2], head[3], head.skip(4).toList()));
    } else if (head.first == 'text') {
      texts[head[1]] = (
        head.skip(2).join(' '),
        s.substring(s.indexOf('\n') + 1).trimRight(),
      );
    }
  }
  final rust = [
    for (final (name, version, repo, ids) in crates)
      Licence(name, '$version · ${spdx['$name $version'] ?? ''}', () async {
        if (ids.isEmpty) {
          return l10n.licencesNoFile(
            spdx['$name $version'] ?? '',
            repo == '-' ? '' : repo,
          );
        }
        // Several files (LICENSE-MIT and LICENSE-APACHE) one after the other, each under its file name.
        return [
          for (final id in ids)
            if (texts[id] case (final file, final text)) '$file\n\n$text',
        ].join('\n\n\n');
      }),
  ];

  // Flutter's registry: one entry per notice, often several per package; joined per package.
  final dart = <String, List<String>>{};
  await for (final entry in LicenseRegistry.licenses) {
    final text = entry.paragraphs.map((p) => p.text).join('\n\n');
    for (final package in entry.packages) {
      (dart[package] ??= []).add(text);
    }
  }
  final dartNames = dart.keys.toList()
    ..sort((a, b) => a.toLowerCase().compareTo(b.toLowerCase()));

  final gpl = await rootBundle.loadString('assets/licences/gerdTV.txt');
  return [
    LicenceGroup('gerdTV', [
      Licence('gerdTV', 'GPL-3.0', () async => '$ownNotice\n\n$gpl'),
    ]),
    LicenceGroup(l10n.licencesNative, native),
    LicenceGroup(l10n.licencesFont, [
      Licence(
        'Nunito',
        'SIL Open Font License 1.1',
        () => rootBundle.loadString('assets/fonts/OFL.txt'),
      ),
    ]),
    LicenceGroup(l10n.licencesRust, rust),
    LicenceGroup(l10n.licencesDart, [
      for (final name in dartNames)
        Licence(name, '', () async => dart[name]!.join('\n\n\n')),
    ]),
  ];
}
