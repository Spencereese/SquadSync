# sq8-voice-token (NOT DEPLOYED)

Mints a short-lived LiveKit **access token** for the caller's group voice room.
Deploying it needs Spencer's yes; nothing in this PR deploys it.

## Request

`POST /functions/v1/sq8-voice-token` with the signed-in user's Supabase access token
(`Authorization: Bearer <jwt>`, `apikey: <anon key>`) and body `{"squad_id": "<uuid>"}`.

## Answers

| Status | Body | When |
|---|---|---|
| 200 | `{ok:true, url, token, room:"sq8-<squad uuid>", identity, expires_at}` | caller is in the group |
| 400 | `{ok:false, reason:"bad_squad_id"}` | `squad_id` missing or not a uuid |
| 401 | `{ok:false, reason:"signed_out"}` | no bearer, or Supabase Auth rejects it |
| 403 | `{ok:false, reason:"not_a_member"}` | no `sq8_squad_members` row for (squad, caller) |
| 405 | `{ok:false, reason:"method_not_allowed"}` | not POST |
| 502 | `{ok:false, reason:"membership_unreadable"}` | the membership read failed |
| 503 | `{ok:false, reason:"voice_not_configured"}` | `LIVEKIT_URL`, `LIVEKIT_API_KEY` or `LIVEKIT_API_SECRET` unset |

The app treats 404 (function not deployed) and 503 the same: "Voice isn't set up yet".

## How it checks

1. `GET /auth/v1/user` with the caller's token: the user id (no token parsing here).
2. Secrets present, else 503 (checked before any database read).
3. `GET /rest/v1/sq8_squad_members?squad_id=eq.X&user_id=eq.<caller>` **with the caller's
   own token**, so row level security (`sq8_members_select`, `sq8.is_member`) decides.
   No service role key is used.
4. Optional `GET /rest/v1/sq8_profiles?id=eq.<caller>&select=display_name` with the
   caller's token. A failed or blank name is omitted; join still succeeds.
5. HS256 JWT signed with `LIVEKIT_API_SECRET`:
   `{iss: LIVEKIT_API_KEY, sub: <lowercase user uuid>, name?, nbf: now-30s, iat: now-30s,
   exp: now+60min, video: {roomJoin:true, room:"sq8-<squad>", canPublish:true,
   canSubscribe:true, canPublishData:false, canPublishSources:["microphone"]}}`.
   The grant is audio-only: microphone publish, subscribe, no data, no camera.

The secret is never returned or logged. `url` is the LiveKit server (`wss://…`).

## Secrets

`LIVEKIT_URL`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET` (Supabase function secrets).
`SUPABASE_URL` and `SUPABASE_ANON_KEY` are provided by the platform.

## Deploy (only after Spencer's yes)

Files: `index.ts`, `voice.ts`. Entrypoint `index.ts`. `verify_jwt` may stay on (the
function also checks the session itself).

## Tests

```
deno test --allow-env supabase/functions/sq8-voice-token
```
