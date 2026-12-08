# Squad message push

Live on `sfckxrnoiwetmzdycqaa` as version 12 (updated Nov 29, 2026, 8:45 PM CT), with the squad-message, side-thread, Game on, bump, photo and unsend paths. The function does not contain a key. Applying the migration, creating the Firebase apps, and setting the secrets are Spencer's steps.

## What it does

On an insert into `sq8_messages`, it asks `sq8.message_push_targets(squad, sender)` for device tokens. That query keeps current members and drops the sender. A row with `platform = ios` is sent to APNs HTTP/2. Any other platform is sent as one FCM HTTP v1 message:

`POST https://fcm.googleapis.com/v1/projects/<project id>/messages:send`

The project id comes from the service-account JSON. The access token is a JWT signed with that account's private key, Web Crypto, scope `https://www.googleapis.com/auth/firebase.messaging`. The token is cached until a minute before it expires.

The data payload is:

```json
{ "type": "squad_message", "squad_id": "<uuid>", "message_id": "<uuid>" }
```

The same three fields are copied next to `aps` so an iOS tap still has them. Android `collapse_key` and APNs `apns-collapse-id` / `thread-id` are `squad:<squad id>`.

## Side-thread replies

A second Database Webhook, on `public.sq8_thread_messages` INSERT, sends the same function a side-thread reply (a side group or a DM, 0017 and 0024). The function tells the two apart by the webhook body's `table`; a body for `sq8_messages`, or one with no `table`, takes the squad path above exactly as before.

For a reply it asks `sq8_thread_push_targets(thread, sender)` (0026, service role only). That returns the tokens of the people in that side thread who are still in its squad, never the sender, and never a device the sender has also registered. Nobody outside the thread is notified: only thread members can read it. Then `sq8_thread_push_context(thread, sender)` gives the sender's name and the thread's kind and title for the banner. If that read fails the push still goes out with plain wording.

The banner is `Riley in Ranked` (side group) or `Riley · Direct message` (DM), and the body is the reply text, whitespace folded and cut at 140 characters. The data payload is:

```json
{ "type": "thread_message", "squad_id": "<uuid>", "thread_id": "<uuid>", "message_id": "<uuid>" }
```

The same four fields sit next to `aps`. Android `collapse_key` / `tag`, APNs `apns-collapse-id`, and `thread-id` are `thread:<thread id>`, so replies group (and collapse) by side thread, apart from the squad chat. A dead token is dropped the same way as on the squad path. The iOS app opens that side thread over the chat with the reply on screen, and doesn't banner a reply for the side thread that's open.

## Game on

A third Database Webhook, on `public.sq8_spot_calls` INSERT, sends a new Game on (file 0028, `kind = 'game_on'`). A spot-call row that isn't a Game on (an old build's spot call) is acknowledged with nothing sent, and bodies for `sq8_messages` and `sq8_thread_messages` take their paths exactly as before. Only INSERT fires it: joins, Ready and End don't push.

