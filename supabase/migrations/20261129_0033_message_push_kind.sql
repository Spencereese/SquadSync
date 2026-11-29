-- 0033: the sq8_messages push webhook carries kind and bump_of_id.
--
-- Live on sfckxrnoiwetmzdycqaa (applied Nov 29, 2026, as message_push_kind,
-- with Spencer's yes, together with 0032 and sq8-notify-message v10).
--
-- The function below mirrors the live definition: it is the text read with
-- pg_get_functiondef before applying, with only 'kind' and 'bump_of_id' added
-- to the record. It keeps the live error handling, where only the
-- net.http_post call sits in its own begin/exception block, so a Vault read
-- error still fails the insert as it did before.
--
-- Apply right after 0032 (it reads new.kind and new.bump_of_id, which 0032 adds),
-- and deploy the sq8-notify-message build that reads them in the same sitting.
-- The order between the function and this file doesn't matter: the current
-- function ignores the extra fields, and the new one treats a body without
-- `kind` as a plain message (the old "New message" banner).
--
-- Replaces sq8.notify_message_push, the live AFTER INSERT trigger function on
-- public.sq8_messages that was set up outside this repo (see 0031's header).
-- Only the webhook record changes: it gains 'kind' and 'bump_of_id'. Everything
-- else is as 0031 describes the live one: security definer, empty search_path,
-- the webhook secret read by name from Vault (sq8_push_webhook_secret) at call
-- time and sent in x-sq8-webhook-secret, the same URL, a 5 s timeout, a no-op
-- without the secret, and a failure is a warning that never blocks the insert.
-- No secret value is in this file.
--
-- Before applying: read the live definition (pg_get_functiondef on
-- 'sq8.notify_message_push'::regproc) and check it differs from this text only
-- in the two new record fields. If live has drifted, fold those two fields into
-- the live text instead of applying this one.
--
-- Needs Vault and pg_net, so supabase/tests/run.sh does not apply it (like 0031).

CREATE OR REPLACE FUNCTION sq8.notify_message_push()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  hook_secret text;
begin
  select decrypted_secret
    into hook_secret
  from vault.decrypted_secrets
  where name = 'sq8_push_webhook_secret'
  limit 1;

  if hook_secret is null then
    return new;
  end if;

  begin
    perform net.http_post(
      url := 'https://sfckxrnoiwetmzdycqaa.supabase.co/functions/v1/sq8-notify-message',
      body := jsonb_build_object(
        'type', 'INSERT',
        'table', 'sq8_messages',
        'schema', 'public',
        'record', jsonb_build_object(
          'id', new.id,
          'squad_id', new.squad_id,
          'sender_id', new.sender_id,
          'kind', new.kind,
          'bump_of_id', new.bump_of_id
        ),
        'old_record', null
      ),
      headers := jsonb_build_object(
        'Content-Type', 'application/json',
        'x-sq8-webhook-secret', hook_secret
      ),
      timeout_milliseconds := 5000
    );
  exception when others then
    raise warning 'sq8_notify_message_push failed: %', sqlstate;
  end;

  return new;
end;
$function$;

revoke all on function sq8.notify_message_push() from public, anon, authenticated;

-- The trigger itself (sq8_messages_push, AFTER INSERT, FOR EACH ROW) already
-- points at this function by name, so it isn't recreated here.

-- Down: re-apply the live definition read before applying (the same function
-- without 'kind' and 'bump_of_id' in the record).
