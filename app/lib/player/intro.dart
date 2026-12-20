// Skip intro and Skip recap (owner decision: a button, never by itself, so a wrong time can't jump over the story).
// The times come per episode from TheIntroDB and IntroDB (core: segments.rs, Session.segments). For a series they
// don't know, gerdTV learns the intro's end from the user: a jump forward in an episode's first minutes (the seek bar,
// +10 s, the remote's Right held) is taken as skipping the intro, its target is kept for the series (a profile
// setting), and later episodes show Skip intro until shortly before it.
// Debugging: no button means neither service has the episode (or the series has no TMDB id, or Skip times is off in
// Settings) and no jump was learned yet (setting `intro:<series key>`).

import '../src/rust/api/library.dart';

/// The button and the learning only in an episode's first minutes.
const introWindow = Duration(minutes: 10);

/// Where the series' intro ends (seconds), as a profile setting.
String introSetting(String seriesKey) => 'intro:$seriesKey';

/// A jump from [from] to [to] (seconds) that teaches where the intro ends: forward by more than 20 s (playback's own
/// ticks are under a second), not from the very start (a resumed episode jumps there by itself) and within the window.
bool learnsIntro(double from, double to) =>
    from >= 2 && to - from > 20 && to <= introWindow.inSeconds;

/// What the skip button offers: over the recap or the intro, to where (seconds).
typedef SkipOffer = ({bool recap, double to});

/// The offer at [position] (seconds): inside a recap or intro the services know ([times]), until 3 s before its end.
/// Only without a known intro the [learned] end counts, from the episode's start on.
SkipOffer? skipOffer(double position, SegmentsInfo? times, int? learned) {
  SkipOffer? inside(bool recap, int? startMs, int? endMs) {
    if (startMs == null || endMs == null) return null;
    final end = endMs / 1000;
    return position >= startMs / 1000 && position < end - 3
        ? (recap: recap, to: end)
        : null;
  }

  final known =
      inside(true, times?.recapStartMs, times?.recapEndMs) ??
      inside(false, times?.introStartMs, times?.introEndMs);
  if (known != null || times?.introEndMs != null || learned == null) {
    return known;
  }
  return position < learned - 3 && position < introWindow.inSeconds
      ? (recap: false, to: learned.toDouble())
      : null;
}
