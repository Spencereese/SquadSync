// Live on sfckxrnoiwetmzdycqaa as version 12 (updated Nov 29, 2026, 8:45 PM CT).
// Version 12 handles every path below:
// - Squad messages: a new sq8_messages row notifies the other current members
//   of that squad. Recipients come from sq8.message_push_targets, which drops
//   the sender.
// - Side-thread replies (0026 targets, 0031 webhook on sq8_thread_messages).
// - Game on (a sq8_spot_calls INSERT with kind = 'game_on'; 0028, 0031 webhook).
// - Bump (a sq8_messages record with kind = 'bump'; 0032, and 0033 which adds
//   kind to that webhook's record).
// - Photo (kind = 'photo'; 0034 + 0035, and 0033 for kind in the record):
//   "<Name> sent a photo: <caption>".
// - Unsend (0036) is an UPDATE and never pushes: the trigger is AFTER INSERT,
//   and this function also ignores UPDATE/DELETE bodies and rows with deleted_at.
// A side-thread reply notifies that thread's members who are still in the
// squad, from sq8.thread_push_targets (0026), which also drops the sender.
// This function uses the service role, so it must not trust a client-supplied
// recipient list. FCM is HTTP v1 with a service-account JWT, not the legacy
// server key.
// A refused send that isn't a dead token is counted in `failed`, logged with
// its status and reason, and returned in `failures` (failures.ts). Tokens are
// only ever shown by their last six characters.
// Not deployed (proposed 0039): each iOS token is sent with the bundle id and
// the APNs environment (sandbox or production) its app recorded when it
// registered the token. A token with no record keeps APNS_BUNDLE_ID and the
// global APNS_SANDBOX setting. A 400 BadDeviceToken is retried once on the
// other APNs host.

import {
  type ApnsEnvironment,
  apnsAuthorization,
  apnsEnvironmentFor,
  apnsHost,
  apnsRetryLogLine,
  apnsTopicFor,
  buildApnsPayload,
  isBadDeviceToken,
  missingApnsSecrets,
  otherApnsEnvironment,
} from "./apns.ts";
import { unauthorizedResponse, webhookAuthorized } from "./auth.ts";
import {
  type PushFailure,
  apnsFailure,
  failureLogLine,
  fcmFailure,
  maxReportedFailures,
  networkFailure,
} from "./failures.ts";
import {
  AccessTokenCache,
  type ServiceAccount,
  buildSquadMessage,
  jwtSigningInput,
  pemToPkcs8,
  tokenShouldBeDropped,
} from "./fcm.ts";
import {
  type ThreadContext,
  buildThreadApnsPayload,
  buildThreadFcmMessage,
  isThreadWebhook,
  readThreadRecord,
  threadApnsHeaders,
  threadBanner,
} from "./thread.ts";
import {
  type BumpContext,
  buildBumpApnsPayload,
  buildBumpFcmMessage,
  bumpBanner,
  readBumpRecord,
} from "./bump.ts";
import {
  type PhotoContext,
  buildPhotoApnsPayload,
  buildPhotoFcmMessage,
  photoBanner,
  readPhotoRecord,
} from "./photo.ts";
import {
  type GameOnContext,
  buildGameOnApnsPayload,
  buildGameOnFcmMessage,
  gameOnApnsHeaders,
  gameOnBanner,
  isGameOnInsert,
  isGameOnWebhook,
  readGameOnRecord,
} from "./gameon.ts";
import { isQuietMessageChange } from "./unsend.ts";

const cors = { "content-type": "application/json" };
const cache = new AccessTokenCache();

type MessageRecord = {
  id?: string;
  squad_id?: string;
  sender_id?: string;
};

/// One device a notification goes to, from sq8_message_push_targets or
/// sq8_thread_push_targets. bundle_id (0039) is the app that registered the
/// token; absent or null on a server without 0039, and then the topic is
/// APNS_BUNDLE_ID.
type PushTargetRow = {
  token: string;
  platform: string;
  bundle_id?: string | null;
  apns_environment?: string | null;
};

