# Known issues

## AX5 reactions: main thread hangs in LazyVStack placement

**Status:** fix candidate, awaiting Mac proof (branch `ios/ax5-reactions-hang`).
Not fixed until `testReactionsSitUnderTheBubbleOnItsSideAtLargeText` passes
repeatedly standalone on the Mac. Deferred out of PR #38 to its own slice.

**Symptom.** At the largest accessibility text size (AX5, `-uitest-largeText`),
on the iOS 26.2 simulator (iPhone 17 Pro Max), opening or closing the emoji row
under your own message sometimes hangs the main thread for minutes. In
`testReactionsSitUnderTheBubbleOnItsSideAtLargeText` it shows as a hang at
`tap-add` ("+ did not open the emoji row") or at `tap-take-back`, then
"Timed out while evaluating UI query" or, with the hang watchdog, an abort after
90 s. Roughly 1–3 clean runs in 5 standalone; it usually passes inside the full
suite. Default text size is not affected.

**It predates the Stream SDK.** The test fails the same way on e9a0941, which
has no Stream code.

**Evidence (Mac passes of 35b486f, 64b2b97, e3f3210).**
- `sample` while hung: 5864/5865 samples in one SwiftUI transaction
  (`_UIHostingView.beginTransaction` > `GraphHost.flushTransactions` >
  `AG::Graph::UpdateStack::update`), nested `StackLayout` / `_FlexFrameLayout` /
  `_PaddingLayout` / `_ZStackLayout` sizing up to 334 frames deep, plus
  `LazyStack.measureEstimates`. Almost no app frames.
- Watchdog crash reports (`SquadSync-*.ips`), Thread 0, all the same family:
  `LazyStack.place(subviews:context:cache:in:)` > `ForEachList.applyNodes` >
  `ForEachState.forEachItem` > `_LazyLayout_Subviews.applyNodes` >
  `StackPlacement.place` > `_LazyLayout_Subviews.apply(from:style:to:)`.
  Not a lock or a wait.
- DEBUG `HangProbe` counters are flat for the whole hang: no row body builds,
  no scroll-view KVO, no controller offset sets, no row geometry callbacks, no
  `ChipFlow` calls. No app code runs; SwiftUI is stuck placing the lazy list.
- Logs: `main-stall` "main thread blocked N ms so far" climbs to 150–220 s;
  polls (every 3 s on the mock backend) stop.

**Tried, in PR #38.**
1. 6b38612: the mock poll no longer rewrites unchanged state every 3 s (it
   redrew the whole thread and flashed a spot "Loading" row). Fixed the
   scroll-older stall; not this hang.
2. 64b2b97: `ChipFlow` measures each chip once per update and answers a
   zero-width probe honestly (it claimed a minimum wider than the screen).
   Correct and kept; not this hang (ChipFlow never runs during it).
3. e3f3210: emoji row moved to an overlay over the list so the message row's
   height doesn't change. Did not stop the hang (it still hung at tap-add and
   take-back) and looked wrong; reverted in the next commit.

**Fix candidate (ios/ax5-reactions-hang, not yet proven on the Mac).**
At accessibility sizes the thread's rows sit in a plain `VStack` instead of the
`LazyVStack` (`ChatListStack.isLazy(accessibilitySize:)`, unit tested; the rows
themselves are one shared `chatRows` builder, so both stacks show the same
content). Every hang sample and crash report is inside `LazyStack.place` /
`measureEstimates` with no app code running, and the two app-side causes
already tried (ChipFlow sizing, the row's height change) didn't stop it, so the
remaining suspect is the lazy placement itself: at AX5 a row is often taller
than the screen, the stack's height estimates are far off, and one row growing
by the emoji row leaves it re-placing without settling. A non-lazy stack has
no estimates to reconcile. Cost: at AX sizes every loaded row is laid out (one
page is 50 messages, more as older pages load); only a row or two fits on
screen there, so laziness bought little. Default and non-accessibility sizes
keep the `LazyVStack`, unchanged. If the Mac still hangs with this, the next
step is the minimal LazyVStack repro below, and this change can be reverted.

**Diagnostics that stay (DEBUG only).**
- `MainThreadStallWatch` (category `main-stall`): off-main watchdog; logs every
  second while the main thread is blocked, with `HangProbe` counts.
- `SQ_HANG_ABORT_SECONDS` in the app's environment aborts after that long
  blocked so the simulator writes a crash report. UI tests' `launchChat` sets it
  to 90 s (`hangAbortSeconds`).
- The reactions test prints `[ui-timing] reactions-ax5 <step> <s>s` and fails if
  the app is no longer running after tap-add or take-back (a dead app made a
  "doesn't exist" wait pass once).
- Capture: `xcrun simctl spawn <UDID> log stream --level debug --predicate
  'subsystem == "com.spencereese.squadsync"'`.

**Candidate next steps.**
- (Being tried, see above.) At accessibility sizes, render the thread in a
  non-lazy `VStack` (bounded by the loaded pages), so there is no lazy placement
  to loop. A `List` is the other option if the VStack is too slow.
- Disable animation on the reaction height change (`transaction.disablesAnimations`
  / `.animation(nil, value:)` on the chips and emoji row) so the lazy stack
  doesn't place through an animated height.
- Reserve the chip row's space while the emoji row opens and closes (or keep the
  row's height fixed for the transition) so no row changes height in one update.
- Reduce nesting in the message row (Spacer plus a max-width frame in one
  `HStack`, a flexible frame around a `VStack`, the outer min-height frame).
- Bisect on a minimal LazyVStack repro at AX5 and file a Feedback if it
  reproduces without app code.

## Chat-first round 1 (PR #45)

- Written and tested on Linux only (unit tests through the Foundation harness, SQL and Deno tests). The SwiftUI views, the home model changes and the UI tests have not been compiled on the Mac yet.
- Old app builds read `sq8_read_open_spot`, so once 0028 is live they can show a Game on as a spot call. Its `join_until` is the idle deadline, so it expires on the same clock.
- The spot card, Who's in board and presence strip code is still in the app, unused, for the round 2 cleanup.
- The invite link is a custom scheme (`squadsync://join/CODE`). Some apps don't make it tappable, so the share text includes the code. A universal link needs a domain, an apple-app-site-association file and the Associated Domains entitlement.

## Header test at AX5: the empty composer, not the header (Dec 7, 2026)

`testHeaderIsOneRowAtLargeText` failed on ios/main 49e76eb and PR51 3b38319 with the
chat list at 311.7 pt, under the 349.6 pt (40% of 874) it needs. The pinned area and
the header were not the cause. The message list starts at y=321 and ends at y=633,
but the composer row sits at about y=722–748, with empty space above and below it.

The composer row has `.frame(maxHeight: composerLine * 3)`. `composerLine` is a
`@ScaledMetric` that is about 68 pt at AX5, so the cap is about 206 pt. A frame that
only sets a maximum is flexible, so the VStack gave it the full cap. The row ended up
centred in roughly 200 pt of composer.

Fix (branch ios/large-text-header): at accessibility sizes only, add
`.fixedSize(horizontal: false, vertical: true)` after the cap. The row then takes its
ideal height, still capped at 3 lines, and the list gets back about 150 pt. Default
sizes are unchanged. The header, the pinned card and the Game on button are unchanged.
This has not been compiled or run on a Mac yet.
