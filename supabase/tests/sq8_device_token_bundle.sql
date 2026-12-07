-- 0039 device token bundle: the app's bundle id is stored with its token and
-- comes back from the push target lists. Not the live project.
\set ON_ERROR_STOP on

insert into auth.users (id, email) values
  ('cf000000-0000-4000-8000-000000000001', 'bundle-owner@example.com'),
  ('cf000000-0000-4000-8000-000000000002', 'bundle-mate@example.com'),
  ('cf000000-0000-4000-8000-000000000003', 'bundle-outsider@example.com');

insert into public.sq8_squads (id, owner_id)
values ('cf100000-0000-4000-8000-000000000001', 'cf000000-0000-4000-8000-000000000001');

insert into public.sq8_squad_members (squad_id, user_id)
values ('cf100000-0000-4000-8000-000000000001', 'cf000000-0000-4000-8000-000000000002');

-- Only the 4-argument register function exists, so PostgREST has one candidate.
do $$
declare
  n integer;
begin
  select count(*) into n
  from pg_proc
  where proname = 'sq8_register_device_token'
    and pronamespace = 'public'::regnamespace;
  if n <> 1 then
    raise exception 'expected one sq8_register_device_token, found %', n;
  end if;
  if to_regprocedure('public.sq8_register_device_token(text, text, text, text)') is null then
    raise exception 'the 4-argument register function is missing';
  end if;
end $$;

-- anon cannot register, with or without a bundle.
set role anon;
do $$
begin
  perform public.sq8_register_device_token('anon-token', 'ios', 'com.example.codSquadApp');
  raise exception 'anon registered a token';
exception
  when insufficient_privilege then
    null;
end $$;
reset role;

-- The mate runs the SquadPulse build.
select set_config('request.jwt.claim.sub', 'cf000000-0000-4000-8000-000000000002', false);
set role authenticated;

-- An older build's 2-argument call still works and records no bundle.
select public.sq8_register_device_token(device_token => 'mate-old', device_platform => 'ios');

do $$
declare
  b text;
begin
  select bundle_id into b from public.sq8_device_tokens where token = 'mate-old';
  if b is not null then
    raise exception 'a 2-argument call recorded bundle %', b;
  end if;
end $$;

select public.sq8_register_device_token('mate-pulse', 'ios', 'com.example.codSquadApp');

do $$
declare
  b text;
begin
  select bundle_id into b from public.sq8_device_tokens where token = 'mate-pulse';
  if b is distinct from 'com.example.codSquadApp' then
    raise exception 'bundle was %', b;
  end if;
end $$;

-- The same token registered again without a bundle (an older build) keeps it.
select public.sq8_register_device_token('mate-pulse', 'ios');

-- A malformed bundle is dropped, and the token is still registered.
select public.sq8_register_device_token('mate-bad', 'ios', 'not a bundle!');

do $$
declare
  b text;
  n integer;
begin
  select bundle_id into b from public.sq8_device_tokens where token = 'mate-pulse';
  if b is distinct from 'com.example.codSquadApp' then
    raise exception 'a call without a bundle wiped it: %', b;
  end if;
  select count(*) into n from public.sq8_device_tokens where token = 'mate-bad';
  if n <> 1 then
    raise exception 'a malformed bundle stopped the token from being registered';
  end if;
  select bundle_id into b from public.sq8_device_tokens where token = 'mate-bad';
  if b is not null then
    raise exception 'a malformed bundle was stored: %', b;
  end if;
end $$;

-- The same token moves to the SquadSync build: the bundle follows it.
select public.sq8_register_device_token('mate-pulse', 'ios', ' com.spencereese.squadsync ');

do $$
declare
  b text;
begin
  select bundle_id into b from public.sq8_device_tokens where token = 'mate-pulse';
  if b is distinct from 'com.spencereese.squadsync' then
    raise exception 'bundle did not follow the app: %', b;
  end if;
end $$;

reset role;

-- The owner runs SquadPulse too.
select set_config('request.jwt.claim.sub', 'cf000000-0000-4000-8000-000000000001', false);
set role authenticated;
select public.sq8_register_device_token('owner-pulse', 'ios', 'com.example.codSquadApp');

