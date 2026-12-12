# Sport: follow teams, leagues and words; sport without categories (in flight)

Started 13:41. Owner answers: following shows a Following block at the top of the Sport page and a Home row; teams,
leagues and free-text words can be followed; stored as user data (new table, migration 17), synced like favourites.

## Progress
- 13:42 Step 1/4, small ideas (sport category names, guide stripe and filter without categories, day names across
  DST): committed 13:47.
- 13:48 Step 2/4, follow in the core and API: delegated.
- Next: step 3, the app (Sport page block and menu, Home row, Settings list); step 4, docs, gate, PR, release.

## Decisions
- One genre rule (epg::programme_genre) for Home's on-now rows and the guide's stripe and filter.
- Followed events sit in a Following block at the top of the Sport page, out of the day lists below (no duplicates).
