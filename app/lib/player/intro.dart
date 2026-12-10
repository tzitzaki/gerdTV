// Skip intro (owner request): no service knows where a series' intro ends, so gerdTV learns it from the user. A jump
// forward in an episode's first minutes (the seek bar, +10 s, the remote's Right held) is taken as skipping the intro:
// its target is kept for the series (a profile setting), and later episodes show Skip intro until shortly before it.
// Debugging: no button means no jump was learned for that series yet (setting `intro:<series key>`), or the episode
// is past the window.

/// The button and the learning only in an episode's first minutes.
const introWindow = Duration(minutes: 10);

/// Where the series' intro ends (seconds), as a profile setting.
String introSetting(String seriesKey) => 'intro:$seriesKey';

/// A jump from [from] to [to] (seconds) that teaches where the intro ends: forward by more than 20 s (playback's own
/// ticks are under a second), not from the very start (a resumed episode jumps there by itself) and within the window.
bool learnsIntro(double from, double to) =>
    from >= 2 && to - from > 20 && to <= introWindow.inSeconds;

/// Whether Skip intro shows at [position] for a learned [end]: until 3 s before it.
bool showsSkipIntro(double position, int? end) =>
    end != null && position < end - 3 && position < introWindow.inSeconds;