-- Signed-in people still cannot list push targets.
do $$
begin
  perform public.sq8_message_push_targets(
    'cf100000-0000-4000-8000-000000000001',
    'cf000000-0000-4000-8000-000000000001'
  );
  raise exception 'authenticated listed push targets';
exception
  when insufficient_privilege then
    null;
end $$;

do $$
begin
  perform public.sq8_thread_push_targets(
    'cf100000-0000-4000-8000-000000000001',
    'cf000000-0000-4000-8000-000000000001'
  );
  raise exception 'authenticated listed thread push targets';
exception
  when insufficient_privilege then
    null;
end $$;
reset role;

-- Squad targets for a message from the owner: the mate's three tokens, each
-- with its bundle (null when none was recorded).
do $$
declare
  n integer;
  pulse integer;
  blank integer;
begin
  select count(*),
         count(*) filter (where bundle_id = 'com.spencereese.squadsync'),
         count(*) filter (where bundle_id is null)
    into n, pulse, blank
  from public.sq8_message_push_targets(
    'cf100000-0000-4000-8000-000000000001',
    'cf000000-0000-4000-8000-000000000001'
  );
  if n <> 3 or pulse <> 1 or blank <> 2 then
    raise exception 'squad targets: % rows, % squadsync, % null', n, pulse, blank;
  end if;

  select count(*) into n
  from sq8.message_push_targets(
    'cf100000-0000-4000-8000-000000000001',
    'cf000000-0000-4000-8000-000000000002'
  )
  where user_id = 'cf000000-0000-4000-8000-000000000002';
  if n <> 0 then
    raise exception 'sender was included in their own push targets';
  end if;

  select count(*) into n
  from public.sq8_message_push_targets(
    'cf100000-0000-4000-8000-000000000001',
    'cf000000-0000-4000-8000-000000000002'
  )
  where bundle_id = 'com.example.codSquadApp';
  if n <> 1 then
    raise exception 'owner SquadPulse token missing from targets (%)', n;
  end if;
end $$;

-- Side-thread targets carry the bundle too.
insert into public.sq8_threads (id, squad_id, kind, title, created_by)
values ('cf200000-0000-4000-8000-000000000001', 'cf100000-0000-4000-8000-000000000001', 'dm', null,
        'cf000000-0000-4000-8000-000000000001');
insert into public.sq8_thread_members (thread_id, user_id, added_by)
values
  ('cf200000-0000-4000-8000-000000000001', 'cf000000-0000-4000-8000-000000000001', 'cf000000-0000-4000-8000-000000000001'),
  ('cf200000-0000-4000-8000-000000000001', 'cf000000-0000-4000-8000-000000000002', 'cf000000-0000-4000-8000-000000000001');

do $$
declare
  n integer;
begin
  select count(*) into n
  from public.sq8_thread_push_targets(
    'cf200000-0000-4000-8000-000000000001',
    'cf000000-0000-4000-8000-000000000001'
  )
  where bundle_id = 'com.spencereese.squadsync';
  if n <> 1 then
    raise exception 'thread targets lost the bundle (%)', n;
  end if;
end $$;

-- Grants after the drop and recreate: service_role can execute when it exists,
-- and anon / authenticated cannot.
do $$
declare
  f text;
begin
  foreach f in array array['public.sq8_message_push_targets(uuid, uuid)', 'public.sq8_thread_push_targets(uuid, uuid)']
  loop
    if has_function_privilege('anon', f, 'execute') or has_function_privilege('authenticated', f, 'execute') then
      raise exception '% is executable by anon or authenticated', f;
    end if;
    if exists (select 1 from pg_roles where rolname = 'service_role')
       and not has_function_privilege('service_role', f, 'execute') then
      raise exception 'service_role cannot execute %', f;
    end if;
  end loop;
  if has_function_privilege('anon', 'public.sq8_register_device_token(text, text, text, text)', 'execute') then
    raise exception 'anon can execute the register function';
  end if;
  if not has_function_privilege('authenticated', 'public.sq8_register_device_token(text, text, text, text)', 'execute') then
    raise exception 'authenticated cannot execute the register function';
  end if;
