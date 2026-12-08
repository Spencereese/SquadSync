-- 0040 bump push context: the original's sender name and unsent flag, the old
-- three columns unchanged, and service-role-only execute after the drop and
-- recreate. Local throwaway only. Not the live project.
--
-- run.sh applies this after 0040. It also applies 0040 once more here, so the
-- file is proven re-runnable, and captures the old shape first by comparing
-- the first three columns with what 0035 returned.
\set ON_ERROR_STOP on

insert into auth.users (id, email) values
  ('d4000000-0000-4000-8000-000000000001', 'bump40-jordan@example.com'),
  ('d4000000-0000-4000-8000-000000000002', 'bump40-alex@example.com');

update public.sq8_profiles set display_name = 'Jordan'
  where id = 'd4000000-0000-4000-8000-000000000001';
update public.sq8_profiles set display_name = 'Alex'
  where id = 'd4000000-0000-4000-8000-000000000002';

insert into public.sq8_squads (id, owner_id)
values ('d4100000-0000-4000-8000-000000000001', 'd4000000-0000-4000-8000-000000000001');
insert into public.sq8_squad_members (squad_id, user_id)
values ('d4100000-0000-4000-8000-000000000001', 'd4000000-0000-4000-8000-000000000002');

-- Alex: a text message, a two-photo message with a caption, and a message Alex
-- later unsends. Jordan bumps each.
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at) values
  ('d4200000-0000-4000-8000-000000000001', 'd4100000-0000-4000-8000-000000000001',
   'd4000000-0000-4000-8000-000000000002', 'Who''s on tonight?', now() - interval '2 hours');
insert into storage.objects (bucket_id, name, owner_id) values
  ('sq8-chat-media', 'd4100000-0000-4000-8000-000000000001/d4200000-0000-4000-8000-000000000002/0.jpg', 'd4000000-0000-4000-8000-000000000002'),
  ('sq8-chat-media', 'd4100000-0000-4000-8000-000000000001/d4200000-0000-4000-8000-000000000002/1.jpg', 'd4000000-0000-4000-8000-000000000002');
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, attachments) values
  ('d4200000-0000-4000-8000-000000000002', 'd4100000-0000-4000-8000-000000000001',
   'd4000000-0000-4000-8000-000000000002', 'Lobby''s up', now() - interval '2 hours', 'photo',
   '[{"path":"d4100000-0000-4000-8000-000000000001/d4200000-0000-4000-8000-000000000002/0.jpg","width":10,"height":10,"bytes":10,"mime":"image/jpeg"},
     {"path":"d4100000-0000-4000-8000-000000000001/d4200000-0000-4000-8000-000000000002/1.jpg","width":10,"height":10,"bytes":10,"mime":"image/jpeg"}]');
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at) values
  ('d4200000-0000-4000-8000-000000000003', 'd4100000-0000-4000-8000-000000000001',
   'd4000000-0000-4000-8000-000000000002', 'secret plan for friday', now() - interval '2 hours');

insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id) values
  ('d4300000-0000-4000-8000-000000000001', 'd4100000-0000-4000-8000-000000000001',
   'd4000000-0000-4000-8000-000000000001', 'Bumped: Who''s on tonight?', now() - interval '1 hour',
   'bump', 'd4200000-0000-4000-8000-000000000001');
update public.sq8_messages set sent_at = sent_at - interval '2 minutes'
 where id = 'd4300000-0000-4000-8000-000000000001';
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id) values
  ('d4300000-0000-4000-8000-000000000002', 'd4100000-0000-4000-8000-000000000001',
   'd4000000-0000-4000-8000-000000000001', 'Bumped: 2 photos', now() - interval '1 hour' + interval '2 minutes',
   'bump', 'd4200000-0000-4000-8000-000000000002');
update public.sq8_messages set sent_at = sent_at - interval '2 minutes'
 where id = 'd4300000-0000-4000-8000-000000000002';
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id) values
  ('d4300000-0000-4000-8000-000000000003', 'd4100000-0000-4000-8000-000000000001',
   'd4000000-0000-4000-8000-000000000001', 'Bumped: secret plan for friday', now() - interval '1 hour' + interval '5 minutes',
   'bump', 'd4200000-0000-4000-8000-000000000003');

-- A photo Alex later unsends, bumped by Jordan.
insert into storage.objects (bucket_id, name, owner_id) values
  ('sq8-chat-media', 'd4100000-0000-4000-8000-000000000001/d4200000-0000-4000-8000-000000000004/0.jpg', 'd4000000-0000-4000-8000-000000000002');
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, attachments) values
  ('d4200000-0000-4000-8000-000000000004', 'd4100000-0000-4000-8000-000000000001',
   'd4000000-0000-4000-8000-000000000002', 'my holiday address', now() - interval '2 hours', 'photo',
   '[{"path":"d4100000-0000-4000-8000-000000000001/d4200000-0000-4000-8000-000000000004/0.jpg","width":10,"height":10,"bytes":10,"mime":"image/jpeg"}]');
update public.sq8_messages set sent_at = sent_at - interval '2 minutes'
 where id = 'd4300000-0000-4000-8000-000000000003';
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id) values
  ('d4300000-0000-4000-8000-000000000004', 'd4100000-0000-4000-8000-000000000001',
   'd4000000-0000-4000-8000-000000000001', 'Bumped: Photo', now(),
   'bump', 'd4200000-0000-4000-8000-000000000004');

