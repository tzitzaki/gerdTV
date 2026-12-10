# Trailer controls and media hub

Task start 11:36. Plan: trailer mute/replay (remembered sound per device), My list, cast & crew pages, collections, Home spotlight.

## Progress
- 11:36 Step 1 (trailer controls) started; done 11:41.
- 11:42 Step 2 (My list) started; done 11:49.
- 11:49 Step 3 (cast & crew) started; done 11:53.
- 11:53 Step 4 (collections) started; done 11:58.
- 11:58 Step 5 (Home spotlight) started; unit tests green 12:03, integration running.

## Decisions
- The trailer sound choice is per device (app setting, not synced); the mute toggle is the setting.
- A trailer starts muted while a stream plays in the now-playing bar.

- The collection row leaves out the movie it is on (no current-part marker needed); TMDB's name is its label.
- PersonScreen lives in browse_screen.dart beside the rows (it opens items with openItem).

## Open questions
- None.