end $$;

-- APNs environment (sandbox / production) per token.
select set_config('request.jwt.claim.sub', 'cf000000-0000-4000-8000-000000000002', false);
set role authenticated;

-- The mate's TestFlight build records production; a development build records sandbox.
select public.sq8_register_device_token('mate-pulse', 'ios', 'com.example.codSquadApp', 'production');
select public.sq8_register_device_token('mate-dev', 'ios', 'com.spencereese.squadsync', ' Sandbox ');
-- Older builds send no environment: nothing recorded.
select public.sq8_register_device_token('mate-noenv', 'ios', 'com.example.codSquadApp');
-- An unknown environment is not stored; the token is still registered.
select public.sq8_register_device_token('mate-oddenv', 'ios', null, 'staging');

do $$
declare
  e text;
  n integer;
begin
  select apns_environment into e from public.sq8_device_tokens where token = 'mate-pulse';
  if e is distinct from 'production' then
    raise exception 'mate-pulse environment was %', e;
  end if;
  select apns_environment into e from public.sq8_device_tokens where token = 'mate-dev';
  if e is distinct from 'sandbox' then
    raise exception 'mate-dev environment was %', e;
  end if;
  select apns_environment into e from public.sq8_device_tokens where token = 'mate-noenv';
  if e is not null then
    raise exception 'a call without an environment recorded %', e;
  end if;
  select count(*) into n from public.sq8_device_tokens where token = 'mate-oddenv';
  if n <> 1 then
    raise exception 'an unknown environment stopped the token from being registered';
  end if;
  select apns_environment into e from public.sq8_device_tokens where token = 'mate-oddenv';
  if e is not null then
    raise exception 'an unknown environment was stored: %', e;
  end if;
end $$;

-- A later call without an environment keeps the stored one; a new one replaces it.
select public.sq8_register_device_token('mate-pulse', 'ios');
do $$
declare
  e text;
begin
  select apns_environment into e from public.sq8_device_tokens where token = 'mate-pulse';
  if e is distinct from 'production' then
    raise exception 'a call without an environment wiped it: %', e;
  end if;
end $$;

select public.sq8_register_device_token('mate-dev', 'ios', null, 'production');
do $$
declare
  e text;
  b text;
begin
  select apns_environment, bundle_id into e, b from public.sq8_device_tokens where token = 'mate-dev';
  if e is distinct from 'production' then
    raise exception 'environment did not follow the build: %', e;
  end if;
  if b is distinct from 'com.spencereese.squadsync' then
    raise exception 'a call without a bundle wiped it: %', b;
  end if;
end $$;

reset role;

-- The table check refuses anything but sandbox / production.
do $$
begin
  update public.sq8_device_tokens set apns_environment = 'staging' where token = 'mate-dev';
  raise exception 'the environment check let staging through';
exception
  when check_violation then
    null;
end $$;

-- Both target lists return the environment.
do $$
declare
  n integer;
begin
  select count(*) into n
  from public.sq8_message_push_targets(
    'cf100000-0000-4000-8000-000000000001',
    'cf000000-0000-4000-8000-000000000001'
  )
  where token = 'mate-pulse' and apns_environment = 'production' and bundle_id = 'com.example.codSquadApp';
  if n <> 1 then
    raise exception 'squad targets lost the environment (%)', n;
  end if;

  select count(*) into n
  from public.sq8_thread_push_targets(
    'cf200000-0000-4000-8000-000000000001',
    'cf000000-0000-4000-8000-000000000001'
  )
  where token = 'mate-pulse' and apns_environment = 'production';
  if n <> 1 then
    raise exception 'thread targets lost the environment (%)', n;
  end if;
end $$;

-- The harness applies 0039 twice before this file; it must leave one of each function.

do $$
declare
  n integer;
begin
  select count(*) into n
  from pg_proc
  where proname in ('sq8_register_device_token', 'sq8_message_push_targets', 'sq8_thread_push_targets',
                'message_push_targets', 'thread_push_targets');
  if n <> 5 then
    raise exception 'rerun left % functions (expected 5: register, 2 squad, 2 thread)', n;
  end if;
end $$;