It reuses `sq8_message_push_targets(squad, starter)` (0012), so everyone in the group with a token except the starter gets it, then `sq8_game_on_push_context(call_id)` (0028, service role only) for the starter's name, the game and how many more they need. The banner is `Alex's on Warzone, need 1`. The data payload is:

```json
{ "type": "game_on", "squad_id": "<uuid>", "call_id": "<uuid>" }
```

The app opens the group chat with the card pinned. Tests: `gameon_test.ts`.

If FCM answers `UNREGISTERED` or `INVALID_ARGUMENT`, the function calls `sq8_drop_device_token` with the service role and deletes that token. It does not trust a client-supplied recipient list.

The `x-sq8-webhook-secret` header is checked first. A request without the right value (or any request while `SQ8_PUSH_WEBHOOK_SECRET` is unset) gets a 401 `unauthorized` and nothing else: no secret names, no body read. After that, the webhook secret, `SUPABASE_URL`, and `SUPABASE_SERVICE_ROLE_KEY` are required. If both the FCM service account and the APNs key are missing, the function returns `notifications off` and sends nothing. If only one sender is configured, the other platform is counted as `skipped`.

### Response and refused sends

The response is `{ ok, sent, dropped, skipped, failed, failures, apns }`. `dropped` is a dead token removed: APNs 410 (`Unregistered`), or FCM `UNREGISTERED` / `INVALID_ARGUMENT`. That cleanup is unchanged. Any other refusal is counted in `failed`, and `failures` lists up to 20 of them as `{ platform, status, reason, token }`, for example `{ "platform": "ios", "status": 400, "reason": "BadDeviceToken", "token": "…7e8f9f" }`. A send with no HTTP answer at all is status `0` with reason `network: <error name>`. Each one is also logged with `console.warn` (`sq8-notify-message push failed platform=… status=… reason=… token=…`), visible in the function's logs. The token is only ever its last six characters, in the log and in the response. A refused token is not dropped: a `BadDeviceToken` can also mean a sandbox token sent to production (or the reverse), so `APNS_SANDBOX` is the first thing to check.

## Secrets Spencer provides

Set these as Supabase function secrets. Do not commit them and do not paste them into the repo.

| Name | Where it comes from |
| --- | --- |
| `SQ8_PUSH_WEBHOOK_SECRET` | A long random string Spencer invents. The same value is the webhook header below. |
| `FCM_SERVICE_ACCOUNT_JSON` | The raw JSON of a Google service account whose key can call the FCM HTTP v1 API. The file has `project_id`, `client_email`, and `private_key`. |
| `SUPABASE_URL` | Already injected for hosted functions. Do not copy it into git. |
| `SUPABASE_SERVICE_ROLE_KEY` | Already injected for hosted functions. This is the bypass-RLS key. Do not copy it into git. |

There is no `FCM_SERVER_KEY`. The legacy `https://fcm.googleapis.com/fcm/send` endpoint is not used.

iOS now registers the raw APNs device token, not an FCM token. `platform = ios` rows are sent with APNs HTTP/2 from this function. Android rows still use FCM. A raw APNs token will not work if it is sent only through FCM.

The `.p8` is a human gate. It is not in this repo.

| Name | Where it comes from |
| --- | --- |
| `APNS_KEY_P8` | The PEM text of the Apple Push Notifications key. Spencer uploads it as a Supabase secret. Do not commit the file. |
| `APNS_KEY_ID` | The Key ID from Apple Developer → Keys. |
| `APNS_TEAM_ID` | The Apple team id. |
| `APNS_BUNDLE_ID` | `com.spencereese.squadsync`. |
| `APNS_SANDBOX` | `true` for development builds. Set `false` only for a production push environment. |

Until those four APNs values exist, iOS tokens are skipped and the response says `apns: "key missing"`. The function still sends Android tokens when the FCM service account exists.

iOS delivery through Firebase, if you ever switch back to FCM tokens, also needs an APNs auth key uploaded to Firebase, not to this repo:

- Apple Developer → Keys → Apple Push Notifications service (APNs), a `.p8` file.
- Key ID, and Team ID `K4ZTXPQ8J9`.
- Bundle id `com.spencereese.squadsync`.
- Firebase → Project settings → Cloud Messaging → Apple app → upload the `.p8`.

Android needs `google-services.json`. iOS needs `GoogleService-Info.plist`. Both stay out of git, and `lib/firebase_options.dart` stays out of git. Without those files the app says "Notifications off: not set up yet" and does not call `sq8_register_device_token`.

## Console steps

