# TV seek bar and watch marks

Task start 22:46. Owner: on Android TV a movie or episode can't be seeked (10 s per press, the seek bar out of the
remote's reach); cloud (Premiumize) files need a watched mark and the time they were left at.

## Decisions (owner, up front)
- A focusable seek bar in the remote's controls, focused first; Left/Right scrub with growing steps, one jump after
  the keys rest. Left/Right on the bare picture bring it up and scrub the same way.
- Marks in the shared tile, for every movie and episode: a check badge when watched, the progress bar wherever a
  started item shows, "Stopped at 42:10"; a cloud series counts its watched episodes. Folders and episode lists too.

## Progress
- 22:50 Step 1+2 scrub helper (player/scrub.dart) and the seek bar in RemoteControls.
- 23:02 Step 3+4 resume data and marks committed; docs updated. Next: integration screen check (TV), branch review, just ready, PR.
