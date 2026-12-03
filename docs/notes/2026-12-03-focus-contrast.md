# Focus contrast on the TV

Task started 21:52: extend the accent contrast check to focus, selected and hover states (guide cells, channel lists,
programme sheet, favourite star), fix pairs under WCAG AA, test it.

## Progress
- 21:52 Audit (scheme pairs for all 64 themes): focused running cell 2.98:1, hovered 4.19, focused cell 4.27, the
  player's channel list focused: selected title 3.13, subtitle 3.73. Focus tint changes a cell by only 1.1–1.7:1.
  Pass: guide channel column, the programme sheet's buttons, the favourite star (focus doesn't touch its disc).
- 21:56 Questions to the owner; building the recommendation meanwhile: a ring in the cell's text colour instead of
  the tint, on the guide cells, the guide's channel column and the player's channel list.

## Open questions
- Ring vs other fixes; scope (these widgets or app-wide); the 3:1 focused-vs-unfocused bar; poster tiles under
  reduced motion; merge and release or stop at the draft PR; where long runs go.
