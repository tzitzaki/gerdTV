# Apple's own tab bar, Mediathek in the navigation, Settings out of it
Started 22:10.

## Decided (owner)
- iPhone: Apple's real tab bar instead of a glass pane under Material's bar. iPad: Apple's floating tab bar at the top instead of the side menu.
- Android phone: the same look and dragging, drawn by Flutter. Mac, Linux, TV: side menu stays, Mediathek in it, Settings as a gear at its bottom.
- Phones: Settings is a round button at the top right of Home, and in the sections' overflow menu. It opens as a page with Back.
- Premiumize stays an entry of its own while linked (the sixth).
- Extras (shrink on scroll, player strip, tap again to the top, search button): not chosen.

## Steps
1. Native bar in gerdtv_glass → verify: simulator pictures on iPhone and iPad, hit test
2. Shell: sections, Settings page → verify: widget tests
3. Android bar → verify: widget test, Linux picture in phone size
4. TV and desktop menus → verify: screen check
5. Docs, just ready, PR, release
- 22:18 owner: search fields look different in Settings, none in Premiumize, Mediathek must use the same bar: one shared search bar everywhere, streamline the looks.
