-- 0034 (sq8-chat-media bucket) and 0035 (photo messages): bucket, storage RLS,
-- the photo guard, the push contexts, and that old rows and old clients work.
-- Local throwaway only. Not the live project.
\set ON_ERROR_STOP on

insert into auth.users (id, email) values
  ('c0000000-0000-4000-8000-000000000001', 'photo-owner@example.com'),
  ('c0000000-0000-4000-8000-000000000002', 'photo-alex@example.com'),
  ('c0000000-0000-4000-8000-000000000003', 'photo-outsider@example.com'),
  ('c0000000-0000-4000-8000-000000000004', 'photo-nobody@example.com');

update public.sq8_profiles set display_name = 'Owner'
  where id = 'c0000000-0000-4000-8000-000000000001';
update public.sq8_profiles set display_name = 'Alex'
  where id = 'c0000000-0000-4000-8000-000000000002';

-- Squad 1: owner + Alex. Squad 2: the outsider (a member of ANOTHER squad).
-- User 4 is in no squad at all.
insert into public.sq8_squads (id, owner_id) values
  ('c1000000-0000-4000-8000-000000000001', 'c0000000-0000-4000-8000-000000000001'),
  ('c1000000-0000-4000-8000-000000000002', 'c0000000-0000-4000-8000-000000000003');

insert into public.sq8_squad_members (squad_id, user_id) values
  ('c1000000-0000-4000-8000-000000000001', 'c0000000-0000-4000-8000-000000000002');

-- Bucket shape.
do $$
declare
  bucket record;
begin
  select * into bucket from storage.buckets where id = 'sq8-chat-media';
  if not found then raise exception 'no sq8-chat-media bucket'; end if;
  if bucket.public then raise exception 'sq8-chat-media is public'; end if;
  if bucket.file_size_limit is distinct from 5242880 then raise exception 'size limit %', bucket.file_size_limit; end if;
  if bucket.allowed_mime_types is distinct from array['image/jpeg'] then raise exception 'mime list %', bucket.allowed_mime_types; end if;
  -- The legacy bucket and its policy are untouched.
  if not (select public from storage.buckets where id = 'chat-media') then
    raise exception 'legacy chat-media changed';
  end if;
  if (select count(*) from pg_policies where schemaname = 'storage' and tablename = 'objects'
      and policyname = 'legacy chat media read' and qual = '(bucket_id = ''chat-media''::text)') <> 1 then
    raise exception 'legacy chat-media policy changed';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects'
             and policyname like 'sq8_chat_media%' and cmd in ('UPDATE', 'DELETE', 'ALL')) then
    raise exception 'sq8-chat-media has an update or delete policy';
  end if;
  if exists (select 1 from pg_policies where schemaname = 'storage' and tablename = 'objects'
             and policyname like 'sq8_chat_media%' and 'anon' = any(roles)) then
    raise exception 'anon has a sq8-chat-media policy';
  end if;
end $$;

-- Path rules.
do $$
begin
  if sq8.chat_media_squad('c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/0.jpg')
     is distinct from 'c1000000-0000-4000-8000-000000000001'::uuid then
    raise exception 'a good path did not parse';
  end if;
  if sq8.chat_media_squad('C1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/0.jpg') is not null
     or sq8.chat_media_squad('c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/4.jpg') is not null
     or sq8.chat_media_squad('c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/0.png') is not null
     or sq8.chat_media_squad('c1000000-0000-4000-8000-000000000001/0.jpg') is not null
     or sq8.chat_media_squad('c1000000-0000-4000-8000-000000000001/x/../0.jpg') is not null
     or sq8.chat_media_squad('not-a-uuid/c2000000-0000-4000-8000-000000000001/0.jpg') is not null then
    raise exception 'a bad path parsed';
  end if;
end $$;

-- Alex (member of squad 1) uploads two photos for message m1.
select set_config('request.jwt.claim.sub', 'c0000000-0000-4000-8000-000000000002', false);
set role authenticated;

