-- 0035: photo messages (metadata on sq8_messages).
--
-- Proposed. NOT applied. Needs Spencer's yes before it goes live.
-- Apply after 0032 (kind), 0033 (kind in the push record) and 0034 (the
-- bucket): this file's guard checks that a photo's files are in storage.
-- Running it again is safe.
--
-- Additive: one nullable jsonb column, the kind check widened to 'photo', one
-- shape check, one BEFORE INSERT guard, a service-role read for the push, and
-- the bump push context taught to quote a photo as "Photo". No policy, grant to
-- authenticated, or Auth change. Existing rows keep attachments = null (no
-- table rewrite), and an old build's insert never names the column.
--
-- Why a column and not a table: a photo message is ONE insert. The row, its
-- photos and its caption land together in the same transaction, so:
--   * the existing client-id idempotency (`resolution=ignore-duplicates` on the
--     message id) covers the photos too: a retry can't make a second message or
--     a message with half its photos;
--   * the realtime echo and the push webhook (both fired by this insert) already
--     see the photos, with no window where a message exists without them;
--   * the existing member-only RLS on sq8_messages covers the metadata, with no
--     second table to keep in step (policies, grants, publication, cascade).
-- An sq8_message_attachments table would need a second insert after the
-- message (or before it, with nowhere to hang it), its own RLS, and the push
-- would race it. The list is at most 4 items and only ever read with its
-- message, so jsonb validated by a trigger is the smaller, safer shape.
--
-- Row shape (kind = 'photo'):
--   body         the caption, or '📷 Photo' when there isn't one (builds without
--                photos show the body as text, so it says what it is).
--   attachments  [{"path": "<squad_id>/<message_id>/<n>.jpg", "width": int,
--                  "height": int, "bytes": int, "mime": "image/jpeg"}, ...]
--                1 to 4 items, n = 0, 1, 2, 3 in order, lower-case ids, the
--                squad and message ids are this row's own.
--   sq8_messages_photo_shape: kind = 'photo' exactly when attachments is set.
--
-- Guard (sq8.message_photo_guard, BEFORE INSERT, every role):
--   * Rows that aren't photos pass untouched (one cheap comparison).
--   * A row the insert policy will refuse anyway (someone else's sender_id, a
--     squad you're not in) skips the guard and is refused there.
--   * A retry of a message that's already stored passes; the primary key decides.
--   * Shape (sq8_photo_shape): the list above, exactly. width and height
--     1..8192, bytes 1..5 MiB (the bucket's limit), only those five keys.
--   * Uploads (sq8_photo_upload_missing): every path must be an object in the
--     sq8-chat-media bucket (0034). The app uploads first, then inserts, so a
--     row never points at nothing. Checked only where storage.objects exists.
--
-- Errors (SQLSTATE P0001; PostgREST returns HTTP 400 with the code in
-- "message"). The app matches the code:
--   sq8_photo_shape            the attachments list isn't the shape above
--   sq8_photo_upload_missing   a listed file isn't in the bucket
--
-- Push: 0033's webhook record already carries `kind`. sq8-notify-message reads
-- sq8_photo_push_context (service role only) for "<Name> sent a photo: caption".
-- Without the new function a photo still pushes as "<Someone> sent a photo".

alter table public.sq8_messages
  add column if not exists attachments jsonb;

do $$
begin
  -- Widen 0032's kind check to 'photo'. Drop and add in one transaction (the
  -- migration's), so no row can sneak in between.
  if exists (
    select 1 from pg_constraint
    where conrelid = 'public.sq8_messages'::regclass
      and conname = 'sq8_messages_kind'
      and pg_get_constraintdef(oid) not like '%photo%'
  ) then
    alter table public.sq8_messages drop constraint sq8_messages_kind;
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.sq8_messages'::regclass
      and conname = 'sq8_messages_kind'
  ) then
    alter table public.sq8_messages
      add constraint sq8_messages_kind check (kind in ('text', 'bump', 'photo'));
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.sq8_messages'::regclass
      and conname = 'sq8_messages_photo_shape'
  ) then
    alter table public.sq8_messages
      add constraint sq8_messages_photo_shape
        check ((kind = 'photo') = (attachments is not null));
  end if;