1. Apply `supabase/migrations/20261110_0012_device_tokens.sql` on the project. It is not applied by this agent.
2. In Firebase, create the project. Add the iOS app and the Android app with bundle id `com.spencereese.squadsync`. Download `GoogleService-Info.plist` and `google-services.json` onto the build machine only. Run `flutterfire configure` there if you want `firebase_options.dart`. Do not commit any of those three files.
3. Apple Developer → Keys → create the APNs `.p8`. Note the Key ID and Team ID `K4ZTXPQ8J9`. Do not commit the `.p8`. Set `APNS_KEY_P8`, `APNS_KEY_ID`, `APNS_TEAM_ID` (`K4ZTXPQ8J9`), and `APNS_BUNDLE_ID` (`com.spencereese.squadsync`) as function secrets. Leave `APNS_SANDBOX` unset or `true` until a production push environment exists. On the Mac, turn on Push Notifications for `com.spencereese.squadsync` and point the signed build at `app/SquadSync/SquadSync.entitlements`. That file is in the repo and is not attached to the unsigned Debug and Release configs.
4. Google Cloud → the Firebase project → IAM → create a service account that can send FCM (role "Firebase Cloud Messaging API Admin", or a key allowed to call `https://www.googleapis.com/auth/firebase.messaging`). Create a JSON key. Enable the Firebase Cloud Messaging API for the project.
5. From a machine that is already logged into the Supabase CLI, set the secrets without echoing them: `supabase secrets set SQ8_PUSH_WEBHOOK_SECRET=...`, the four `APNS_*` values, and, for Android, `supabase secrets set FCM_SERVICE_ACCOUNT_JSON="$(cat the-service-account.json)"`. The JSON and the `.p8` text are secret values, not files in git.
6. Deploy only when those secrets exist: `supabase functions deploy sq8-notify-message --no-verify-jwt`. The webhook is authenticated by `SQ8_PUSH_WEBHOOK_SECRET`, not by a user JWT.
7. In the Supabase dashboard, add a Database Webhook on `public.sq8_messages` INSERT. Point it at the function URL. Header: `x-sq8-webhook-secret: <the same secret>`.
   For side-thread replies: apply `20261126_0026_thread_push_targets.sql`, redeploy the function, and add a second Database Webhook on `public.sq8_thread_messages` INSERT to the same URL with the same header.
   For Game on: apply `20261126_0027_spot_reconcile.sql` and `20261126_0028_game_on.sql`, redeploy the function (`--no-verify-jwt` as above), and add a third Database Webhook on `public.sq8_spot_calls` INSERT to the same URL with the same header. None of this is done; each step needs Spencer's yes.
8. The iOS app asks for notification permission after the person is signed in and has a squad, not on first launch. It registers the APNs device token and calls `sq8_register_device_token`. A changed token unregisters the previous one and then registers the new one. Sign-out calls `sq8_unregister_device_token`. A tap opens that squad's chat when `type` is `squad_message`, or the squad card when `type` is `squad`. A squad the person is not in says "You're not in that squad." Android still needs `google-services.json` on the build machine if you send through FCM. Do not commit it.

## Spot nudges, design only

Do not build this until file 12 is applied and `sq8-notify-message` is deployed with FCM. No table, function, or client change belongs to this note.

When someone calls a spot (`sq8_spot_calls` insert, status `open`), notify the members of that squad who are not starters and who have no RSVP row yet. The caller is not notified. A starter is already in, so they are not notified. A member who has already answered in or out is not notified. Send once, at the moment the call is created. Do not send again for an RSVP, a lock, an end, or a cancel. The payload type is `spot_call`, with `squad_id` and the call id, on the same FCM HTTP v1 path as a squad message.

## Tests

`deno test --allow-env --allow-read supabase/functions/sq8-notify-message` runs `apns_test.ts`, `fcm_test.ts`, `auth_test.ts`, `thread_test.ts`, `bump_test.ts`, `photo_test.ts`, and `handler_test.ts`. `auth_test.ts` drives the real handler with no header and with every secret unset, and expects a 401. `handler_test.ts` drives the real handler with `fetch` stubbed and throwaway keys: a squad message still asks `sq8_message_push_targets` and sends the old payload; a side-thread reply asks `sq8_thread_push_targets`, then the context, and sends by thread to APNs and FCM.

## Bumps (live: 0032/0033, function v12)

