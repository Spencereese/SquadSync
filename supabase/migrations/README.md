# Migrations

## Status on project `sfckxrnoiwetmzdycqaa` (updated Nov 26, 2026)

- **Live:** 0001–0024. 0012 (device tokens), 0015 (Steam links), 0016 (scheduled sessions), 0017 (side threads), 0022 (check-in game and console) and 0023 (profile games list) were applied live on Nov 18, 2026 (about 4:54–4:55 PM CT) with Spencer's yes. Their tables and columns were confirmed afterwards with a read-only catalog query.
- 0024 (side-thread guards, a security fix for 0017) was applied live on Nov 19, 2026 (about 2:27 PM CT) with Spencer's yes. Its functions, both insert policies and both triggers were confirmed afterwards with read-only catalog queries.
- 0025–0030 and 0031 (push webhooks) were applied live on Nov 26, 2026 by Grok Bot, which reported them as steps Spencer approved. `supabase_migrations.schema_migrations` lists them as versions 20261126141539–20261126141554 (0025–0030) and 20261126141715 (`sq8_thread_and_game_on_push_webhooks`, the file 0031 here). A read-only catalog query the same day confirmed the 0031 functions and triggers match the file.

Nothing here is applied by the app or by CI. Every not-applied file needs Spencer's yes before it runs. Older notes below that say "not applied" for files now on the live list are kept for history and are out of date.

Files 1–4 are the slice 2 schema. Spencer reported on Nov 8 that they are already applied on project `sfckxrnoiwetmzdycqaa`, with forced row level security, and that the old app tables were left in place. This checkout did not connect to that project and did not re-apply them. Running them again would fail on objects that already exist.

File 5 is now live (see the status above). It originally said not to run it until the check below is empty, because the unique index will fail if two squads already share an owner:

```sql
select owner_id
from public.sq8_squads
group by owner_id
having count(*) > 1;
```

`supabase/tests/` is a local harness only. It is not part of the apply.

The old schema already has `public.squads`, `public.messages`, and `public.chat_read_states`. Every new table is prefixed `sq8_` so these files do not reuse those names. `profiles` and `squad_members` did not exist; they are still prefixed so the set stays together.

## Apply order

Run these in order, in one project, as the migration role:

