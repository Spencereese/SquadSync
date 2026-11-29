-- Local throwaway only. A small stand-in for Supabase's storage schema
-- (storage.buckets, storage.objects with RLS, storage.foldername) so 0034's
-- bucket and policies can be applied and tested on plain Postgres. The real
-- storage API also enforces file_size_limit and allowed_mime_types; this stub
-- only stores them. Do not run this file on the live project.

create schema if not exists storage;
grant usage on schema storage to anon, authenticated;

create table if not exists storage.buckets (
  id text primary key,
  name text not null unique,
  owner uuid,
  public boolean not null default false,
  file_size_limit bigint,
  allowed_mime_types text[],
  created_at timestamptz not null default now()
);

create table if not exists storage.objects (
  id uuid primary key default gen_random_uuid(),
  bucket_id text references storage.buckets (id),
  name text not null,
  owner uuid,
  owner_id text,
  metadata jsonb,
  created_at timestamptz not null default now(),
  unique (bucket_id, name)
);

alter table storage.objects enable row level security;
alter table storage.buckets enable row level security;

-- Supabase grants table access broadly and lets RLS decide.
grant select, insert, update, delete on storage.objects to anon, authenticated;
grant select on storage.buckets to anon, authenticated;

create or replace function storage.foldername(name text)
returns text[]
language sql
immutable
as $$
  select (string_to_array(name, '/'))[1:array_length(string_to_array(name, '/'), 1) - 1];
$$;

-- The legacy public chat-media bucket, with an open read policy, as live has
-- it. 0034 must leave both exactly as they are.
insert into storage.buckets (id, name, public)
values ('chat-media', 'chat-media', true)
on conflict (id) do nothing;

do $$
begin
  if not exists (
    select 1 from pg_policies
    where schemaname = 'storage' and tablename = 'objects' and policyname = 'legacy chat media read'
  ) then
    create policy "legacy chat media read" on storage.objects
      for select to anon, authenticated using (bucket_id = 'chat-media');
  end if;
end $$;
