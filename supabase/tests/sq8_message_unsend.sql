-- 0036 (unsend) and 0038 (an unsent photo's files stop being readable).
-- Local throwaway only. Not the live project.
\set ON_ERROR_STOP on

-- Users: 1 owner, 2 Alex (sender), 3 outsider (another squad), 4 nobody, 5 Sam.
insert into auth.users (id, email) values
  ('5a000000-0000-4000-8000-000000000001', 'unsend-owner@example.com'),
  ('5a000000-0000-4000-8000-000000000002', 'unsend-alex@example.com'),
  ('5a000000-0000-4000-8000-000000000003', 'unsend-outsider@example.com'),
  ('5a000000-0000-4000-8000-000000000004', 'unsend-nobody@example.com'),
  ('5a000000-0000-4000-8000-000000000005', 'unsend-sam@example.com');

insert into public.sq8_squads (id, owner_id) values
  ('5b000000-0000-4000-8000-000000000001', '5a000000-0000-4000-8000-000000000001'),
  ('5b000000-0000-4000-8000-000000000002', '5a000000-0000-4000-8000-000000000003');
insert into public.sq8_squad_members (squad_id, user_id) values
  ('5b000000-0000-4000-8000-000000000001', '5a000000-0000-4000-8000-000000000002'),
  ('5b000000-0000-4000-8000-000000000001', '5a000000-0000-4000-8000-000000000005');

-- Shape: the column, the RPC for authenticated only, no new table grant.
do $$
begin
  if not exists (select 1 from information_schema.columns where table_schema = 'public'
                 and table_name = 'sq8_messages' and column_name = 'deleted_at') then
    raise exception 'no deleted_at column';
  end if;
  if has_function_privilege('anon', 'public.sq8_unsend_message(uuid)', 'execute') then
    raise exception 'anon can call sq8_unsend_message';
  end if;
  if not has_function_privilege('authenticated', 'public.sq8_unsend_message(uuid)', 'execute') then
    raise exception 'authenticated cannot call sq8_unsend_message';
  end if;
  if has_table_privilege('authenticated', 'public.sq8_messages', 'update')
     or has_table_privilege('authenticated', 'public.sq8_messages', 'delete') then
    raise exception 'authenticated got update or delete on sq8_messages';
  end if;
end $$;

-- Seed (as the table owner): Alex's text m1 with a link, Owner's reply to it,
-- a reaction on m1, Alex's photo m3 (one file) and Alex's photo m4 (kept).
insert into storage.objects (bucket_id, name) values
  ('sq8-chat-media', '5b000000-0000-4000-8000-000000000001/5c000000-0000-4000-8000-000000000003/0.jpg'),
  ('sq8-chat-media', '5b000000-0000-4000-8000-000000000001/5c000000-0000-4000-8000-000000000004/0.jpg');

insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at) values
  ('5c000000-0000-4000-8000-000000000001', '5b000000-0000-4000-8000-000000000001',
   '5a000000-0000-4000-8000-000000000002', 'secret plan https://example.com/x', now() - interval '20 minutes');
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, reply_to_id) values
  ('5c000000-0000-4000-8000-000000000002', '5b000000-0000-4000-8000-000000000001',
   '5a000000-0000-4000-8000-000000000001', 'on it', now() - interval '19 minutes',
   '5c000000-0000-4000-8000-000000000001');
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, attachments) values
  ('5c000000-0000-4000-8000-000000000003', '5b000000-0000-4000-8000-000000000001',
   '5a000000-0000-4000-8000-000000000002', 'oops wrong pic', now() - interval '18 minutes', 'photo',
   '[{"path": "5b000000-0000-4000-8000-000000000001/5c000000-0000-4000-8000-000000000003/0.jpg", "width": 10, "height": 10, "bytes": 100, "mime": "image/jpeg"}]'),
  ('5c000000-0000-4000-8000-000000000004', '5b000000-0000-4000-8000-000000000001',
   '5a000000-0000-4000-8000-000000000002', 'keeper', now() - interval '17 minutes', 'photo',
   '[{"path": "5b000000-0000-4000-8000-000000000001/5c000000-0000-4000-8000-000000000004/0.jpg", "width": 10, "height": 10, "bytes": 100, "mime": "image/jpeg"}]');
