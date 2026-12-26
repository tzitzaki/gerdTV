# Native glass, autoplay in the Mediathek, audit (started 16:20)

Owner's answers: iOS 26+: Apple's glass on the capsule, the round player/trailer buttons, sheets and dialogs; Mac: Apple's
glass now; the native-and-performant rule for all projects (done, dotfiles) plus an audit of this app now (list only, build
nothing from it without an OK); a temporary simulator screenshot workflow (removed before the merge); Flutter 3.50.4.

Plan
1. Flutter 3.50.4 → analyze and tests green.
2. Autoplay of the next Mediathek episode → tests.
3. Audit → list for the owner.
4. Native glass: overlay views for capsule and buttons, platform view behind sheets and dialogs → tests, screenshots by CI.
5. Docs, `just ready`, wrap-up, release.
