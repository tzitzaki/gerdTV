// refresh.dart's two rules: a page is built again for a value it reads, not for every notice of the session; a clock
// stands still while nobody can see it and is right again at once.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/refresh.dart';

class _Source extends ChangeNotifier {
  int shown = 0;
  void say() => notifyListeners();
}

void main() {
  testWidgets('only a changed value builds again', (tester) async {
    final source = _Source();
    addTearDown(source.dispose);
    var builds = 0;
    await tester.pumpWidget(
      Watch(
        listenable: source,
        value: () => (source.shown, 'fixed'),
        builder: (_, of) {
          builds++;
          return Text('${of.$1}', textDirection: TextDirection.ltr);
        },
      ),
    );
    source.say();
    await tester.pump();
    expect(builds, 1, reason: 'the same values');
    source
      ..shown = 7
      ..say();
    await tester.pump();
    expect(builds, 2);
    expect(find.text('7'), findsOneWidget);
  });

  testWidgets('the clock stands still while hidden', (tester) async {
    var ticks = 0;
    final ticker = VisibleTicker(const Duration(minutes: 1), () => ticks++);
    void state(AppLifecycleState s) =>
        tester.binding.handleAppLifecycleStateChanged(s);
    addTearDown(() => state(AppLifecycleState.resumed));
    await tester.pump(const Duration(minutes: 1));
    expect(ticks, 1);
    state(AppLifecycleState.inactive);
    await tester.pump(const Duration(minutes: 1));
    expect(ticks, 2, reason: 'without the focus, but in sight');
    state(AppLifecycleState.hidden);
    await tester.pump(const Duration(hours: 1));
    expect(ticks, 2);
    state(AppLifecycleState.inactive);
    expect(ticks, 3, reason: 'right at once');
    await tester.pump(const Duration(minutes: 1));
    expect(ticks, 4);
    ticker.cancel();
    await tester.pump(const Duration(minutes: 5));
    expect(ticks, 4);
  });
}
