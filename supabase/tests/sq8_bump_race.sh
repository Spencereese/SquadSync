#!/usr/bin/env bash
# 0032 under concurrency. Two people bump the same message at the same time:
# one bump goes in, the other gets sq8_bump_message_cooldown. One person bumps
# two messages at the same time: one goes in, the other gets
# sq8_bump_user_cooldown. Not the live project.
set -euo pipefail

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

SQUAD='ba100000-0000-4000-8000-000000000001'
U1='ba000000-0000-4000-8000-000000000001'
U2='ba000000-0000-4000-8000-000000000002'
U3='ba000000-0000-4000-8000-000000000003'
M1='ba200000-0000-4000-8000-000000000001'
M2='ba200000-0000-4000-8000-000000000002'
M3='ba200000-0000-4000-8000-000000000003'

psql -v ON_ERROR_STOP=1 -q <<SQL
insert into auth.users (id, email) values
  ('$U1', 'bump-race-1@example.com'),
  ('$U2', 'bump-race-2@example.com'),
  ('$U3', 'bump-race-3@example.com');
insert into public.sq8_squads (id, owner_id) values ('$SQUAD', '$U1');
insert into public.sq8_squad_members (squad_id, user_id) values ('$SQUAD', '$U2'), ('$SQUAD', '$U3');
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at) values
  ('$M1', '$SQUAD', '$U1', 'one', now() - interval '1 hour'),
  ('$M2', '$SQUAD', '$U1', 'two', now() - interval '1 hour'),
  ('$M3', '$SQUAD', '$U1', 'three', now() - interval '1 hour');
SQL

bump() {
  local user_id="$1" bump_id="$2" original="$3" out="$4"
  psql -v ON_ERROR_STOP=1 -tA >"$out" 2>&1 <<SQL
begin;
select set_config('request.jwt.claim.sub', '$user_id', false);
set role authenticated;
insert into public.sq8_messages (id, squad_id, sender_id, body, sent_at, kind, bump_of_id)
values ('$bump_id', '$SQUAD', '$user_id', 'Bumped', now(), 'bump', '$original');
select pg_sleep(1);
commit;
SQL
}

set +e
bump "$U2" ba300000-0000-4000-8000-000000000001 "$M1" "$tmp/a.out" &
pid_a=$!
bump "$U3" ba300000-0000-4000-8000-000000000002 "$M1" "$tmp/b.out" &
pid_b=$!
wait "$pid_a"; wait "$pid_b"
set -e

n="$(psql -tA -c "select count(*) from public.sq8_messages where kind = 'bump' and bump_of_id = '$M1'")"
cool="$(grep -h 'sq8_bump_message_cooldown' "$tmp/a.out" "$tmp/b.out" | wc -l | tr -d ' ')"
if [ "$n" != "1" ] || [ "$cool" != "1" ]; then
  echo "same-message bump race expected 1 bump and one sq8_bump_message_cooldown, got bumps=$n cooldown=$cool" >&2
  cat "$tmp/a.out" "$tmp/b.out" >&2
  exit 1
fi

set +e
bump "$U1" ba300000-0000-4000-8000-000000000003 "$M2" "$tmp/c.out" &
pid_c=$!
bump "$U1" ba300000-0000-4000-8000-000000000004 "$M3" "$tmp/d.out" &
pid_d=$!
wait "$pid_c"; wait "$pid_d"
set -e

n="$(psql -tA -c "select count(*) from public.sq8_messages where kind = 'bump' and sender_id = '$U1'")"
cool="$(grep -h 'sq8_bump_user_cooldown' "$tmp/c.out" "$tmp/d.out" | wc -l | tr -d ' ')"
if [ "$n" != "1" ] || [ "$cool" != "1" ]; then
  echo "same-person bump race expected 1 bump and one sq8_bump_user_cooldown, got bumps=$n cooldown=$cool" >&2
  cat "$tmp/c.out" "$tmp/d.out" >&2
  exit 1
fi

echo "bump races ok"
