-- 0032 bumps: shape, guard, rate limits, RLS, and the push context.
-- Local throwaway only. Not the live project.
\set ON_ERROR_STOP on

insert into auth.users (id, email) values
  ('b0000000-0000-4000-8000-000000000001', 'bump-owner@example.com'),
  ('b0000000-0000-4000-8000-000000000002', 'bump-alex@example.com'),
  ('b0000000-0000-4000-8000-000000000003', 'bump-outsider@example.com');

update public.sq8_profiles set display_name = 'Owner'
  where id = 'b0000000-0000-4000-8000-000000000001';
update public.sq8_profiles set display_name = 'Alex'
  where id = 'b0000000-0000-4000-8000-000000000002';

insert into public.sq8_squads (id, owner_id) values
  ('b1000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000000001'),
  ('b1000000-0000-4000-8000-000000000002', 'b0000000-0000-4000-8000-000000000003');

insert into public.sq8_squad_members (squad_id, user_id) values
  ('b1000000-0000-4000-8000-000000000001', 'b0000000-0000-4000-8000-000000000002');

-- Two plain messages in squad 1 and one in squad 2, the way an old build
-- inserts them (no kind, no bump_of_id).
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at) values
  ('b2000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000001',
   'b0000000-0000-4000-8000-000000000002', 'Who''s on tonight?', now() - interval '1 hour'),
  ('b2000000-0000-4000-8000-000000000002', 'b1000000-0000-4000-8000-000000000001',
   'b0000000-0000-4000-8000-000000000001', 'Lobby''s up', now() - interval '30 minutes'),
  ('b2000000-0000-4000-8000-000000000003', 'b1000000-0000-4000-8000-000000000002',
   'b0000000-0000-4000-8000-000000000003', 'other group', now() - interval '30 minutes');

do $$
begin
  if (select kind from public.sq8_messages where id = 'b2000000-0000-4000-8000-000000000001') <> 'text' then
    raise exception 'an old-style insert did not default to kind text';
  end if;
end $$;

select set_config('request.jwt.claim.sub', 'b0000000-0000-4000-8000-000000000001', false);
set role authenticated;

-- The owner bumps Alex's message. A back-dated client time is replaced by the
-- server's clock, so the bump is the newest message.
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
values (
  'b3000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000001',
  'b0000000-0000-4000-8000-000000000001', 'Bumped: Who''s on tonight?', '2000-01-01T00:00:00Z',
  'bump', 'b2000000-0000-4000-8000-000000000001'
);

do $$
declare
  stamp timestamptz;
begin
  select sent_at into stamp from public.sq8_messages where id = 'b3000000-0000-4000-8000-000000000001';
  if stamp < now() - interval '1 minute' then
    raise exception 'a bump kept its client sent_at: %', stamp;
  end if;
  if (select sent_at from public.sq8_messages where id = 'b2000000-0000-4000-8000-000000000001')
     > now() - interval '59 minutes' then
    raise exception 'bumping rewrote the original''s sent_at';
  end if;
end $$;

-- The same client id again (a retry after a lost answer) is not a second bump.
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
values (
  'b3000000-0000-4000-8000-000000000001', 'b1000000-0000-4000-8000-000000000001',
  'b0000000-0000-4000-8000-000000000001', 'Bumped: Who''s on tonight?', now(),
  'bump', 'b2000000-0000-4000-8000-000000000001'
)
on conflict (id) do nothing;

do $$
begin
  if (select count(*) from public.sq8_messages where kind = 'bump') <> 1 then
    raise exception 'a retried bump made a second row';
  end if;
end $$;

-- One bump per person per minute, even of another message.
do $$
begin
  insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
  values (
    'b3000000-0000-4000-8000-000000000002', 'b1000000-0000-4000-8000-000000000001',
    'b0000000-0000-4000-8000-000000000001', 'Bumped: Lobby''s up', now(),
    'bump', 'b2000000-0000-4000-8000-000000000002'
  );
  raise exception 'a second bump inside a minute went in';
exception
  when raise_exception then
    if sqlerrm <> 'sq8_bump_user_cooldown' then raise; end if;