-- Alex unsends the third message (0036). The bump of it stays.
select set_config('request.jwt.claim.sub', 'd4000000-0000-4000-8000-000000000002', false);
set role authenticated;
select public.sq8_unsend_message('d4200000-0000-4000-8000-000000000003');
select public.sq8_unsend_message('d4200000-0000-4000-8000-000000000004');
reset role;

-- The result shape: five columns, the first three exactly as before 0040.
do $$
declare
  cols text;
begin
  select string_agg(pg_get_function_result(p.oid), ' | ')
    into cols
  from pg_proc p
  where p.proname in ('bump_push_context', 'sq8_bump_push_context');
  if cols <> 'TABLE(kind text, bumper_name text, original_body text, original_sender_name text, original_unsent boolean) | TABLE(kind text, bumper_name text, original_body text, original_sender_name text, original_unsent boolean)' then
    raise exception 'unexpected result shapes: %', cols;
  end if;
end $$;

-- Text original: bumper Jordan, original sender Alex, text kept, not unsent.
do $$
declare
  row record;
begin
  select * into row from public.sq8_bump_push_context('d4300000-0000-4000-8000-000000000001');
  if row.kind <> 'bump' or row.bumper_name <> 'Jordan' or row.original_body <> 'Who''s on tonight?'
     or row.original_sender_name <> 'Alex' or row.original_unsent then
    raise exception 'text bump context wrong: %', row;
  end if;
  -- The old call shape, as the deployed v13 function reads it: the three old
  -- columns by name.
  perform kind, bumper_name, original_body
    from public.sq8_bump_push_context('d4300000-0000-4000-8000-000000000001');
end $$;

-- Photo original: 0035's wording, plus the sender.
do $$
declare
  row record;
begin
  select * into row from public.sq8_bump_push_context('d4300000-0000-4000-8000-000000000002');
  if row.original_body <> '2 photos: Lobby''s up' or row.original_sender_name <> 'Alex' or row.original_unsent then
    raise exception 'photo bump context wrong: %', row;
  end if;
end $$;

-- Unsent original: no text at all, flagged unsent. The sender name is still
-- returned, but the edge function never prefixes it (body "Message unsent").
do $$
declare
  row record;
begin
  select * into row from public.sq8_bump_push_context('d4300000-0000-4000-8000-000000000003');
  if row.original_body <> 'Message unsent' or not row.original_unsent then
    raise exception 'unsent original leaked or not flagged: %', row;
  end if;
  if row.original_body like '%secret%' then
    raise exception 'unsent text came back: %', row.original_body;
  end if;
  if row.bumper_name <> 'Jordan' then
    raise exception 'bumper lost: %', row;
  end if;
end $$;

-- Unsent photo original: "Message unsent", not "Photo: ..." with the caption.
do $$
declare
  row record;
begin
  select * into row from public.sq8_bump_push_context('d4300000-0000-4000-8000-000000000004');
  if row.original_body <> 'Message unsent' or not row.original_unsent or row.original_body like '%holiday%' then
    raise exception 'unsent photo original leaked or not flagged: %', row;
  end if;
end $$;

-- A plain message and a missing id behave as before.
do $$
declare
  row record;
begin
  select * into row from public.sq8_bump_push_context('d4200000-0000-4000-8000-000000000001');
  if row.kind <> 'text' or row.original_body is not null or row.original_sender_name is not null then
    raise exception 'a plain message got a bump context: %', row;
  end if;
  if exists (select 1 from public.sq8_bump_push_context('d4999999-0000-4000-8000-000000000000')) then
    raise exception 'a missing message got a push context';
  end if;
end $$;

-- Re-running 0040 is safe (drop and recreate). Supabase's default privileges
-- grant execute on new public functions to anon and authenticated, so set that
-- up first: the revoke in 0040 has to win over it.
do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'service_role') then
    create role service_role nologin;
  end if;
end $$;
alter default privileges for role postgres in schema public
  grant execute on functions to anon, authenticated, service_role;

\i :root/migrations/20261207_0040_bump_push_original_sender.sql

do $$
declare
  row record;
begin
  select * into row from public.sq8_bump_push_context('d4300000-0000-4000-8000-000000000001');
  if row.original_sender_name <> 'Alex' then
    raise exception 'rerunning 0040 lost the sender: %', row;
  end if;
end $$;

-- Grants: anon and authenticated cannot execute either function, as a
-- privilege check and as a real call. service_role can execute the public
-- wrapper (when the role exists here).
do $$
declare
  f text;
begin
  foreach f in array array['public.sq8_bump_push_context(uuid)', 'sq8.bump_push_context(uuid)']
  loop
    if has_function_privilege('anon', f, 'execute') or has_function_privilege('authenticated', f, 'execute') then
      raise exception '% is executable by anon or authenticated', f;
    end if;
  end loop;
  if exists (select 1 from pg_roles where rolname = 'service_role')
     and not has_function_privilege('service_role', 'public.sq8_bump_push_context(uuid)', 'execute') then
    raise exception 'service_role cannot execute public.sq8_bump_push_context';
  end if;
end $$;

set role anon;
do $$
begin
  perform * from public.sq8_bump_push_context('d4300000-0000-4000-8000-000000000001');
  raise exception 'anon read the bump push context';
exception
  when insufficient_privilege then null;
end $$;
reset role;

select set_config('request.jwt.claim.sub', 'd4000000-0000-4000-8000-000000000001', false);
set role authenticated;
do $$
begin
  perform * from public.sq8_bump_push_context('d4300000-0000-4000-8000-000000000001');
  raise exception 'authenticated read the bump push context';
exception
  when insufficient_privilege then null;
end $$;
reset role;

\echo 'sq8 bump push original sender (0040) tests passed'