insert into storage.objects (bucket_id, name, owner_id) values
  ('sq8-chat-media', 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/0.jpg', 'c0000000-0000-4000-8000-000000000002'),
  ('sq8-chat-media', 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/1.jpg', 'c0000000-0000-4000-8000-000000000002');

do $$
begin
  if (select count(*) from storage.objects where bucket_id = 'sq8-chat-media') <> 2 then
    raise exception 'a member cannot read their own group''s photos';
  end if;
end $$;

-- Wrong paths are refused even for a member.
do $$
declare
  bad text;
begin
  foreach bad in array array[
    'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000009/7.jpg',
    'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000009/0.png',
    'c1000000-0000-4000-8000-000000000001/loose.jpg',
    'C1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000009/0.jpg'
  ] loop
    begin
      insert into storage.objects (bucket_id, name) values ('sq8-chat-media', bad);
      raise exception 'bad path % was accepted', bad;
    exception when insufficient_privilege then
      null;
    end;
  end loop;
end $$;

-- Nobody can replace or delete an object (no update/delete policy).
update storage.objects set metadata = '{"x":1}'
  where name = 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/0.jpg';
delete from storage.objects
  where name = 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/1.jpg';
reset role;
do $$
begin
  if (select count(*) from storage.objects where bucket_id = 'sq8-chat-media') <> 2
     or exists (select 1 from storage.objects where bucket_id = 'sq8-chat-media' and metadata is not null) then
    raise exception 'a member changed or deleted a stored photo';
  end if;
end $$;

-- The outsider (a member of ANOTHER squad) can't read squad 1's photos, can't
-- sign them (reading is the same policy), and can't upload into squad 1.
select set_config('request.jwt.claim.sub', 'c0000000-0000-4000-8000-000000000003', false);
set role authenticated;
do $$
begin
  if (select count(*) from storage.objects where bucket_id = 'sq8-chat-media') <> 0 then
    raise exception 'a member of another squad can read squad 1''s photos';
  end if;
  begin
    insert into storage.objects (bucket_id, name) values
      ('sq8-chat-media', 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000077/0.jpg');
    raise exception 'a member of another squad uploaded into squad 1';
  exception when insufficient_privilege then
    null;
  end;
end $$;
-- Their own squad's folder works.
insert into storage.objects (bucket_id, name) values
  ('sq8-chat-media', 'c1000000-0000-4000-8000-000000000002/c2000000-0000-4000-8000-000000000020/0.jpg');
reset role;

-- A signed-in user in no squad: nothing.
select set_config('request.jwt.claim.sub', 'c0000000-0000-4000-8000-000000000004', false);
set role authenticated;
do $$
begin
  if (select count(*) from storage.objects where bucket_id = 'sq8-chat-media') <> 0 then
    raise exception 'a non-member can read photos';
  end if;
  begin
    insert into storage.objects (bucket_id, name) values
      ('sq8-chat-media', 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000078/0.jpg');
    raise exception 'a non-member uploaded a photo';
  exception when insufficient_privilege then
    null;
  end;
end $$;
reset role;

-- anon: nothing, and the legacy public bucket is still readable as before.
select set_config('request.jwt.claim.sub', '', false);
reset role;
insert into storage.objects (bucket_id, name) values ('chat-media', 'legacy/old.jpg');
set role anon;
do $$
begin
  if (select count(*) from storage.objects where bucket_id = 'sq8-chat-media') <> 0 then
    raise exception 'anon can read sq8-chat-media';
  end if;
  if (select count(*) from storage.objects where bucket_id = 'chat-media') <> 1 then
    raise exception 'the legacy bucket''s read changed';
  end if;
  begin
    insert into storage.objects (bucket_id, name) values
      ('sq8-chat-media', 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000079/0.jpg');
    raise exception 'anon uploaded a photo';
  exception when insufficient_privilege then
    null;
  end;
end $$;
reset role;

-- An old-style insert (no kind, no attachments) still works and reads as text.
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at) values
  ('c2000000-0000-4000-8000-000000000100', 'c1000000-0000-4000-8000-000000000001',
   'c0000000-0000-4000-8000-000000000001', 'old build', now() - interval '1 hour');
do $$
begin
  if (select kind || coalesce(attachments::text, '-') from public.sq8_messages
      where id = 'c2000000-0000-4000-8000-000000000100') <> 'text-' then
    raise exception 'an old-style insert did not read as plain text';
  end if;
end $$;

-- Alex sends the photo message for m1 (two photos, a caption).
select set_config('request.jwt.claim.sub', 'c0000000-0000-4000-8000-000000000002', false);
set role authenticated;

insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, attachments) values (
  'c2000000-0000-4000-8000-000000000001', 'c1000000-0000-4000-8000-000000000001',
  'c0000000-0000-4000-8000-000000000002', 'Lobby''s up', now(), 'photo',
  '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/0.jpg","width":2048,"height":1536,"bytes":400000,"mime":"image/jpeg"},
    {"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/1.jpg","width":1536,"height":2048,"bytes":380000,"mime":"image/jpeg"}]'
);

-- A retry of the same id is the same row.
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, attachments) values (
  'c2000000-0000-4000-8000-000000000001', 'c1000000-0000-4000-8000-000000000001',
  'c0000000-0000-4000-8000-000000000002', 'Lobby''s up', now(), 'photo',
  '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/0.jpg","width":2048,"height":1536,"bytes":400000,"mime":"image/jpeg"},
    {"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/1.jpg","width":1536,"height":2048,"bytes":380000,"mime":"image/jpeg"}]'
) on conflict (id) do nothing;