end $$;

-- A bump has to name its original.
do $$
begin
  insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind)
  values (
    'b3000000-0000-4000-8000-000000000003', 'b1000000-0000-4000-8000-000000000001',
    'b0000000-0000-4000-8000-000000000001', 'Bumped: ?', now(), 'bump'
  );
  raise exception 'a bump with no original went in';
exception
  when raise_exception then
    if sqlerrm <> 'sq8_bump_original_missing' then raise; end if;
end $$;

-- A plain message can't point at an original, and kind is only text or bump.
do $$
begin
  insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
  values (
    'b3000000-0000-4000-8000-000000000004', 'b1000000-0000-4000-8000-000000000001',
    'b0000000-0000-4000-8000-000000000001', 'sneaky', now(),
    'text', 'b2000000-0000-4000-8000-000000000001'
  );
  raise exception 'a text row with bump_of_id went in';
exception
  when check_violation then null;
end $$;

do $$
begin
  insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind)
  values (
    'b3000000-0000-4000-8000-000000000005', 'b1000000-0000-4000-8000-000000000001',
    'b0000000-0000-4000-8000-000000000001', 'odd', now(), 'poll'
  );
  raise exception 'an unknown kind went in';
exception
  when check_violation then null;
end $$;

-- Alex: the same original again inside 10 minutes, a bump of a bump, and
-- another squad's message (which reads as missing).
reset role;
select set_config('request.jwt.claim.sub', 'b0000000-0000-4000-8000-000000000002', false);
set role authenticated;

do $$
begin
  insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
  values (
    'b3000000-0000-4000-8000-000000000006', 'b1000000-0000-4000-8000-000000000001',
    'b0000000-0000-4000-8000-000000000002', 'Bumped: Who''s on tonight?', now(),
    'bump', 'b2000000-0000-4000-8000-000000000001'
  );
  raise exception 'the same message was bumped twice inside 10 minutes';
exception
  when raise_exception then
    if sqlerrm <> 'sq8_bump_message_cooldown' then raise; end if;
end $$;

do $$
begin
  insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
  values (
    'b3000000-0000-4000-8000-000000000007', 'b1000000-0000-4000-8000-000000000001',
    'b0000000-0000-4000-8000-000000000002', 'Bumped: bump', now(),
    'bump', 'b3000000-0000-4000-8000-000000000001'
  );
  raise exception 'a bump of a bump went in';
exception
  when raise_exception then
    if sqlerrm <> 'sq8_bump_of_bump' then raise; end if;
end $$;

do $$
begin
  insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
  values (
    'b3000000-0000-4000-8000-000000000008', 'b1000000-0000-4000-8000-000000000001',
    'b0000000-0000-4000-8000-000000000002', 'Bumped: other group', now(),
    'bump', 'b2000000-0000-4000-8000-000000000003'
  );
  raise exception 'a bump of another squad''s message went in';
exception
  when raise_exception then
    if sqlerrm <> 'sq8_bump_original_missing' then raise; end if;
end $$;

-- Alex can bump a different message (his minute is still free).
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
values (
  'b3000000-0000-4000-8000-000000000009', 'b1000000-0000-4000-8000-000000000001',
  'b0000000-0000-4000-8000-000000000002', 'Bumped: Lobby''s up', now(),
  'bump', 'b2000000-0000-4000-8000-000000000002'
);

-- Alex can't bump as the owner.
do $$
begin
  insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
  values (
    'b3000000-0000-4000-8000-00000000000a', 'b1000000-0000-4000-8000-000000000001',
    'b0000000-0000-4000-8000-000000000001', 'Bumped: x', now(),
    'bump', 'b2000000-0000-4000-8000-000000000002'
  );
  raise exception 'a bump went in under someone else''s name';
exception
  when insufficient_privilege then null;
end $$;

-- An outsider can't bump into squad 1, and learns nothing about its messages.
reset role;
select set_config('request.jwt.claim.sub', 'b0000000-0000-4000-8000-000000000003', false);
set role authenticated;

