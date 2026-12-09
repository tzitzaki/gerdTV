# Playful overhaul (task note, deleted in the PR that finishes it)

Started 10:53.

## Steps
1. Branch and note: 10:53.
2. Font (Nunito, OFL).
3. Colour tokens: section gradients, monogram hues.
4. Compact density everywhere.
5. Guide one line per row.
6. Monogram logos and poster placeholders.
7. Lively motion.
8. Home as a hub.
9. Update check at start and hourly.
10. Docs.
11. Wrap-up and release.

## Decisions
- Owner: playful colour, one rounded font everywhere, lively motion, Home hub everywhere, compact everywhere incl. TV and Settings, guide one line with smaller font, updates at start then hourly.

## Progress
- 2 done 10:56 (Nunito variable, 277 KB; FontWeight moves its axis, measured; static instancing was blocked as running downloaded code, not needed).
- 3 done 10:59 (Section enum + SectionScope + sectionWash; rail/bar indicator and TV menu in the section colour; monogram palette, all AA).
- 4 done 11:01 (density compact everywhere, ListTile min padding 4; compact rows 32 px, list rows 60 px with now · next on one line; player list 52 px; settings cards 40 px headers, 4 px gaps).
- 11:01 step 5 guide one line: rows 28 px from the text style (textScaler), one-line titles and names, logos 24 px, running cell in the section colour with white ink. No pulsing now-line: a repeating animation never settles (pumpAndSettle in every guide test) and redraws the grid each frame on the TV box.
- 11:04 step 6 monograms: `Logo.item` (one constructor for every item picture) shows clean initials on the name's colour while there is no logo or poster; posters show initials on a gradient, not the title (their caption already shows it).
- 11:05 owner added the two "later" ideas to this session: theme presets for the section colours (Settings → Appearance) and haptic ticks on phones when zapping. New steps 9a and 9b, after the updater.
- 11:07 step 7 Lively: `Entrance` (first 12 items of every list fade and slide in, 30 ms apart, 200 ms each), lifted tiles glow in the section colour, `EmptyState` (popping icon in the section colour) replaces the bare empty texts. Tiles already zoomed (1.05/1.1 on TV); rows don't zoom (they would overlap their neighbours). The rail and bar indicators already animate (Material 3).
- 11:09 step 8 Home hub: Jump in on every form factor (TV, Guide, Movies, Series in their section gradients, a smaller tile off the TV), Surprise me as the row's last tile (a random movie or series), Recently added (10 newest movies + 10 newest series, posters) as the last row, greeting in a heavy headline. `sectionOf(ShellPage, guide:)` is the one page→colour map (shell and Jump in).
- 11:12 step 9 updater: first check after 5 s, then hourly, and on resume when the last round is ≥ 1 h old (wall clock, injectable for the test); `Updater.dispose()` now stops the timers and the lifecycle listener (Session.dispose calls it).
- 11:15 step 9a section presets: `SectionPreset` (Playful, Ocean, Calm) in Settings → Appearance (TvChoice like Theme), stored as app setting `theme_sections` and synced (core SYNCED_APP_SETTINGS); carried by a ThemeExtension, read through `sectionGradient`/`sectionColour`. Calm is one slate for all, near the old look.
- 11:18 step 9b haptics: `HapticFeedback.selectionClick()` in the player's `_switchTo` (every zap path). No widget test pumps PlayerScreen (media_kit), so it goes to DEVICE_CHECKS (phone: a tick per zap).
- 11:18 step 10 docs: DESIGN (playful colour, monograms, compact everywhere, guide rows, motion, haptics), DECISIONS (look line, density, updates, Home hub), SPEC (Home, Updates, guide grid, Appearance), DEVICE_CHECKS (folded into existing lines).
- 11:24 diff review (agy): fixed Entrance running tickers for items past the first screenful, guide row height scaling (scale the font, then the line height; 24 px floor for the logo), the player's channel rows growing with the text size, Updater.dispose clearing its fields. Rejected: subtitle "empty line" (already guarded), Home's Surprise `library!` (Home only exists with a library, as the existing button), Jump in height at huge text sizes (as before on TV).