/// What one notification carries, per platform. The squad path and the thread
/// path differ only here; the send loop is shared.
type Delivery = {
  apns: () => Record<string, unknown>;
  apnsHeaders: Record<string, string>;
  fcm: (token: string) => { message: Record<string, unknown> };
};

/// A service-role call to a public RPC.
function rpc(url: string, key: string, name: string, args: Record<string, unknown>): Promise<Response> {
  return fetch(`${url}/rest/v1/rpc/${name}`, {
    method: "POST",
    headers: {
      apikey: key,
      authorization: `Bearer ${key}`,
      "content-type": "application/json",
    },
    body: JSON.stringify(args),
  });
}

function missingSecrets(): string[] {
  const names = [
    "SUPABASE_URL",
    "SUPABASE_SERVICE_ROLE_KEY",
    "SQ8_PUSH_WEBHOOK_SECRET",
    "FCM_SERVICE_ACCOUNT_JSON",
  ];
  return names.filter((name) => !Deno.env.get(name));
}

function readAccount(): ServiceAccount | null {
  const raw = Deno.env.get("FCM_SERVICE_ACCOUNT_JSON");
  if (!raw) return null;
  try {
    const parsed = JSON.parse(raw) as Partial<ServiceAccount>;
    if (!parsed.client_email || !parsed.private_key || !parsed.project_id) {
      return null;
    }
    return {
      client_email: parsed.client_email,
      private_key: parsed.private_key,
      project_id: parsed.project_id,
    };
  } catch {
    return null;
  }
}

function readRecord(body: unknown): MessageRecord | null {
  if (!body || typeof body !== "object") return null;
  const record = (body as { record?: unknown }).record;
  if (!record || typeof record !== "object") return null;
  const row = record as MessageRecord;
  if (!row.id || !row.squad_id || !row.sender_id) return null;
  return row;
}

async function signServiceJwt(account: ServiceAccount, nowSeconds: number): Promise<string> {
  const signingInput = jwtSigningInput(account, nowSeconds);
  const pkcs8 = pemToPkcs8(account.private_key);
  const keyBytes = new ArrayBuffer(pkcs8.byteLength);
  new Uint8Array(keyBytes).set(pkcs8);
  const key = await crypto.subtle.importKey(
    "pkcs8",
    keyBytes,
    { name: "RSASSA-PKCS1-v1_5", hash: "SHA-256" },
    false,
    ["sign"],
  );
  const signature = new Uint8Array(
    await crypto.subtle.sign(
      "RSASSA-PKCS1-v1_5",
      key,
      new TextEncoder().encode(signingInput),
    ),
  );
  let binary = "";
  for (const byte of signature) binary += String.fromCharCode(byte);
  const encoded = btoa(binary).replaceAll("+", "-").replaceAll("/", "_").replace(/=+$/, "");
  return `${signingInput}.${encoded}`;
}

async function accessToken(account: ServiceAccount): Promise<string | null> {
  const now = Math.floor(Date.now() / 1000);
  const cached = cache.get(now);
  if (cached) return cached;
  const assertion = await signServiceJwt(account, now);
  const response = await fetch("https://oauth2.googleapis.com/token", {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({
      grant_type: "urn:ietf:params:oauth:grant-type:jwt-bearer",
      assertion,
    }),
  });
  if (!response.ok) return null;
  const minted = await response.json() as { access_token?: string; expires_in?: number };
  if (!minted.access_token) return null;
  const lifetime = minted.expires_in ?? 3600;
  cache.set(minted.access_token, now + lifetime);
  return minted.access_token;
}