do $$
begin
  insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
  values (
    'b3000000-0000-4000-8000-00000000000b', 'b1000000-0000-4000-8000-000000000001',
    'b0000000-0000-4000-8000-000000000003', 'Bumped: x', now(),
    'bump', 'b2000000-0000-4000-8000-000000000001'
  );
  raise exception 'an outsider bumped into a squad';
exception
  when insufficient_privilege then null;
end $$;

do $$
begin
  if exists (select 1 from public.sq8_messages where kind = 'bump') then
    raise exception 'an outsider can read another squad''s bumps';
  end if;
end $$;

do $$
begin
  perform * from public.sq8_bump_push_context('b3000000-0000-4000-8000-000000000001');
  raise exception 'authenticated read the push context';
exception
  when insufficient_privilege then null;
end $$;

reset role;
set role anon;

do $$
begin
  perform * from public.sq8_bump_push_context('b3000000-0000-4000-8000-000000000001');
  raise exception 'anon read the push context';
exception
  when insufficient_privilege then null;
end $$;

do $$
begin
  insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
  values (
    'b3000000-0000-4000-8000-00000000000c', 'b1000000-0000-4000-8000-000000000001',
    'b0000000-0000-4000-8000-000000000001', 'Bumped: x', now(),
    'bump', 'b2000000-0000-4000-8000-000000000001'
  );
  raise exception 'anon bumped';
exception
  when insufficient_privilege then null;
end $$;

reset role;

-- The push context (service role in live; the owner here).
do $$
declare
  row record;
begin
  select * into row from public.sq8_bump_push_context('b3000000-0000-4000-8000-000000000001');
  if row.kind <> 'bump' or row.bumper_name <> 'Owner' or row.original_body <> 'Who''s on tonight?' then
    raise exception 'wrong push context: %', row;
  end if;
  select * into row from public.sq8_bump_push_context('b2000000-0000-4000-8000-000000000002');
  if row.kind <> 'text' or row.original_body is not null then
    raise exception 'a plain message got a bump context: %', row;
  end if;
  if exists (select 1 from public.sq8_bump_push_context('b9999999-0000-4000-8000-000000000000')) then
    raise exception 'a missing message got a push context';
  end if;
end $$;

-- After the limits pass, bumping works again: the owner's minute and the
-- original's 10 minutes are moved into the past.
update public.sq8_messages set sent_at = now() - interval '11 minutes'
  where id = 'b3000000-0000-4000-8000-000000000001';

select set_config('request.jwt.claim.sub', 'b0000000-0000-4000-8000-000000000001', false);
set role authenticated;

insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
values (
  'b3000000-0000-4000-8000-00000000000d', 'b1000000-0000-4000-8000-000000000001',
  'b0000000-0000-4000-8000-000000000001', 'Bumped: Who''s on tonight?', now(),
  'bump', 'b2000000-0000-4000-8000-000000000001'
);

reset role;

-- Deleting an original (service role only) keeps its bump cards, with no original.
delete from public.sq8_messages where id = 'b2000000-0000-4000-8000-000000000001';

do $$
begin
  if (select count(*) from public.sq8_messages
      where id in ('b3000000-0000-4000-8000-000000000001', 'b3000000-0000-4000-8000-00000000000d')
        and kind = 'bump' and bump_of_id is null) <> 2 then
    raise exception 'deleting an original lost or broke its bumps';
  end if;
end $$;

-- authenticated still can't delete or update a message (bumps included).
select set_config('request.jwt.claim.sub', 'b0000000-0000-4000-8000-000000000001', false);
set role authenticated;

do $$
begin
  delete from public.sq8_messages where id = 'b3000000-0000-4000-8000-00000000000d';
  raise exception 'authenticated deleted a bump';
exception
  when insufficient_privilege then null;
end $$;

do $$
begin
  update public.sq8_messages set kind = 'text', bump_of_id = null
    where id = 'b3000000-0000-4000-8000-000000000009';
  raise exception 'authenticated rewrote a message';
exception
  when insufficient_privilege then null;
end $$;

reset role;
select set_config('request.jwt.claim.sub', '', false);
