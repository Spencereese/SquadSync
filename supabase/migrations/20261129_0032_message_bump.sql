-- 0032: bump a message.
--
-- Proposed. NOT applied. Needs Spencer's yes before it goes live.
-- Apply after 3 (sq8_messages) and 14 (reply_to_id). Running it again is safe.
-- Additive: two columns with defaults, two check constraints, two partial
-- indexes, one BEFORE INSERT guard, and one service-role read for the push.
-- No policy, grant to authenticated, or Auth change. Existing rows become
-- kind = 'text' through the column default (no table rewrite on Postgres 11+),
-- and an old build's insert, which never names the new columns, is unchanged.
--
-- A bump is a NEW row in sq8_messages (kind = 'bump', bump_of_id = the original).
-- It shows as the newest message ("Alex bumped a message" over a quote) and goes
-- through the existing sq8_messages_push webhook like any message. The original
-- row is never touched: its sent_at, body and position in history stay the same.
--
-- Shape rules (sq8_messages_kind, sq8_messages_bump_shape):
--   * kind is 'text' or 'bump'.
--   * A 'text' row never has bump_of_id.
--   * A NEW bump must name its original (the guard below). The table check is
--     only "kind = 'bump' or bump_of_id is null", not "iff", on purpose:
--     bump_of_id is ON DELETE SET NULL, and a strict iff check would make deleting
--     an original fail (or need CASCADE, which would silently delete everyone's
--     bump cards along with it, or RESTRICT, which would make an original that was
--     ever bumped undeletable, including by the squad cascade's ordering). With
--     SET NULL the bump card stays and the app says the original is gone. Today
--     nobody but the service role can delete a message at all (authenticated has
--     select and insert only), so a null bump_of_id only ever means "deleted by an
--     admin after it was bumped".
--
-- Guard (sq8.message_bump_guard, BEFORE INSERT, runs for every role):
--   * The original must exist, be in the same squad, and not be a bump itself
--     (no bump of a bump). An original in another squad gets the same answer as
--     a missing one. A row the insert policy will reject anyway (someone else's
--     sender_id, or a squad you're not in) skips the guard and is refused there.
--   * At most one bump per person per 60 seconds, and one bump of a given
--     original per 10 minutes (by anyone). Two transaction-scoped advisory locks
--     (person first, then original, always in that order, so they can't deadlock)
--     make concurrent bumps take turns, so two at once can't both pass.
--   * A bump's sent_at is the server's clock, so the limits can't be dodged by
--     a back-dated client time and the card really is the newest message.
--   * A retried insert of a bump that is already stored (same client id) passes
--     the guard untouched, so `resolution=ignore-duplicates` still keeps one row
--     and the retry isn't mistaken for a second bump.
--   * Membership is the existing insert policy (sender is you, you're in the
--     squad). Reads are the existing select policy (members only).
--
-- Errors (SQLSTATE P0001; PostgREST returns them as HTTP 400 with the text in
-- "message"). The app matches the text, not the wording around it:
--   sq8_bump_user_cooldown     you bumped something less than 60 seconds ago
--   sq8_bump_message_cooldown  this message was bumped less than 10 minutes ago
--   sq8_bump_of_bump           the target is itself a bump
--   sq8_bump_original_missing  no original named, it isn't on the server, or
--                              it's in another squad (the same answer on purpose)
--
-- The push banner needs the bump's kind in the webhook body. The live
-- sq8.notify_message_push sends only id, squad_id and sender_id, so file 0033
-- adds kind and bump_of_id to it. Without 0033 a bump still pushes, as the plain
-- "New message" banner.

alter table public.sq8_messages
  add column if not exists kind text not null default 'text';

alter table public.sq8_messages
  add column if not exists bump_of_id uuid
    references public.sq8_messages (id) on delete set null;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.sq8_messages'::regclass
      and conname = 'sq8_messages_kind'
  ) then
    alter table public.sq8_messages
      add constraint sq8_messages_kind check (kind in ('text', 'bump'));
  end if;
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.sq8_messages'::regclass
      and conname = 'sq8_messages_bump_shape'
  ) then
    alter table public.sq8_messages
      add constraint sq8_messages_bump_shape
        check (kind = 'bump' or bump_of_id is null);
  end if;
end $$;

-- The two rate-limit lookups. Partial, so plain messages don't pay for them.
create index if not exists sq8_messages_bumps_by_sender
  on public.sq8_messages (sender_id, sent_at desc)
  where kind = 'bump';

create index if not exists sq8_messages_bumps_by_original
  on public.sq8_messages (bump_of_id, sent_at desc)
  where kind = 'bump';

create or replace function sq8.message_bump_guard()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  original_squad uuid;
  original_kind text;
begin
  if new.kind is distinct from 'bump' then
    -- A plain message. sq8_messages_bump_shape rejects a bump_of_id on it.
    return new;
  end if;

  if new.bump_of_id is null then
    raise exception 'sq8_bump_original_missing'
      using errcode = 'P0001', hint = 'A bump has to name the message it bumps.';
  end if;

  -- Posting as someone else, or into a squad you're not in: the insert policy
  -- rejects the row. Say nothing here about other squads' messages.
  if (select auth.uid()) is not null
     and (new.sender_id is distinct from (select auth.uid())
          or not sq8.is_member(new.squad_id)) then
    return new;
  end if;

  -- A retry of a bump that's already stored: let the primary key decide.
  if exists (select 1 from public.sq8_messages where id = new.id) then
    return new;
  end if;

  select messages.squad_id, messages.kind
    into original_squad, original_kind
  from public.sq8_messages as messages
  where messages.id = new.bump_of_id;

  -- Another squad's message reads the same as a missing one, so a member
  -- can't use bumps to learn which ids exist elsewhere.
  if not found or original_squad is distinct from new.squad_id then
    raise exception 'sq8_bump_original_missing'
      using errcode = 'P0001', hint = 'That message is not in this chat.';
  end if;
  if original_kind = 'bump' then
    raise exception 'sq8_bump_of_bump'
      using errcode = 'P0001', hint = 'Bump the original message instead.';
  end if;

  -- Person first, then original: every bump takes them in this order.
  perform pg_advisory_xact_lock(hashtextextended('sq8_bump_sender:' || new.sender_id::text, 0));
  perform pg_advisory_xact_lock(hashtextextended('sq8_bump_original:' || new.bump_of_id::text, 0));

  -- Read after the locks (each statement here takes a fresh snapshot), so a
  -- bump committed while this one waited is seen.
  if exists (
    select 1 from public.sq8_messages as messages
    where messages.kind = 'bump'
      and messages.sender_id = new.sender_id
      and messages.sent_at > now() - interval '60 seconds'
  ) then
    raise exception 'sq8_bump_user_cooldown'
      using errcode = 'P0001', hint = 'One bump a minute.';
  end if;
  if exists (
    select 1 from public.sq8_messages as messages
    where messages.kind = 'bump'
      and messages.bump_of_id = new.bump_of_id
      and messages.sent_at > now() - interval '10 minutes'
  ) then
    raise exception 'sq8_bump_message_cooldown'
      using errcode = 'P0001', hint = 'That message was bumped in the last 10 minutes.';
  end if;

  new.sent_at := now();
  return new;
end;
$$;

revoke all on function sq8.message_bump_guard() from public, anon, authenticated;

drop trigger if exists sq8_messages_bump_guard on public.sq8_messages;
create trigger sq8_messages_bump_guard
  before insert on public.sq8_messages
  for each row execute function sq8.message_bump_guard();

-- What a bump's push says: who bumped and the original's text. One row when
-- the message exists, none otherwise. original_body is null when the message
-- isn't a bump or its original is gone.
create or replace function sq8.bump_push_context(message uuid)
returns table (kind text, bumper_name text, original_body text)
language sql
stable
security definer
set search_path = ''
as $$
  select bumps.kind, profiles.display_name, originals.body
  from public.sq8_messages as bumps
  left join public.sq8_profiles as profiles
    on profiles.id = bumps.sender_id
  left join public.sq8_messages as originals
    on originals.id = bumps.bump_of_id
   and originals.squad_id = bumps.squad_id
  where bumps.id = message;
$$;

revoke all on function sq8.bump_push_context(uuid) from public, anon, authenticated;

create or replace function public.sq8_bump_push_context(message uuid)
returns table (kind text, bumper_name text, original_body text)
language sql
stable
security definer
set search_path = ''
as $$
  select context.kind, context.bumper_name, context.original_body
  from sq8.bump_push_context(message) as context;
$$;

revoke all on function public.sq8_bump_push_context(uuid) from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.sq8_bump_push_context(uuid) to service_role';
  end if;
end $$;

-- Down (commented out; run by hand only if this file must be undone, and only
-- after the app build that bumps is gone; it deletes every bump row):
-- drop function if exists public.sq8_bump_push_context(uuid);
-- drop function if exists sq8.bump_push_context(uuid);
-- drop trigger if exists sq8_messages_bump_guard on public.sq8_messages;
-- drop function if exists sq8.message_bump_guard();
-- delete from public.sq8_messages where kind = 'bump';
-- drop index if exists public.sq8_messages_bumps_by_original;
-- drop index if exists public.sq8_messages_bumps_by_sender;
-- alter table public.sq8_messages drop constraint if exists sq8_messages_bump_shape;
-- alter table public.sq8_messages drop constraint if exists sq8_messages_kind;
-- alter table public.sq8_messages drop column if exists bump_of_id;
-- alter table public.sq8_messages drop column if exists kind;
