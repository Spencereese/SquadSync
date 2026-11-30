-- 0038: an unsent photo's files stop being readable.
--
-- Proposed. NOT applied. Needs Spencer's yes before it goes live.
-- Apply after 0034 (the sq8-chat-media bucket and its read policy) and 0036
-- (deleted_at). Running it again is safe.
--
-- Replaces 0034's sq8_chat_media_read policy with the same rule plus one
-- more: the file's message (the second folder of its path) must not be
-- unsent. The storage API only issues a signed URL when the read policy
-- passes, so after an unsend nobody gets a new URL for those photos.
--
-- Why not delete the files: storage objects belong to the storage API. A
-- Postgres delete from storage.objects leaves the bytes in the bucket
-- (orphaned), and 0034 deliberately gives users no delete policy (files are
-- write-once). Deleting live, inside the unsend RPC, would also need the
-- service role in the database. So: unreadable now, bytes removed later by a
-- service-role cleanup job through the storage API (not in this change).
--
-- Known limit: a signed URL issued before the unsend keeps working until it
-- expires (the app asks for one-hour URLs), and anyone who already saw or
-- saved the photo still has it. The unsend dialog says "Some people may have
-- already seen it."
--
-- A file whose message row doesn't exist yet (uploaded, insert not landed)
-- stays readable as before: the check is "no unsent row", not "a live row".

create or replace function sq8.chat_media_unsent(folder uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1 from public.sq8_messages
    where id = folder and deleted_at is not null
  );
$$;

revoke all on function sq8.chat_media_unsent(uuid) from public, anon;
grant execute on function sq8.chat_media_unsent(uuid) to authenticated;

drop policy if exists sq8_chat_media_read on storage.objects;
create policy sq8_chat_media_read
  on storage.objects
  for select
  to authenticated
  using (
    bucket_id = 'sq8-chat-media'
    and sq8.is_member(sq8.chat_media_squad(name))
    and not sq8.chat_media_unsent(sq8.chat_media_message(name))
  );

-- Down (commented out; run by hand only): 0034's policy again.
-- drop policy if exists sq8_chat_media_read on storage.objects;
-- create policy sq8_chat_media_read
--   on storage.objects
--   for select
--   to authenticated
--   using (
--     bucket_id = 'sq8-chat-media'
--     and sq8.is_member(sq8.chat_media_squad(name))
--   );
-- drop function if exists sq8.chat_media_unsent(uuid);