Deno.serve(async (request) => {
  // First, before anything else: no secret header, no answer beyond a 401.
  if (
    !webhookAuthorized(
      Deno.env.get("SQ8_PUSH_WEBHOOK_SECRET"),
      request.headers.get("x-sq8-webhook-secret"),
    )
  ) {
    return unauthorizedResponse(cors);
  }

  const requiredMissing = missingSecrets().filter((name) =>
    name !== "FCM_SERVICE_ACCOUNT_JSON"
  );
  const account = readAccount();
  const apnsEnv = {
    APNS_KEY_P8: Deno.env.get("APNS_KEY_P8"),
    APNS_KEY_ID: Deno.env.get("APNS_KEY_ID"),
    APNS_TEAM_ID: Deno.env.get("APNS_TEAM_ID"),
    APNS_BUNDLE_ID: Deno.env.get("APNS_BUNDLE_ID"),
  };
  const apnsMissing = missingApnsSecrets(apnsEnv);
  if (requiredMissing.length > 0 || (!account && apnsMissing.length > 0)) {
    return new Response(
      JSON.stringify({
        ok: false,
        reason: "notifications off",
        missing: [
          ...requiredMissing,
          ...(account ? [] : ["FCM_SERVICE_ACCOUNT_JSON"]),
          ...apnsMissing,
        ],
      }),
      { status: 200, headers: cors },
    );
  }

  const payload = await request.json().catch(() => null);
  const url = Deno.env.get("SUPABASE_URL")!;
  const key = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!;

  let rows: Array<PushTargetRow>;
  let content: Delivery;
  if (isGameOnWebhook(payload)) {
    // A Game on: the group's other members, like a chat message, with its own banner.
    const call = readGameOnRecord(payload);
    if (!call) {
      return new Response(JSON.stringify({ ok: false, reason: "bad payload" }), {
        status: 400,
        headers: cors,
      });
    }
    if (!isGameOnInsert(payload, call)) {
      // An old build's spot call, or an update: nothing to send.
      return new Response(JSON.stringify({ ok: true, sent: 0, reason: "not a new game on" }), {
        status: 200,
        headers: cors,
      });
    }
    const targets = await rpc(url, key, "sq8_message_push_targets", {
      squad: call.squad_id,
      sender: call.caller_id,
    });
    if (!targets.ok) {
      return new Response(
        JSON.stringify({ ok: false, reason: "target lookup failed" }),
        { status: 502, headers: cors },
      );
    }
    rows = await targets.json() as Array<PushTargetRow>;
    let context: GameOnContext | null = null;
    if (rows.length > 0) {
      // The banner still goes out (with plain wording) if this read fails.
      const lookup = await rpc(url, key, "sq8_game_on_push_context", { call_id: call.id });
      if (lookup.ok) {
        const found = await lookup.json().catch(() => []) as GameOnContext[];
        context = found[0] ?? null;
      } else {
        await lookup.body?.cancel();
      }
    }
    const banner = gameOnBanner(context, call);
    content = {
      apns: () => buildGameOnApnsPayload(call, banner),
      apnsHeaders: gameOnApnsHeaders(call),
      fcm: (token) => buildGameOnFcmMessage({ token, record: call, banner }),
    };
  } else if (isThreadWebhook(payload)) {
    // A side-thread reply: its thread's members (not the whole squad), by thread.
    const reply = readThreadRecord(payload);
    if (!reply) {
      return new Response(JSON.stringify({ ok: false, reason: "bad payload" }), {
        status: 400,
        headers: cors,
      });
    }
    const targets = await rpc(url, key, "sq8_thread_push_targets", {
      thread: reply.thread_id,
      sender: reply.sender_id,
    });
    if (!targets.ok) {
      return new Response(
        JSON.stringify({ ok: false, reason: "target lookup failed" }),
        { status: 502, headers: cors },
      );
    }
    rows = await targets.json() as Array<PushTargetRow>;
    let context: ThreadContext | null = null;
    if (rows.length > 0) {
      // The banner still goes out (with plain wording) if this read fails.
      const lookup = await rpc(url, key, "sq8_thread_push_context", {
        thread: reply.thread_id,
        sender: reply.sender_id,
      });
      if (lookup.ok) {
        const found = await lookup.json().catch(() => []) as ThreadContext[];
        context = found[0] ?? null;
      } else {
        await lookup.body?.cancel();
      }
    }
    const banner = threadBanner(context, reply.body);
    content = {
      apns: () => buildThreadApnsPayload(reply, banner),
      apnsHeaders: threadApnsHeaders(reply),
      fcm: (token) => buildThreadFcmMessage({ token, record: reply, banner }),
    };
  } else {
    const record = readRecord(payload);
    if (!record) {
      return new Response(JSON.stringify({ ok: false, reason: "bad payload" }), {
        status: 400,
        headers: cors,
      });
    }
    if (isQuietMessageChange(payload, record)) {
      // An unsend (0036) or any other change to an existing row: never a push.
      return new Response(JSON.stringify({ ok: true, sent: 0, reason: "not a new message" }), {
        status: 200,
        headers: cors,
      });
    }

    const targets = await rpc(url, key, "sq8_message_push_targets", {
      squad: record.squad_id,
      sender: record.sender_id,
    });
    if (!targets.ok) {
      return new Response(
        JSON.stringify({ ok: false, reason: "target lookup failed" }),
        { status: 502, headers: cors },
      );
    }
    rows = await targets.json() as Array<PushTargetRow>;
    const bump = readBumpRecord((payload as { record?: unknown }).record);
    const photo = readPhotoRecord((payload as { record?: unknown }).record);
    if (photo) {
      // A photo (0035, with 0033's kind in the record): same people, its own banner.
      let context: PhotoContext | null = null;
      if (rows.length > 0) {
        // The banner still goes out (as "Someone sent a photo") if this read fails.
        const lookup = await rpc(url, key, "sq8_photo_push_context", { message: photo.id });
        if (lookup.ok) {
          const found = await lookup.json().catch(() => []) as PhotoContext[];
          context = found[0] ?? null;
        } else {
          await lookup.body?.cancel();
        }
      }
      const banner = photoBanner(context);
      content = {
        apns: () => buildPhotoApnsPayload(photo, banner),
        apnsHeaders: {},
        fcm: (token) => buildPhotoFcmMessage({ token, record: photo, banner }),
      };
    } else if (bump) {
      // A bump (0032, with 0033's kind in the record): same people, its own banner.
      let context: BumpContext | null = null;
      if (rows.length > 0) {
        // The banner still goes out (with plain wording) if this read fails.
        const lookup = await rpc(url, key, "sq8_bump_push_context", { message: bump.id });
        if (lookup.ok) {
          const found = await lookup.json().catch(() => []) as BumpContext[];
          context = found[0] ?? null;
        } else {
          await lookup.body?.cancel();
        }
      }
      const banner = bumpBanner(context);
      content = {
        apns: () => buildBumpApnsPayload(bump, banner),
        apnsHeaders: {},
        fcm: (token) => buildBumpFcmMessage({ token, record: bump, banner }),
      };
    } else {
      content = {
        apns: () => buildApnsPayload({
          squadId: record.squad_id!,
          messageId: record.id!,
        }),
        apnsHeaders: {},
        fcm: (token) => buildSquadMessage({
          token,
          squadId: record.squad_id!,
          messageId: record.id!,
        }),
      };
    }
  }

  const bearer = account ? await accessToken(account) : null;
  let apnsBearer: string | null = null;
  if (apnsMissing.length === 0) {
    try {
      apnsBearer = await apnsAuthorization({
        keyPem: apnsEnv.APNS_KEY_P8 ?? "",
        keyId: apnsEnv.APNS_KEY_ID ?? "",
        teamId: apnsEnv.APNS_TEAM_ID ?? "",
        nowSeconds: Math.floor(Date.now() / 1000),
      });
    } catch {
      apnsBearer = null;
    }
  }

  let sent = 0;
  let dropped = 0;
  let skipped = 0;
  const failures: PushFailure[] = [];
  const fail = (failure: PushFailure) => {
    failures.push(failure);
    console.warn(failureLogLine(failure));
  };
  // One APNs POST to one host. Returns the response, or the thrown error.
  const apnsBundleFallback = apnsEnv.APNS_BUNDLE_ID ?? "";
  const postApns = async (
    environment: ApnsEnvironment,
    row: PushTargetRow,
  ): Promise<{ response: Response | null; error: unknown }> => {
    try {
      const response = await fetch(
        `${apnsHost(environment === "sandbox")}/3/device/${row.token}`,
        {
          method: "POST",
          headers: {
            authorization: `bearer ${apnsBearer}`,
            "apns-topic": apnsTopicFor(row.bundle_id, apnsBundleFallback),
            "apns-push-type": "alert",
            "apns-priority": "10",
            ...content.apnsHeaders,
            "content-type": "application/json",
          },
          body: JSON.stringify(content.apns()),
        },
      );
      return { response, error: null };
    } catch (error) {
      return { response: null, error };
    }
  };

  for (const row of rows) {
    if (row.platform === "ios") {
      if (!apnsBearer || !apnsEnv.APNS_BUNDLE_ID) {
        skipped += 1;
        continue;
      }
      // Per token (0039): a recorded sandbox/production picks the host; no
      // record keeps the global APNS_SANDBOX setting.
      const environment = apnsEnvironmentFor(
        row.apns_environment,
        Deno.env.get("APNS_SANDBOX") !== "false",
      );
      const first = await postApns(environment, row);
      if (!first.response) {
        fail(networkFailure("ios", row.token, first.error));
        continue;
      }
      const response = first.response;
      if (response.ok) {
        await response.body?.cancel();
        sent += 1;
        continue;
      }
      const refusal = await response.json().catch(() => null);
      if (response.status === 410) {
        // Unregistered: the token is dead. Cleanup is unchanged.
        const removed = await rpc(url, key, "sq8_drop_device_token", { device_token: row.token });
        if (removed.ok) dropped += 1;
        await removed.body?.cancel();
        continue;
      }
      if (isBadDeviceToken(response.status, refusal)) {
        // BadDeviceToken can mean the token belongs to the other environment.
        // A refused send delivered nothing, so one retry on the other host
        // can't show the notification twice. At most one retry per token.
        const other = otherApnsEnvironment(environment);
        const retry = await postApns(other, row);
        if (!retry.response) {
          console.warn(apnsRetryLogLine({ from: environment, to: other, outcome: "unreachable", status: 0 }));
          fail(apnsFailure(row.token, response.status, refusal));
          continue;
        }
        if (retry.response.ok) {
          await retry.response.body?.cancel();
          console.warn(apnsRetryLogLine({ from: environment, to: other, outcome: "sent", status: retry.response.status }));
          sent += 1;
          continue;
        }
        console.warn(apnsRetryLogLine({
          from: environment,
          to: other,
          outcome: "refused",
          status: retry.response.status,
        }));
        if (retry.response.status === 410) {
          const removed = await rpc(url, key, "sq8_drop_device_token", { device_token: row.token });
          if (removed.ok) dropped += 1;
          await removed.body?.cancel();
          continue;
        }
        // Report the first refusal: it is the host the token was meant for.
        fail(apnsFailure(row.token, response.status, refusal));
        continue;
      }
      fail(apnsFailure(row.token, response.status, refusal));
      continue;
    }
    if (!bearer || !account) {
      skipped += 1;
      continue;
    }
    let response: Response;
    try {
      response = await fetch(
        `https://fcm.googleapis.com/v1/projects/${account.project_id}/messages:send`,
        {
          method: "POST",
          headers: {
            authorization: `Bearer ${bearer}`,
            "content-type": "application/json",
          },
          body: JSON.stringify(content.fcm(row.token)),
        },
      );
    } catch (error) {
      fail(networkFailure("android", row.token, error));
      continue;
    }
    if (response.ok) {
      await response.body?.cancel();
      sent += 1;
      continue;
    }
    const failure = await response.json().catch(() => null);
    if (!tokenShouldBeDropped(failure)) {
      fail(fcmFailure(row.token, response.status, failure));
      continue;
    }
    const removed = await rpc(url, key, "sq8_drop_device_token", { device_token: row.token });
    if (removed.ok) dropped += 1;
    await removed.body?.cancel();
  }

  return new Response(JSON.stringify({
    ok: true,
    sent,
    dropped,
    skipped,
    failed: failures.length,
    failures: failures.slice(0, maxReportedFailures),
    apns: apnsMissing.length === 0 ? "ready" : "key missing",
  }), {
    status: 200,
    headers: cors,
  });
});
