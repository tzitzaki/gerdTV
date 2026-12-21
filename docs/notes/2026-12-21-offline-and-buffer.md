# Offline downloads, growing film buffer, player menus

Task start 04:03. Branch `feat/offline-and-buffer`, one PR, one release.

## Decisions (owner)
- A click outside a player menu or the channel list only closes it.
- The film cache reads ahead on disk over the one provider connection; limit 4 GB (TV 1 GB), adjustable in Settings, never over a quarter of the free space.
- Downloads: movies, episodes, seasons, "keep the next 3 unwatched", catch-up programmes, copies between paired devices.
- One connection: playing pauses a download; the title being downloaded plays from its own download. Recordings go first.
- iPhone and iPad download through the system's background session. Wi-Fi only by default, with a switch.
- A download goes once it is watched (after it was downloaded). Downloads stay on their device, never synced.
- A Downloads page from Home, a mark on tiles, an offline state, picture, plot and online subtitles kept with a download, free space checked first.

## Measured
- The provider answers byte ranges (206, exact bytes on resume) and frees its one connection at once.

## Steps
1. Bug fixes and click outside.
2. Core: read-ahead, downloads, table, bridge.
3. App: downloads service, pages, settings, offline state, seek bar.
4. Native: free space, metered network, iOS background session, Android service.
5. Copies between devices.
6. Checks (`just ready`), docs, PR, release.
