-- Proposed. NOT applied. Needs Spencer's yes before it goes live.
-- Push to more than one app bundle (the TestFlight build is SquadPulse,
-- com.example.codSquadApp; the repo's bundle id is com.spencereese.squadsync).
-- APNs refuses a send whose apns-topic is not the bundle id of the app that
-- got the token (400 DeviceTokenNotForTopic). Today sq8-notify-message sends
-- every iOS token with the one secret APNS_BUNDLE_ID, so tokens from the other
-- app never arrive.
--
-- What this adds, on the existing 0012 table (no second token table):
--   * sq8_device_tokens.bundle_id (nullable). Null means "not recorded": the
--     sender keeps using APNS_BUNDLE_ID, exactly as before.
--   * public.sq8_register_device_token gains an optional third argument
--     device_bundle_id (default null). The old 2-argument function is dropped
--     so PostgREST never has two candidates; a 2-argument call from an older
--     build still resolves to the new function through the default. A call
--     without a bundle keeps a bundle already stored for that token.
--   * sq8_device_tokens.apns_environment (nullable, 'sandbox' or
--     'production'). Null means "not recorded": the sender keeps using the
--     one global APNS_SANDBOX setting, exactly as before. A development-signed
--     build gets a sandbox token; a TestFlight or App Store build gets a
--     production token. Apple refuses a token sent to the other host with
--     400 BadDeviceToken.
--   * public.sq8_register_device_token also gains an optional fourth argument
--     device_apns_environment (default null), with the same keep-if-omitted
--     rule. Anything other than sandbox/production is not stored.
--   * sq8.message_push_targets / public.sq8_message_push_targets (0012) and
--     sq8.thread_push_targets / public.sq8_thread_push_targets (0026) also
--     return bundle_id and apns_environment. Their rows and rules (drop the
--     sender, thread members only, service role only) are unchanged.
-- Additive and idempotent: running it again is safe. No policy, Auth, or
-- table privilege change. authenticated cannot list other people's tokens.
-- Apply after 0012 and 0026. Deploy order: this file, then the
-- sq8-notify-message build from the same branch (the old function ignores the
-- extra column; the new function treats a missing column as "not recorded").

alter table public.sq8_device_tokens
  add column if not exists bundle_id text;

alter table public.sq8_device_tokens
  add column if not exists apns_environment text;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'sq8_device_tokens_apns_environment'
      and conrelid = 'public.sq8_device_tokens'::regclass
  ) then
    alter table public.sq8_device_tokens
      add constraint sq8_device_tokens_apns_environment
      check (apns_environment is null or apns_environment in ('sandbox', 'production'));
  end if;
end $$;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conname = 'sq8_device_tokens_bundle_id_shape'
      and conrelid = 'public.sq8_device_tokens'::regclass
  ) then
    alter table public.sq8_device_tokens
      add constraint sq8_device_tokens_bundle_id_shape
      check (
        bundle_id is null
        or (char_length(bundle_id) between 1 and 255 and bundle_id ~ '^[A-Za-z0-9.-]+$')
      );
  end if;
end $$;

-- Register: same checks as 0012, plus the optional bundle.
drop function if exists public.sq8_register_device_token(text, text);
drop function if exists public.sq8_register_device_token(text, text, text);

create or replace function public.sq8_register_device_token(
  device_token text,
  device_platform text,
  device_bundle_id text default null,
  device_apns_environment text default null
)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  me uuid := (select auth.uid());
  bundle text := nullif(btrim(device_bundle_id), '');
  apns_env text := lower(nullif(btrim(device_apns_environment), ''));
begin
  if me is null then
    raise exception 'sq8_device_token_signed_out' using errcode = '42501';
  end if;
  if device_platform is null or device_platform not in ('ios', 'android') then
    raise exception 'sq8_device_token_platform' using errcode = '22023';
  end if;
  if device_token is null or char_length(btrim(device_token)) = 0 then
    raise exception 'sq8_device_token_blank' using errcode = '22023';
  end if;
  -- A malformed bundle is not stored; the token itself is still registered.
  if bundle is not null
     and (char_length(bundle) > 255 or bundle !~ '^[A-Za-z0-9.-]+$') then
    bundle := null;
  end if;
  if apns_env is not null and apns_env not in ('sandbox', 'production') then
    apns_env := null;
  end if;

  insert into public.sq8_device_tokens as registered (user_id, token, platform, bundle_id, apns_environment)
  values (me, btrim(device_token), device_platform, bundle, apns_env)
  on conflict (user_id, token) do update
    set platform = excluded.platform,
        bundle_id = coalesce(excluded.bundle_id, registered.bundle_id),
        apns_environment = coalesce(excluded.apns_environment, registered.apns_environment),
        updated_at = now();
