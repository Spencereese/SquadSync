-- 0040: the bump push banner names the original's sender.
--
-- Proposed. NOT applied. Needs Spencer's yes before it goes live.
-- Apply after 0032 (bump), 0035 (photos) and 0036 (unsend).
--
-- Changes only the bump push context that sq8-notify-message reads with the
-- service role. It adds two columns to the result:
--   original_sender_name  the original message's sender (null once it's gone)
--   original_unsent       the original was unsent (0036's deleted_at)
-- The existing columns (kind, bumper_name, original_body) are unchanged, and
-- original_body keeps 0035's photo wording ("Photo", "Photo: caption",
-- "3 photos"). With these, the bump banner can read
--   title "Jordan bumped a message" / body "Alex: Who's on tonight?"
-- Without this file the edge function still works: the body is the preview
-- without the sender's name, and an unsent original is still caught by its
-- server-written body "Message unsent".
--
-- Postgres can't add columns to a function's result with CREATE OR REPLACE, so
-- both functions are dropped and recreated in one transaction. No table, row,
-- policy or Auth change. Execute stays revoked from public, anon and
-- authenticated; service_role keeps it.

begin;

drop function if exists public.sq8_bump_push_context(uuid);
drop function if exists sq8.bump_push_context(uuid);

create function sq8.bump_push_context(message uuid)
returns table (
  kind text,
  bumper_name text,
  original_body text,
  original_sender_name text,
  original_unsent boolean
)
language sql
stable
security definer
set search_path = ''
as $$
  select bumps.kind,
         profiles.display_name,
         case
           when originals.deleted_at is not null then 'Message unsent'
           when originals.kind = 'photo' then
             (case when jsonb_array_length(originals.attachments) > 1
                   then jsonb_array_length(originals.attachments)::text || ' photos'
                   else 'Photo' end)
             || (case when btrim(originals.body) = '📷 Photo' then '' else ': ' || originals.body end)
           else originals.body
         end,
         original_profiles.display_name,
         coalesce(originals.deleted_at is not null, false)
  from public.sq8_messages as bumps
  left join public.sq8_profiles as profiles
    on profiles.id = bumps.sender_id
  left join public.sq8_messages as originals
    on originals.id = bumps.bump_of_id
   and originals.squad_id = bumps.squad_id
  left join public.sq8_profiles as original_profiles
    on original_profiles.id = originals.sender_id
  where bumps.id = message;
$$;

revoke all on function sq8.bump_push_context(uuid) from public, anon, authenticated;

create function public.sq8_bump_push_context(message uuid)
returns table (
  kind text,
  bumper_name text,
  original_body text,
  original_sender_name text,
  original_unsent boolean
)
language sql
stable
security definer
set search_path = ''
as $$
  select context.kind, context.bumper_name, context.original_body,
         context.original_sender_name, context.original_unsent
  from sq8.bump_push_context(message) as context;
$$;

revoke all on function public.sq8_bump_push_context(uuid) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.sq8_bump_push_context(uuid) to service_role';
  end if;
end $$;

commit;

-- Down (commented out; run by hand only): drop both functions and re-run 0035's
-- definitions of sq8.bump_push_context and public.sq8_bump_push_context.
