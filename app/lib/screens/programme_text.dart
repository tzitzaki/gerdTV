// How a programme's time reads everywhere (search, lists, programme sheet, mini-guide): "Now · 20:15–21:00" while it runs,
// "20:15–21:00" later today, "Sat 20:15–21:00" on other days. 24 h clock in the device's time zone. And its picture
// from the guide, where one is shown (programme sheet, the TV guide's details, the player's banner).

import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';

import '../l10n/gen/app_localizations.dart';
import '../src/rust/api/library.dart';
import '../theme.dart';
import 'logo.dart';

String programmeWhen(
  AppLocalizations l10n,
  String locale,
  ProgrammeInfo p, {
  DateTime? now,
}) {
  final at = now ?? DateTime.now();
  DateTime local(int secs) =>
      DateTime.fromMillisecondsSinceEpoch(secs * 1000).toLocal();
  final start = local(p.start);
  final hm = DateFormat.Hm(locale);
  final span = '${hm.format(start)}–${hm.format(local(p.stop))}';
  final nowSecs = at.millisecondsSinceEpoch ~/ 1000;
  if (p.start <= nowSecs && nowSecs < p.stop) {
    return '${l10n.programmeNow} · $span';
  }
  final sameDay =
      start.year == at.year && start.month == at.month && start.day == at.day;
  return sameDay ? span : '${DateFormat.E(locale).format(start)} $span';
}

/// Whether the guide names a picture for [p] that can be fetched (some guides carry local paths or nothing).
bool hasProgrammePicture(ProgrammeInfo p) =>
    p.icon.startsWith('https://') || p.icon.startsWith('http://');

/// The guide's picture of a programme, 16:9 at [width], rounded, through the logo cache (fetched only where it is
/// shown, never in bulk: the cache keeps what it fetched). Nothing without one ([hasProgrammePicture]).
class ProgrammePicture extends StatelessWidget {
  const ProgrammePicture({
    super.key,
    required this.programme,
    required this.width,
  });
  final ProgrammeInfo programme;
  final double width;

  @override
  Widget build(BuildContext context) {
    if (!hasProgrammePicture(programme)) return const SizedBox.shrink();
    return ClipRRect(
      key: const Key('programme.picture'),
      borderRadius: BorderRadius.circular(Tokens.radius),
      child: SizedBox(
        width: width,
        height: width * 9 / 16,
        child: Logo(
          url: programme.icon,
          size: width,
          icon: Icons.tv,
          fill: true,
        ),
      ),
    );
  }
}