insert into public.sq8_message_reactions (message_id, squad_id, user_id, emoji) values
  ('5c000000-0000-4000-8000-000000000001', '5b000000-0000-4000-8000-000000000001',
   '5a000000-0000-4000-8000-000000000001', '👍');

-- Owner bumps m1 (through the app's path: authenticated insert).
select set_config('request.jwt.claim.sub', '5a000000-0000-4000-8000-000000000001', false);
set role authenticated;
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id) values
  ('5d000000-0000-4000-8000-000000000001', '5b000000-0000-4000-8000-000000000001',
   '5a000000-0000-4000-8000-000000000001', 'Bumped: secret plan', now(), 'bump',
   '5c000000-0000-4000-8000-000000000001');

-- Owner can't unsend Alex's message: not the sender. Nothing changes.
do $$
begin
  begin
    perform public.sq8_unsend_message('5c000000-0000-4000-8000-000000000001');
    raise exception 'a non-sender unsent a message';
  exception when raise_exception then
    if sqlerrm <> 'sq8_unsend_not_sender' then raise; end if;
  end;
end $$;
reset role;
do $$
begin
  if (select body || coalesce(deleted_at::text, '-') from public.sq8_messages
      where id = '5c000000-0000-4000-8000-000000000001') <> 'secret plan https://example.com/x-' then
    raise exception 'a refused unsend changed the message';
  end if;
end $$;

-- The outsider (another squad) and a user in no squad get not_found, the same
-- answer as a message that doesn't exist.
do $$
declare
  who text;
begin
  foreach who in array array['5a000000-0000-4000-8000-000000000003', '5a000000-0000-4000-8000-000000000004'] loop
    perform set_config('request.jwt.claim.sub', who, false);
    set local role authenticated;
    begin
      perform public.sq8_unsend_message('5c000000-0000-4000-8000-000000000001');
      raise exception 'a non-member (%) unsent a message', who;
    exception when raise_exception then
      if sqlerrm <> 'sq8_unsend_not_found' then raise; end if;
    end;
    begin
      perform public.sq8_unsend_message('5c000000-0000-4000-8000-0000000000ff');
      raise exception 'a missing message unsent';
    exception when raise_exception then
      if sqlerrm <> 'sq8_unsend_not_found' then raise; end if;
    end;
    reset role;
  end loop;
end $$;

-- Signed out (authenticated with no subject): not_signed_in. anon: no execute.
select set_config('request.jwt.claim.sub', '', false);
set role authenticated;
do $$
begin
  begin
    perform public.sq8_unsend_message('5c000000-0000-4000-8000-000000000001');
    raise exception 'unsend without a user';
  exception when raise_exception then
    if sqlerrm <> 'sq8_unsend_not_signed_in' then raise; end if;
  end;
end $$;
reset role;
set role anon;
do $$
begin
  begin
    perform public.sq8_unsend_message('5c000000-0000-4000-8000-000000000001');
    raise exception 'anon unsent a message';
  exception when insufficient_privilege then
    null;
  end;
end $$;
reset role;

-- Alex unsends m1: the content is cleared on the server.
select set_config('request.jwt.claim.sub', '5a000000-0000-4000-8000-000000000002', false);
set role authenticated;
create temp table first_unsend as
  select public.sq8_unsend_message('5c000000-0000-4000-8000-000000000001') as reply;
reset role;
do $$
declare
  reply jsonb := (select reply from first_unsend);
  row record;