1. `20261103_0001_profiles.sql`
2. `20261103_0002_squad_members.sql`
3. `20261103_0003_messages.sql`
4. `20261103_0004_read_state.sql`
5. `20261108_0005_own_profile_and_squad_guard.sql` — **live** (was "not applied" when written). Spencer has to approve this one before it runs. It adds an insert of only your own profile, one squad per owner, and a lock so two overlapping joins cannot pass eight members.
6. `20261108_0006_check_ins.sql` — **live** (was "not applied" when written). This is the availability board. It can be applied after files 1 and 2 whether or not file 5 is applied. It adds `sq8_check_ins` only.
7. `20261109_0007_squad_owner_select.sql` — idempotent owner select on `sq8_squads`. A reported live copy already exists; this checkout did not query that project. Running the file again does not replace an existing policy of the same name.
8. `20261109_0008_invites.sql` — **live** (was "not applied" when written). Invite codes and the join function. Apply only after 1, 2, 5, and 7. Before applying, `select public.sq8_join_with_code('x');` should fail because the function is absent, and `select owner_id from public.sq8_squads group by owner_id having count(*) > 1;` should return no rows.
9. `20261109_0009_realtime_roster.sql` — **live** (was "not applied" when written). Adds `sq8_squad_members` and `sq8_check_ins` to `supabase_realtime`. `sq8_messages` is already there from file 3. Realtime still uses the select policies, so a non-member does not receive the rows. The app reloads on resume and pull-to-refresh even when this publication is missing.
10. `20261109_0010_revoke_anon_invite_rpcs.sql` — **live** (was "not applied" when written). Needs Spencer's approval. Revokes `EXECUTE` from `anon` and `public` on `public.sq8_join_with_code`, `public.sq8_create_invite`, and the `sq8` implementations. `authenticated` keeps the two public wrappers. Running it again is safe.
11. `20261109_0011_invite_capacity_by_members.sql` — live per Grok Bot report (~4:13 AM CT Nov 9, matches `33a26ab`). This checkout did not query the project. Apply after file 8 if a project does not have it yet. Files 9 and 10 may already be applied or not; this file does not depend on either. Preflight: `sq8.join_with_code(text)` and `public.sq8_invites` exist. Running it again is safe. It does not grant `anon` or `public`.
12. `20261110_0012_device_tokens.sql` — **live** (applied Nov 18, 2026). Device tokens for the signed-in person, and `sq8.message_push_targets` for the service role only. Apply after files 1 and 2. Running it again is safe. It does not grant `anon` or `public`, and authenticated cannot list other people's tokens. The iOS app calls `sq8_register_device_token` and `sq8_unregister_device_token` on this table. A new token unregisters the previous one. Do not add a second token table. The edge function in `supabase/functions/sq8-notify-message` is not deployed. Secrets and console steps are in that folder's README.
13. `20261110_0013_spot_calls.sql` — **live** (was "not applied" when written). A squad spot call, RSVPs, a lock, cancel, and end. The join window is five minutes on the database clock. A starter is available now, or available later from `until_at` through the next 60 minutes. The caller can cancel before lock. The caller or the owner can end a locked call. A locked call older than 6 hours ends when the next call is made. Apply after files 1, 2, and 6. Running it again is safe. It does not grant `anon` or `public`. `authenticated` gets the public wrappers only. Lock order is the squad row, then the call. `sq8_spot_calls` and `sq8_spot_rsvps` are added to `supabase_realtime` when that publication exists or is created here.
14. `20261110_0014_chat_messenger.sql` — **live** (was "not applied" when written). Reactions, a shared read cursor, and `reply_to_id` on `sq8_messages`. Typing is not a table. Apply after files 1, 2, and 3: file 3 creates the messages table this file alters, and files 1 and 2 create the profiles and squads it references. Running it again is safe. It does not grant `anon` or `public`. Members of the squad can read. A person writes only their own reaction and their own cursor. Both tables are added to `supabase_realtime` when that publication is missing them.
15. `20261110_0015_steam_links.sql` — **live** (applied Nov 18, 2026). One SteamID64 per person. The person can read and write only their own row. Squad mates cannot read the id. The presence function reads it with the service role. Apply after files 1 and 2. Running it again is safe. It does not grant `anon` or `public`.
16. `20261110_0016_sessions.sql` — **live** (applied Nov 18, 2026). A scheduled session and self-only RSVPs. Members can read. The creator or the owner can update. At most eight RSVPs can be `in`. Apply after files 1 and 2. Running it again is safe. It does not grant `anon` or `public`. Both tables are added to `supabase_realtime` when that publication is missing them.
17. `20261113_0017_side_threads.sql` — **live** (applied Nov 18, 2026). Side groups and DMs inside a squad. File 24 fixes its member and message guards.
18. `20261113_0018_squad_name.sql` — **live**.
19. `20261115_0019_self_leave.sql` — **live**.
20. `20261116_0020_ready_lock.sql` — **live**.
21. `20261116_0021_rename_squad.sql` — **live**.
22. `20261117_0022_check_in_details.sql` — **live** (applied Nov 18, 2026). Optional game and console on a check-in. The app probes for the columns by name and still works without them.
23. `20261117_0023_profile_games.sql` — **live** (applied Nov 18, 2026). The profile games list. On a server without it, the app keeps the list on the phone and says so.
24. `20261118_0024_side_thread_guards.sql` — **applied live on Nov 19, 2026**. A security fix for file 17, written against the live 0017 objects:
    - Only the thread's creator or an existing member of that thread can add someone, and the person added must be in the thread's squad (a security definer helper, `sq8.can_add_thread_member`). This also fixes a 0017 bug: the creator couldn't add themself, because the policy's lookup of the thread was filtered by the thread select policy.
    - A DM holds at most 2 people. A trigger locks the thread row before counting.
    - A thread message's `squad_id` must be its thread's squad (policy plus trigger), and the sender must be a thread member. Under 0017, someone who moved to another squad could still file messages in the old squad's thread under the new squad.

    Apply after file 17. Running it again is safe. It does not grant `anon` or `public`. The two preflight queries in the file header should return no rows. Local check: `supabase/tests/sq8_side_thread_guards.sql` (in `tests/run.sh`).
