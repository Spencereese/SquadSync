-- Local throwaway only. A small stand-in for Supabase's realtime schema
-- (realtime.messages with RLS on, realtime.topic()) so 0037's policies can be
-- applied and tested on plain Postgres. In Supabase, Realtime sets the topic
-- for the policy check itself; here a test sets `realtime.topic`. Do not run
-- this file on the live project.

create schema if not exists realtime;
grant usage on schema realtime to anon, authenticated;

create table if not exists realtime.messages (
  id bigserial primary key,
  topic text not null,
  extension text not null,
  event text,
  payload jsonb,
  private boolean default true,
  inserted_at timestamptz not null default now()
);

-- Supabase has RLS on already (0037 must not try to turn it on).
alter table realtime.messages enable row level security;

grant select, insert on realtime.messages to anon, authenticated;
grant usage, select on sequence realtime.messages_id_seq to anon, authenticated;

create or replace function realtime.topic()
returns text
language sql
stable
as $$
  select nullif(current_setting('realtime.topic', true), '');
$$;

grant execute on function realtime.topic() to anon, authenticated;