begin
  if (reply ->> 'already')::boolean is distinct from false or reply ->> 'deleted_at' is null
     or reply ->> 'id' <> '5c000000-0000-4000-8000-000000000001' then
    raise exception 'unexpected first reply %', reply;
  end if;
  select * into row from public.sq8_messages where id = '5c000000-0000-4000-8000-000000000001';
  if row.deleted_at is null or row.deleted_at <> (reply ->> 'deleted_at')::timestamptz then
    raise exception 'deleted_at not set to the reply''s stamp';
  end if;
  if row.body <> 'Message unsent' or position('secret' in row.body) > 0 then
    raise exception 'the body was not cleared: %', row.body;
  end if;
  if row.kind <> 'text' or row.sender_id <> '5a000000-0000-4000-8000-000000000002' then
    raise exception 'unsend changed the kind or sender';
  end if;
  if exists (select 1 from public.sq8_message_reactions where message_id = '5c000000-0000-4000-8000-000000000001') then
    raise exception 'reactions on an unsent message survived';
  end if;
  if (select body from public.sq8_messages where id = '5d000000-0000-4000-8000-000000000001') <> 'Bumped: Message unsent' then
    raise exception 'a bump of it still quotes the content';
  end if;
  if (select bump_of_id from public.sq8_messages where id = '5d000000-0000-4000-8000-000000000001')
     is distinct from '5c000000-0000-4000-8000-000000000001'::uuid then
    raise exception 'the bump lost its original';
  end if;
  if (select reply_to_id from public.sq8_messages where id = '5c000000-0000-4000-8000-000000000002')
     is distinct from '5c000000-0000-4000-8000-000000000001'::uuid
     or (select body from public.sq8_messages where id = '5c000000-0000-4000-8000-000000000002') <> 'on it' then
    raise exception 'a reply to it changed';
  end if;
end $$;

-- Idempotent: again returns the same stamp, already = true, nothing changes.
set role authenticated;
create temp table second_unsend as
  select public.sq8_unsend_message('5c000000-0000-4000-8000-000000000001') as reply;
reset role;
do $$
begin
  if ((select reply from second_unsend) ->> 'already')::boolean is distinct from true
     or (select reply from second_unsend) ->> 'deleted_at' <> (select reply from first_unsend) ->> 'deleted_at' then
    raise exception 'a second unsend was not idempotent: %', (select reply from second_unsend);
  end if;
  if (select count(*) from public.sq8_messages where id = '5c000000-0000-4000-8000-000000000001') <> 1 then
    raise exception 'the row went away';
  end if;
end $$;

-- Alex unsends the photo m3: the list is emptied, the kind stays photo.
set role authenticated;
select public.sq8_unsend_message('5c000000-0000-4000-8000-000000000003');
reset role;
do $$
begin
  if (select kind || ':' || attachments::text || ':' || body from public.sq8_messages
      where id = '5c000000-0000-4000-8000-000000000003') <> 'photo:[]:Message unsent' then
    raise exception 'an unsent photo kept its content: %',
      (select kind || ':' || attachments::text || ':' || body from public.sq8_messages where id = '5c000000-0000-4000-8000-000000000003');
  end if;
  if (select attachments from public.sq8_messages where id = '5c000000-0000-4000-8000-000000000004') = '[]'::jsonb then
    raise exception 'another photo was emptied';
  end if;
end $$;

-- 0038: the unsent photo's file is no longer readable (no new signed URL);
-- the kept photo's file still is.
set role authenticated;
do $$
begin
  if exists (select 1 from storage.objects
             where name = '5b000000-0000-4000-8000-000000000001/5c000000-0000-4000-8000-000000000003/0.jpg') then
    raise exception 'an unsent photo''s file is still readable';
  end if;
  if not exists (select 1 from storage.objects
                 where name = '5b000000-0000-4000-8000-000000000001/5c000000-0000-4000-8000-000000000004/0.jpg') then
    raise exception 'a kept photo''s file became unreadable';
  end if;
end $$;

