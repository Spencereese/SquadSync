# Beta chat audit (Dec 7, 2026, against ios/main 49e76eb)

Bar: Messenger-level group chat for the friend beta. Read from the code and
tests, not from earlier claims. "Fine" means the code is there and a unit or
simulator UI test already covers it; nothing here is device-proven.

| Area | State | Notes |
| --- | --- | --- |
| Send, fail, retry with the same id, dedupe | Fine | `OutboundSend`, outbox on disk, `testDebugFailSendRetriesIntoOneBubble`, `testFailedSendSaysNotDeliveredThenOneBubbleSaysSent`, `testFailedMessageIsStillThereAfterRelaunch`. |
| Reconnect, catch-up | Fine | `ChatDurability`, `RealtimeResumeTests`, `testBannerClearsAfterRetryOnceTheNetworkIsBack`. |
| History paging and scroll position | Fine | `ChatOlderPaging`, `scrollHold.prepareForPrepend`, `testScrollingUpLoadsOlderMessagesUntilStartOfChat`. |
| Unread divider, jump to latest | Fine; **improved** | Divider and count existed. The pill now names who bumped while their bump is unread. |
| Typing indicators | Fine | 0037 channel, degrades silently without it (`testWithoutTheTypingChannel…`). |
| Reply / quote | Fine; **gap fixed** | Long-press Reply and the quote existed. Tapping the quote did nothing; it now jumps to the original (paging back) and outlines it. Swipe-to-reply is **deferred** (gesture tuning against the scroll view and context menu needs Mac iterations). |
| Long-press menu | Fine | Tapbacks, Reply, Bump, Copy (with "Copied"), Retry, Unsend (own, confirmed). |
| Grouping, timestamps, day separators | Fine | `ChatThread.rows`, `testThreadGroupsBySenderUnderDaySeparators`. A per-message time on tap is **deferred** (group headers already show the time). |
| Link detection | Fine | `ChatLinkDetector`, link cards, in-app Safari. |
| Photo send progress and failure | Fine on the mock | `ChatStatusLine`, `testUploadProgressShowsWhileThePhotosGoUp`, `testAFailedPhotoUpload…`. Never proven against the live bucket. |
| Bump: action, limits, feedback | Fine | One a minute per person, one per message per 10 minutes, no bump of a bump; refusals say why. Now also a success / warning haptic. |
| Bump: receiver side | **Gap fixed** | Someone else's bump looked like any other row. It now lands outlined in the accent for 6 s (value "New bump") with one light haptic, without moving the list; the jump pill names the bumper while you're scrolled up; a push-opened message or bump card is outlined like a bump jump. |
| Bump: push | Not this branch | `sq8-notify-message` builds "Name bumped a message: snippet" and opens the bump (needs 0033 for `kind` in the webhook record). Owned by the ios/push-multi-bundle worker; not touched here. |
| Empty, loading, error states | Fine | `ChatHistoryState`, `testEmptySquadSaysSo`, `testHistoryErrorOffersRetryThenLoads`, `testHistoryLoadingShowsThenMessagesArrive`. |
| Send button | **Gap fixed** | Send was always on. It's now off until there's text (not just spaces) or photos. |
| Keyboard, composer growth | Keyboard fine; growth **deferred** | Interactive dismiss and AX5 keyboard tests exist. The field is single-line (`TextField` without `axis: .vertical`), so long or pasted text scrolls sideways. Fixing it turns the field into a text view for XCUITest, which changes ~17 existing `textFields["Message"]` / `["Add a caption"]` queries; do it as its own slice with a Mac in the loop. |
| Dynamic Type, VoiceOver | Fine | AX5 tests across the chat; new pieces have labels, values, hints and actions. |
| Dark mode | Fine (dark only) | The app forces dark by design; the light palette passes contrast but isn't shipped. |
| Haptics | **Gap fixed** | Only Send tapped. Now: reaction (selection), bump sent (success), bump refused or send failed (warning), someone's bump landed (light tap). |
