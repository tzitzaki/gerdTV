// New, because nothing owned the guide presets: every community guide is one distinct country file URL of the
// expected form, the sheet lists them by project (collapsed sections of chips, opened by a search) and hands the picked
// one's URL on; added ones are listed by their short name, with the URL on tap.
import 'package:flutter/services.dart' show LogicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/l10n/gen/app_localizations.dart';
import 'package:gerdtv/screens/guide_settings.dart';
import 'package:gerdtv/services/session.dart';
import 'package:gerdtv/src/rust/api/library.dart';
import 'package:gerdtv/theme.dart';
import 'package:material_ui/material_ui.dart';

import 'support/fake_core.dart';

class _GuideLibrary extends Fake implements Library {
  final sources = <GuideSourceInfo>[
    const GuideSourceInfo(
      id: 0,
      url: '',
      builtin: true,
      lastFetch: 0,
      status: '',
      channels: 0,
      programmes: 0,
      matched: 0,
      offsetHours: 0,
    ),
    const GuideSourceInfo(
      id: 1,
      url: 'https://example.invalid/a.xml',
      builtin: false,
      lastFetch: 0,
      status: '',
      channels: 0,
      programmes: 0,
      matched: 0,
      offsetHours: 0,
    ),
    const GuideSourceInfo(
      id: 2,
      url: 'https://example.invalid/b.xml',
      builtin: false,
      lastFetch: 0,
      status: '',
      channels: 0,
      programmes: 0,
      matched: 0,
      offsetHours: 0,
    ),
    const GuideSourceInfo(
      id: 3,
      url: 'https://example.invalid/c.xml',
      builtin: false,
      lastFetch: 0,
      status: '',
      channels: 0,
      programmes: 0,
      matched: 0,
      offsetHours: 0,
    ),
  ];

  @override
  Future<List<GuideSourceInfo>> guideSources() async => List.of(sources);

  @override
  Future<void> removeGuideSource({required int id}) async {
    sources.removeWhere((s) => s.id == id);
  }
}

const _share = 'https://epgshare01.online/epgshare01/epg_ripper_';

void main() {
  test('presets are distinct files; only Rytec is plain HTTP', () {
    final urls = [
      for (final p in guideProjects)
        for (final f in p.files) p.url(f),
    ];
    expect(urls.toSet().length, urls.length);
    for (final p in guideProjects) {
      for (final f in p.files) {
        expect(f, matches(RegExp(r'^\w+$')), reason: p.name);
        if (p.name != 'Rytec') expect(p.url(f), startsWith('https://'));
      }
    }
    expect(urls, contains('https://free-epg.de/api/epg/at.xml.gz'));
    expect(urls, contains('http://www.xmltvepg.nl/rytecDE_Basic.xz'));
    expect(urls, contains('${_share}BEIN1.xml.gz'));
    // The guide list names a community file by file and project and any other source by its URL.
    expect(guideSourceLabel('${_share}DE1.xml.gz'), 'DE · epgshare01');
    expect(guideSourceLabel('${_share}US2.xml.gz'), 'US 2 · epgshare01');
    expect(
      guideSourceLabel('https://free-epg.de/api/epg/at.xml.gz'),
      'AT · free-epg',
    );
    const own = 'https://example.invalid/guide.xml.gz';
    expect(guideSourceLabel(own), own);
  });

  testWidgets('a source row shows its URL and offset on tap', (tester) async {
    final offsets = <int>[];
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showGuideSourceUrl(
                context,
                '${_share}UK1.xml.gz',
                offsetHours: 1,
                onOffset: offsets.add,
              ),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('UK · epgshare01'), findsOneWidget);
    expect(find.text('${_share}UK1.xml.gz'), findsOneWidget);
    await tester.tap(find.byKey(const Key('guide.source.offset')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('+2 h').last);
    await tester.pumpAndSettle();
    expect(offsets, [2]);
    await tester.tap(find.byKey(const Key('guide.source.close')));
    await tester.pumpAndSettle();
    expect(find.text('UK · epgshare01'), findsNothing);
  });

  testWidgets('the sheet offers what is not added and hands the picked on', (
    tester,
  ) async {
    final picked = <String>[];
    var added = <String>{};
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  pickCommunityGuide(context, picked.add, added: added),
              child: const Text('open'),
            ),
          ),
        ),
      ),
    );
    const search = Key('guide.community.search');
    const de = Key('guide.community.epgshare01.DE1');
    Future<void> open(String query) async {
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(search), query);
      await tester.pumpAndSettle();
    }

    // Without a search: one collapsed section per project, its file count under the name; a tap opens it.
    await open('');
    expect(find.byKey(de), findsNothing);
    final count = guideProjects.first.files.length;
    expect(find.text('$count guides'), findsOneWidget);
    await tester.tap(find.text('epgshare01'));
    await tester.pumpAndSettle();
    expect(find.byKey(de), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    // A search opens the projects with a match.
    await open('de epgshare');
    await tester.tap(find.byKey(de));
    await tester.pumpAndSettle();
    expect(picked, ['${_share}DE1.xml.gz']);
    // Added (or pasted by hand): not offered; its project's heading goes with the last match.
    added = {picked.single};
    await open('de epgshare');
    expect(find.byKey(de), findsNothing);
    expect(find.text('epgshare01'), findsNothing);
    expect(find.text('No more guides to add.'), findsOneWidget);
    await tester.tapAt(const Offset(10, 10));
    await tester.pumpAndSettle();
    // Removed: offered again.
    added = {};
    await open('de epgshare');
    expect(find.byKey(de), findsOneWidget);
  });

  testWidgets(
    'TV: removing a guide source moves focus to next, prev, then nearest control',
    (tester) async {
      useFakeCore();
      final lib = _GuideLibrary();
      final session = Session(appDir: '/nonexistent')..library = lib;
      addTearDown(session.dispose);
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          builder: (context, child) => TvScope(tv: true, child: child!),
          home: Scaffold(body: GuideSources(session: session)),
        ),
      );
      await tester.pumpAndSettle();

      bool focusedIn(Key key) => find
          .descendant(
            of: find.byKey(key),
            matching: find.byWidgetPredicate(
              (w) => w == FocusManager.instance.primaryFocus?.context?.widget,
            ),
          )
          .evaluate()
          .isNotEmpty;

      // Focus source 2's remove button and press OK -> moves to source 3 (next).
      Focus.of(
        tester.element(
          find.descendant(
            of: find.byKey(const Key('guide.source.remove.2')),
            matching: find.byType(Icon),
          ),
        ),
      ).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(focusedIn(const Key('guide.source.remove.3')), isTrue);

      // Remove source 3 (now last) -> moves to source 1 (previous).
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(focusedIn(const Key('guide.source.remove.1')), isTrue);

      // Remove source 1 (last removable) -> moves to nearest control on the page (URL field or Add button).
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(
        focusedIn(const Key('guide.add')) || focusedIn(const Key('guide.url')),
        isTrue,
      );
    },
  );
}