end $$;

-- Null when the list is fine for this message, otherwise 'sq8_photo_shape'.
create or replace function sq8.message_attachments_problem(
  target_squad uuid,
  target_message uuid,
  attachments jsonb
)
returns text
language plpgsql
immutable
set search_path = ''
as $$
declare
  item jsonb;
  position_number bigint;
  expected text;
  total int;
begin
  if attachments is null or jsonb_typeof(attachments) <> 'array' then
    return 'sq8_photo_shape';
  end if;
  total := jsonb_array_length(attachments);
  if total < 1 or total > 4 then
    return 'sq8_photo_shape';
  end if;
  for item, position_number in
    select value, ordinality from jsonb_array_elements(attachments) with ordinality
  loop
    if jsonb_typeof(item) <> 'object' then
      return 'sq8_photo_shape';
    end if;
    -- Exactly these keys, nothing else.
    if (select array_agg(key order by key) from jsonb_object_keys(item) as key)
       is distinct from array['bytes', 'height', 'mime', 'path', 'width'] then
      return 'sq8_photo_shape';
    end if;
    expected := lower(target_squad::text) || '/' || lower(target_message::text)
      || '/' || (position_number - 1)::text || '.jpg';
    if jsonb_typeof(item -> 'path') <> 'string' or item ->> 'path' <> expected then
      return 'sq8_photo_shape';
    end if;
    if jsonb_typeof(item -> 'mime') <> 'string' or item ->> 'mime' <> 'image/jpeg' then
      return 'sq8_photo_shape';
    end if;
    if jsonb_typeof(item -> 'width') <> 'number'
       or jsonb_typeof(item -> 'height') <> 'number'
       or jsonb_typeof(item -> 'bytes') <> 'number' then
      return 'sq8_photo_shape';
    end if;
    if (item ->> 'width') !~ '^[0-9]+$' or (item ->> 'height') !~ '^[0-9]+$' or (item ->> 'bytes') !~ '^[0-9]+$' then
      return 'sq8_photo_shape';
    end if;
    if length(item ->> 'width') > 5 or length(item ->> 'height') > 5 or length(item ->> 'bytes') > 8 then
      return 'sq8_photo_shape';
    end if;
    if (item ->> 'width')::int not between 1 and 8192
       or (item ->> 'height')::int not between 1 and 8192
       or (item ->> 'bytes')::int not between 1 and 5242880 then
      return 'sq8_photo_shape';
    end if;
  end loop;
  return null;
end;
$$;

revoke all on function sq8.message_attachments_problem(uuid, uuid, jsonb) from public, anon, authenticated;

create or replace function sq8.message_photo_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  problem text;
  paths text[];
  stored int;
begin
  if new.kind is distinct from 'photo' then
    -- sq8_messages_photo_shape rejects attachments on any other kind.
    return new;
  end if;

  -- Posting as someone else, or into a squad you're not in: the insert policy
  -- rejects the row. Say nothing here about other squads.
  if (select auth.uid()) is not null
     and (new.sender_id is distinct from (select auth.uid())
          or not sq8.is_member(new.squad_id)) then
    return new;
  end if;

  -- A retry of a message that's already stored: let the primary key decide.
  if exists (select 1 from public.sq8_messages where id = new.id) then
    return new;
  end if;

  problem := sq8.message_attachments_problem(new.squad_id, new.id, new.attachments);
  if problem is not null then
    raise exception 'sq8_photo_shape'
      using errcode = 'P0001', hint = 'One to four photos at <group>/<message>/<n>.jpg.';
  end if;

  -- The files have to be uploaded first. Only where Supabase storage exists.
  if to_regclass('storage.objects') is not null then
    select array_agg(value ->> 'path') into paths
    from jsonb_array_elements(new.attachments);
    execute 'select count(*) from storage.objects where bucket_id = $1 and name = any($2)'
      into stored
      using 'sq8-chat-media', paths;
    if stored <> cardinality(paths) then
      raise exception 'sq8_photo_upload_missing'
        using errcode = 'P0001', hint = 'Upload the photos, then send the message.';
    end if;
  end if;

  return new;