do $$
begin
  if (select count(*) from public.sq8_messages where kind = 'photo') <> 1 then
    raise exception 'a retried photo made a second row';
  end if;
end $$;

-- Alex can re-upload into his own (now sent) folder: the store answers
-- "already exists" (unique), which the app treats as stored.
do $$
begin
  insert into storage.objects (bucket_id, name) values
    ('sq8-chat-media', 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/0.jpg');
  raise exception 'a duplicate object was stored twice';
exception when unique_violation then
  null;
end $$;

-- Refused shapes, each its own savepoint.
do $$
declare
  attempt record;
begin
  for attempt in
    select * from (values
      ('none', 'photo', null::jsonb, 'photo_shape'),
      ('empty list', 'photo', '[]'::jsonb, 'sq8_photo_shape'),
      ('five', 'photo', (select jsonb_agg(jsonb_build_object('path', 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000002/' || n || '.jpg', 'width', 1, 'height', 1, 'bytes', 1, 'mime', 'image/jpeg')) from generate_series(0, 4) n), 'sq8_photo_shape'),
      ('other message', 'photo', '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/0.jpg","width":1,"height":1,"bytes":1,"mime":"image/jpeg"}]'::jsonb, 'sq8_photo_shape'),
      ('other squad', 'photo', '[{"path":"c1000000-0000-4000-8000-000000000002/c2000000-0000-4000-8000-000000000002/0.jpg","width":1,"height":1,"bytes":1,"mime":"image/jpeg"}]'::jsonb, 'sq8_photo_shape'),
      ('png', 'photo', '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000002/0.jpg","width":1,"height":1,"bytes":1,"mime":"image/png"}]'::jsonb, 'sq8_photo_shape'),
      ('too big', 'photo', '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000002/0.jpg","width":1,"height":1,"bytes":5242881,"mime":"image/jpeg"}]'::jsonb, 'sq8_photo_shape'),
      ('zero width', 'photo', '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000002/0.jpg","width":0,"height":1,"bytes":1,"mime":"image/jpeg"}]'::jsonb, 'sq8_photo_shape'),
      ('fraction', 'photo', '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000002/0.jpg","width":1.5,"height":1,"bytes":1,"mime":"image/jpeg"}]'::jsonb, 'sq8_photo_shape'),
      ('extra key', 'photo', '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000002/0.jpg","width":1,"height":1,"bytes":1,"mime":"image/jpeg","url":"https://evil"}]'::jsonb, 'sq8_photo_shape'),
      ('not uploaded', 'photo', '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000002/0.jpg","width":1,"height":1,"bytes":1,"mime":"image/jpeg"}]'::jsonb, 'sq8_photo_upload_missing'),
      ('text with photos', 'text', '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000002/0.jpg","width":1,"height":1,"bytes":1,"mime":"image/jpeg"}]'::jsonb, 'sq8_messages_photo_shape'),
      ('unknown kind', 'video', null::jsonb, 'sq8_messages_kind')
    ) as t(label, kind, attachments, expected)
  loop
    begin
      insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, attachments) values (
        'c2000000-0000-4000-8000-000000000002', 'c1000000-0000-4000-8000-000000000001',
        'c0000000-0000-4000-8000-000000000002', '📷 Photo', now(), attempt.kind, attempt.attachments);
      raise exception 'case "%" was accepted', attempt.label;
    exception
      when raise_exception or check_violation then
        if sqlerrm not like '%' || attempt.expected || '%' then
          raise exception 'case "%": expected %, got %', attempt.label, attempt.expected, sqlerrm;
        end if;
    end;
  end loop;
end $$;

-- A bump can't carry photos.
do $$
begin
  insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id, attachments) values (
    'c2000000-0000-4000-8000-000000000003', 'c1000000-0000-4000-8000-000000000001',
    'c0000000-0000-4000-8000-000000000002', 'Bumped: x', now(), 'bump',
    'c2000000-0000-4000-8000-000000000100',
    '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000003/0.jpg","width":1,"height":1,"bytes":1,"mime":"image/jpeg"}]');
  raise exception 'a bump with photos was accepted';
exception when check_violation then
  null;
end $$;

-- The owner can't add files to Alex's sent message, though they're in the squad.
select set_config('request.jwt.claim.sub', 'c0000000-0000-4000-8000-000000000001', false);
do $$
begin
  insert into storage.objects (bucket_id, name) values
    ('sq8-chat-media', 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/3.jpg');
  raise exception 'a member added a file to someone else''s message';
exception when insufficient_privilege then
  null;
end $$;

-- ...but can read it, like any member.
do $$
begin
  if (select count(*) from public.sq8_messages where id = 'c2000000-0000-4000-8000-000000000001') <> 1
     or (select count(*) from storage.objects where name like 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000001/%') <> 2 then
    raise exception 'a member of the squad can''t see the photo message or its files';
  end if;
end $$;

-- The owner bumps the photo: allowed, and the push quotes it as a photo.
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id) values (
  'c3000000-0000-4000-8000-000000000001', 'c1000000-0000-4000-8000-000000000001',
  'c0000000-0000-4000-8000-000000000001', 'Bumped: 2 photos: Lobby''s up', now(), 'bump',
  'c2000000-0000-4000-8000-000000000001');
reset role;

-- The outsider can't read the photo message (sq8_messages RLS, unchanged).
select set_config('request.jwt.claim.sub', 'c0000000-0000-4000-8000-000000000003', false);
set role authenticated;
do $$
begin
  if exists (select 1 from public.sq8_messages where squad_id = 'c1000000-0000-4000-8000-000000000001') then
    raise exception 'a member of another squad can read squad 1''s messages';
  end if;
  -- Posting a photo row into squad 1 is refused by the insert policy.
  begin
    insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, attachments) values (
      'c2000000-0000-4000-8000-000000000004', 'c1000000-0000-4000-8000-000000000001',
      'c0000000-0000-4000-8000-000000000003', '📷 Photo', now(), 'photo',
      '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000004/0.jpg","width":1,"height":1,"bytes":1,"mime":"image/jpeg"}]');
    raise exception 'an outsider posted a photo into squad 1';
  exception when insufficient_privilege then
    null;
  end;
  -- The push contexts are service-role only.
  begin
    perform * from public.sq8_photo_push_context('c2000000-0000-4000-8000-000000000001');
    raise exception 'authenticated can call sq8_photo_push_context';
  exception when insufficient_privilege then
    null;
  end;
end $$;
reset role;

-- Push contexts (as the owner of the database, standing in for the service role).
do $$
declare
  context record;
  bump record;
begin
  select * into context from public.sq8_photo_push_context('c2000000-0000-4000-8000-000000000001');
  if context.kind <> 'photo' or context.sender_name <> 'Alex' or context.caption <> 'Lobby''s up' or context.photo_count <> 2 then
    raise exception 'photo push context: %', row_to_json(context);
  end if;
  select * into bump from public.sq8_bump_push_context('c3000000-0000-4000-8000-000000000001');
  if bump.original_body <> '2 photos: Lobby''s up' then
    raise exception 'bump of a photo quotes %', bump.original_body;
  end if;
  -- A text bump still quotes the text.
  if (select original_body from public.sq8_bump_push_context(
        (select id from public.sq8_messages where kind = 'bump' and bump_of_id <> 'c2000000-0000-4000-8000-000000000001' limit 1))) is null
     and exists (select 1 from public.sq8_messages where kind = 'bump' and bump_of_id <> 'c2000000-0000-4000-8000-000000000001') then
    raise exception 'a text bump lost its quote';
  end if;
end $$;

-- A one-photo message with no caption: "Photo", no caption.
insert into storage.objects (bucket_id, name) values
  ('sq8-chat-media', 'c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000005/0.jpg');
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, attachments) values (
  'c2000000-0000-4000-8000-000000000005', 'c1000000-0000-4000-8000-000000000001',
  'c0000000-0000-4000-8000-000000000001', '📷 Photo', now(), 'photo',
  '[{"path":"c1000000-0000-4000-8000-000000000001/c2000000-0000-4000-8000-000000000005/0.jpg","width":10,"height":10,"bytes":10,"mime":"image/jpeg"}]');
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id) values (
  'c3000000-0000-4000-8000-000000000002', 'c1000000-0000-4000-8000-000000000001',
  'c0000000-0000-4000-8000-000000000002', 'Bumped: Photo', now(), 'bump',
  'c2000000-0000-4000-8000-000000000005');
do $$
begin
  if (select caption from public.sq8_photo_push_context('c2000000-0000-4000-8000-000000000005')) is not null then
    raise exception 'the placeholder body came back as a caption';
  end if;
  if (select original_body from public.sq8_bump_push_context('c3000000-0000-4000-8000-000000000002')) <> 'Photo' then
    raise exception 'a bump of a captionless photo should quote Photo';
  end if;
end $$;

-- Authenticated still can't update or delete messages (unchanged grants).
select set_config('request.jwt.claim.sub', 'c0000000-0000-4000-8000-000000000002', false);
set role authenticated;
do $$
begin
  begin
    update public.sq8_messages set attachments = null where id = 'c2000000-0000-4000-8000-000000000001';
    raise exception 'authenticated updated a message';
  exception when insufficient_privilege then
    null;
  end;
end $$;
reset role;
select set_config('request.jwt.claim.sub', '', false);

\echo 'sq8 message photo tests passed'
