// New, because nothing owns the sleep timer (owner decision): playback stops the chosen minutes after it was set,
// setting it again starts over, Off or Stop (Session.stopPlayback cancels it) ends it without stopping anything.
import 'package:flutter_test/flutter_test.dart';
import 'package:gerdtv/player/sleep_timer.dart';

void main() {
  testWidgets('stops after the chosen minutes, once', (tester) async {
    var stops = 0;
    final t = SleepTimer(() => stops++);
    t.set(15);
    expect(t.minutes, 15);
    expect(t.at.value, isNotNull);
    await tester.pump(const Duration(minutes: 14));
    expect(stops, 0);
    // Set again: from now, not from the first time.
    t.set(15);
    await tester.pump(const Duration(minutes: 14));
    expect(stops, 0);
    await tester.pump(const Duration(minutes: 1));
    expect(stops, 1);
    expect((t.minutes, t.at.value), (0, null), reason: 'off once it fired');
    await tester.pump(const Duration(minutes: 90));
    expect(stops, 1);
  });

  testWidgets('Off and a cancel (Stop) end it without stopping', (
    tester,
  ) async {
    var stops = 0;
    final t = SleepTimer(() => stops++);
    t.set(30);
    t.set(0);
    expect(t.at.value, isNull);
    t.set(30);
    t.cancel();
    await tester.pump(const Duration(minutes: 31));
    expect(stops, 0);
  });
}
