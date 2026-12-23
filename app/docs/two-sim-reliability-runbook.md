# Two-simulator reliability pass (Mac mini)

Live pass of the same ten scenarios as `TwoClientReliabilityTests`. This machine
cannot run the iOS simulator. Use existing test accounts only. Do not create
accounts, write SQL, or change Auth.

Accounts already used by `scripts/live/run-live.sh`:

- Simulator A: Grok Test (owner)
- Simulator B: Grok Test 2 (member)

Both stay signed in. Launch with `-backend live`. Keep the 6-digit email OTP if
a session has ended; do not invent a new sign-in path.

## Before the run

1. Check out the reliability branch on the Mac mini. Build the Debug simulator
   app the same way as `app/README.md`.
2. Boot two simulators (A and B). Confirm each opens the same group chat.
3. Create a log folder, for example `logs/reliability-<timestamp>/`.
4. Start a log stream on each simulator:

```bash
xcrun simctl spawn "$SIM_A" log stream --level debug \
  --predicate 'subsystem == "com.spencereese.squadsync"' \
  > logs/reliability/applog-A.txt &
xcrun simctl spawn "$SIM_B" log stream --level debug \
  --predicate 'subsystem == "com.spencereese.squadsync"' \
  > logs/reliability/applog-B.txt &
```

5. Screenshot after every step (`xcrun simctl io <UDID> screenshot <file>.png`).
   Record a short screen capture when a state is easy to miss (Sending…,
   Not delivered, unread divider, Game on seats).

Existing live harness: `scripts/live/run-live.sh` and `scripts/live/LiveTwoSim.swift`.
This runbook is the manual interruption pass; it does not replace that script.

## Cut and restore connectivity on one simulator

The Debug build can fake offline without host Network Link Conditioner:

1. Launch the target simulator with `-SQ8NetworkFault` (starts online) or
   `-SQ8NetworkFault offline`.
2. On the chat screen, use the network toggle the flag arms. Offline makes
   HTTP fail the way a phone with no signal does.
3. Toggle back online to restore. Confirm the connection banner clears after a
   successful send, poll, or foreground reload.

If the flag is not available, use Simulator's Network Link Conditioner profile
**100% Loss** on that one simulator only, then switch it back to **None**.
Do not put the Mac itself offline.

## Kill and relaunch

```bash
xcrun simctl terminate "$SIM_B" com.spencereese.squadsync
xcrun simctl launch "$SIM_B" com.spencereese.squadsync -backend live
```

Background without killing: Simulator menu **Device → Home**, wait, then tap
the app icon. That is the background/foreground path, not a kill.

## Evidence to capture

For every scenario keep:

- UTC timestamp
- which simulator acted
- screenshots of both chats after the action and after reconnect
- whether the bubble says Sending…, Not delivered, or neither (sent)
- message count for that body (must be 1 on both clients)
- unread divider / jump-pill count
- Game on seat names
- photos gallery count vs photo bubbles in the chat
- the opened message id after a push tap
- applog excerpts for `chat-open`, `poll`, and send failures

## Scenarios

Use a unique body per run, for example `R-<HHmmss>-1`.

### 1. Send while offline, then reconnect

1. Cut B's network.
2. B sends `R-offline`.
3. Expect: B still shows the bubble as Sending… or Not delivered. A does not
   show it.
4. Restore B's network. Retry if it says Not delivered.
5. Expect: exactly one bubble on A and B, marked sent. Screenshot both.

### 2. Retry the same id; late or duplicated echo

1. Fail one send on B (`-debug-fail-sends 1` on a mock launch, or offline then
   restore on live).
2. Tap Retry.
3. Expect: one bubble, same place, now sent. A also shows one.
4. Leave both chats open for 10 s so a late poll/echo can arrive. Count stays 1.

### 3. Kill or background during send

1. On B, send `R-kill` and immediately terminate the app (or Home, for
   background).
2. Relaunch B.
3. Expect: the message is either sent once, or still there as Not delivered
   with Retry. It is not missing and not doubled.
4. If Not delivered, Retry. Both clients end with one sent bubble.

### 4. Other client backgrounded while messages arrive

1. Leave B at the bottom of the chat, then Home (do not terminate).
2. A sends three messages.
3. Bring B back.
4. Expect: B shows all three, in order, with no hole.
   - Jump pill (`jump-to-latest`): hidden while B is pinned to the bottom.
     It appears only after B scrolls up.
   - Unread count: 3 until B is at the bottom and catch-up marks them read,
     then 0. Scrolled-up catch-up does not mark them read.
   - Unread divider (`unread-divider`): settled once on the chat's first load
     and cleared when you send. Returning from Home does not reopen it for
     messages that arrived while the same chat stayed open. `divider=none`
     on this path is the current behavior, not a missed backfill.

To see the jump pill and a leftover unread count, scroll B up before Home,
then bring B back without jumping to the latest.

November hypothesis to re-check: a foreground send on A while B is backgrounded
must reach Sent on A without waiting for B, and B must backfill on return.

### 5. Reactions while offline or reconnecting

1. Home or offline B.
2. A adds a tapback, then removes it.
3. Restore B.
4. Expect: both chips match. No leftover chip on only one phone.

### 6. Bump while the other client is offline

1. Offline or Home B.
2. A bumps a message.
3. Restore B.
4. Expect: one bump card on both. Reconnect does not add a second card.

### 7. Photo send interrupted

1. Start a photo send on B. Cut the network mid-upload, or background the app.
2. Expect: Not delivered and Retry, or a completed photo. Not a silent drop.
3. Retry. Expect one photo bubble. Open the shared photos gallery: the same
   photo is there, once.
4. Repeat with a download interrupt: open a photo on B while offline, then
   restore and retry the load. The chat still has one bubble.

### 8. Game on while one client reconnects

1. A starts Game on.
2. Home or offline B, then bring B back and Join.
3. Expect: both cards show the same seats. No second card for the same start.

### 9. Chat push opens the exact chat or message

Needs the human push gates in `app/docs/push-device-test.md`. If push is not
deliverable, record **not yet proven** and use the DEBUG stand-in:

```bash
xcrun simctl launch "$SIM_B" com.spencereese.squadsync -backend live \
  -debug-push-open '{"type":"squad_message","squad_id":"<squad>","message_id":"<message>"}'
```

Cold: terminate B first. Warm: leave the chat open, then
`-debug-push-open-after 3` with the same JSON.

Expect: B opens that group and that message, not a different chat.

### 10. Session restore after relaunch

1. Confirm B is signed in and in the group chat.
2. Terminate and relaunch B with `-backend live` (no mock flags).
3. Expect: still signed in, same group, same recent messages. No OTP screen
   unless the saved session actually ended.

## After the run

Stop the log streams. Keep screenshots, notes, and logs together. Mark each
scenario proven pass, proven fail, or not yet proven. Do not merge from this
pass alone.
