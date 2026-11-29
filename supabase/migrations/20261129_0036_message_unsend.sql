-- 0036: unsend a message.
--
-- Proposed. NOT applied. Needs Spencer's yes before it goes live.
-- Apply after 3 (sq8_messages), 14 (reactions, reply_to_id) and 0032 (kind,
-- bump_of_id). Independent of 0034 and 0035: if 0035's attachments column is
-- there, an unsent photo's list is cleared too; if not, that step is skipped.
-- Running it again is safe.
--
-- Additive: one nullable column, one RPC, one BEFORE INSERT guard on
-- sq8_messages and one on sq8_message_reactions. No new grant on the table:
-- authenticated still has only select and insert on sq8_messages, so the only
-- way to change a row is the RPC below. No policy or Auth change. Existing
-- rows get deleted_at = null (no table rewrite), and an old build's insert,
-- which never names the column, is unchanged.
--
-- sq8_unsend_message(message uuid) -> jsonb {id, deleted_at, already}
--   * security definer, search_path ''. Only the signed-in sender may unsend;
--     anyone else gets 'sq8_unsend_not_sender'. A message that doesn't exist,
--     or that's in a squad you're not in, gets 'sq8_unsend_not_found' (the same
--     answer, so the RPC can't be used to learn which ids exist elsewhere).
--     A sender who has since left the squad can't unsend there either.
--   * Soft delete: the row stays (its id, sender, squad, sent_at, kind,
--     reply_to_id and bump_of_id are kept, so threads, replies and bump
--     cooldowns still line up), and the content is cleared on the server:
--       body        -> 'Message unsent' (the body can't be blank: 3's check)
--       attachments -> '[]' (0035's shape check allows an empty list on a photo)
--     Bumps that quote it get body 'Bumped: Message unsent', and its reactions
--     are deleted. The words are what an old build shows, since it doesn't
--     know deleted_at.
--   * Idempotent: a second call returns the first call's stamp with
--     already = true and changes nothing.
--   * No time limit. Like Messenger: you can unsend your own message any time.
--     A limit would mostly stop people cleaning up an old mistake, and the
--     server would still have to enforce it (a client-side limit is no limit).
--   * One row lock (`for update`), so two calls at once take turns and the
--     second sees the first's stamp.
--
-- Guards:
--   sq8.message_unsend_guard (BEFORE INSERT on sq8_messages, every role)
--     * deleted_at is always null on a new row (nobody inserts a pre-unsent row).
--     * A new bump of an unsent message is refused: 'sq8_bump_original_missing',
--       the same answer as a deleted original. A retry of a stored row passes.
--   sq8.reaction_unsend_guard (BEFORE INSERT on sq8_message_reactions)
--     * Reacting to an unsent message: 'sq8_message_unsent'.
--
-- Push: nothing. sq8.notify_message_push is AFTER INSERT only, so the RPC's
-- UPDATEs never reach sq8-notify-message. The function also ignores UPDATE
-- and DELETE payloads and any record with deleted_at (defence in depth).
--
-- Realtime: sq8_messages is already in supabase_realtime and the app listens
-- to every event on it, so each member's app gets the row's UPDATE (with
-- deleted_at) and swaps the bubble for "Message unsent" live. The select
-- policy (members only) still decides who receives it.
--
-- Storage: photo files are NOT deleted here. Postgres can't delete storage
-- objects safely (the storage API owns the files), and 0034 has no delete
-- policy. 0038 makes an unsent message's files unreadable instead, so no new
-- signed URL is issued for them. Removing the bytes is a later service-role job.
--
-- Errors (SQLSTATE P0001; PostgREST returns HTTP 400 with the code in
-- "message"). The app matches the code:
--   sq8_unsend_not_signed_in  no auth.uid()
--   sq8_unsend_not_found      no such message in a squad you're in
--   sq8_unsend_not_sender     it's someone else's message
--   sq8_message_unsent        reacting to an unsent message

alter table public.sq8_messages
  add column if not exists deleted_at timestamptz;

create or replace function public.sq8_unsend_message(message uuid)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  caller uuid := (select auth.uid());
  target_squad uuid;
  target_sender uuid;
  gone timestamptz;
  has_attachments boolean;
begin
  if caller is null then
    raise exception 'sq8_unsend_not_signed_in'
      using errcode = 'P0001', hint = 'Sign in to unsend a message.';
  end if;

  select messages.squad_id, messages.sender_id, messages.deleted_at
    into target_squad, target_sender, gone
  from public.sq8_messages as messages
  where messages.id = message
  for update;

  if not found or not sq8.is_member(target_squad) then
    raise exception 'sq8_unsend_not_found'
      using errcode = 'P0001', hint = 'That message is not in this chat.';
  end if;
  if target_sender is distinct from caller then
    raise exception 'sq8_unsend_not_sender'
      using errcode = 'P0001', hint = 'You can only unsend your own messages.';
  end if;

  if gone is not null then
    return jsonb_build_object('id', message, 'deleted_at', gone, 'already', true);
  end if;

  gone := now();
  update public.sq8_messages
     set deleted_at = gone,
         body = 'Message unsent'
   where id = message;

  -- 0035's column, only when it's there (this file doesn't need 0035).
  select exists (
    select 1 from information_schema.columns
    where table_schema = 'public'
      and table_name = 'sq8_messages'
      and column_name = 'attachments'
  ) into has_attachments;
  if has_attachments then
    execute 'update public.sq8_messages set attachments = ''[]''::jsonb '
         || 'where id = $1 and attachments is not null'
      using message;
  end if;

  -- Bumps quoting it stop quoting it.
  update public.sq8_messages
     set body = 'Bumped: Message unsent'
   where bump_of_id = message
     and kind = 'bump';

  delete from public.sq8_message_reactions where message_id = message;

  return jsonb_build_object('id', message, 'deleted_at', gone, 'already', false);
end;
$$;

revoke all on function public.sq8_unsend_message(uuid) from public, anon;
grant execute on function public.sq8_unsend_message(uuid) to authenticated;

create or replace function sq8.message_unsend_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  -- A new row is never already unsent.
  new.deleted_at := null;

  if new.kind is distinct from 'bump' or new.bump_of_id is null then
    return new;
  end if;
  -- A retry of a stored row: let the primary key decide.
  if exists (select 1 from public.sq8_messages where id = new.id) then
    return new;
  end if;
  if exists (
    select 1 from public.sq8_messages
    where id = new.bump_of_id and deleted_at is not null
  ) then
    raise exception 'sq8_bump_original_missing'
      using errcode = 'P0001', hint = 'That message was unsent.';
  end if;
  return new;
end;
$$;

revoke all on function sq8.message_unsend_guard() from public, anon, authenticated;

drop trigger if exists sq8_messages_unsend_guard on public.sq8_messages;
create trigger sq8_messages_unsend_guard
  before insert on public.sq8_messages
  for each row execute function sq8.message_unsend_guard();

create or replace function sq8.reaction_unsend_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if exists (
    select 1 from public.sq8_messages
    where id = new.message_id and deleted_at is not null
  ) then
    raise exception 'sq8_message_unsent'
      using errcode = 'P0001', hint = 'That message was unsent.';
  end if;
  return new;
end;
$$;

revoke all on function sq8.reaction_unsend_guard() from public, anon, authenticated;

drop trigger if exists sq8_message_reactions_unsend_guard on public.sq8_message_reactions;
create trigger sq8_message_reactions_unsend_guard
  before insert on public.sq8_message_reactions
  for each row execute function sq8.reaction_unsend_guard();

-- Down (commented out; run by hand only, after the build that unsends is gone):
-- drop trigger if exists sq8_message_reactions_unsend_guard on public.sq8_message_reactions;
-- drop trigger if exists sq8_messages_unsend_guard on public.sq8_messages;
-- drop function if exists sq8.reaction_unsend_guard();
-- drop function if exists sq8.message_unsend_guard();
-- drop function if exists public.sq8_unsend_message(uuid);
-- alter table public.sq8_messages drop column if exists deleted_at;
-- (Unsent rows keep the body 'Message unsent' after the down; the content is gone.)
