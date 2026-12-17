# TV redesign (one calm, immersive 10-foot interface)

Started 11:47. Branch `feat/tv-redesign`. Owner decisions: one immersive hero, the whole TV app, an overlay rail,
build it all without checkpoints, the spotlight's room reserved on first load.

## Steps
1. Spotlight flicker fix (all form factors), started 11:47, done 11:52.
2. TV tokens.
3. Overlay rail and frame.
4. Immersive Home.
5. Tiles and rows.
6. Title page on TV.
7. Live TV and guide.
8. Player overlays.
9. Settings and search on TV.
10. Performance check (Shield).
11. Docs and tests.
12. Ship (ready, PR, merge, release).

## Decisions
- Jump in stays (slimmer); the greeting only off the TV; phone and desktop unchanged apart from step 1.
- One TV focus treatment (scale, border, glow) for every tile.
- Names under posters only on focus on the TV; the hero carries title and facts.