end;
$$;

revoke all on function public.sq8_register_device_token(text, text, text, text) from public, anon;
grant execute on function public.sq8_register_device_token(text, text, text, text) to authenticated;

-- Squad message targets: same rows as 0012, plus bundle_id and apns_environment.
drop function if exists public.sq8_message_push_targets(uuid, uuid);
drop function if exists sq8.message_push_targets(uuid, uuid);

create function sq8.message_push_targets(
  squad uuid,
  sender uuid
)
returns table (user_id uuid, token text, platform text, bundle_id text, apns_environment text)
language sql
stable
security definer
set search_path = ''
as $$
  select tokens.user_id, tokens.token, tokens.platform, tokens.bundle_id, tokens.apns_environment
  from public.sq8_squad_members as members
  join public.sq8_device_tokens as tokens
    on tokens.user_id = members.user_id
  where members.squad_id = squad
    and members.user_id is distinct from sender;
$$;

revoke all on function sq8.message_push_targets(uuid, uuid) from public, anon, authenticated;

create function public.sq8_message_push_targets(
  squad uuid,
  sender uuid
)
returns table (user_id uuid, token text, platform text, bundle_id text, apns_environment text)
language sql
stable
security definer
set search_path = ''
as $$
  select targets.user_id, targets.token, targets.platform, targets.bundle_id, targets.apns_environment
  from sq8.message_push_targets(squad, sender) as targets;
$$;

revoke all on function public.sq8_message_push_targets(uuid, uuid)
  from public, anon, authenticated;

-- Side-thread reply targets: same rows as 0026, plus bundle_id and apns_environment.
drop function if exists public.sq8_thread_push_targets(uuid, uuid);
drop function if exists sq8.thread_push_targets(uuid, uuid);

create function sq8.thread_push_targets(
  thread uuid,
  sender uuid
)
returns table (user_id uuid, token text, platform text, bundle_id text, apns_environment text)
language sql
stable
security definer
set search_path = ''
as $$
  select tokens.user_id, tokens.token, tokens.platform, tokens.bundle_id, tokens.apns_environment
  from public.sq8_threads as threads
  join public.sq8_thread_members as members
    on members.thread_id = threads.id
  join public.sq8_squad_members as squad_members
    on squad_members.squad_id = threads.squad_id
   and squad_members.user_id = members.user_id
  join public.sq8_device_tokens as tokens
    on tokens.user_id = members.user_id
  where threads.id = thread
    and members.user_id is distinct from sender
    and not exists (
      select 1
      from public.sq8_device_tokens as own
      where own.user_id = sender
        and own.token = tokens.token
    );
$$;

revoke all on function sq8.thread_push_targets(uuid, uuid) from public, anon, authenticated;

create function public.sq8_thread_push_targets(
  thread uuid,
  sender uuid
)
returns table (user_id uuid, token text, platform text, bundle_id text, apns_environment text)
language sql
stable
security definer
set search_path = ''
as $$
  select targets.user_id, targets.token, targets.platform, targets.bundle_id, targets.apns_environment
  from sq8.thread_push_targets(thread, sender) as targets;
$$;

revoke all on function public.sq8_thread_push_targets(uuid, uuid)
  from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_roles where rolname = 'service_role') then
    execute 'grant execute on function public.sq8_message_push_targets(uuid, uuid) to service_role';
    execute 'grant execute on function public.sq8_thread_push_targets(uuid, uuid) to service_role';
  end if;
end $$;

-- Down (commented out; run by hand only if this file must be undone). Re-run
-- the function blocks of 0012 and 0026 afterwards to restore their 3-column
-- targets and the 2-argument register function.
-- drop function if exists public.sq8_register_device_token(text, text, text, text);
-- drop function if exists public.sq8_message_push_targets(uuid, uuid);
-- drop function if exists sq8.message_push_targets(uuid, uuid);
-- drop function if exists public.sq8_thread_push_targets(uuid, uuid);
-- drop function if exists sq8.thread_push_targets(uuid, uuid);
-- alter table public.sq8_device_tokens drop constraint if exists sq8_device_tokens_bundle_id_shape;
-- alter table public.sq8_device_tokens drop column if exists bundle_id;
-- alter table public.sq8_device_tokens drop constraint if exists sq8_device_tokens_apns_environment;
-- alter table public.sq8_device_tokens drop column if exists apns_environment;
