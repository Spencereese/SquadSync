#!/usr/bin/env bash
# Applies the slice 2 migrations to whatever database PG* points at, then
# runs the local RLS checks. Point this at a throwaway Postgres only.
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"

psql -v ON_ERROR_STOP=1 -f "$root/tests/00_harness.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261103_0001_profiles.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261103_0002_squad_members.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261103_0003_messages.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261103_0004_read_state.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261108_0005_own_profile_and_squad_guard.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261108_0006_check_ins.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261109_0007_squad_owner_select.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261109_0007_squad_owner_select.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261109_0008_invites.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261109_0009_realtime_roster.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261109_0010_revoke_anon_invite_rpcs.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261109_0011_invite_capacity_by_members.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261109_0011_invite_capacity_by_members.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261110_0012_device_tokens.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261110_0012_device_tokens.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261110_0013_spot_calls.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261110_0013_spot_calls.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261110_0014_chat_messenger.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261110_0014_chat_messenger.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261110_0015_steam_links.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261110_0015_steam_links.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261110_0016_sessions.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261110_0016_sessions.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261113_0017_side_threads.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261113_0017_side_threads.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261118_0024_side_thread_guards.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261118_0024_side_thread_guards.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261126_0026_thread_push_targets.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261126_0026_thread_push_targets.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_rls.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_recovery.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_check_ins.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_invites.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_invite_anon.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_invite_capacity.sql"
bash "$root/tests/sq8_invite_race.sh"
bash "$root/tests/sq8_invite_rotate_race.sh"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_device_tokens.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_spot_calls.sql"
# 0018-0023 are live (migrations/README.md) but were never applied here, so CI
# tested a pre-0020 spot schema. They go on after the 0013 spot test, the way
# they landed on live data, so the fresh database ends up shaped like live.
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261113_0018_squad_name.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261113_0018_squad_name.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261115_0019_self_leave.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261115_0019_self_leave.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261116_0020_ready_lock.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261116_0020_ready_lock.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261116_0021_rename_squad.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261116_0021_rename_squad.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261117_0022_check_in_details.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261117_0022_check_in_details.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261117_0023_profile_games.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261117_0023_profile_games.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_rename_squad.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_chat_messenger.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_steam_links.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_sessions.sql"
# 0025 goes on after the 0016 test, the way it would land on live data.
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_session_guards_pre.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261126_0025_session_guards.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261126_0025_session_guards.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_session_guards.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_side_thread_guards.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_thread_push.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_thread_create.sql"
# Chat-first round 1. 0027 must change nothing on a live-shaped database.
bash "$root/tests/sq8_spot_reconcile_noop.sh"
# Live's default privileges first, so 0030 is tested against what it fixes.
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_spot_privileges_pre.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261126_0028_game_on.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261126_0028_game_on.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261126_0029_member_invites.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261126_0029_member_invites.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261126_0030_spot_privileges.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261126_0030_spot_privileges.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_spot_shape.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_game_on.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_member_invites.sql"
bash "$root/tests/sq8_game_on_race.sh"
bash "$root/tests/sq8_spot_race.sh"
bash "$root/tests/sq8_spot_expiry_race.sh"
bash "$root/tests/sq8_concurrency.sh"
bash "$root/tests/sq8_cap_unlocked.sh"

# 0032 bump goes on last, the way it would land on live data.
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0032_message_bump.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0032_message_bump.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_message_bump.sql"
bash "$root/tests/sq8_bump_race.sh"

# 0034 (photo bucket) and 0035 (photo messages), on a stand-in storage schema.
psql -v ON_ERROR_STOP=1 -f "$root/tests/00_storage_stub.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0034_chat_media_bucket.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0034_chat_media_bucket.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0035_message_photos.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0035_message_photos.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_message_photos.sql"

# 0036 (unsend) and 0038 (unsent photos unreadable) after the photo files.
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0036_message_unsend.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0036_message_unsend.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0038_unsent_media_unreadable.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0038_unsent_media_unreadable.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_message_unsend.sql"

# 0037 (typing channel policies), on a stand-in realtime schema.
psql -v ON_ERROR_STOP=1 -f "$root/tests/00_realtime_stub.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0037_typing_channel.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261129_0037_typing_channel.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_typing_channel.sql"

# 0039 (push to more than one app bundle), last, the way it would land on live data.
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261207_0039_device_token_bundle.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261207_0039_device_token_bundle.sql"
psql -v ON_ERROR_STOP=1 -f "$root/tests/sq8_device_token_bundle.sql"

# 0040 (bump push context: original sender and unsent flag), proposed. Applied
# twice, like 0039; the test re-applies it once more.
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261207_0040_bump_push_original_sender.sql"
psql -v ON_ERROR_STOP=1 -f "$root/migrations/20261207_0040_bump_push_original_sender.sql"
psql -v ON_ERROR_STOP=1 -v root="$root" -f "$root/tests/sq8_bump_push_original_sender.sql"

echo "sq8 sql tests passed"