A bump is a `sq8_messages` row with `kind = 'bump'` (migration 0032). It arrives on the existing `sq8_messages_push` webhook; migration 0033 adds `kind` and `bump_of_id` to that webhook's record. When the record says `kind: "bump"`, the function asks `sq8_message_push_targets` as for any message (everyone else in the squad), then `sq8_bump_push_context(message)` for the bumper's name and the original's text, and sends the title "<bumper> bumped a message" with a body that previews the original ("<original sender>: <snippet>", snippet at most 100 characters). The original sender's name and an unsent flag come from proposed 0040 (not applied); until it's applied the body is the preview alone, and an unsent original is still shown as "Message unsent" because 0036 writes that into its body. A photo original is quoted as "Photo" (0035). If there's no preview the body says "Open the chat to see it". Not deployed. The tap data is the plain squad-message shape (`type: squad_message`, `squad_id`, `message_id` = the bump), so a tap opens the chat at the bump card. If the context read fails the banner says "Someone bumped a message". A record without `kind` (the webhook before 0033) or with `kind: "text"` keeps the old "New message" path and asks nothing extra. Deploy order: 0032, then 0033 and this build together; none of it is live until Spencer says yes.

## Photos (live: 0034/0035, function v12)

A photo is a `sq8_messages` row with `kind = 'photo'` and `attachments` (migrations 0034 and 0035). It arrives on the existing `sq8_messages_push` webhook, which carries `kind` once 0033 is applied. When the record says `kind: "photo"`, the function asks `sq8_message_push_targets` as for any message (everyone else in the squad), then `sq8_photo_push_context(message)` for the sender's name, the caption and the photo count, and sends "Alex sent a photo", "Alex sent 3 photos", or either with ": <caption>" (title SquadSync, caption at most 100 characters). The photo itself is never in the push. The tap data is the plain squad-message shape (`type: squad_message`, `squad_id`, `message_id`), so a tap opens the chat at the photo. If the context read fails the banner says "Someone sent a photo". Without 0033 the record has no `kind` and a photo pushes as the old "New message" banner (its body is the caption or "📷 Photo"). Deploy order was 0032, 0033, 0034, 0035, then this build; all of it is live now (migrations recorded live, function v12).

## Unsend (live: 0036, function v12)

Unsending (0036's `sq8_unsend_message`) is an UPDATE of the message row, and it never pushes. The `sq8_messages_push` trigger is AFTER INSERT only, so an unsend never reaches this function. As a second line of defence, the squad path also answers `{ ok: true, sent: 0, reason: "not a new message" }` without reading targets or calling APNs/FCM when the body's `type` is anything but `INSERT`, or when the record has a `deleted_at` (`unsend.ts`; tests in `unsend_test.ts` and `handler_test.ts`). A body with no `type` is still treated as an INSERT, as before. This is in live v12, and the trigger already keeps unsends quiet.

## More than one app bundle (proposed 0039, not applied, not deployed)

The TestFlight build is SquadPulse, bundle id `com.example.codSquadApp`; the repo's bundle id is `com.spencereese.squadsync`. APNs refuses a push whose `apns-topic` isn't the bundle id of the app that got the device token (`400 DeviceTokenNotForTopic`). This build sends each iOS token with the bundle id that app recorded when it registered the token (`sq8_device_tokens.bundle_id`, returned by the push target lists), when that bundle is one of `com.spencereese.squadsync` or `com.example.codSquadApp`. A token with no recorded bundle, an unknown bundle, or a server without 0039 keeps `APNS_BUNDLE_ID`, as before. No new secret. Both apps must be on the same Apple team as the `.p8` (K4ZTXPQ8J9), and each App ID needs Push Notifications.

Sandbox versus production is per token too (same proposed 0039). The app records `sandbox` or `production` with its token (`sq8_device_tokens.apns_environment`, returned by the push target lists). It reads `aps-environment` from its embedded provisioning profile (`development` means sandbox, `production` means production); with no profile, as on the simulator, a DEBUG build is sandbox and a Release build is production. The function sends a token with a recorded environment to that host. A token with no record keeps the global `APNS_SANDBOX` setting (sandbox unless `false`). If APNs answers `400 BadDeviceToken`, which can mean the token belongs to the other environment, the function retries that one token once on the other host. A refused send delivered nothing, so this can't show a notification twice, and a 410 on the retry still drops the token. The retry is logged as `sq8-notify-message apns retry other host from=… to=… outcome=… status=…`, with no token and no text.
