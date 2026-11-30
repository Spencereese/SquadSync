-- 0034: the private bucket for chat photos (sq8-chat-media) and its policies.
--
-- Proposed. NOT applied. Needs Spencer's yes before it goes live.
-- Apply after 0003 (sq8_messages) and 0002 (sq8.is_member); before 0035 (photo
-- messages), whose guard checks this bucket. Running it again is safe.
--
-- A NEW bucket. The legacy public `chat-media` bucket and its policies are not
-- read, changed or reused here (it's public, so anything in it is readable by
-- anyone with the URL; chat photos must not be).
--
-- Bucket: private (public = false), 5 MiB per file, image/jpeg only. The app
-- re-encodes every picked photo or screenshot to a JPEG of at most 2048 px on
-- the long edge with no metadata, so real files are far under the limit. Size
-- and type are enforced by the storage API from these columns.
--
-- Paths: <squad_id>/<message_id>/<n>.jpg, lower-case ids, n = 0..3. Anything
-- else is refused on write and unreadable on read.
--
-- Policies on storage.objects, for `authenticated` only (anon gets nothing):
--   sq8_chat_media_read    a member of the path's group can read (and so sign
--                          URLs for) its objects. Nobody else: not a non-member,
--                          not a member of another group.
--   sq8_chat_media_insert  a member of the path's group can upload into it, as
--                          long as the message folder isn't someone else's sent
--                          message (you can't add files to another person's
--                          message). Your own folder stays writable, so a retry
--                          after a lost answer gets "already exists", which the
--                          app treats as stored.
--   No update or delete policy: objects are write-once for users. A file is
--   never replaced under a message, so the app caches by path forever.
--   Cleanup of files from abandoned sends (uploaded, message never inserted)
--   is left to a later service-role job; nothing here deletes.
--
-- The app reads through signed URLs (POST /storage/v1/object/sign/...), which
-- the storage API only issues when the read policy passes, valid for an hour.
--
-- Needs Supabase's storage schema. supabase/tests/run.sh applies it to a local
-- stand-in for storage.buckets / storage.objects (tests/00_storage_stub.sql).

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('sq8-chat-media', 'sq8-chat-media', false, 5242880, array['image/jpeg'])
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

-- The group a chat-media path belongs to, or null when the path isn't
-- <uuid>/<uuid>/<0-3>.jpg (lower case). Pure text, so policies can call it.
create or replace function sq8.chat_media_squad(object_name text)
returns uuid
language sql
immutable
set search_path = ''
as $$
  select case
    when object_name ~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}/[0-3][.]jpg$'
    then split_part(object_name, '/', 1)::uuid
  end;
$$;

-- The message folder of a chat-media path, or null.
create or replace function sq8.chat_media_message(object_name text)
returns uuid
language sql
immutable
set search_path = ''
as $$
  select case
    when sq8.chat_media_squad(object_name) is not null
    then split_part(object_name, '/', 2)::uuid
  end;
$$;

-- True when someone other than the caller already sent a message with this id
-- (so its folder is closed to the caller). Security definer: it has to see the
-- row whatever squad it's in, and it only ever answers yes or no.
create or replace function sq8.chat_media_folder_taken(folder uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.sq8_messages
    where id = folder
      and sender_id is distinct from (select auth.uid())
  );
$$;

revoke all on function sq8.chat_media_squad(text) from public, anon;
revoke all on function sq8.chat_media_message(text) from public, anon;
revoke all on function sq8.chat_media_folder_taken(uuid) from public, anon;
grant execute on function sq8.chat_media_squad(text) to authenticated;
grant execute on function sq8.chat_media_message(text) to authenticated;
grant execute on function sq8.chat_media_folder_taken(uuid) to authenticated;

drop policy if exists sq8_chat_media_read on storage.objects;
create policy sq8_chat_media_read
  on storage.objects
  for select
  to authenticated
  using (
    bucket_id = 'sq8-chat-media'
    and sq8.is_member(sq8.chat_media_squad(name))
  );

drop policy if exists sq8_chat_media_insert on storage.objects;
create policy sq8_chat_media_insert
  on storage.objects
  for insert
  to authenticated
  with check (
    bucket_id = 'sq8-chat-media'
    and sq8.is_member(sq8.chat_media_squad(name))
    and not sq8.chat_media_folder_taken(sq8.chat_media_message(name))
  );

-- Down (commented out; run by hand only, after 0035's down and after the app
-- build that sends photos is gone. Empty the bucket through the storage API or
-- dashboard first: the storage API refuses to delete a bucket with files):
-- drop policy if exists sq8_chat_media_insert on storage.objects;
-- drop policy if exists sq8_chat_media_read on storage.objects;
-- drop function if exists sq8.chat_media_folder_taken(uuid);
-- drop function if exists sq8.chat_media_message(text);
-- drop function if exists sq8.chat_media_squad(text);
-- delete from storage.buckets where id = 'sq8-chat-media';
