-- 0037: the private typing channel. Only members of a squad may receive or
-- send broadcasts on realtime:sq8-typing:<squad>. Runs on 00_realtime_stub.sql.
-- Local throwaway only. Not the live project.
\set ON_ERROR_STOP on

insert into auth.users (id, email) values
  ('6a000000-0000-4000-8000-000000000001', 'typing-owner@example.com'),
  ('6a000000-0000-4000-8000-000000000002', 'typing-alex@example.com'),
  ('6a000000-0000-4000-8000-000000000003', 'typing-outsider@example.com'),
  ('6a000000-0000-4000-8000-000000000004', 'typing-nobody@example.com');

insert into public.sq8_squads (id, owner_id) values
  ('6b000000-0000-4000-8000-000000000001', '6a000000-0000-4000-8000-000000000001'),
  ('6b000000-0000-4000-8000-000000000002', '6a000000-0000-4000-8000-000000000003');
insert into public.sq8_squad_members (squad_id, user_id) values
  ('6b000000-0000-4000-8000-000000000001', '6a000000-0000-4000-8000-000000000002');

-- The file is policies only: two of them, broadcast, authenticated.
do $$
begin
  if (select count(*) from pg_policies where schemaname = 'realtime' and tablename = 'messages'
      and policyname in ('sq8_typing_receive', 'sq8_typing_send')
      and roles = array['authenticated']::name[]) <> 2 then
    raise exception 'expected the two typing policies for authenticated';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'realtime' and tablename = 'messages'
             and policyname like 'sq8_typing%' and cmd in ('UPDATE', 'DELETE', 'ALL')) then
    raise exception 'a typing policy allows update or delete';
  end if;
  if sq8.typing_topic_squad('sq8-typing:6b000000-0000-4000-8000-000000000001')
     is distinct from '6b000000-0000-4000-8000-000000000001'::uuid then
    raise exception 'a typing topic did not parse';
  end if;
  if sq8.typing_topic_squad('sq8:6b000000-0000-4000-8000-000000000001') is not null
     or sq8.typing_topic_squad('sq8-typing:6B000000-0000-4000-8000-000000000001') is not null
     or sq8.typing_topic_squad('sq8-typing:6b000000-0000-4000-8000-000000000001:x') is not null
     or sq8.typing_topic_squad('sq8-typing:') is not null
     or sq8.typing_topic_squad(null) is not null then
    raise exception 'a bad typing topic parsed';
  end if;
end $$;

-- Alex (member of squad 1) says they're typing and hears the channel.
select set_config('request.jwt.claim.sub', '6a000000-0000-4000-8000-000000000002', false);
select set_config('realtime.topic', 'sq8-typing:6b000000-0000-4000-8000-000000000001', false);
set role authenticated;
insert into realtime.messages (topic, extension, event, payload) values
  ('sq8-typing:6b000000-0000-4000-8000-000000000001', 'broadcast', 'typing',
   '{"user_id": "6a000000-0000-4000-8000-000000000002", "typing": true}');
do $$
begin
  if (select count(*) from realtime.messages) <> 1 then
    raise exception 'a member cannot receive their group''s typing';
  end if;
  -- Broadcast only: presence on the same topic is refused.
  begin
    insert into realtime.messages (topic, extension) values
      ('sq8-typing:6b000000-0000-4000-8000-000000000001', 'presence');
    raise exception 'presence was allowed on the typing topic';
  exception when insufficient_privilege then
    null;
  end;
end $$;

-- The same member on a topic that isn't a typing topic: nothing (0037 only
-- covers its own topics; the main chat channel stays public, not policy-gated).
select set_config('realtime.topic', 'sq8:6b000000-0000-4000-8000-000000000001', false);
do $$
begin
  if (select count(*) from realtime.messages) <> 0 then
    raise exception 'a non-typing topic passed the typing policy';
  end if;
  begin
    insert into realtime.messages (topic, extension) values
      ('sq8:6b000000-0000-4000-8000-000000000001', 'broadcast');
    raise exception 'a non-typing topic accepted a broadcast';
  exception when insufficient_privilege then
    null;
  end;
end $$;
reset role;

-- The outsider (in another squad) can't hear or fake squad 1's typing, but
-- their own squad's channel works.
select set_config('request.jwt.claim.sub', '6a000000-0000-4000-8000-000000000003', false);
select set_config('realtime.topic', 'sq8-typing:6b000000-0000-4000-8000-000000000001', false);
set role authenticated;
do $$
begin
  if (select count(*) from realtime.messages) <> 0 then
    raise exception 'a member of another squad can hear squad 1 typing';
  end if;
  begin
    insert into realtime.messages (topic, extension, event, payload) values
      ('sq8-typing:6b000000-0000-4000-8000-000000000001', 'broadcast', 'typing',
       '{"user_id": "6a000000-0000-4000-8000-000000000002", "typing": true}');
    raise exception 'a member of another squad faked typing in squad 1';
  exception when insufficient_privilege then
    null;
  end;
end $$;
select set_config('realtime.topic', 'sq8-typing:6b000000-0000-4000-8000-000000000002', false);
insert into realtime.messages (topic, extension) values
  ('sq8-typing:6b000000-0000-4000-8000-000000000002', 'broadcast');
reset role;

-- Signed in but in no squad: nothing.
select set_config('request.jwt.claim.sub', '6a000000-0000-4000-8000-000000000004', false);
select set_config('realtime.topic', 'sq8-typing:6b000000-0000-4000-8000-000000000001', false);
set role authenticated;
do $$
begin
  if (select count(*) from realtime.messages) <> 0 then
    raise exception 'a non-member can hear typing';
  end if;
  begin
    insert into realtime.messages (topic, extension) values
      ('sq8-typing:6b000000-0000-4000-8000-000000000001', 'broadcast');
    raise exception 'a non-member sent typing';
  exception when insufficient_privilege then
    null;
  end;
end $$;
reset role;

-- anon (the public key, no sign-in): nothing, even knowing the squad id.
select set_config('request.jwt.claim.sub', '', false);
set role anon;
do $$
begin
  if (select count(*) from realtime.messages) <> 0 then
    raise exception 'anon can hear typing';
  end if;
  begin
    insert into realtime.messages (topic, extension) values
      ('sq8-typing:6b000000-0000-4000-8000-000000000001', 'broadcast');
    raise exception 'anon sent typing';
  exception when insufficient_privilege then
    null;
  end;
end $$;
reset role;

-- Alex leaves the squad: the next check refuses them (Realtime itself caches a
-- result per connection until the token refreshes; see 0037).
delete from public.sq8_squad_members
  where squad_id = '6b000000-0000-4000-8000-000000000001'
    and user_id = '6a000000-0000-4000-8000-000000000002';
select set_config('request.jwt.claim.sub', '6a000000-0000-4000-8000-000000000002', false);
set role authenticated;
do $$
begin
  if (select count(*) from realtime.messages) <> 0 then
    raise exception 'someone who left can still hear typing';
  end if;
end $$;
reset role;
select set_config('request.jwt.claim.sub', '', false);
select set_config('realtime.topic', '', false);

\echo 'sq8 typing channel tests passed'
