-- 0037: who may hear and say "typing…" in a group.
--
-- Proposed. NOT applied. Needs Spencer's yes before it goes live.
-- Needs only 2 (sq8.is_member). Independent of 0032-0036. Running it again
-- is safe. Nothing is stored: typing is a Realtime broadcast, never a row.
--
-- The app joins a second channel on its existing socket:
--   topic   realtime:sq8-typing:<squad id, lower case>   (private: true)
--   event   broadcast "typing" {user_id, typing}
-- Realtime only lets a private channel join, receive or send when the
-- caller's role passes RLS on realtime.messages (Supabase "Realtime
-- Authorization"). These two policies say: signed in, a member of that
-- squad, broadcast only. Everyone else's join is refused, so nobody outside
-- the group can listen to or fake typing, even with the anon key and the
-- squad's id.
--
-- Why private and not a public channel: a public broadcast channel has no
-- authorization at all. Anyone holding the (public) anon key who learns a
-- squad's id could watch when its members type, or show fake "typing…" to
-- them. So the app has no public fallback: without this file the private
-- join is refused and the typing line simply never shows. Nothing else in
-- the chat changes.
--
-- What this file does NOT do:
--   * No `alter table realtime.messages enable row level security`: Supabase
--     already has RLS on that table, and the statement fails (42501, not the
--     owner) when run as postgres on a hosted project.
--   * No change to the "Allow public access" Realtime setting. The main chat
--     channel (realtime:sq8:<squad>) is public and must stay joinable, so that
--     switch stays on.
--   * No presence and no postgres_changes on the typing topic.
--
-- Known limit: Realtime caches these policy results per connection until the
-- access token is refreshed (the app refreshes it about hourly, and on resume).
-- Someone removed from a group can keep hearing its typing until then. They
-- still can't read any message: those are sq8_messages and its own policies.

create or replace function sq8.typing_topic_squad(topic text)
returns uuid
language plpgsql
immutable
set search_path = ''
as $$
begin
  if topic is null
     or topic !~ '^sq8-typing:[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    return null;
  end if;
  return substr(topic, 12)::uuid;
end;
$$;

revoke all on function sq8.typing_topic_squad(text) from public, anon;
grant execute on function sq8.typing_topic_squad(text) to authenticated;

do $$
begin
  if to_regclass('realtime.messages') is null then
    raise notice 'realtime.messages is missing: no typing policies (not a Supabase database?)';
    return;
  end if;

  execute 'drop policy if exists sq8_typing_receive on realtime.messages';
  execute $policy$
    create policy sq8_typing_receive
      on realtime.messages
      for select
      to authenticated
      using (
        realtime.messages.extension = 'broadcast'
        and sq8.is_member(sq8.typing_topic_squad((select realtime.topic())))
      )
  $policy$;

  execute 'drop policy if exists sq8_typing_send on realtime.messages';
  execute $policy$
    create policy sq8_typing_send
      on realtime.messages
      for insert
      to authenticated
      with check (
        realtime.messages.extension = 'broadcast'
        and sq8.is_member(sq8.typing_topic_squad((select realtime.topic())))
      )
  $policy$;
end $$;

-- Down (commented out; run by hand only). The app's typing line goes quiet.
-- drop policy if exists sq8_typing_send on realtime.messages;
-- drop policy if exists sq8_typing_receive on realtime.messages;
-- drop function if exists sq8.typing_topic_squad(text);