end;
$$;

revoke all on function sq8.message_photo_guard() from public, anon, authenticated;

drop trigger if exists sq8_messages_photo_guard on public.sq8_messages;
create trigger sq8_messages_photo_guard
  before insert on public.sq8_messages
  for each row execute function sq8.message_photo_guard();

-- What a photo's push says: who sent it, the caption (null when it's the
-- placeholder) and how many photos. One row when the message exists.
create or replace function sq8.photo_push_context(message uuid)
returns table (kind text, sender_name text, caption text, photo_count int)
language sql
stable
security definer
set search_path = ''
as $$
  select messages.kind,
         profiles.display_name,
         case when btrim(messages.body) = '📷 Photo' then null else messages.body end,
         case when jsonb_typeof(messages.attachments) = 'array'
              then jsonb_array_length(messages.attachments) else 0 end
  from public.sq8_messages as messages
  left join public.sq8_profiles as profiles
    on profiles.id = messages.sender_id
  where messages.id = message;
$$;

revoke all on function sq8.photo_push_context(uuid) from public, anon, authenticated;

create or replace function public.sq8_photo_push_context(message uuid)
returns table (kind text, sender_name text, caption text, photo_count int)
language sql
stable
security definer
set search_path = ''
as $$
  select context.kind, context.sender_name, context.caption, context.photo_count
  from sq8.photo_push_context(message) as context;
$$;

revoke all on function public.sq8_photo_push_context(uuid) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.sq8_photo_push_context(uuid) to service_role';
  end if;
end $$;

-- 0032's bump push context, now quoting a photo original as "Photo" (or
-- "Photo: caption", "3 photos"), like the app's bump card. Same signature.
create or replace function sq8.bump_push_context(message uuid)
returns table (kind text, bumper_name text, original_body text)
language sql
stable
security definer
set search_path = ''
as $$
  select bumps.kind,
         profiles.display_name,
         case
           when originals.kind = 'photo' then
             (case when jsonb_array_length(originals.attachments) > 1
                   then jsonb_array_length(originals.attachments)::text || ' photos'
                   else 'Photo' end)
             || (case when btrim(originals.body) = '📷 Photo' then '' else ': ' || originals.body end)
           else originals.body
         end
  from public.sq8_messages as bumps
  left join public.sq8_profiles as profiles
    on profiles.id = bumps.sender_id
  left join public.sq8_messages as originals
    on originals.id = bumps.bump_of_id
   and originals.squad_id = bumps.squad_id
  where bumps.id = message;
$$;

revoke all on function sq8.bump_push_context(uuid) from public, anon, authenticated;

-- Down (commented out; run by hand only if this file must be undone, and only
-- after the app build that sends photos is gone; it deletes every photo row
-- and leaves the files in the bucket for 0034's down to remove):
-- re-run 0032's sq8.bump_push_context definition;
-- drop function if exists public.sq8_photo_push_context(uuid);
-- drop function if exists sq8.photo_push_context(uuid);
-- drop trigger if exists sq8_messages_photo_guard on public.sq8_messages;
-- drop function if exists sq8.message_photo_guard();
-- drop function if exists sq8.message_attachments_problem(uuid, uuid, jsonb);
-- delete from public.sq8_messages where kind = 'photo';
-- alter table public.sq8_messages drop constraint if exists sq8_messages_photo_shape;
-- alter table public.sq8_messages drop constraint if exists sq8_messages_kind;
-- alter table public.sq8_messages add constraint sq8_messages_kind check (kind in ('text', 'bump'));
-- alter table public.sq8_messages drop column if exists attachments;
