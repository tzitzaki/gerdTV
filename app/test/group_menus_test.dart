// New, because nothing owns the user's order in the menus: where a move leads, and when there is none.
// Extended: "Remove from history" in itemMenu (live channels, started titles, or history rows) calls
// library.forgetWatched and refreshes rows via Session.forgotWatched; a movie's "Mark as watched" and back.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/group_menus.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/src/rust/api/premiumize.dart' show PmResume;
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

class _Library extends Fake implements Library {
  final forgotten = <String>[];
  List<PmResume> resumeList = [
    const PmResume(key: 'movie:1', position: 600, duration: 3600),
  ];

  @override
  List<String> watchlistKeys() => const [];

  final seen = <String>{};
  @override
  List<String> watchedKeys() => seen.toList();
  @override
  Future<void> setWatched({required String key, required bool watched}) async =>
      watched ? seen.add(key) : seen.remove(key);

  @override
  List<String> notInterestedKeys() => const [];

  @override
  List<PmResume> resumes() => List.of(resumeList);

  @override
  Future<void> forgetWatched({required String key}) async {
    forgotten.add(key);
    resumeList.removeWhere((r) => r.key == key);
  }
}

ItemInfo _item(String key, ItemKind kind) => ItemInfo(
  key: key,
  kind: kind,
  name: key,
  category: 'g',
  logo: '',
  archiveDays: 0,
  group: '',
);

void main() {
  test('moving keeps the others in order and stops at the ends', () {
    const ids = ['a', 'b', 'c'];
    for (final (from, by, want) in [
      (1, -1, ['b', 'a', 'c']),
      (1, 1, ['a', 'c', 'b']),
      (2, -2, ['c', 'a', 'b']),
      (0, -1, null),
      (2, 1, null),
      (-1, 1, null), // not in the list
    ]) {
      expect(moved(ids, from, by), want, reason: '$from by $by');
    }
    expect(isOwnGroup('custom:1') && !isOwnGroup('12'), isTrue);
  });

  testWidgets(
    'Remove from history shows for channels, started items and history rows, and refreshes',
    (tester) async {
      useFakeCore();
      final lib = _Library();
      final session = Session(appDir: 'unused-by-the-fake')..library = lib;
      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          home: Builder(
            builder: (context) {
              ctx = context;
              return const SizedBox();
            },
          ),
        ),
      );
      MenuEntry? forgetOf(ItemInfo it, {bool inHistory = false}) => itemMenu(
        ctx,
        session,
        it,
        inHistory: inHistory,
      ).where((e) => e.key == 'forgetWatched').firstOrNull;

      final live = _item('live:1', ItemKind.live);
      final started = _item('movie:1', ItemKind.movie);
      final unstarted = _item('movie:2', ItemKind.movie);

      MenuEntry? watchedOf(ItemInfo it) => itemMenu(
        ctx,
        session,
        it,
      ).where((e) => e.key == 'watched').firstOrNull;
      expect(watchedOf(live), isNull);
      for (final (label, after) in [
        ('Mark as watched', {'movie:2'}),
        ('Mark as not watched', <String>{}),
      ]) {
        final entry = watchedOf(unstarted)!;
        expect(entry.label, label);
        entry.run();
        // The mark shows at once, the write follows.
        expect(session.watched, after);
        await tester.pump();
        expect(lib.seen, after);
      }

      expect(forgetOf(live)?.label, 'Remove from history');
      expect(forgetOf(started)?.label, 'Remove from history');
      expect(forgetOf(unstarted), isNull);
      expect(
        forgetOf(unstarted, inHistory: true)?.label,
        'Remove from history',
      );

      final before = session.favouritesChanged.value;
      forgetOf(started)!.run();
      await tester.pump();
      expect(lib.forgotten, ['movie:1']);
      expect(session.favouritesChanged.value, before + 1);
      // Cached resumes were cleared so the item no longer offers Remove from history.
      expect(session.resumes.containsKey('movie:1'), isFalse);
      expect(forgetOf(started), isNull);
    },
  );
}