-- No direct writes: authenticated still can't update a message (so nobody can
-- "un-unsend" or unsend someone else's row around the RPC).
do $$
begin
  begin
    update public.sq8_messages set deleted_at = null where id = '5c000000-0000-4000-8000-000000000001';
    raise exception 'authenticated updated a message';
  exception when insufficient_privilege then
    null;
  end;
end $$;

-- An old-style insert (no kind, no deleted_at) still works; a new row can't
-- arrive already unsent.
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at) values
  ('5c000000-0000-4000-8000-000000000010', '5b000000-0000-4000-8000-000000000001',
   '5a000000-0000-4000-8000-000000000002', 'old build still sends', now());
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, deleted_at) values
  ('5c000000-0000-4000-8000-000000000011', '5b000000-0000-4000-8000-000000000001',
   '5a000000-0000-4000-8000-000000000002', 'sneaky', now(), now());
reset role;
do $$
begin
  if (select kind || coalesce(deleted_at::text, '-') from public.sq8_messages
      where id = '5c000000-0000-4000-8000-000000000010') <> 'text-' then
    raise exception 'an old-style insert changed';
  end if;
  if (select deleted_at from public.sq8_messages where id = '5c000000-0000-4000-8000-000000000011') is not null then
    raise exception 'a new row arrived unsent';
  end if;
end $$;

-- Sam can't bump an unsent message (same answer as a deleted original), and
-- can't react to one.
select set_config('request.jwt.claim.sub', '5a000000-0000-4000-8000-000000000005', false);
set role authenticated;
do $$
begin
  begin
    insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id) values
      ('5d000000-0000-4000-8000-000000000002', '5b000000-0000-4000-8000-000000000001',
       '5a000000-0000-4000-8000-000000000005', 'Bumped: oops', now(), 'bump',
       '5c000000-0000-4000-8000-000000000003');
    raise exception 'a bump of an unsent message was accepted';
  exception when raise_exception then
    if sqlerrm <> 'sq8_bump_original_missing' then raise; end if;
  end;
  begin
    insert into public.sq8_message_reactions (message_id, squad_id, user_id, emoji) values
      ('5c000000-0000-4000-8000-000000000003', '5b000000-0000-4000-8000-000000000001',
       '5a000000-0000-4000-8000-000000000005', '🔥');
    raise exception 'a reaction to an unsent message was accepted';
  exception when raise_exception then
    if sqlerrm <> 'sq8_message_unsent' then raise; end if;
  end;
end $$;
-- A live message still takes both.
insert into public.sq8_message_reactions (message_id, squad_id, user_id, emoji) values
  ('5c000000-0000-4000-8000-000000000004', '5b000000-0000-4000-8000-000000000001',
   '5a000000-0000-4000-8000-000000000005', '🔥');
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id) values
  ('5d000000-0000-4000-8000-000000000003', '5b000000-0000-4000-8000-000000000001',
   '5a000000-0000-4000-8000-000000000005', 'Bumped: keeper', now(), 'bump',
   '5c000000-0000-4000-8000-000000000004');
reset role;

-- Members still read the unsent row (as the placeholder), outsiders still don't.
select set_config('request.jwt.claim.sub', '5a000000-0000-4000-8000-000000000001', false);
set role authenticated;
do $$
begin
  if (select body from public.sq8_messages where id = '5c000000-0000-4000-8000-000000000001') <> 'Message unsent' then
    raise exception 'a member cannot read the unsent placeholder';
  end if;
end $$;
reset role;
select set_config('request.jwt.claim.sub', '5a000000-0000-4000-8000-000000000003', false);
set role authenticated;
do $$
begin
  if exists (select 1 from public.sq8_messages where squad_id = '5b000000-0000-4000-8000-000000000001') then
    raise exception 'an outsider can read squad messages';
  end if;
end $$;
reset role;
select set_config('request.jwt.claim.sub', '', false);

\echo 'sq8 message unsend tests passed'