25. `20261126_0025_session_guards.sql` — **live** (applied Nov 26, 2026). Server-side guards for play sessions (file 16). The app's schedule and RSVP slice works on file 16 alone; this only tightens it:
    - Puts the table privileges back to what file 16 meant. Supabase's default privileges left `authenticated` with DELETE, TRUNCATE, REFERENCES and TRIGGER on both session tables (read-only check, Nov 26, 2026). TRUNCATE skips RLS.
    - A session's squad, creator and `created_at` can't change. A time that's set or moved must be no more than 5 minutes ago and at most 60 days ahead. A game is at most 60 characters. Cancelling is final and stamped with the server's clock.
    - An RSVP only goes in or changes while its session isn't cancelled or over (start plus duration, or 2 hours), and only for someone still in that squad. `updated_at` is the server's clock.

    Apply after file 16. Running it again is safe. It does not grant `anon` or `public` and touches no non-sq8 table. Existing rows aren't rewritten. Local check: `supabase/tests/sq8_session_guards.sql` (in `tests/run.sh`, after `sq8_session_guards_pre.sql` gives `authenticated` the live default privileges so the revoke is tested).

26. `20261126_0026_thread_push_targets.sql` — **live** (applied Nov 26, 2026). (PR43.) Read-only push targets for side-thread replies, service role only. Additive, idempotent.
27. `20261126_0027_spot_reconcile.sql` — **live** (applied Nov 26, 2026). Restates 0020's `seat_target`/`ready`/`expired` shape on `sq8_spot_calls`/`sq8_spot_rsvps` with existence checks. A read-only catalog compare (Nov 26, 2026 about 3:40 AM CT) found live matching the repo's 0001–0026 for those tables; the real gaps were CI's `run.sh` skipping 0018–0023 (fixed) and table privileges (file 30).
28. `20261126_0028_game_on.sql` — **live** (applied Nov 26, 2026). Game on (chat-first round 1) on the spot tables: a `kind` column (`'spot'` default, `'game_on'`), `sq8_start_game_on(squad, game, need)`, `sq8_join_game_on`, `sq8_leave_game_on`, `sq8_set_game_on_ready`, `sq8_close_game_on`, and the service-role `sq8_game_on_push_context` for the push. At most 2 open per group, joins until the seats fill, ends when the starter closes it, when everyone leaves, or after 3 hours idle (swept under the squad lock). The one-live unique index now covers `kind = 'spot'` only; 0013/0020 functions are unchanged so old builds keep working. Writes only through security definer functions; reads stay on 0013's member select policies. Apply after 13, 20 and 27. Local check: `supabase/tests/sq8_game_on.sql`.
29. `20261126_0029_member_invites.sql` — **live** (applied Nov 26, 2026). `sq8_member_invite()`: any member gets the group's link; reuses the current code when it has more than a day left, otherwise rotates it the 0011 way. The 8-person cap and owner-only removal are unchanged. Apply after 8, 10 and 11. Local check: `supabase/tests/sq8_member_invites.sql`.
30. `20261126_0030_spot_privileges.sql` — **live** (applied Nov 26, 2026). Revokes everything but SELECT from `authenticated` on the two spot tables (live has INSERT/UPDATE/DELETE/TRUNCATE/REFERENCES/TRIGGER from Supabase's default privileges; TRUNCATE skips RLS). All writes already go through security definer functions. Apply after 13.
31. `20261126_0031_thread_and_game_on_push_webhooks.sql` — **live** (applied Nov 26, 2026 as version 20261126141715). Push webhooks for side-thread replies (`sq8_thread_messages_push` on `sq8_thread_messages`) and Game on (`sq8_spot_calls_push` on `sq8_spot_calls`; the function only sends for `kind = 'game_on'`), built like the live `sq8_messages_push`: the webhook secret is read from Vault by name at call time, so no secret is in the file. Needs Vault and pg_net, so `tests/run.sh` doesn't apply it. Apply after 17 and 28, with `sq8-notify-message` deployed.
32. `20261129_0032_message_bump.sql` — **proposed, not applied** (needs Spencer's yes). Bump a message: `sq8_messages.kind` (`'text'` default, `'bump'`) and `bump_of_id` (`on delete set null`), check constraints `sq8_messages_kind` and `sq8_messages_bump_shape` (`kind = 'bump' or bump_of_id is null`), the BEFORE INSERT guard `sq8_messages_bump_guard` (original must exist in the same squad and not be a bump; one bump per person per 60 s and per original per 10 min, under advisory locks; a bump's `sent_at` is the server clock; a retried id passes untouched), and the service-role `sq8_bump_push_context(message)` for the push. Errors are `P0001` with the message `sq8_bump_user_cooldown`, `sq8_bump_message_cooldown`, `sq8_bump_of_bump` or `sq8_bump_original_missing`. Why the check isn't a strict "iff": a strict check plus `on delete set null` would make deleting an original fail; `cascade` would silently delete everyone's bump cards, and `restrict` would make a bumped original undeletable. Only the service role can delete messages today, so a bump with a null `bump_of_id` only means "the original was deleted later", and the app says so. Old builds keep working: they never name the new columns, and a bump row's body (`Bumped: <snippet>`) reads sensibly as a plain message. Apply after 3 and 14. Local check: `supabase/tests/sq8_message_bump.sql` and `sq8_bump_race.sh` (in `tests/run.sh`).
33. `20261129_0033_message_push_kind.sql` — **proposed, not applied** (needs Spencer's yes). Replaces the live `sq8.notify_message_push` so the `sq8_messages_push` webhook record also carries `kind` and `bump_of_id`; nothing else changes. Compare against the live definition first (the file says how). Needs Vault and pg_net, so `tests/run.sh` doesn't apply it. Apply right after 32, with the `sq8-notify-message` build that has `bump.ts` deployed. Without it a bump still pushes, as the plain "New message" banner.
34. `20261129_0034_chat_media_bucket.sql` — **proposed, not applied** (needs Spencer's yes). A NEW private Storage bucket `sq8-chat-media` for chat photos (`public = false`, `file_size_limit = 5242880`, `allowed_mime_types = {image/jpeg}`), and policies on `storage.objects` for `authenticated` only: `sq8_chat_media_read` (select) when the path's first folder is a squad you're in, and `sq8_chat_media_insert` when the path is exactly `<squad_id>/<message_id>/<0-3>.jpg` (lower-case uuids), you're in that squad, and no message with that id belongs to someone else. No update or delete policy, so objects are write-once (the app caches them for good) and the app uploads without `x-upsert`. Nothing for `anon`. The legacy public `chat-media` bucket and its policies are not touched. Helpers `sq8.chat_media_squad(text)`, `sq8.chat_media_message(text)` and `sq8.chat_media_folder_taken(uuid)`. The app reads through signed URLs (1 hour) and only for members, because signing goes through the same select policy. Re-runnable. Local check: `supabase/tests/sq8_message_photos.sql` on the stand-in `tests/00_storage_stub.sql` (the real Storage API also enforces the size and MIME limits; the stub only stores them). Apply before 35.
35. `20261129_0035_message_photos.sql` — **proposed, not applied** (needs Spencer's yes). Photo messages: `sq8_messages.attachments jsonb` (null except on photos), `sq8_messages_kind` widened to `'photo'`, check `sq8_messages_photo_shape` (`(kind = 'photo') = (attachments is not null)`), and the BEFORE INSERT guard `sq8_messages_photo_guard`: 1–4 items, exactly the keys `path,width,height,bytes,mime`, `path` = `<squad_id>/<message_id>/<n>.jpg` for this row, `image/jpeg`, sides 1–8192, bytes up to 5 MiB (`sq8_photo_shape`), and every file already in `sq8-chat-media` (`sq8_photo_upload_missing`). A retried id passes untouched. Also the service-role `sq8_photo_push_context(message)` and a replaced `sq8_bump_push_context` that quotes a photo original as `Photo`, `3 photos` or `Photo: <caption>`. Why a column and not a table: the photos are part of the one message insert, so the id's idempotency, realtime and the push all see them together; a table would need a second write with its own RLS and a window where a message has no photos. A photo row's `body` is the caption or `📷 Photo`, so old builds show readable text. Old builds keep working: they never name the new column. Apply after 32 and 34. Then redeploy `sq8-notify-message` (with `photo.ts`) for "<Name> sent a photo" pushes; until then a photo pushes as the plain message banner.
36. `20261129_0036_message_unsend.sql` — **proposed, not applied** (needs Spencer's yes). Unsend: `sq8_messages.deleted_at timestamptz` (soft delete) and the security-definer RPC `public.sq8_unsend_message(message uuid) → {id, deleted_at, already}` (execute for `authenticated` only). Only the signed-in sender, still in the squad, can unsend (`sq8_unsend_not_sender`; a missing message or one in another squad is `sq8_unsend_not_found`, the same answer on purpose). It locks the row, sets `deleted_at = now()`, replaces the body with `Message unsent` (the not-blank check forbids `''`), empties 0035's `attachments` to `[]` when that column exists, rewrites bumps of it to `Bumped: Message unsent`, and deletes its reactions. Kind, `reply_to_id` and `bump_of_id` stay, so bump cooldowns still count. Idempotent: a second call returns the first stamp with `already = true`. No time limit (like Messenger). BEFORE INSERT guards: a new row's `deleted_at` is always null; a bump of an unsent message is `sq8_bump_original_missing`; a reaction to one is `sq8_message_unsent`. No new table grant: `authenticated` still can't UPDATE `sq8_messages` directly. No push: the push trigger is AFTER INSERT only (and `sq8-notify-message` now also ignores UPDATE/DELETE payloads and rows with `deleted_at`). Old builds: they never name the column, so their inserts work; they show the server's `Message unsent` text after a reload (an unsent bump still draws as a bump card quoting nothing). Storage files are not deleted (see 38). Apply after 3, 14 and 32; independent of 34 and 35. Local check: `supabase/tests/sq8_message_unsend.sql` (in `tests/run.sh`).
37. `20261129_0037_typing_channel.sql` — **proposed, not applied** (needs Spencer's yes). Typing indicator authorization: two policies on `realtime.messages` for `authenticated` (`sq8_typing_receive` select, `sq8_typing_send` insert), `extension = 'broadcast'` and the private topic `sq8-typing:<squad>` of a squad you're in (helper `sq8.typing_topic_squad(text)`). No table, nothing stored. Does NOT run `alter table realtime.messages enable row level security` (already on in Supabase; fails with 42501) and does not change the Realtime "Allow public access" setting (the main chat channel is public and must stay joinable). Without this file the app's private typing join is refused and the typing line just never shows; there is deliberately no public fallback (a public channel would let anyone with the anon key and a squad id watch or fake typing). Realtime caches the policy result per connection until the token refreshes. Needs only 2. Local check: `supabase/tests/sq8_typing_channel.sql` on the stand-in `tests/00_realtime_stub.sql`.
38. `20261129_0038_unsent_media_unreadable.sql` — **proposed, not applied** (needs Spencer's yes). Replaces 0034's `sq8_chat_media_read` with the same rule plus "the file's message isn't unsent" (helper `sq8.chat_media_unsent(uuid)`), so no new signed URL is issued for an unsent photo. Files are not deleted (the storage API owns the bytes and users have no delete policy); a signed URL issued before the unsend works until it expires (1 hour). A later service-role cleanup job can remove the bytes. Apply after 34 and 36. Local check: the media section of `supabase/tests/sq8_message_unsend.sql`.
39. `20261207_0039_device_token_bundle.sql` — **proposed, not applied** (needs Spencer's yes). Push to more than one app bundle: nullable `sq8_device_tokens.bundle_id`; nullable `sq8_device_tokens.apns_environment` (`sandbox` or `production`); `sq8_register_device_token` gets optional arguments `device_bundle_id` and `device_apns_environment` (the old 2-argument function is dropped; 2-argument calls still work through the defaults, and a call without them keeps stored values); the squad and side-thread push target lists (0012, 0026) also return `bundle_id` and `apns_environment`. The app sends its own bundle id and APNs environment when it registers its token and falls back to the old call when the server answers PGRST202; `sq8-notify-message` uses a known recorded bundle (`com.spencereese.squadsync`, `com.example.codSquadApp`) as `apns-topic`, else `APNS_BUNDLE_ID`. Apply after 0012 and 0026, then deploy the function from the same branch. Local check: `supabase/tests/sq8_device_token_bundle.sql` (in `tests/run.sh`).
40. `20261207_0040_bump_push_original_sender.sql` — **proposed, not applied** (needs Spencer's yes). Adds `original_sender_name` and `original_unsent` to the result of `sq8_bump_push_context` (drops and recreates both the `sq8` function and its public wrapper, same grants: service_role only), so the bump push banner can read title "Jordan bumped a message" / body "Alex: Who's on tonight?". An unsent original returns "Message unsent". No table, row, policy or Auth change. The edge function works without it (preview without the sender's name). Apply after 0032, 0035 and 0036.

The app works without 27–30 and 32–35: without 32 Bump stays out of the long-press menu (the app probes for `kind` and `bump_of_id` read-only); without 34 or 35 Add photos stays hidden (the app probes `attachments` and lists its own squad's folder in `sq8-chat-media`, both read-only); without 28 the Game on area says it needs a server update and the chat keeps working; without 29 non-owners are told only the owner can make an invite until the server is updated.

## What each file does

1. **Profiles.** When someone signs up, a row is created in `sq8_profiles` with `default_game` Call of Duty. A person can read and update only their own profile until the next file. They cannot insert a profile for someone else.
2. **Squad and members.** `sq8_squads` plus `sq8_squad_members`. Creating a squad seats the owner. A second create for the same person rolls back, because that person can be a member only once. That does not need file 5. An insert of a 9th member is rejected only when the count sees eight rows already. Two overlapping inserts can both see seven and both commit, so the table can hold 9. Deleting the owner is rejected. Members can read the squad, the member list, and each other's profiles. Only the owner adds or removes members.
3. **Messages.** `sq8_messages` uses the client UUID as the primary key, so a second insert of the same id conflicts. The paging index is `(squad_id, sent_at desc, id desc)`. Members can read. An insert must be from yourself. The table is added to the `supabase_realtime` publication.
4. **Read state.** `sq8_chat_read_state` is one cursor per user per squad. You can read and write only your own row. Opening one squad does not write any other row.
5. **Own profile and squad guard.** Not applied. An authenticated person may insert `sq8_profiles` only when `id` is their own auth id. A second insert does not change the name or default game. `sq8_squads.owner_id` is unique. The member cap locks the squad row before it counts, so two overlapping adds cannot both pass eight. Without this file the live cap is not safe. This checkout did not query the live project.
6. **Check-ins.** Not applied. One row per person in `sq8_check_ins`. A member can read the squad's rows. Only that person can write or delete their own row. "Available now" is stamped to 60 minutes. "Available later" must be more than a minute ahead and within 7 days, and it is not rewritten to available now. A non-member and another squad cannot read the row. Leaving the squad deletes it.
7. **Owner select.** Idempotent. Adds `sq8_squads_select_owner` with `using (owner_id = auth.uid())` when that policy name is absent. This matches the policy reported on the live project. This checkout did not open that project.
8. **Invites.** Not applied. `sq8_invites` is readable by the squad owner only. `public.sq8_create_invite` and `public.sq8_join_with_code` are the only functions granted to `authenticated`. A code lasts 7 days, is 8 characters, and rotating it revokes the previous one. Joining locks the squad row, refuses a ninth person, treats the same squad as success, deletes an empty squad the caller owns, and refuses any other existing squad. File 8 also stops a join once `uses` reaches `max_uses`. File 11 removes that cap.
11. **Invite capacity.** Live per Grok Bot report (~4:13 AM CT Nov 9). This checkout did not query the project. Does not depend on file 10. A join is full only when the locked squad already has 8 members. Leaving and rejoining does not spend a seat. `uses` still counts new joins and does not cap them. `max_uses` on a new code is 8, not the number of open seats. Expired and revoked codes are unchanged. Join locks the squad row before its invite, the same order as rotating a code. `create or replace` keeps existing grants, and this file does not grant `anon` or `public`.

## Rollback

Run these in reverse order. This deletes the slice 2 rows. It does not touch the old tables.

File 24 only (back to the 0017 guards; deletes no rows): drop the triggers `sq8_thread_members_dm_cap` and `sq8_thread_messages_squad_match`, drop the functions `sq8.thread_members_dm_cap()`, `sq8.thread_messages_squad_match()`, `sq8.can_add_thread_member(uuid, uuid)` and `sq8.thread_in_squad(uuid, uuid)` after the policies that use them, then re-run the `sq8_thread_members_insert` and `sq8_thread_messages_insert` blocks from file 17.

```sql
-- 16 only.
drop trigger if exists sq8_session_rsvps_cap on public.sq8_session_rsvps;
drop function if exists sq8.limit_session_rsvp();
do $$
begin
  if exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'sq8_session_rsvps'
  ) then
    alter publication supabase_realtime drop table public.sq8_session_rsvps;
  end if;
  if exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'sq8_sessions'
  ) then
    alter publication supabase_realtime drop table public.sq8_sessions;
  end if;
end $$;
drop table if exists public.sq8_session_rsvps;
drop table if exists public.sq8_sessions;

-- 15 only.
drop table if exists public.sq8_steam_links;

-- 14 only.
alter table public.sq8_messages drop column if exists reply_to_id;
do $$
begin
  if exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'sq8_message_reads'
  ) then
    alter publication supabase_realtime drop table public.sq8_message_reads;
  end if;
  if exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'sq8_message_reactions'
  ) then
    alter publication supabase_realtime drop table public.sq8_message_reactions;
  end if;
end $$;
drop table if exists public.sq8_message_reads;
drop table if exists public.sq8_message_reactions;

-- 13 only.
do $$
begin
  if exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'sq8_spot_rsvps'
  ) then
    alter publication supabase_realtime drop table public.sq8_spot_rsvps;
  end if;
  if exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'sq8_spot_calls'
  ) then
    alter publication supabase_realtime drop table public.sq8_spot_calls;
  end if;
end $$;
drop function if exists public.sq8_cancel_spot(uuid);
drop function if exists public.sq8_end_spot(uuid);
drop function if exists public.sq8_lock_spot(uuid);
drop function if exists public.sq8_rsvp_spot(uuid, text);
drop function if exists public.sq8_call_spot(uuid, text, timestamptz);
drop function if exists sq8.cancel_spot(uuid);
drop function if exists sq8.end_spot(uuid);
drop function if exists sq8.lock_spot(uuid);
drop function if exists sq8.rsvp_spot(uuid, text);
drop function if exists sq8.call_spot(uuid, text, timestamptz);
drop table if exists public.sq8_spot_rsvps;
drop table if exists public.sq8_spot_calls;

-- 12 only.
drop function if exists public.sq8_message_push_targets(uuid, uuid);
drop function if exists sq8.message_push_targets(uuid, uuid);
drop function if exists public.sq8_drop_device_token(text);
drop function if exists public.sq8_unregister_device_token(text);
drop function if exists public.sq8_register_device_token(text, text);
drop table if exists public.sq8_device_tokens;

-- 11 only. Re-applying file 8's function bodies would put the use cap back.
-- Do not grant execute to anon or public.

-- 10 only. Nothing to drop. Do not grant execute back to anon.
-- The function drops under file 8 remove the wrappers.

-- 9 only.
-- alter publication supabase_realtime drop table public.sq8_squad_members;
-- alter publication supabase_realtime drop table public.sq8_check_ins;

-- 8 only. Also restores the owner-removal function from file 2 if you stop here.
drop function if exists public.sq8_join_with_code(text);
drop function if exists public.sq8_create_invite();
drop function if exists sq8.join_with_code(text);
drop function if exists sq8.create_invite();
drop function if exists sq8.random_invite_code();
drop function if exists sq8.normalize_invite_code(text);
drop table if exists public.sq8_invites;
drop table if exists sq8.empty_squad_leave;

-- 7 only.
drop policy if exists sq8_squads_select_owner on public.sq8_squads;

-- 6 only. Does not touch check-in rows in other tables.
drop trigger if exists sq8_squad_members_clear_check_in on public.sq8_squad_members;
drop table if exists public.sq8_check_ins;
drop function if exists sq8.clear_check_in_on_leave();
drop function if exists sq8.stamp_check_in();

-- 5 only. This does not drop the cap function. It puts the unlocked count back.
drop policy if exists sq8_profiles_insert_own on public.sq8_profiles;
drop index if exists public.sq8_squads_one_owner;
revoke insert on public.sq8_profiles from authenticated;

create or replace function sq8.reject_ninth_member()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  member_count integer;
begin
  select count(*)
    into member_count
  from public.sq8_squad_members
  where squad_id = new.squad_id;

  if member_count >= 8 then
    raise exception 'sq8_squad_full' using errcode = '23514';
  end if;
  return new;
end;
$$;

revoke all on function sq8.reject_ninth_member() from public;

-- 4
drop table if exists public.sq8_chat_read_state;

-- 3
do $$
begin
  if exists (
    select 1
    from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'public'
      and tablename = 'sq8_messages'
  ) then
    alter publication supabase_realtime drop table public.sq8_messages;
  end if;
end $$;
drop table if exists public.sq8_messages;

-- 2. The profile policy references the member table, so it goes first.
drop policy if exists sq8_profiles_select_squad on public.sq8_profiles;
drop trigger if exists sq8_squads_seat_owner on public.sq8_squads;
drop trigger if exists sq8_squad_members_owner on public.sq8_squad_members;
drop trigger if exists sq8_squad_members_cap on public.sq8_squad_members;
drop table if exists public.sq8_squad_members;
drop table if exists public.sq8_squads;
drop function if exists sq8.add_owner_member();
drop function if exists sq8.reject_owner_removal();
drop function if exists sq8.reject_ninth_member();
drop function if exists sq8.is_member(uuid);

-- 1
drop trigger if exists sq8_on_auth_user_created on auth.users;
drop function if exists sq8.handle_new_user();
drop table if exists public.sq8_profiles;
drop schema if exists sq8;
```

To undo only file 6, run the statements above the `-- 5 only` comment and stop. To undo only file 5, run from `-- 5 only` through the `revoke all on function sq8.reject_ninth_member()` and stop before `-- 4`. The rest deletes the slice 2 rows. `drop table` on members and squads removes the policies with the tables. The profile policy added in file 2 is dropped explicitly because the profiles table stays until step 1.

## Auth settings — NOT DONE

The app sends an email one-time code (`signInWithOtp` + `verifyOTP` with type `email`). It does not open a magic link. Nothing below has been changed in the dashboard.

1. **NOT DONE.** Authentication → Providers → Email: leave Email enabled. This is the only provider this slice uses.
2. **Not changed here.** An earlier workflow reported the Magic Link template was saved with `{{ .Token }}`. This run did not open the template and does not treat that report as verified. Do not edit it again unless a real sign-in shows no code. The app still expects the email to contain the code:

   ```html
   <h2>Your SquadSync code</h2>
   <p>Enter this code in the app: {{ .Token }}</p>
   ```

3. **NOT DONE.** Authentication → Providers → Email → Email OTP Expiration: leave the default, or set it under one day. The app asks for that code. It does not need a redirect for the code path.
4. **NOT DONE, only if the template still contains a link.** Authentication → URL Configuration. Add redirect URL `com.spencereese.squadsync://login-callback`. The app does not handle that link in this slice. Skip this if the template is the code-only body above.
5. **NOT DONE.** Do not enable phone, Google, or Apple for this slice. Do not put the service-role key in the app.

After files 1–4, a new signup creates the profile (default game Call of Duty). The app can insert `sq8_squads` with `owner_id` set to that person, and the owner-member trigger seats them. A person who already existed in Auth before the signup trigger has no profile row. Creating that row, and stopping two overlapping creates from making two owner squads or a ninth member, needs file 5. File 5 is not applied. Until it is, the app shows the failure on the profile form and does not pretend the row was saved. Do not hand-insert a squad row.
