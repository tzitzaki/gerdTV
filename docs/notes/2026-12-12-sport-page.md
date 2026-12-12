# Sport page and gerdtv:// links (in flight)

Started 10:06. Plan: a Sport page from the guide plus free fixture lists, and gerdtv://play links.

## Progress
- 10:07 Step 1/7, measure the guide: done 10:10.
- 10:10 Steps 2–4, core, fixtures, page: committed 10:20 and 10:27 (review fixes 10:27).
- 10:28 Step 5, links: committed with the page; Linux hand-off checked under Xvfb 10:30 (second start forwards and exits 0).
- 10:31 Step 6, docs; next: just ready, draft PR, merge, wrap-up release.

## Measured (the real account's provider guide, next 3 days, counts only)
- 44,410 programmes on 1,862 channels; none has a category, so genre_of finds no sport there (Home's Sport on now stays empty).
- 337 channels have a sport word in their name; 4,798 of their programmes, 1,106 with a pairing "A - B" in the title, 453 more in the description, 195 generic live titles.
- OpenLigaDB 2026 season against the guide (both teams' name or short name within kick-off −45 … +15 min): Bundesliga 5 of 8, 2. Bundesliga 4 of 7, 3. Liga 1 of 9, DEL 0 of 7; every miss had no programme naming either team (not in the guide).
- football-data.org answers an anonymous request with an empty result: it needs the user's token.

## Decisions
- Sport is a programme whose category says so, or one on a channel named like a sport channel, or one whose title matches a fixture.
- OpenLigaDB leagues: bl1, bl2, bl3, dfb, del (official ones; the site also hosts community-made leagues).

- No Sport tile in the TV menu: it lists sections only (the Mediathek lives in Jump in too).
- The screen check skips the Sport page like the Mediathek: it would need the real fixture APIs.
- DEVICE_CHECKS (90/90) and HANDOVER (60/60) are full: the new device checks go to the PR body; the owner picks lines to drop.

## Open questions
- Which seen DEVICE_CHECKS lines can go, so the Sport page and link checks fit?
